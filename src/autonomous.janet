# Autonomous runs (ported from pa-core autonomous): the run state with its
# budget limits and usage accounting, the quality gates evaluated after each
# settled turn, the continuation texts, the per-turn driver the engine's turn
# loop consults, and the `/autonomous` command's arguments and status block.
#
# A run's configuration is the wire's camelCase shape ({:enabled
# :maxContinuations :maxTurns :maxTokens :timeoutMs :continuationPrompt
# :gates {:commands :maxRetries :timeoutMs} :subagentKeepAliveMs}); its status
# is camelCase too. The state is a mutable table the driver updates in place.
#
# A gate runner is a table {:run-gate (fn [command timeout-ms] result)
# :capture-snapshot (fn [] snapshot-or-nil)}; a result is {:status code-or-nil
# :stdout :stderr :error :timed-out :output-truncated}. `shell-runner` runs the
# gates in a session's directory; tests script their own. A failed gate is
# not run again over an unchanged workspace: the git snapshot taken after the
# failure must differ first (a nil snapshot always reruns).

(import ./shell :as shell)
(import ./schedule :as schedule)
(import ./std/sha256 :as sha256)

(def default-continuation-prompt
  "The continuation text's body when the run names none."
  "No human input is available in autonomous mode. Continue working until the host evaluator, verifier, or configured autonomous limits stop the run. If you were asking the user a question, make a reasonable assumption and verify it. If you believe you are blocked, prove it with host-observable evidence, preserve that evidence, and keep looking for safe progress while budget remains. Do not end the session yourself; the verifier/evaluator decides completion when configured gates pass.")

(def default-max-continuations 3)
(def default-max-turns 12)
(def default-max-tokens 80000)
(def default-timeout-ms (* 30 60 1000))
(def default-gate-max-retries 3)
(def default-gate-timeout-ms (* 5 60 1000))
(def default-subagent-keep-alive-ms
  "One keep-alive continuation per 25 minutes of subagent activity, below the default wall-clock budget."
  (* 25 60 1000))
(def max-subagent-keep-alive-ms "The largest keep-alive window accepted." 2147483647)
(def unlimited "The JSON-safe limit that means no cap." 9007199254740991)
(def status-custom-type "The custom row type of `/autonomous` output and the driver's stop rows." "autonomous_status")
(def not-rerun-exit-text "not rerun: workspace unchanged since previous failed gate")

(def- max-gate-output-chars 6000)
(def- snapshot-timeout-ms 10000)
(def- unchanged-note
  "The autonomous gate was not rerun because the workspace has not changed since this failure. Edit source files, tests, or a blocker artifact before attempting to finish again.")

(defn now-ms "Unix milliseconds now." [] (math/floor (* 1000 (os/clock :realtime))))

(defn- normalize [value default] (if (and (number? value) (pos? value)) value default))

(defn- normalize-keep-alive [value]
  (if (= value 0) 0 (min (normalize value default-subagent-keep-alive-ms) max-subagent-keep-alive-ms)))

(defn make-state
  ```A run's state from `config` (nil: disabled with the default limits);
  `defaults` supplies the limits `config` leaves out.```
  [&opt config defaults]
  (def defaults (or defaults {}))
  (def enabled (truthy? (and config (= true (config :enabled)))))
  (defn limit [k default] (normalize (get config k) (normalize (defaults k) default)))
  (def gates (get config :gates {}))
  (def prompt (when-let [p (get config :continuationPrompt)] (string/trim p)))
  @{:enabled enabled :continuations-used 0 :turns-used 0 :tokens-used 0
    :started-at (when enabled (now-ms))
    :limits @{:maxContinuations (limit :maxContinuations default-max-continuations)
              :maxTurns (limit :maxTurns default-max-turns)
              :maxTokens (limit :maxTokens default-max-tokens)
              :timeoutMs (limit :timeoutMs default-timeout-ms)}
    :continuation-prompt (if (and prompt (not (empty? prompt))) prompt default-continuation-prompt)
    :gates @{:commands (array ;(get gates :commands []))
             :maxRetries (normalize (gates :maxRetries) default-gate-max-retries)
             :timeoutMs (normalize (gates :timeoutMs) default-gate-timeout-ms)}
    :gate-attempts @{} :last-gate-failure nil :last-gate-failure-snapshot nil
    :subagent-keep-alive-ms (normalize-keep-alive (when config (config :subagentKeepAliveMs)))})

