# What bounds a turn (agent/loop.janet, agent/loop-guard.janet, agent/task.janet): no step
# cap or context budget unless one is given, as in OMP; OMP's tool-call loop guard steers a
# model that repeats a call; a subagent stops at 1.5x its soft request budget.
(defn assistant [stop & content] {:role :assistant :content content :stop stop :usage (usage)})
(defn call [id name args] {:type :tool-call :id id :name name :arguments args})
(defn text [t] {:type :text :text t})
(defn user-texts [request]
  (seq [m :in (request :messages) :when (= :user (m :role))] (get-in m [:content 0 :text])))
(def big (string/repeat "x" 40000))

# An agent as open-agent builds it, its model scripted: (step i request) answers request i
# (from 1); its tools are `probe`, answering "ok <arguments' n>" (big with :big), and `wait`,
# answering as omp's wait with nothing to wait for (a useless result). It runs prompts
# (default ["go"]) as turns and returns the last one's result.
(defn run-agent [config step &opt prompts]
  (def requests @[])
  (def a (open-agent (merge {:registry (standard-registry) :provider :openai :model "m" :root "." :access :read
                             :system "s" :tools :eval} config)))
  (defer ((a :close))
    (def tools (get-in a [:agent :tools]))
    (define-tool tools {:name "probe" :description "probe" :params [[:n :string false] [:big :boolean false]]
                        :run (fn [args] (if (args :big) big (string "ok " (args :n))))})
    (define-tool tools {:name "wait" :description "wait" :params [[:n :string false]]
                        :run (fn [_] {:content [(text wait-nothing)] :useless true})})
    (put (a :agent) :call (fn [request on-event]
                            (array/push requests request)
                            (step (length requests) request)))
    (def result (last (map |((a :run) $) (or prompts ["go"]))))
    [result requests]))

# A model that calls probe with new arguments until request n, then answers.
(defn explorer [n &opt args]
  (fn [i _]
    (if (< i n)
      (assistant :tool-use (call (string "c" i) "probe" (merge {:n (string i)} (or args {}))))
      (assistant :stop (text "done")))))

# --- no default step cap ---------------------------------------------------------------
(let [[result requests] (run-agent {} (explorer 40))]
  (assert (= :complete (result :status)) (string/format "%q" (result :status)))
  (assert (= 40 (result :steps) (length requests))))
# An explicit cap still stops the turn.
(let [[result requests] (run-agent {:steps 3} (explorer 40))]
  (assert (deep= [:budget 3 3] [(result :status) (result :steps) (length requests)])))

# --- no default context budget: nothing is hidden; an explicit budget hides --------------
(defn stubs [request]
  (seq [m :in (request :messages) :when (and (= :tool-result (m :role)) (string/find "[result hidden" (get-in m [:content 0 :text])))]
    (m :id)))
(let [[result requests] (run-agent {} (explorer 16 {:big true}))]
  (assert (= :complete (result :status)))
  (assert (empty? (stubs (last requests))) "a 150k-token context is not hidden by default"))
# A given budget hides the oldest results until the rest fits.
(let [[result requests] (run-agent {:context-budget 50000} (explorer 16 {:big true}))]
  (assert (= :complete (result :status)))
  (assert (deep= (map |(string "c" $) (range 1 12)) (stubs (last requests))) (string/format "%q" (stubs (last requests)))))

# --- the tool-call loop guard ------------------------------------------------------------
(def corrective
  (string "<system-interrupt reason=\"tool_call_loop_detected\">\n"
          "The `probe` call pattern repeated for 5 consecutive turns:\n"
          "`{\"n\":\"same\"}`\n\n"
          "Last result (truncated): `ok same`\n\n"
          "NEVER repeat the `probe` call pattern this turn. Change the operation or choose a different tool. Summarize findings and yield if complete.\n"
          "</system-interrupt>"))
# A model that repeats one call (named name) until it is told otherwise, then answers;
# 12 requests at most.
(defn repeater [name args]
  (fn [i request]
    (if (or (= i 12) (string/find "tool_call_loop_detected" (or (last (user-texts request)) "")))
      (assistant :stop (text "changed course"))
      (assistant :tool-use (call (string "r" i) name args)))))
(defn interrupts [requests] (seq [r :in requests t :in (user-texts r) :when (string/find "tool_call_loop_detected" t)] t))

