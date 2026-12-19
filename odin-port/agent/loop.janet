# Agent orchestration over normalized messages.
#
# Tools are declared with define-tool (agent/lifecycle.janet).
# An agent is {:context ctx :call (fn [request on-event] assistant-message) :model s
#              :system s? :tools {name tool} :budget steps :retries n? :max-tokens n?
#              :runtime rt? :context-budget tokens? :keep-recent tokens?}.
# With a :context-budget, old tool results are hidden (fit-context) before each request
# that would cross it, keeping the newest :keep-recent tokens of messages (settings
# compaction.keepRecentTokens; agent/context.janet has the policy and the default). Where
# hiding cannot keep the context under it, a turn starts by summarizing the older history
# (compact-context, Rust's threshold compaction at the pre-turn boundary), and a request the
# provider refuses as too long is retried once after a compaction (Rust's overflow
# compact-and-retry). :reserve (settings compaction.reserveTokens) sizes the summary calls.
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

(defn- specs-of [agent] (unless (empty? (or (tools-of agent) {})) (tool-specs (tools-of agent))))

(defn- request-for [agent]
  (def tools (specs-of agent))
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

# Summarizes the older history (agent/context.janet compact-context); the summary calls
# go through the :model-request hook like every model call, without streaming. on-event
# sees {:type :compaction :status :start|:done|:skipped|:failed :reason :threshold|:overflow
# :tokens-before n? :first-kept id? :error s?}. Returns compact-context's result, nil when
# nothing was summarized or the compaction failed (nothing recorded).
(defn- compact [agent reason on-event tokens-before]
  (defn emit [event]
    (when on-event (on-event (merge {:type :compaction :reason reason} event))))
  (emit {:status :start :tokens-before tokens-before})
  (def complete
    (fn [request]
      (extended agent :model-request (partial call-model agent) (merge request {:model (agent :model)}) nil)))
  (try
    (let [r (compact-context (agent :context) complete :keep (agent :keep-recent) :budget (agent :context-budget)
                             :reserve (agent :reserve) :tokens-before tokens-before)]
      (emit (if r {:status :done :tokens-before (r :tokens-before) :first-kept (r :first-kept)} {:status :skipped}))
      r)
    ([err] (emit {:status :failed :error (string err)}) nil)))

(def- overflow-recovery-failed-message "Context overflow recovery failed after one compact-and-retry attempt. Try reducing context or switching to a larger-context model.")

# on-event receives the model's stream events, {:type :tool-result :name :result} after each
# tool runs and the compaction events (compact).
# Runs one user turn to completion, a failure, the step budget or the agent's :deadline
# (an (os/clock :monotonic) time, checked before each model request). A nil prompt runs a
# turn on the waiting notices alone. untrusted names the outside source of an untrusted
# turn's prompt (already marked, agent/assembly.janet): its entry's meta records it, so a
# compaction never carries it as the user's own message (agent/context.janet).
# Returns {:status :complete|:length|:error|:aborted|:budget|:timeout :message m? :usage u}.
(defn agent-turn [agent prompt &named on-event untrusted]
  (def ctx (agent :context))
  (def budget (agent :budget))
  (assert (and (int? budget) (> budget 0)) "positive step budget required")
  # A subagent's turn is part of its parent's: it must not forget the parent's interrupt.
  (unless (agent :nested) (native/turn-start))
  (var result nil)
  (var total nil)
  (var step 0)
  (var overflow-compacted false)
  (when-let [limit (agent :context-budget)
             tokens (compaction-due ctx limit (request-overhead (agent :system) (specs-of agent)) (agent :keep-recent))]
    (when-let [r (compact agent :threshold on-event tokens)] (set total (add-usage total (r :usage)))))
  (take-notices agent ctx)
  (when prompt (record-entry ctx {:role :user :content [{:type :text :text prompt}]}
                             (when untrusted {:untrusted untrusted})))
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
    (def overflow (and (= :context-overflow (get-in message [:failure :kind])) (empty? (message :content))
                       (agent :context-budget)))
    (cond
      (and overflow (not overflow-compacted))
      (do
        (set overflow-compacted true)
        (if-let [r (compact agent :overflow on-event nil)]
          (set total (add-usage total (r :usage)))
          (set result {:status :error :message message :failure (message :failure)})))
      overflow
      (set result {:status :error :message message
                   :failure (merge (message :failure) {:message overflow-recovery-failed-message})})
      (case (message :stop)
        :tool-use (each block (message :content)
                    (when (= :tool-call (block :type))
                      (def result (extended agent :tool (partial run-tool (tools-of agent)) block))
                      (record-entry ctx result)
                      (when on-event (on-event {:type :tool-result :name (block :name) :result result}))))
        :stop (set result {:status :complete :message message})
        :length (set result {:status :length :message message})
        (set result {:status (message :stop) :message message :failure (message :failure)}))))
  (sync-context ctx)
  (merge (or result {:status :budget}) {:usage (or total (usage)) :steps step}))
