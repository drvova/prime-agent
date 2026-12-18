# Agent orchestration over normalized messages.
#
# Tools are declared with define-tool (agent/lifecycle.janet).
# An agent is {:context ctx :call (fn [request on-event] assistant-message) :model s
#              :system s? :tools {name tool} :budget steps :retries n? :max-tokens n?
#              :runtime rt? :context-budget tokens?}.
# With a :context-budget, old tool results are hidden (fit-context) before each request.
# :call is usually (partial provider-call registry id); tests inject scripted calls.
# With a :runtime, model calls and tool runs pass through its :model-request and
# :tool hooks, and its tools are used when :tools is absent. An agent's own :hooks
# ({:model-request [wrapper ...] :tool [...]}, same shape; per session, e.g. its stream
# rules) wrap closest to the model call or tool, inside the runtime's.
# A :model-request hook may answer a message carrying :inject [{:message m :meta meta?}]:
# the reply is dropped (not recorded), the messages are recorded instead and the step is
# asked again (it counts against the budget).
# An agent's :hold (fn [] [{:message m :meta meta?}] or nil) may keep a turn open when the
# model ends it: while background work owes the turn results, it waits for them and
# returns them to record (an empty list when the wait was cancelled or timed out), and the
# model is asked again; nil lets the turn end.

# The model-facing evaluator; isolation is the injected evaluate function's job.
# languages adds OMP's other eval runtimes beside Janet: [[token label description run] ...], run
# (fn [args] result) taking the call's {:code :timeout :reset :title} (agent/omp-eval.janet's
# py). With them the contract is OMP's eval (language, code, title, timeout, reset), the
# language defaulting to Janet.
(defn eval-tool [evaluate &named languages]
  (defn run-janet [args]
    (if-let [t (args :timeout)]
      (evaluate (args :code) (min 600 (max 1 t)))
      (evaluate (args :code))))
  (if (empty? (or languages []))
    {:name "eval" :description "Evaluate Janet source and return the result."
     :params [[:code :string true "Janet source to evaluate"]
              [:timeout :integer false "seconds this cell may run (1-600)"]]
     :run run-janet}
    (let [tokens ["janet" ;(map first languages)]]
      {:name "eval"
       :description (string/join ["Evaluate a cell and return its output. Janet (language \"janet\", the default): the session's sandboxed Janet runtime; definitions persist between cells."
                                  ;(map |($ 2) languages)] "\n")
       :params [[:language |(index-of $ tokens) false
                 (string/join (map |(string/format "%j: %s" ($ 0) ($ 1)) [["janet" "Janet (default)"] ;languages]) "; ")
                 {:type "string" :enum tokens}]
                [:code :string true "Code or standalone % command."]
                [:title :string false "Short transcript label."]
                [:timeout :number false "Cell deadline in seconds (py: default 30; nonzero values clamp to 1–3600, 0 means the ceiling; cells stop at 300 natively)."]
                [:reset :boolean false "Wipe only this kernel (py)."]]
       :run (fn [args]
              (def language (or (args :language) "janet"))
              (if (= language "janet")
                (do
                  (when (args :reset) (error "reset applies to the py kernel; the Janet session keeps its definitions"))
                  (run-janet (if-let [t (args :timeout)] (merge args {:timeout (math/ceil t)}) args)))
                ((get (find |(= language ($ 0)) languages) 3) args)))})))

(defn tool-specs [tools]
  (seq [name :in (sort (keys tools)) :let [tool (tools name)]]
    {:name name :description (tool :description) :parameters (contract-schema (tool :params))}))

# A tool returns text, or {:content blocks} for a result with images (the read tool's).
(defn run-tool [tools call]
  (def tool (get tools (call :name)))
  (def [ok value]
    (if tool
      (try [true (let [v ((tool :run) (contract-decode (tool :params) (call :arguments)))]
                   (if (and (dictionary? v) (indexed? (v :content))) v (string v)))]
        ([err] [false (string err)]))
      [false (string "unknown tool " (call :name))]))
  (def result {:role :tool-result :id (call :id) :name (call :name)
               :content (if (dictionary? value) (value :content) [{:type :text :text value}])})
  (if ok result (merge result {:error true})))

# Costs (present for catalog models with prices) sum like the token counts.
(defn- add-usage [total u]
  (if total
    (let [sum (usage :input (+ (total :input) (u :input)) :output (+ (total :output) (u :output))
                     :cache-read (+ (total :cache-read) (u :cache-read))
                     :cache-write (+ (total :cache-write) (u :cache-write))
                     :reasoning (+ (total :reasoning) (u :reasoning)))
          [a b] [(total :cost) (u :cost)]]
      (when (or a b)
        (put sum :cost (if (and a b) (tabseq [[k v] :pairs a] k (+ v (b k))) (or a b))))
      sum)
    u))