(defn set-enabled
  "Turn the run on or off; turning it on resets every counter and the failure record."
  [state enabled]
  (put state :enabled enabled)
  (put state :gate-attempts @{})
  (put state :last-gate-failure nil)
  (put state :last-gate-failure-snapshot nil)
  (if enabled
    (merge-into state {:continuations-used 0 :turns-used 0 :tokens-used 0 :started-at (now-ms)})
    (put state :started-at nil))
  state)

(defn set-limits
  "Apply the fields present in `config`; the rest keep their values."
  [state config]
  (def limits (state :limits))
  (each k [:maxContinuations :maxTurns :maxTokens :timeoutMs]
    (put limits k (normalize (config k) (limits k))))
  (when-let [p (config :continuationPrompt)]
    (unless (empty? (string/trim p)) (put state :continuation-prompt (string/trim p))))
  (when-let [g (config :gates)]
    (when (g :commands) (put-in state [:gates :commands] (array ;(g :commands))))
    (each k [:maxRetries :timeoutMs]
      (put-in state [:gates k] (normalize (g k) (get-in state [:gates k])))))
  (when (not= nil (config :subagentKeepAliveMs))
    (put state :subagent-keep-alive-ms (normalize-keep-alive (config :subagentKeepAliveMs))))
  state)

(defn status
  "The run's status snapshot (the wire's camelCase shape)."
  [state]
  (def out @{:enabled (state :enabled) :continuationsUsed (state :continuations-used)
             :turnsUsed (state :turns-used) :tokensUsed (state :tokens-used)
             :limits (table/to-struct (state :limits))
             :gates {:commands (tuple ;(get-in state [:gates :commands]))
                     :maxRetries (get-in state [:gates :maxRetries])
                     :timeoutMs (get-in state [:gates :timeoutMs])}
             :gateAttempts (table/to-struct (state :gate-attempts))
             :subagentKeepAliveMs (state :subagent-keep-alive-ms)})
  (when (state :started-at) (put out :startedAt (state :started-at)))
  (when-let [f (state :last-gate-failure)] (put out :lastGateFailure (table/to-struct f)))
  (table/to-struct out))

(defn token-delta
  "The tokens one model message costs the run: input, output and cache writes (cache reads are repeated context)."
  [usage]
  (+ (get usage :input 0) (get usage :output 0) (get usage :cache-write 0)))

(defn account
  "Account one settled model message's `usage` into an enabled run."
  [state usage]
  (when (state :enabled)
    (update state :turns-used inc)
    (update state :tokens-used + (token-delta (or usage {})))))

(defn limit-reason
  ```The first budget limit `counters` (a state, or a status snapshot) has
  reached at `now` (ms): :maxContinuations, :maxTurns, :maxTokens,
  :timeoutMs, or nil.```
  [counters now]
  (def snapshot? (not= nil (counters :continuationsUsed)))
  (defn used [state-key status-key] (counters (if snapshot? status-key state-key)))
  (def limits (counters :limits))
  (def started (used :started-at :startedAt))
  (cond
    (>= (used :continuations-used :continuationsUsed) (limits :maxContinuations)) :maxContinuations
    (>= (used :turns-used :turnsUsed) (limits :maxTurns)) :maxTurns
    (>= (used :tokens-used :tokensUsed) (limits :maxTokens)) :maxTokens
    (and started (>= (- now started) (limits :timeoutMs))) :timeoutMs
    nil))