# The fifth identical turn earns OMP's corrective before the next request (default threshold 5).
(let [[result requests] (run-agent {} (repeater "probe" {:n "same"}))]
  (assert (= :complete (result :status)))
  (assert (= 6 (length requests)) (string (length requests)))
  (assert (= corrective (last (user-texts (last requests)))) (last (user-texts (last requests))))
  (assert (= 1 (length (interrupts requests)))))
# Exempt tools (OMP's default wait, or model.toolCallLoopGuard.exemptTools) and a disabled
# guard never steer; the threshold is a setting.
(defn interrupted [config name]
  (def [_ requests] (run-agent config (repeater name {:n "same"})))
  [(length requests) (length (interrupts requests))])
(assert (deep= [12 0] (interrupted {} "wait")))
(assert (deep= [12 0] (interrupted {:settings {"model" {"toolCallLoopGuard" {"exemptTools" ["probe"]}}}} "probe")))
(assert (deep= [12 0] (interrupted {:settings {"model.toolCallLoopGuard.enabled" false}} "probe")))
(assert (deep= [3 1] (interrupted {:settings {"model" {"toolCallLoopGuard" {"threshold" 2}}}} "probe")))
# A wait that had nothing to wait for (useless) is skipped, not a reset: alternating it with
# a repeated call is still a loop (threshold 3: the third probe earns the corrective).
(let [[_ requests] (run-agent {:settings {"model.toolCallLoopGuard.threshold" 3}}
                              (fn [i request]
                                (cond
                                  (string/find "tool_call_loop_detected" (or (last (user-texts request)) ""))
                                  (assistant :stop (text "changed course"))
                                  (= i 20) (assistant :stop (text "never told"))
                                  (odd? i) (assistant :tool-use (call (string "r" i) "probe" {:n "same"}))
                                  (assistant :tool-use (call (string "w" i) "wait" {})))))]
  (assert (deep= [6 1] [(length requests) (length (interrupts requests))])))
# A turn's corrective is its own: one owed by a turn that ran out of steps is dropped, not
# delivered after the next prompt; the repetition still counts in the next turn.
(let [[_ requests] (run-agent {:steps 5} (repeater "probe" {:n "same"}) ["go" "again"])]
  (assert (= "again" (last (user-texts (requests 5)))) (last (user-texts (requests 5))))
  (assert (deep= [7 1] [(length requests) (length (interrupts requests))])))
# An injected message spends no step: five repeats, the corrective and the answer fit six.
(let [[result requests] (run-agent {:steps 6} (repeater "probe" {:n "same"}))]
  (assert (deep= [:complete 6 6] [(result :status) (result :steps) (length requests)])))

# The detector (OMP ToolCallLoopGuard.recordTurn) on its own.
(defn turns [guard & specs]
  (last (seq [[content unresolved] :in specs]
          (def message {:role :assistant :content content})
          (loop-guard-record guard {:message message
                                    :results (seq [c :in content :when (= :tool-call (c :type))]
                                               {:role :tool-result :id (c :id) :name (c :name) :content [(text (string "result of " (c :id)))]})
                                    :unresolved (if unresolved (tabseq [c :in content :when (= :tool-call (c :type))] (c :id) true) {})}))))
# Prose digits are erased while the assistant's text repeats; path and progress keys keep
# theirs; the intent field is ignored.
(assert (deep= {:kind :repeated-tool-call :tool-name "bash" :count 3 :result-summary "result of b3"
                :arguments-summary `{"command":"sleep 3"}`}
               (turns (new-loop-guard 3 [])
                      [[(text "polling") (call "b1" "bash" {:command "sleep 1" :i "first"})]]
                      [[(text "polling") (call "b2" "bash" {:command "sleep 2"})]]
                      [[(text "polling") (call "b3" "bash" {:command "sleep 3"})]])))
(assert (nil? (turns (new-loop-guard 3 [])
                     [[(text "next page") (call "p1" "grep" {:pattern "x" :offset 1})]]
                     [[(text "next page") (call "p2" "grep" {:pattern "x" :offset 2})]]
                     [[(text "next page") (call "p3" "grep" {:pattern "x" :offset 3})]])))
(assert (nil? (turns (new-loop-guard 3 [])
                     [[(call "s1" "bash" {:command "sleep 1"})]]
                     [[(call "s2" "bash" {:command "sleep 2"})]]
                     [[(call "s3" "bash" {:command "sleep 3"})]]))
        "without repeated text only exact repeats count")
