# Agent orchestration over normalized messages.
#
# A tool is {:name s :description s :params contract-fields :run (fn [args] text)};
# its JSON schema and argument validation both derive from :params.
# An agent is {:context ctx :call (fn [request on-event] assistant-message) :model s
#              :system s? :tools {name tool} :budget steps :retries n? :max-tokens n?}.
# :call is usually (partial provider-call registry id); tests inject scripted calls.

(def tool-fields [[:name string? true] [:description string? true]
                  [:params indexed? true] [:run function? true]])

(defn define-tool [tools declaration]
  (def tool (contract-decode tool-fields declaration))
  (contract-schema (tool :params))
  (put tools (tool :name) tool)
  (tool :name))

# The model-facing evaluator; isolation is the injected evaluate function's job.
(defn eval-tool [evaluate]
  {:name "eval" :description "Evaluate Janet source and return the result."
   :params [[:code :string true "Janet source to evaluate"]]
   :run (fn [args] (evaluate (args :code)))})

(defn tool-specs [tools]
  (seq [name :in (sort (keys tools)) :let [tool (tools name)]]
    {:name name :description (tool :description) :parameters (contract-schema (tool :params))}))

(defn run-tool [tools call]
  (def tool (get tools (call :name)))
  (def [ok value]
    (if tool
      (try [true (string ((tool :run) (contract-decode (tool :params) (call :arguments))))]
        ([err] [false (string err)]))
      [false (string "unknown tool " (call :name))]))
  (def result {:role :tool-result :id (call :id) :name (call :name)
               :content [{:type :text :text value}]})
  (if ok result (merge result {:error true})))

(defn- add-usage [total u]
  (if total
    (usage :input (+ (total :input) (u :input)) :output (+ (total :output) (u :output))
           :cache-read (+ (total :cache-read) (u :cache-read))
           :cache-write (+ (total :cache-write) (u :cache-write))
           :reasoning (+ (total :reasoning) (u :reasoning)))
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

(defn- request-for [agent]
  (def request @{:model (agent :model) :messages (visible-messages (agent :context))})
  (each key [:system :max-tokens :temperature :reasoning]
    (when (agent key) (put request key (agent key))))
  (unless (empty? (agent :tools)) (put request :tools (tool-specs (agent :tools))))
  request)

# Runs one user turn to completion, a failure or the step budget.
# Returns {:status :complete|:length|:error|:aborted|:budget :message m? :usage u}.
(defn agent-turn [agent prompt &named on-event]
  (def ctx (agent :context))
  (def budget (agent :budget))
  (assert (and (int? budget) (> budget 0)) "positive step budget required")
  (record-entry ctx {:role :user :content [{:type :text :text prompt}]})
  (var result nil)
  (var total nil)
  (var step 0)
  (while (and (nil? result) (< step budget))
    (++ step)
    (def message (call-model agent (request-for agent) on-event))
    (set total (add-usage total (message :usage)))
    (unless (empty? (message :content))
      (record-entry ctx {:role :assistant :content (message :content)}
                    {:usage (message :usage) :stop (message :stop) :model (message :model)}))
    (case (message :stop)
      :tool-use (each block (message :content)
                  (when (= :tool-call (block :type))
                    (record-entry ctx (run-tool (agent :tools) block))))
      :stop (set result {:status :complete :message message})
      :length (set result {:status :length :message message})
      (set result {:status (message :stop) :message message :failure (message :failure)})))
  (merge (or result {:status :budget}) {:usage (or total (usage)) :steps step}))