(defn describe-limit
  "A limit as `<limit> reached (used/cap)`, from a status snapshot."
  [st reason now]
  (def cap (get-in st [:limits reason]))
  (def used (case reason
              :maxContinuations (st :continuationsUsed)
              :maxTurns (st :turnsUsed)
              :maxTokens (st :tokensUsed)
              :timeoutMs (if (st :startedAt) (max 0 (- now (st :startedAt))) 0)))
  (string/format "%s reached (%d/%d)" reason used cap))

(defn latest-gate-attempt
  "The highest recorded gate attempt of a status snapshot."
  [st]
  (max (get-in st [:lastGateFailure :attempt] 0) ;(values (get st :gateAttempts {})) 0))

(defn exit-stderr
  ```What a headless run reports on stderr (exiting 1) when its autonomous
  run ended without terminal evidence, at `now` (ms): a gate still failing
  (with the limit reached, if one was), or, without gates, the limit that
  stopped it. nil otherwise.```
  [state now]
  (def st (status state))
  (def limit (limit-reason st now))
  (def failure (st :lastGateFailure))
  (cond
    (and failure (st :enabled) (not (empty? (get-in st [:gates :commands]))))
    (string "Autonomous quality gate still failing after attempt " (latest-gate-attempt st) "/"
            (get-in st [:gates :maxRetries]) ": " (failure :exit-text)
            (if limit (string "; autonomous limit reached: " (describe-limit st limit now)) ""))
    (and (st :enabled) (empty? (get-in st [:gates :commands])) limit)
    (string "Autonomous run stopped before terminal evidence; " (describe-limit st limit now))))

(defn continuation-text "The plain continuation's text." [state]
  (string "[autonomous-continuation]\n\n" (state :continuation-prompt)))

(defn gate-failure-continuation
  "The continuation after a failed gate, at `timestamp` (ms)."
  [failure max-retries timestamp]
  (string "[autonomous-continuation: gate-failed]\n\nAutonomous quality gate failed (attempt "
          (failure :attempt) "/" max-retries "): `" (failure :command) "` " (failure :exit-text) ".\n"
          (if (empty? (failure :output)) "" (string "\nOutput:\n" (failure :output) "\n"))
          "\n\nContinue working. Fix the failure, then produce terminal evidence. Timestamp: "
          (schedule/iso timestamp) "."))

(defn keep-alive-text
  "The keep-alive delivered while subagents are still running."
  [state]
  (def minutes (max 1 (div (state :subagent-keep-alive-ms) 60000)))
  (string "[autonomous-continuation: subagent-keep-alive]\n\nSubagents have been running for at least "
          minutes " minute" (if (= minutes 1) "" "s")
          " without a reply or exit being delivered. Check their status (for example agent_observe, rlm.list_subagents, or process inspection) and cancel or unblock any that are hung; then continue working."))

# ------------------------------------------------------------------
# Gates

(defn format-exit
  "How a gate's process ended, in words."
  [result]
  (cond
    (result :timed-out) "timed out"
    (result :error) (result :error)
    (result :status) (string "exited with code " (result :status))
    "killed by signal"))

(defn truncate-output
  ```Keep a failing gate's output within `cap`: [:head n] the first n
  characters, [:tail n] the last n (where test runners print their summary).```
  [output truncated cap]
  (def [side n] cap)
  (if (and (<= (length output) n) (not truncated))
    output
    (case side
      :head (string (string/slice output 0 (min n (length output))) "\n... [truncated]")
      :tail (string "[truncated] ...\n" (string/slice output (max 0 (- (length output) n)))))))

(defn- attempt-result [attempt max-retries] (if (> attempt max-retries) :retry-exhausted :failed))

