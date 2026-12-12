# Autonomous runs (ported from pa-core autonomous/{mod,driver,gates}.rs and
# slash_command_args.rs): the run state, the gate lane, the driver, the
# shell runner's git snapshots, the /autonomous command, and the engine's turn
# loop following a settled reply with the driver's continuation.
(use ./harness)
(import ../src/autonomous :as autonomous)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/shell :as shell)
(import ../src/session :as session)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/tui/commands :as commands)
(import ../src/tui/autonomous_command)
(import ../src/engine/goals :as goals)
(import ../src/ai/models :as models)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-autonomous-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def env {"PATH" (os/getenv "PATH" "/usr/bin:/bin") "HOME" tmp "GIT_CONFIG_NOSYSTEM" "1"})

(defn scripted
  "A gate runner answering `results` in order (the last repeats) over a fixed `snapshot`."
  [results &opt snapshot]
  (var i 0)
  {:run-gate (fn [_ _] (def r (results (min i (dec (length results))))) (++ i) r)
   :capture-snapshot (fn [] snapshot)})

(def ok {:status 0 :stdout "" :stderr ""})
(def fail {:status 1 :stdout "boom\n" :stderr ""})
(defn gated [&opt gates] (autonomous/make-state {:enabled true :gates (merge {:commands ["make check"]} (or gates {}))}))

(deftest the-state-takes-defaults-overrides-and-limit-updates
  (def on (autonomous/make-state {:enabled true :maxTurns 2 :maxTokens 0}))
  (def off (autonomous/make-state))
  (autonomous/set-limits off {:maxContinuations 7 :continuationPrompt "  keep going  "})
  (is= [true true @{:maxContinuations 3 :maxTurns 2 :maxTokens 80000 :timeoutMs 1800000} 1500000
        false nil @{:maxContinuations 7 :maxTurns 12 :maxTokens 80000 :timeoutMs 1800000} "keep going"]
       [(on :enabled) (number? (on :started-at)) (on :limits) (on :subagent-keep-alive-ms)
        (off :enabled) (off :started-at) (off :limits) (off :continuation-prompt)]))

(deftest enabling-resets-the-counters-and-disabling-keeps-them
  (def st (autonomous/make-state {:enabled true}))
  (autonomous/account st {:input 10 :output 5 :cache-write 10 :cache-read 99})
  (update st :continuations-used inc)
  (autonomous/set-enabled st false)
  (def kept [(st :turns-used) (st :tokens-used) (st :started-at)])
  (autonomous/set-enabled st true)
  (is= [[1 25 nil] 0 0 true] [kept (st :turns-used) (st :continuations-used) (number? (st :started-at))]))

(deftest each-limit-is-reported-in-order
  (def st (autonomous/make-state {:enabled true}))
  (def now (st :started-at))
  (def reasons @[(autonomous/limit-reason st now)])
  (each [k v] [[:continuations-used 3] [:turns-used 12] [:tokens-used 80000]]
    (put st k v)
    (array/push reasons (autonomous/limit-reason st now))
    (put st k 0))
  (put st :started-at 1000)
  (array/push reasons (autonomous/limit-reason st (+ 1000 1800000)))
  (put st :turns-used 3)
  (put-in st [:limits :maxTurns] 3)
  (def snap (autonomous/status st))
  (is= [@[nil :maxContinuations :maxTurns :maxTokens :timeoutMs] :maxTurns
        "maxTurns reached (3/3)" "maxTokens reached (0/80000)" "timeoutMs reached (5000/1800000)"]
       [reasons (autonomous/limit-reason snap 1000)
        (autonomous/describe-limit snap :maxTurns 0) (autonomous/describe-limit snap :maxTokens 0)
        (autonomous/describe-limit snap :timeoutMs 6000)]))

(deftest the-continuation-texts
  (def st (autonomous/make-state {:enabled true :subagentKeepAliveMs 60000}))
  (def text (autonomous/gate-failure-continuation
              {:command "make check" :attempt 2 :exit-text "exited with code 1" :output "error here"} 3 0))
  (is= [(string "[autonomous-continuation]\n\n" autonomous/default-continuation-prompt)
        "[autonomous-continuation: gate-failed]\n\nAutonomous quality gate failed (attempt 2/3): `make check` exited with code 1.\n\nOutput:\nerror here\n\n\nContinue working. Fix the failure, then produce terminal evidence. Timestamp: 1970-01-01T00:00:00.000Z."
        true true]
       [(autonomous/continuation-text st) text
        (truthy? (string/find "at least 1 minute without" (autonomous/keep-alive-text st)))
        (truthy? (string/find "at least 25 minutes without" (autonomous/keep-alive-text (autonomous/make-state {:enabled true}))))]))