# A turn without tool calls, or of exempt calls only, ends the run.
(assert (nil? (turns (new-loop-guard 2 ["wait"])
                     [[(call "a" "probe" {})]] [[(call "w" "wait" {})]] [[(call "a2" "probe" {})]])))
(assert (nil? (turns (new-loop-guard 2 ["wait"]) [[(call "w1" "wait" {})]] [[(call "w2" "wait" {})]])))
(assert (nil? (turns (new-loop-guard 2 [])
                     [[(call "a" "probe" {})]] [[(text "thinking")]] [[(call "a2" "probe" {})]])))
# Turns that called only missing tools count, whatever their names, and win a tie.
(def missing (turns (new-loop-guard 2 [])
                    [[(call "m1" "nope" {:x 1})] true] [[(call "m2" "other" {:y 2})] true]))
(assert (deep= {:kind :unresolved-tool-call :tool-name "other" :count 2 :result-summary "result of m2"
                :arguments-summary `{"y":2}`} missing))
(assert (= (string "<system-interrupt reason=\"tool_call_loop_detected\">\n"
                   "Your last 2 turns called only tools that do not exist. Latest: `other` with\n"
                   "`{\"y\":2}`\n\nLast result (truncated): `result of m2`\n\n"
                   "NEVER call a tool name that is not in your tool definitions. Call one of your defined tools by its exact name, or summarize findings and yield if complete.\n"
                   "</system-interrupt>")
           (loop-guard-redirect missing)))
# Through the hook, a call naming no tool of the agent's is unresolved.
(let [[result requests] (run-agent {} (repeater "nope" {:n "x"}))]
  (assert (= 6 (length requests)))
  (assert (string/find "Your last 5 turns called only tools that do not exist. Latest: `nope`" (last (interrupts requests)))))

# --- a subagent's soft request budget ----------------------------------------------------
(assert (deep= [200 100 100 150 100 0 7 0]
               [(task-request-budget "task" {}) (task-request-budget "scout" {}) (task-request-budget "sonic" {})
                (task-request-budget "task" {"task.softRequestBudget" 150})
                (task-request-budget "scout" {"task.softRequestBudget" 150})
                (task-request-budget "task" {"task.softRequestBudget" 0})
                (task-request-budget "scout" {"task" {"agentSoftRequestBudget" {"scout" 7}}})
                (task-request-budget "scout" {"task" {"agentSoftRequestBudget" {"scout" 0}}})]))
# Budget 4: the notice before the fifth request, the turn stopped after the sixth.
(defn budgeted [settings]
  (def requests @[])
  (def child {:agent @{:context (new-context) :model "m" :tools @{"probe" {:name "probe" :params [] :run (fn [_] "ok")}}
                       :call (fn [request _] (array/push requests request)
                               (assistant :tool-use (call (string "c" (length requests)) "probe" {})))}})
  (task-budget-child child "task" settings)
  (def result (agent-turn (child :agent) "go"))
  [(result :status) (length requests) (seq [r :in requests t :in (user-texts r) :when (string/has-prefix? "[budget" t)] t)])
(def [status sent notices] (budgeted {"task.softRequestBudget" 4}))
(assert (deep= [:budget 6] [status sent]))
(assert (= "[budget notice] You have used 4 requests in this run (soft budget: 4). Wrap up now: finish the current step and deliver your final report. At 6 requests the run is force-stopped."
           (first notices)))
(assert (= 2 (length notices)) "the notice is sent once (both later requests carry it)")
(assert (deep= [:budget 6 @[]] (budgeted {"task.softRequestBudget" 4 "task.softRequestBudgetNotice" false})))
# Budgets are non-negative integer request counts; anything else is the default.
(assert (deep= [200 200 200 100 100]
               [(task-request-budget "task" {"task.softRequestBudget" -5})
                (task-request-budget "task" {"task.softRequestBudget" 1.5})
                (task-request-budget "task" {"task.softRequestBudget" "50"})
                (task-request-budget "scout" {"task.agentSoftRequestBudget" {"scout" -1}})
                (task-request-budget "scout" {"task.agentSoftRequestBudget" {"scout" 2.5}})]))
