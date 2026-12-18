# Agent orchestration over normalized messages.
#
# Tools are declared with define-tool (agent/lifecycle.janet).
# An agent is {:context ctx :call (fn [request on-event] assistant-message) :model s
#              :system s? :tools {name tool} :budget steps :retries n? :max-tokens n?
#              :runtime rt? :context-budget tokens? :keep-recent tokens?}.
# With a :context-budget, old tool results are hidden (fit-context) before each request
# that would cross it, keeping the newest :keep-recent tokens of messages (settings
# compaction.keepRecentTokens; agent/context.janet has the policy and the default).
# :call is usually (partial provider-call registry id); tests inject scripted calls.
# With a :runtime, model calls and tool runs pass through its :model-request and
# :tool hooks, and its tools are used when :tools is absent.

# The model-facing evaluator; isolation is the injected evaluate function's job.
(defn eval-tool [evaluate]
  {:name "eval" :description "Evaluate Janet source and return the result."
   :params [[:code :string true "Janet source to evaluate"]
            [:timeout :integer false "seconds this cell may run (1-600)"]]
   :run (fn [args]
          (if-let [t (args :timeout)]
            (evaluate (args :code) (min 600 (max 1 t)))
            (evaluate (args :code))))})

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

# Costs (present for catalog models with prices) sum like the token counts. Either side may
# be nil (no usage yet).
(defn add-usage [total u]
  (if (and total u)
    (let [sum (usage :input (+ (total :input) (u :input)) :output (+ (total :output) (u :output))
                     :cache-read (+ (total :cache-read) (u :cache-read))
                     :cache-write (+ (total :cache-write) (u :cache-write))
                     :reasoning (+ (total :reasoning) (u :reasoning)))
          [a b] [(total :cost) (u :cost)]]
      (when (or a b)
        (put sum :cost (if (and a b) (tabseq [[k v] :pairs a] k (+ v (b k))) (or a b))))
      sum)
    (or u total)))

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

(defn- tools-of [agent] (or (agent :tools) (get-in agent [:runtime :tools])))

(defn- extended [agent key base & args]
  (if-let [runtime (agent :runtime)] (run-hook runtime key base ;args) (base ;args)))

(defn- request-for [agent]
  (def tools (unless (empty? (tools-of agent)) (tool-specs (tools-of agent))))
  (when-let [limit (agent :context-budget)]
    (fit-context (agent :context) limit (request-overhead (agent :system) tools) (agent :keep-recent)))
  (def request @{:model (agent :model) :messages (visible-messages (agent :context))})
  (each key [:system :max-tokens :temperature :reasoning]
    (when (agent key) (put request key (agent key))))
  (when tools (put request :tools tools))
  request)

# Notices waiting in the agent's :inbox ({:text :meta}, a settled child's, agent/assembly.janet)
# are taken as user messages before the prompt and before each later step, as Rust steers
# a delivered row onto a running turn; the history keeps them.
(defn- take-notices [agent ctx]
  (when-let [inbox (agent :inbox)]
    (while (not (empty? inbox))
      (def {:text text :meta meta} (inbox 0))
      (array/remove inbox 0)
      (record-entry ctx {:role :user :content [{:type :text :text text}]} meta))))

# on-event receives the model's stream events and {:type :tool-result :name :result}
# after each tool runs.
# Runs one user turn to completion, a failure, the step budget or the agent's :deadline
# (an (os/clock :monotonic) time, checked before each model request). A nil prompt runs a
# turn on the waiting notices alone.
# Returns {:status :complete|:length|:error|:aborted|:budget|:timeout :message m? :usage u}.
(defn agent-turn [agent prompt &named on-event]
  (def ctx (agent :context))
  (def budget (agent :budget))
  (assert (and (int? budget) (> budget 0)) "positive step budget required")
  # A subagent's turn is part of its parent's: it must not forget the parent's interrupt.
  (unless (agent :nested) (native/turn-start))
  (take-notices agent ctx)
  (when prompt (record-entry ctx {:role :user :content [{:type :text :text prompt}]}))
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
    (take-notices agent ctx)
    (++ step)
    (def message (extended agent :model-request (partial call-model agent)
                           (request-for agent) on-event))
    (set total (add-usage total (message :usage)))
    (unless (empty? (message :content))
      # With its provenance, when the call reports one (a struct drops nil values), and how
      # it ended: an errored or cancelled turn stays in the history but is not replayed.
      (record-entry ctx {:role :assistant :content (message :content) :provider (message :provider)
                         :api (message :api) :model (message :model) :stop (message :stop)}
                    {:usage (message :usage) :response-model (message :response-model)}))
    (case (message :stop)
      :tool-use (each block (message :content)
                  (when (= :tool-call (block :type))
                    (def result (extended agent :tool (partial run-tool (tools-of agent)) block))
                    (record-entry ctx result)
                    (when on-event (on-event {:type :tool-result :name (block :name) :result result}))))
      :stop (set result {:status :complete :message message})
      :length (set result {:status :length :message message})
      (set result {:status (message :stop) :message message :failure (message :failure)})))
  (sync-context ctx)
  (merge (or result {:status :budget}) {:usage (or total (usage)) :steps step}))