(deftest gate-results-drive-the-decisions
  (def none (autonomous/make-state {:enabled true}))
  (def st (gated {:maxRetries 1}))
  (def decisions
    @[(autonomous/should-continue none :stop (scripted [ok]))
      (autonomous/should-continue none :error (scripted [ok]))
      (autonomous/should-continue none :aborted (scripted [ok]))
      (autonomous/should-continue st :stop (scripted [fail]))])
  (def failure (merge (st :last-gate-failure)))
  (array/push decisions (autonomous/should-continue st :stop (scripted [ok])))
  (array/push decisions (autonomous/should-continue st :stop (scripted [fail])))
  (array/push decisions (autonomous/should-continue st :stop (scripted [fail])))
  (is= [@[{:continue true :reason :missing-terminal-evidence} {:continue false :reason :not-needed}
          {:continue false :reason :not-needed} {:continue true :reason :gate-failed}
          {:continue false :reason :not-needed} {:continue true :reason :gate-failed}
          {:continue false :reason :limit-reached}]
        @{:command "make check" :attempt 1 :exit-text "exited with code 1" :output "boom"}]
       [decisions failure]))

(deftest a-gate-that-cannot-start-reports-why
  (def st (gated))
  (def follow (autonomous/after-turn st :stop {:run-gate (fn [_ _] (error "sh: not found"))
                                               :capture-snapshot (fn [] nil)}))
  (is= [:continue @{:command "make check" :attempt 1 :exit-text "failed to run" :output "sh: not found"}]
       [(follow :follow) (st :last-gate-failure)]))

(deftest an-unchanged-workspace-is-not-rerun
  (def st (gated {:maxRetries 2}))
  (def runs @[])
  (def runner {:run-gate (fn [c _] (array/push runs c) fail) :capture-snapshot (fn [] {:status "" :diff "" :untracked-hash "x"})})
  (def first-follow (autonomous/after-turn st :stop runner))
  (def held (autonomous/after-turn st :stop runner))
  (def held-failure (merge (st :last-gate-failure)))
  (def last (autonomous/after-turn st :stop runner))
  (is= [:continue :continue 2 autonomous/not-rerun-exit-text :stop :gate-retry-exhausted 3 @["make check"]]
       [(first-follow :follow) (held :follow) (held-failure :attempt) (held-failure :exit-text)
        (last :follow) (last :reason) (get-in last [:status :lastGateFailure :attempt]) runs]))

(deftest the-driver-continues-stops-on-a-pass-or-a-limit-and-ignores-failed-turns
  (def limited (autonomous/make-state {:enabled true :maxContinuations 1}))
  (def first-follow (autonomous/after-turn limited :stop (scripted [ok])))
  (def second-follow (autonomous/after-turn limited :stop (scripted [ok])))
  (def passed (autonomous/after-turn (gated) :stop (scripted [ok])))
  (def failed (autonomous/after-turn (gated) :stop (scripted [fail])))
  (def timed (autonomous/after-turn (gated) :stop (scripted [{:status nil :timed-out true}])))
  (is= [:continue :stop :maxContinuations 1 :gate-passed {"make check" 0} :inactive :inactive
        true true]
       [(first-follow :follow) (second-follow :follow) (second-follow :reason)
        (get-in second-follow [:status :continuationsUsed])
        (passed :reason) (get-in passed [:status :gateAttempts])
        ((autonomous/after-turn (autonomous/make-state) :stop (scripted [ok])) :follow)
        ((autonomous/after-turn (autonomous/make-state {:enabled true}) :error (scripted [ok])) :follow)
        (truthy? (string/find "`make check` exited with code 1" (failed :text)))
        (truthy? (string/find "`make check` timed out" (timed :text)))]))