(defn run-gate-lane
  ```Run `policy`'s commands ({:commands :max-retries :timeout-ms :output-cap
  :unchanged-note}) in order through `runner`; the first failure wins.
  `memory` is the lane's failure memory (a table with :gate-attempts,
  :last-gate-failure and :last-gate-failure-snapshot), updated in place.
  Returns :passed, :failed or :retry-exhausted.```
  [policy memory runner]
  (def attempts (memory :gate-attempts))
  (var outcome nil)
  (each command (policy :commands)
    (unless outcome
      (def current ((runner :capture-snapshot)))
      (def last (memory :last-gate-failure))
      (if (and last (= (last :command) command) (memory :last-gate-failure-snapshot)
               current (deep= current (memory :last-gate-failure-snapshot)))
        (let [attempt (inc (get attempts command (last :attempt)))]
          (put attempts command attempt)
          (put memory :last-gate-failure
               (merge last {:attempt attempt :exit-text not-rerun-exit-text :output (policy :unchanged-note)}))
          (set outcome (attempt-result attempt (policy :max-retries))))
        (let [[ran result] (protect ((runner :run-gate) command (policy :timeout-ms)))]
          (cond
            # A spawn failure counts as a failed attempt; its error is the output.
            (not ran)
            (let [attempt (inc (get attempts command 0))]
              (put attempts command attempt)
              (put memory :last-gate-failure @{:command command :attempt attempt :exit-text "failed to run"
                                               :output (string result)})
              (put memory :last-gate-failure-snapshot nil)
              (set outcome (attempt-result attempt (policy :max-retries))))
            (and (= 0 (result :status)) (nil? (result :error)) (not (result :timed-out)))
            (do (put attempts command 0)
              (when (and last (= (last :command) command))
                (put memory :last-gate-failure nil)
                (put memory :last-gate-failure-snapshot nil)))
            (let [attempt (inc (get attempts command 0))
                  output (string/trim (string/join (filter |(not (empty? $))
                                                           [(get result :stdout "") (get result :stderr "")]) "\n"))]
              (put attempts command attempt)
              (put memory :last-gate-failure
                   @{:command command :attempt attempt :exit-text (format-exit result)
                     :output (truncate-output output (result :output-truncated) (policy :output-cap))})
              (put memory :last-gate-failure-snapshot ((runner :capture-snapshot)))
              (set outcome (attempt-result attempt (policy :max-retries)))))))))
  (unless outcome
    (put memory :last-gate-failure nil)
    (put memory :last-gate-failure-snapshot nil))
  (or outcome :passed))

(defn should-continue
  ```Whether a settled turn ending with `stop-reason` (:stop, :error,
  :aborted, ...) is followed by a continuation: gates first (a pass stops the
  run), then the budget limits. Returns {:continue bool :reason r}, r one of
  :missing-terminal-evidence, :gate-failed, :not-needed, :limit-reached.```
  [state stop-reason runner]
  (if (or (not (state :enabled)) (index-of stop-reason [:error :aborted]))
    {:continue false :reason :not-needed}
    (let [gate (unless (empty? (get-in state [:gates :commands]))
                 (run-gate-lane {:commands (get-in state [:gates :commands])
                                 :max-retries (get-in state [:gates :maxRetries])
                                 :timeout-ms (get-in state [:gates :timeoutMs])
                                 :output-cap [:head max-gate-output-chars]
                                 :unchanged-note unchanged-note}
                                state runner))
          limit (limit-reason state (now-ms))]
      (case gate
        :passed {:continue false :reason :not-needed}
        :retry-exhausted {:continue false :reason :limit-reached}
        :failed (if limit {:continue false :reason :limit-reached} {:continue true :reason :gate-failed})
        (if limit {:continue false :reason :limit-reached} {:continue true :reason :missing-terminal-evidence})))))

(defn hold-for-rlm-work
  ```Hold the continuation of a settled turn while sub-agents of the session
  still run (TS `_holdAutonomousContinuationForRlmWork`): only a flag
  (:awaits-rlm-work) is set, nothing is decided or counted until they
  settle (engine/turn's take-owed-continuation). A disabled run or one past
  a limit holds nothing, so the usual decision applies its stop. Returns
  whether the hold owns the turn's end.```
  [state]
  (when (and (state :enabled) (nil? (limit-reason state (now-ms))))
    (put state :awaits-rlm-work true)
    true))