# A finished child's report: a yield wins over a turn its last allowed request ended; a
# child stopped by its budget says so.
(assert (deep= {:status "done" :answer `{"x":1}`}
               (task-child-report {:agent @{:yielded {:data {:x 1}}}} {:status :budget} 4)))
(assert (deep= {:status "budget" :error "Soft request budget exceeded (6 requests; budget 4)"}
               (task-child-report {:agent @{}} {:status :budget} 4)))
# --- a turn's hooks: injections are bounded (agent/loop.janet) -----------------------------
(defn hooked [hook]
  (agent-turn @{:context (new-context) :model "m" :tools @{} :call (fn [_ _] (assistant :stop (text "ran")))
                :hooks {:model-request [hook]}}
              "go"))
# A hook that injects on every call errors the turn instead of looping without a request.
(let [r (hooked (fn [_ _ _] {:inject [{:message {:role :user :content [(text "again")]}}] :content @[] :usage (usage)}))]
  (assert (deep= [:error 0 "the :model-request hooks injected messages 16 times in a row without a model request (a hook that injects on every call)"]
                 [(r :status) (r :steps) (get-in r [:failure :message])])
          (string/format "%q" r)))
# An empty :inject is no injection: the hook's answer is the reply (here an empty one,
# which ends the turn).
(let [r (hooked (fn [_ _ _] {:inject [] :content @[] :usage (usage)}))]
  (assert (deep= [nil 0 nil] [(r :status) (r :steps) (r :failure)]) (string/format "%q" r)))
# Injections that let the model run in between are not bounded together.
(var calls 0)
(let [r (hooked (fn [next request on-event]
                  (if (and (< (++ calls) 40) (odd? calls))
                    {:inject [{:message {:role :user :content [(text "note")]}}] :content @[] :usage (usage)}
                    (next request on-event))))]
  (assert (= :complete (r :status))))

# --- a daemon turn's cancel holds from its claim (agent/daemon.janet) ----------------------
(def daemon-root (string (or (os/getenv "TMPDIR") "/tmp") "/omp-turns-" (os/time) "-" (math/rng-int (math/rng) 1000000)))
(os/mkdir daemon-root)
(def registry (standard-registry))
# A model nobody serves: a turn that reached it would end in an error, not :aborted.
(define-provider registry {:id :dead :protocol :openai-chat :endpoint "http://127.0.0.1:1/v1" :credential "OMP_TEST_KEY"})
(def daemon (new-daemon {:registry registry :no-session true}))
(def runtime (get-in daemon [:config :runtime]))
(def entered (ev/chan 4))
(def gate (ev/chan 4))
(def started @[])
(array/push (get-in runtime [:hooks :input])
            (fn [next text]
              (array/push started text)
              (when (= text "held") (ev/give entered true) (ev/take gate))
              (next text)))
(array/push (get-in runtime [:hooks :session-start])
            (fn [next info]
              (when (= "late" (info :session)) (ev/give entered true) (ev/take gate))
              (next info)))
(defn prompt [session text] {:type "prompt" :session session :text text :cwd daemon-root :provider "dead" :model "m" :access "read"})
(defer (do (daemon-close daemon) (os/rmdir daemon-root))
  # A cancel while an input hook runs (after the claim, before :run) ends the turn at once.
  (def done (ev/chan 1))
  (ev/spawn (daemon-local daemon (prompt "x" "held") |(when (index-of ($ :type) ["done" "error"]) (ev/give done $))))
  (ev/take entered)
  (def replies @[])
  (daemon-local daemon {:type "cancel" :session "x"} |(array/push replies $))
  (assert (deep= @[{:type "cancel" :session "x" :cancelled true}] replies) (string/format "%q" replies))
  (ev/give gate true)
  (def ended (ev/take done))
  (assert (= "aborted" (ended :status)) (string/format "%q" ended))
  # A client gone while its turn's session was opening (agent-for yields) never starts it.
  (def conn (daemon-connection (fn [_] nil)))
  (def handled (ev/chan 1))
  (ev/spawn (defer (ev/give handled true) (daemon-handle daemon (prompt "late" "orphan") conn)))
  (ev/take entered)
  (put conn :open false)
  (each agent (values (conn :turns)) (error "no turn is registered while the session opens"))
  (ev/give gate true)
  (ev/take handled)
  (assert (deep= @["held"] started) (string/format "%q" started)))
(print "Turn limit tests passed")