# Retryable failures that produced no content are retried with exponential backoff.
(defn- call-model [agent request on-event]
  (var message nil)
  (var attempt 0)
  (while (nil? message)
    (def reply ((agent :call) request on-event))
    (if (and (get-in reply [:failure :retryable]) (empty? (reply :content))
             (< attempt (or (agent :retries) 0)))
      (do (os/sleep (* (or (agent :backoff) 1) (math/pow 2 attempt))) (++ attempt))
      (set message reply)))
  message)

# An agent's :cell-tools (agent/assembly.janet: its runtime's cell tools bound to its
# session) join its own tools at each use; its own win a name.
(defn agent-tools [agent]
  (def own (or (agent :tools) (get-in agent [:runtime :tools])))
  (if-let [cells (agent :cell-tools)] (merge (cells) own) own))

(defn- extended [agent key base & args]
  (def own (wrap-hooks (or (get-in agent [:hooks key]) []) base))
  (if-let [runtime (agent :runtime)] (run-hook runtime key own ;args) (own ;args)))

# Where the request sits in the conversation (OMP resolveClaudeCodeTurn, for Claude
# Code's attribution): the prompts so far, the newest one's time, and the request and
# response ids of the newest answered request (failed ones skipped).
(defn- request-turn [ctx]
  (var prompts 0)
  (def turn @{})
  (each e (visible-entries ctx)
    (case (get-in e [:message :role])
      :user (do (++ prompts) (put turn :prompt-ms (get-in e [:meta :timestamp])))
      :assistant (unless (= :error (get-in e [:meta :stop]))
                   (when-let [id (get-in e [:meta :request-id])] (put turn :previous-request-id id))
                   (when-let [id (get-in e [:meta :response-id])] (put turn :previous-message-id id)))))
  (put turn :prompts prompts)
  (table/to-struct turn))

# The request the agent's next step sends (before its hooks): the context's visible
# messages under its system prompt, tools and settings.
(defn agent-request [agent]
  (when-let [limit (agent :context-budget)] (fit-context (agent :context) limit))
  (def request @{:model (agent :model) :messages (visible-messages (agent :context))})
  (each key [:system :max-tokens :temperature :reasoning]
    (when (agent key) (put request key (agent key))))
  (when-let [id (get-in agent [:context :omp :session-id])] (put request :session-id id))
  (unless (empty? (agent-tools agent)) (put request :tools (tool-specs (agent-tools agent))))
  (put request :turn (request-turn (agent :context)))
  request)

# on-event receives the model's stream events and {:type :tool-result :name :result}
# after each tool runs.
# Runs one user turn to completion, a failure, the step budget or the agent's :deadline
# (an (os/clock :monotonic) time, checked before each model request).
# Returns {:status :complete|:length|:error|:aborted|:budget|:timeout :message m? :usage u}.
(defn agent-turn [agent prompt &named on-event]
  (def ctx (agent :context))
  (def budget (agent :budget))
  (assert (and (int? budget) (> budget 0)) "positive step budget required")
  # A subagent's turn is part of its parent's: it must not forget the parent's interrupt.
  (unless (agent :nested) (native/turn-start))
  (record-entry ctx {:role :user :content [{:type :text :text prompt}]}
                {:timestamp (math/floor (* 1000 (os/clock :realtime)))})
  (var result nil)
  (var total nil)
  (var step 0)
  (while (and (nil? result) (< step budget))
    (when (get-in agent [:cancel :cancelled])
      (set result {:status :aborted})
      (break))
    (when (and (agent :deadline) (>= (os/clock :monotonic) (agent :deadline)))
      (set result {:status :timeout})
      (break))
    (++ step)
    (def message (extended agent :model-request (partial call-model agent)
                           (agent-request agent) on-event))
    (set total (add-usage total (message :usage)))
    (if-let [injected (message :inject)]
      (each {:message m :meta meta} injected (record-entry ctx m meta))
      (do
        (unless (empty? (message :content))
          (record-entry ctx {:role :assistant :content (message :content)}
                        {:usage (message :usage) :stop (message :stop) :model (message :model)
                         :response-id (message :id) :request-id (message :request-id)}))
        (case (message :stop)
          :tool-use (each block (message :content)
                      (when (= :tool-call (block :type))
                        (def result (extended agent :tool (partial run-tool (agent-tools agent)) block))
                        (record-entry ctx result)
                        (when on-event (on-event {:type :tool-result :name (block :name) :result result}))))
          :stop (if-let [held (when-let [hold (agent :hold)] (hold))]
                  # Owed background results arrived: recorded, and the model goes on.
                  (each {:message m :meta meta} held (record-entry ctx m meta))
                  (set result {:status :complete :message message}))
          :length (set result {:status :length :message message})
          (set result {:status (message :stop) :message message :failure (message :failure)})))))
  (sync-context ctx)
  (merge (or result {:status :budget}) {:usage (or total (usage)) :steps step}))