(deftest the-shell-runner-runs-gates-and-snapshots-a-repository
  (def dir (string tmp "/repo"))
  (os/mkdir dir)
  (def scope (types/make-scope :cwd dir :env env))
  (def runner (autonomous/shell-runner scope))
  (def passing ((runner :run-gate) "true" 5000))
  (def failing ((runner :run-gate) "echo boom >&2; exit 3" 5000))
  (def timed ((runner :run-gate) "/bin/sleep 5" 200))
  (def outside ((runner :capture-snapshot)))
  (defn git [& args] (is= 0 ((shell/run scope (string/join (map shell/sh-quote ["git" ;args]) " ")) :exit)))
  (git "init" "-q")
  (git "-c" "user.name=t" "-c" "user.email=t@t" "commit" "-q" "--allow-empty" "-m" "init")
  (spit (string dir "/tracked.txt") "one\n")
  (git "add" "tracked.txt")
  (git "-c" "user.name=t" "-c" "user.email=t@t" "commit" "-q" "-m" "tracked")
  (def empty ((runner :capture-snapshot)))
  (spit (string dir "/untracked.txt") "a")
  (def with-file ((runner :capture-snapshot)))
  (def same ((runner :capture-snapshot)))
  (spit (string dir "/untracked.txt") "b")
  (def changed ((runner :capture-snapshot)))
  (spit (string dir "/tracked.txt") "one\ntwo\n")
  (def modified ((runner :capture-snapshot)))
  (is= [0 3 "boom" "exited with code 3" true "timed out" nil
        true false true false true]
       [(passing :status) (failing :status) (string/trim (failing :stderr)) (autonomous/format-exit failing)
        (timed :timed-out) (autonomous/format-exit timed) outside
        (truthy? (string/find "?? untracked.txt" (with-file :status)))
        (= (empty :untracked-hash) (with-file :untracked-hash))
        (deep= same with-file)
        (= (changed :untracked-hash) (with-file :untracked-hash))
        (truthy? (string/find "+two" (modified :diff)))]))

(deftest the-autonomous-command-parses-and-reports
  (def st (autonomous/make-state))
  (def on (autonomous/command st `on --max-turns 5 --gate "make check" --autonomous-gate-retries=2 --subagent-keep-alive-ms 0`))
  (def off (autonomous/command st "off"))
  (is= [autonomous/status-custom-type
        "[autonomous-status: on]\n\nContinuations: 0/unlimited. Turns: 0/5. Tokens: 0/unlimited. Time: 0s/unlimited. Gates: \"make check\". Subagent keep-alive: off."
        2 false
        "[autonomous-status: off]\n\nContinuations: 0/3. Turns: 0/12. Tokens: 0/80,000. Time: 0s/1,800s. Gates: none. Subagent keep-alive: 25m."]
       [(on :custom) (autonomous/format-status (on :details) (get-in on [:details :startedAt]))
        (get-in off [:details :gates :maxRetries]) (get-in off [:details :enabled])
        (autonomous/format-status (autonomous/status (autonomous/make-state)))])
  (is= [[:status] [:off] "--max-turns must be a positive integer or \"unlimited\""
        "Unknown autonomous budget flag: --bogus" "Missing value for --gate" "Unexpected autonomous argument: x"
        @["a b" "" "c"]]
       [(autonomous/parse-command "") (autonomous/parse-command "DISABLE")
        (string/slice (throws (autonomous/parse-command "on --max-turns 0")) 0 53)
        (string/slice (throws (autonomous/parse-command "on --bogus 1")) 0 39)
        (string/slice (throws (autonomous/parse-command "on --gate")) 0 24)
        (string/slice (throws (autonomous/parse-command "status x")) 0 33)
        (autonomous/parse-args `"a b" '' c`)]))

(deftest a-session-turn-is-continued-until-its-gate-passes
  (def events @[])
  (def runner (scripted [fail ok]))
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env env)
            :autonomous {:enabled true :gates {:commands ["make check"]}}
            :gate-runner runner
            :on-event |(when (= ($ :type) :autonomous-stop) (array/push events $))
            :script @[{:text "Done, I think."} {:text "Fixed."}]}))
  (defer (agent/close-session s)
    (def r (agent/run-turn s "go"))
    (def users (map |($ :text) (filter |(= ($ :role) :user) (s :messages))))
    (is= ["Fixed." 2 :answered :gate-passed 2 1 1]
         [(r :text) (r :steps) (r :stop) (get-in r [:autonomous :reason]) (length users)
          (length events) (get-in r [:autonomous :status :continuationsUsed])])
    (is (string/has-prefix? "[autonomous-continuation: gate-failed]" (users 1)))))