(defn after-turn
  ```The follow-up of one settled turn whose last model message ended with
  `stop-reason`: {:follow :inactive} (the run does not apply), {:follow
  :continue :text t} (the next turn's user message), or {:follow :stop
  :reason r :status s}, r one of :gate-passed, :gate-retry-exhausted or a
  limit keyword (see `limit-reason`).```
  [state stop-reason runner]
  (if (or (not (state :enabled)) (index-of stop-reason [:error :aborted]))
    {:follow :inactive}
    (let [decision (should-continue state stop-reason runner)]
      (cond
        (decision :continue)
        (do (update state :continuations-used inc)
          {:follow :continue
           :text (if-let [f (and (= (decision :reason) :gate-failed) (state :last-gate-failure))]
                   (gate-failure-continuation f (get-in state [:gates :maxRetries]) (now-ms))
                   (continuation-text state))})
        (= (decision :reason) :not-needed)
        {:follow :stop :reason :gate-passed :status (status state)}
        {:follow :stop :reason (or (limit-reason state (now-ms)) :gate-retry-exhausted) :status (status state)}))))

# Paths whose churn between attempts is never gate-relevant work.
(def- snapshot-excludes ["verification" "target" ".vf-prime-agent" "Cargo.lock" "submission.tar.gz" "runner_args.log"])

# Every snapshot probe starts with these: the fsmonitor hook and index-write
# hooks never run and the user's index is never written. `.gitattributes`
# clean/process filters still run on modified tracked files; no flag
# disables them. The probes' environment allows no transport, so a promisor
# lazy fetch fails closed.
(def- git-overrides ["-c" "core.fsmonitor=false" "-c" "diff.autoRefreshIndex=false" "--no-optional-locks"])
(def- git-env {"GIT_ALLOW_PROTOCOL" "" "GIT_NO_LAZY_FETCH" "1"})

(defn capture-snapshot
  ```The git worktree state of `scope`'s directory: {:status porcelain
  :diff against HEAD :untracked-hash over the untracked files' contents}, or
  nil when any probe fails (not a repository, a timeout, truncated output).```
  [scope]
  (def stat (os/stat (scope :cwd)))
  (when (and stat (= :directory (stat :mode)))
    (def pathspec ["--" "." ;(map |(string ":(exclude)" $) snapshot-excludes)])
    (defn git [args &opt stdin]
      (def r (shell/run scope (string/join (map shell/sh-quote ["git" ;git-overrides ;args]) " ")
                        :timeout (/ snapshot-timeout-ms 1000) :env git-env :stdin stdin))
      (when (and (= 0 (r :exit)) (not (r :timed-out)) (zero? (r :truncated))) (r :stdout)))
    (when-let [st (git ["status" "--porcelain=v1" "-z" "-uall" "--no-renames" "--ignore-submodules=none" ;pathspec])
               diff (git ["diff" "--no-ext-diff" "--no-textconv" "--submodule=short" "--binary" "HEAD"
                          "--ignore-submodules=none" ;pathspec])]
      (def untracked (sort (map |(string/slice $ 3) (filter |(string/has-prefix? "?? " $) (string/split "\0" st)))))
      # Regular files hash by content (one git call, no filters); a symlink by
      # its target; anything else by its size and modification time.
      (def files (filter |(= :file (get (os/lstat (string (scope :cwd) "/" $)) :mode)) untracked))
      (def hashes (if (empty? files) @[]
                    (string/split "\n" (string/trimr (or (git ["hash-object" "--no-filters" "--stdin-paths"]
                                                             (string/join files "\n"))
                                                        "")))))
      (def file-hash (zipcoll files hashes))
      (def aggregate @"")
      (each path untracked
        (def full (string (scope :cwd) "/" path))
        (def info (os/lstat full))
        (buffer/push aggregate path "\0"
                     (cond
                       (nil? info) "missing"
                       (= :link (info :mode)) (string "symlink:" (os/readlink full))
                       (= :file (info :mode)) (string "file:" (get file-hash path "unreadable"))
                       (string "other:" (info :size) ":" (info :modified)))
                     "\0"))
      {:status st :diff diff :untracked-hash (sha256/digest aggregate)})))

