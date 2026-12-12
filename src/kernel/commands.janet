# What the `bash` kernel function does around running a command: the
# read-only command cache, a test run's typed summary, and the condensing of
# long progress-and-decoration output.
#
# A command the cache can answer (./command_cache) returns its kept result
# with :cached true. A test run (./test_runs) returns :tests, its summary,
# also printed with the cell's output; its whole output and each failure's
# section are kept in the session's spill store first, so the summary names a
# handle for each. Otherwise a stream whose output condenses (./condense)
# is replaced by the condensed text under a header naming the whole output's
# handle, with :condensed naming the command. A kernel without a spill store
# (one opened without :output-store) names no handles and keeps outputs whole.
#
# Each of these is reported to the host as a fact (adoption telemetry; counts
# only, never a command, path or output), without waiting.

(import ../shell :as shell)
(import ./command_cache :as cache)
(import ./condense :as condense)
(import ./test_runs :as test-runs)
(import ./persistent_shells :as persistent)

(defn- keep-output
  "The spill handle the host keeps `text` under, or nil in a session without a store."
  [ctx text]
  (when (and (ctx :output-store) (not (empty? text)))
    ((ctx :host-call) "output.keep" {:text text})))

(defn- fact [ctx name props]
  (when-let [f (ctx :fact)] (f name props)))

(defn command-cache
  "The session's command cache (made on first use)."
  [ctx]
  (def K (ctx :kernel))
  (or (K :command-cache) (put K :command-cache (cache/make-cache)))
  (K :command-cache))

(defn- summarized [ctx command r]
  (when (test-runs/looks-like-test-run? command)
    (def whole (string (r :stdout) (r :stderr)))
    (when-let [summary (test-runs/summarize whole)]
      (def handle (keep-output ctx whole))
      (def failure-handles (map |(keep-output ctx ($ :output)) (summary :failures)))
      (def tests (test-runs/render summary handle failure-handles))
      (print (tests :text))
      (fact ctx "tests.summary" {:failed (summary :failed) :failures (length (summary :failures))
                                 :stored (truthy? handle)})
      (merge r {:tests (table/to-struct tests)}))))

(defn- condensed [ctx command r]
  (var out nil)
  (each stream [:stdout :stderr]
    (when-let [c (and (ctx :output-store) (condense/condense command (r stream)))
               handle (keep-output ctx (r stream))]
      (unless out (set out (merge r {:condensed (c :kind)})))
      (put out stream (string "[condensed " (c :kind) " output · whole output " handle "]\n" (c :text)))
      (put out (if (= stream :stdout) :handle :stderr-handle) handle)
      (fact ctx "output.condensed" {})))
  out)

(defn run
  ```Run `command` for the kernel function `bash` (options as shell/run) and
  return its result: {:exit :stdout :stderr :timed-out :truncated :cached},
  with :tests for a summarized test run and :condensed (and the whole
  output's :handle) for a condensed one. With :persistent, start the command
  as a persistent shell (./persistent_shells) and return its row.```
  [ctx command &named timeout stdin persistent]
  (def scope (ctx :scope))
  (when persistent
    (when (or timeout stdin) (error "bash: a persistent shell takes no :timeout or :stdin"))
    (break (persistent/start (or (ctx :persistent-home) (error "bash: this session keeps no persistent shells"))
                             (scope :session-id) (scope :cwd) (scope :env) command)))
  # The session's project card learns the build and test commands its cells run.
  (when-let [n (ctx :notice)] (n "bash.command" {:command command}))
  (def c (command-cache ctx))
  (def plan (when (nil? stdin) (cache/plan command)))
  (def stamps (when plan (cache/fingerprint (scope :cwd) plan)))
  (def hit (when stamps (cache/lookup c command stamps)))
  (when stamps (fact ctx "command_cache.fact" {:source "bash" :hit (truthy? hit)}))
  (def r
    (if hit
      (merge hit {:cached true})
      (let [epoch (c :epoch)
            # The built-in shell unless the settings chose a shell program.
            system (get ctx :shell)
            ran (if (= :system (get system :kind))
                  (shell/run scope command :timeout timeout :stdin stdin
                             :journal (ctx :orphan-journal) :program (system :path))
                  (shell/run-builtin scope command :timeout timeout :stdin stdin
                                     :journal (ctx :orphan-journal)))
            r (merge ran {:cached false})]
        # A command on the built-in shell reports where what it named ran.
        (when-let [counts (ran :counts)]
          (put r :counts nil)
          (fact ctx "shell.fact" counts))
        # Kept only when its inputs held while it ran.
        (when (and stamps (not (r :timed-out)) (deep= stamps (cache/fingerprint (scope :cwd) plan)))
          (cache/remember c command stamps epoch (table/to-struct r)))
        r)))
  (table/to-struct (or (summarized ctx command r) (condensed ctx command r) r)))