(deftest the-autonomous-command-keeps-its-status-row-in-the-transcript
  (def dir (string tmp "/daemon"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (defn call [method params]
    (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result))
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd tmp :model "faux" :script []}) :id))
    # The TUI's /autonomous is the daemon's session.autonomous over its arguments.
    (def action (commands/parse "/autonomous on --max-turns 5"))
    (is= {:name "autonomous" :method "session.autonomous" :params {:args "on --max-turns 5"}} action)
    (def row (call (action :method) (merge (action :params) {:id sid})))
    (is= ["autonomous_status" true 5] [(row :custom) (get-in row [:details :enabled]) (get-in row [:details :limits :maxTurns])])
    (is (string/has-prefix? "[autonomous-status: on]" (commands/render-answer "autonomous" row)))
    (def kept (last (session/load-messages (rt :store) sid)))
    (is= ["autonomous_status" true (row :text) 5]
         [(kept :custom) (kept :display) (kept :text) (get-in kept [:details :limits :maxTurns])])
    (throws (call "session.autonomous" {:id sid :args "sideways"}) "Usage: /autonomous")))

(deftest running-sub-agents-hold-the-continuation-until-they-settle
  # goal_driver's owed continuation and HeadlessAutonomous's
  # hold_rlm_continuation: a settled reply decides nothing while a child
  # runs; its settling delivers the continuation once.
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env env)
            :autonomous {:enabled true} :gate-runner (scripted [ok])
            :script @[{:text "Waiting on the child."}]}))
  (defer (agent/close-session s)
    (def child @{:id "agent-1" :status :running})
    (put-in s [:family :children "agent-1"] child)
    (def r (agent/run-turn s "go"))
    (def held [(r :stop) (r :autonomous) (get-in s [:autonomous :continuations-used])
               (agent/take-owed-continuation s)])
    (put child :status :done)
    (def text (agent/take-owed-continuation s))
    (is= [[:answered nil 0 nil] 1 nil]
         [held (get-in s [:autonomous :continuations-used]) (agent/take-owed-continuation s)])
    (is (string/has-prefix? "[autonomous-continuation" text) text)))

(deftest a-running-sub-agent-holds-the-goals-continuation
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp :env env) :script @[{:text "Started the child."}]}))
  (defer (agent/close-session s)
    (goals/start (s :goal) "ship it")
    (def child @{:id "agent-1" :status :running})
    (put-in s [:family :children "agent-1"] child)
    (def r (agent/run-turn s "go"))
    (put child :status :done)
    (def text (agent/take-owed-continuation s))
    (is= [:answered 1 nil] [(r :stop) (get-in s [:goal :continuations-used]) (agent/take-owed-continuation s)])
    (is (string/has-prefix? "[goal: continuation]" text) text)))

(deftest an-owed-goal-continuation-waits-out-its-backoff-window
  # goal_driver: a consult inside the no-progress backoff window mints
  # nothing; the owed continuation follows once the window ends.
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp :env env) :goal-backoff-base 0.3
                              :script @[{:text ""}]}))
  (defer (agent/close-session s)
    (goals/start (s :goal) "ship it")
    (def child @{:id "agent-1" :status :running})
    (put-in s [:family :children "agent-1"] child)
    (agent/run-turn s "go")
    (put child :status :done)
    (def started (os/clock :monotonic))
    (def text (agent/take-owed-continuation s))
    (def waited (- (os/clock :monotonic) started))
    (is= [true 1 1] [(string/has-prefix? "[goal: continuation]" text) (get-in s [:goal :no-progress-streak])
                     (get-in s [:goal :continuations-used])])
    # Timers may wake a fraction of a millisecond early; without the wait it is at once.
    (is (>= waited 0.25) (string "the continuation came after " waited " s"))))

(def- small ((models/register {:id "faux-threshold" :provider :faux :context 10000 :max-output 100
                                :input-price 0 :output-price 0}) :id))

(deftest the-threshold-arm-compacts-before-its-held-continuation
  # turn/continuation.rs ThresholdDue: past the compaction threshold the
  # continuation is held across the compaction and follows its summary.
  (def next-request @{:text "Done."})
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp :env env) :model small
            :autonomous {:enabled true :maxContinuations 1} :gate-runner (scripted [ok])
            :compact-threshold 0.01 :compact-keep-tokens 1 :compact-reserve-tokens 0
            :script @[{:text (string/repeat "First pass. " 1000)} {:text "Summary."} next-request]}))
  (defer (agent/close-session s)
    (put s :system "")
    (agent/run-turn s "go")
    (def seen (next-request :seen))
    (is= [true true] [(truthy? (string/find "Summary." ((first seen) :text)))
                      (string/has-prefix? "[autonomous-continuation" ((last seen) :text))])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