(defn shell-runner
  "The product gate runner: each gate under /bin/sh in `scope`'s directory."
  [scope]
  {:run-gate (fn [command timeout-ms]
               (def r (shell/run scope command :timeout (/ timeout-ms 1000)))
               {:status (unless (r :timed-out) (r :exit)) :stdout (r :stdout) :stderr (r :stderr)
                :timed-out (r :timed-out) :output-truncated (pos? (r :truncated))})
   :capture-snapshot (fn [] (capture-snapshot scope))})

# ------------------------------------------------------------------
# The /autonomous command

(def usage
  "The `/autonomous` usage line."
  "Usage: /autonomous [status|off] or /autonomous on [--max-continuations <n|unlimited>] [--max-turns <n|unlimited>] [--max-tokens <n|unlimited>] [--timeout-ms <n|unlimited>] [--gate <command>] [--gate-retries <n>] [--gate-timeout-ms <n>] [--subagent-keep-alive-ms <n>]")

(defn parse-args
  ```Split a command's argument text into words: whitespace separates, single
  or double quotes group (an explicitly quoted word may be empty).```
  [text]
  (def out @[])
  (def current @"")
  (var quote nil)
  (var quoted false)
  (each c text
    (cond
      quote (if (= c quote) (set quote nil) (buffer/push-byte current c))
      (or (= c (chr `"`)) (= c (chr "'"))) (do (set quote c) (set quoted true))
      (index-of c [(chr " ") (chr "\t") (chr "\n") (chr "\r")])
      (when (or (pos? (length current)) quoted)
        (array/push out (string current))
        (buffer/clear current)
        (set quoted false))
      (buffer/push-byte current c)))
  (when (or (pos? (length current)) quoted) (array/push out (string current)))
  out)

(defn- budget-int [flag value allow-unlimited]
  (def digits (string/replace-all "_" "" (string/replace-all "," "" value)))
  (cond
    (and allow-unlimited (= "unlimited" (string/ascii-lower value))) unlimited
    (and (not (empty? digits)) (not (string/has-prefix? "0" digits))
         (all |(<= 48 $ 57) digits) (<= (length digits) 16))
    (scan-number digits)
    (errorf "--%s must be a positive integer%s. %s" flag (if allow-unlimited ` or "unlimited"` "") usage)))

(defn- keep-alive-int [value]
  (def digits (string/replace-all "_" "" (string/replace-all "," "" value)))
  (def n (when (and (not (empty? digits)) (all |(<= 48 $ 57) digits) (<= (length digits) 16)
                    (or (= digits "0") (not (string/has-prefix? "0" digits))))
           (scan-number digits)))
  (if (and n (<= n max-subagent-keep-alive-ms))
    n
    (errorf "--subagent-keep-alive-ms must be 0 or a positive integer up to %d. %s" max-subagent-keep-alive-ms usage)))

(def- budget-flags ["max-continuations" "max-turns" "max-tokens" "timeout-ms" "gate" "gate-retries"
                    "gate-timeout-ms" "subagent-keep-alive-ms"])

(defn parse-budget-options
  ```A run's configuration from `--flag value` and `--flag=value` words (the
  `--autonomous-` CLI spelling is accepted too). Naming any budget limit
  makes the ones left unnamed unlimited.```
  [words]
  (def config @{})
  (def gates @{})
  (def commands @[])
  (var i 0)
  (while (< i (length words))
    (def word (words i))
    (unless (string/has-prefix? "--" word) (errorf "Unexpected autonomous argument: %s. %s" word usage))
    (def eq (string/find "=" word))
    (def raw (if eq (string/slice word 0 eq) word))
    (def flag (cond (string/has-prefix? "--autonomous-" raw) (string/slice raw 13) (string/slice raw 2)))
    (unless (index-of flag budget-flags) (errorf "Unknown autonomous budget flag: %s. %s" raw usage))
    (var value (when eq (string/slice word (inc eq))))
    (unless value
      (def next (get words (inc i)))
      (when (or (nil? next) (string/has-prefix? "--" next)) (errorf "Missing value for %s. %s" raw usage))
      (set value next)
      (++ i))
    (when (empty? value) (errorf "Missing value for %s. %s" raw usage))
    (case flag
      "gate" (array/push commands value)
      "gate-retries" (put gates :maxRetries (budget-int flag value false))
      "gate-timeout-ms" (put gates :timeoutMs (budget-int flag value false))
      "max-continuations" (put config :maxContinuations (budget-int flag value true))
      "max-turns" (put config :maxTurns (budget-int flag value true))
      "max-tokens" (put config :maxTokens (budget-int flag value true))
      "timeout-ms" (put config :timeoutMs (budget-int flag value true))
      "subagent-keep-alive-ms" (put config :subagentKeepAliveMs (keep-alive-int value)))
    (++ i))
  (unless (empty? commands) (put gates :commands commands))
  (unless (empty? gates) (put config :gates gates))
  (when (some |(config $) [:maxContinuations :maxTurns :maxTokens :timeoutMs])
    (each k [:maxContinuations :maxTurns :maxTokens :timeoutMs]
      (unless (config k) (put config k unlimited))))
  config)

(defn parse-command
  ````/autonomous [status|off|on <budget flags>]` as [:status], [:off] or
  [:on config]; a usage error otherwise.````
  [text]
  (def words (parse-args text))
  (def sub (string/ascii-lower (get words 0 "status")))
  (cond
    (= sub "status") (if (> (length words) 1)
                       (errorf "Unexpected autonomous argument: %s. %s" (words 1) usage)
                       [:status])
    (index-of sub ["on" "enable" "enabled"]) [:on (parse-budget-options (array/slice words 1))]
    (index-of sub ["off" "disable" "disabled"]) (if (> (length words) 1)
                                                  (errorf "Unexpected autonomous argument: %s. %s" (words 1) usage)
                                                  [:off])
    (error usage)))

(defn- format-count [n]
  (if (= n unlimited)
    "unlimited"
    (let [digits (string n) out @""]
      (eachp [i c] digits
        (when (and (pos? i) (zero? (% (- (length digits) i) 3))) (buffer/push out ","))
        (buffer/push-byte out c))
      (string out))))

(defn format-status
  "The `[autonomous-status: on|off]` block of a status snapshot, at `now` (ms)."
  [st &opt now]
  (def now (or now (now-ms)))
  (def limits (st :limits))
  (def keep (get st :subagentKeepAliveMs 0))
  (string "[autonomous-status: " (if (st :enabled) "on" "off") "]\n\nContinuations: "
          (format-count (st :continuationsUsed)) "/" (format-count (limits :maxContinuations))
          ". Turns: " (format-count (st :turnsUsed)) "/" (format-count (limits :maxTurns))
          ". Tokens: " (format-count (st :tokensUsed)) "/" (format-count (limits :maxTokens))
          ". Time: " (if (st :startedAt) (div (max 0 (- now (st :startedAt))) 1000) 0) "s/"
          (if (= (limits :timeoutMs) unlimited) "unlimited" (string (format-count (div (limits :timeoutMs) 1000)) "s"))
          ". Gates: " (if (empty? (get-in st [:gates :commands])) "none"
                        (string/join (map |(string `"` $ `"`) (get-in st [:gates :commands])) ", "))
          ". Subagent keep-alive: " (cond (zero? keep) "off"
                                          (>= keep 60000) (string (format-count (div keep 60000)) "m")
                                          (string (format-count keep) "ms"))
          "."))

(defn command
  ```Apply `/autonomous <text>` to `state`: on (with its budget flags), off, or
  status. Returns the `autonomous_status` row {:custom :text :details}.```
  [state text]
  (def parsed (parse-command text))
  (case (parsed 0)
    :on (do (set-enabled state true) (set-limits state (parsed 1)))
    :off (set-enabled state false)
    :status nil)
  (def st (status state))
  {:custom status-custom-type :text (format-status st) :details st})
