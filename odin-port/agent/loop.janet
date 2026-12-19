# Agent orchestration over normalized messages.
#
# Tools are declared with define-tool (agent/lifecycle.janet).
# An agent is {:context ctx :call (fn [request on-event &opt cancel] assistant-message) :model s
#              :system s? :tools {name tool} :budget steps :retries n? :max-tokens n?
#              :runtime rt? :context-budget tokens? :keep-recent tokens?}.
# With a :context-budget, old tool results are hidden (fit-context) before each request
# that would cross it, oldest first down to half the budget, never within the newest
# :keep-recent tokens of messages (settings compaction.keepRecentTokens; agent/context.janet
# has the policy and the default). Where
# hiding cannot keep the context under it, a turn starts by summarizing the older history
# (compact-context, Rust's threshold compaction at the pre-turn boundary), and a request the
# provider refuses as too long is retried once after a compaction (Rust's overflow
# compact-and-retry). :reserve (settings compaction.reserveTokens) sizes the summary calls.
# :call is usually (partial provider-call registry id); tests inject scripted calls. A call
# gets a cancel ({:cancelled bool}, the transport's) as its third argument only when the
# agent has a :call-cancel (a background summary's own, start-background); else it uses
# the session's.
# A turn that ends on its own compacts too when due (Rust's settled-turn boundary), or, with
# a :background-percent (settings compaction.backgroundPercent), starts the summary in the
# background past that share of the budget; :compaction-strategy :stub (compaction.strategy)
# compacts without a model call, :summary-model (auxiliaryModel) picks the summary calls'
# model. compact-agent is a user's /compact (with optional instructions).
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
    (def reply (if-let [cancel (agent :call-cancel)]
                 ((agent :call) request on-event cancel)
                 ((agent :call) request on-event)))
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

# Summarizes the older history (agent/context.janet prepare-compaction, summarize-compaction,
# commit-compaction); the summary calls go through the :model-request hook like every model
# call, without streaming, on the agent's :summary-model when it has one (Rust's
# auxiliaryModel: (fn [request] model id or nil), agent/assembly.janet) and its
# :compaction-strategy (:summary or :stub). on-event sees {:type :compaction :status
# :start|:done|:skipped|:failed :reason :threshold|:overflow|:manual :tokens-before n?
# :first-kept id? :error s?}. Returns {:first-kept :tokens-before :usage} (the usage of
# every summary call it waited for), or {:skipped why} / {:failed why :usage u?} (nothing
# recorded; the usage of the calls made, a cancelled one's partial usage included).
# The completer meters every reply it gets into (meter :usage), whatever becomes of the
# summary: the one owner of what the summary calls cost. cancel, when given, is the
# calls' own (a background summary's).
(defn- summary-completer [agent meter &opt cancel]
  (fn [request]
    (def pick (when-let [f (agent :summary-model)] (f request)))
    (def caller (merge agent (if pick {:call (pick :call)} {}) (if cancel {:call-cancel cancel} {})))
    (def reply (extended caller :model-request (partial call-model caller)
                         (merge request {:model (if pick (pick :model) (agent :model))}) nil))
    (put meter :usage (add-usage (meter :usage) (get reply :usage)))
    reply))

(defn- plan-for [agent &opt instructions]
  (prepare-compaction (agent :context) :keep (agent :keep-recent) :budget (agent :context-budget)
                      :reserve (agent :reserve) :instructions instructions
                      :strategy (agent :compaction-strategy)))

# Background compaction (Rust's compaction_background.rs, compaction.backgroundPercent): past
# the soft ceiling (agent/context.janet background-due) a settled turn starts the summary in
# a fiber of its own and returns; the compaction that comes due adopts it when the context
# was not compacted since and what it would leave is under the soft ceiling, else (or when
# it failed, or the compaction names instructions) it is discarded and the compaction
# summarizes as before. Only a session that outlives its turn has :background-percent (the
# daemon's, children's too: their usage reaches the parent's family as their turns' and
# close's do; not `run`). (agent :background): {:fiber :plan :waiters :meter :cancel
# :outcome? :discarded?}; :cancel is the run's own cancel (under the session's, so the
# session's cancel reaches it too), which its summary calls' transport observes.
# A summary not adopted (stale, failed, discarded by a /compact with instructions or by the
# session's close) is billed to the next turn (:unbilled; returned by close-background) as
# far as its calls got: a running one is cancelled and billed when its calls return.
# What the run's calls cost: its meter (every reply, a failed or cancelled run's too), else
# a finished summary's own usage.
(defn- bill-discarded [agent run]
  (def [kind value] (or (run :outcome) []))
  (put agent :unbilled (add-usage (agent :unbilled) (or (get-in run [:meter :usage]) (when (= kind :ok) (value :usage))))))

(defn- start-background [agent]
  (def plan (plan-for agent))
  (unless (plan :skip)
    (def cancel (table/setproto @{} (or (agent :cancel) @{})))
    (def run @{:plan plan :waiters @[] :meter @{} :cancel cancel})
    (put agent :background run)
    (put run :fiber
         (ev/go (fn []
                  (def outcome (try [:ok (summarize-compaction plan (summary-completer agent (run :meter) cancel))]
                                 ([err] [:error (string err)])))
                  (put run :outcome outcome)
                  (when (run :discarded) (bill-discarded agent run))
                  (each ch (run :waiters) (ev/give ch true)))))))

# Discards the background summary; returns its run (nil when there was none).
(defn stop-background [agent]
  (when-let [run (agent :background)]
    (put agent :background nil)
    (put run :discarded true)
    (if (run :outcome) (bill-discarded agent run) (put (run :cancel) :cancelled true))
    run))

# At the session's close: the background summary discarded, a running one's calls waited for
# (they stop at the cancel within a transport slice; at most close-wait seconds), and the
# usage no turn billed (:unbilled) returned, nil when none.
(def- close-wait 10)
(defn close-background [agent]
  (when-let [run (stop-background agent)]
    (def end (+ (os/clock :monotonic) close-wait))
    (while (and (nil? (run :outcome)) (< (os/clock :monotonic) end)) (ev/sleep 0.02)))
  (def unbilled (agent :unbilled))
  (put agent :unbilled nil)
  unbilled)

# The prepared summary, waited for; nil when there is none, or it no longer fits (then
# billed to the next turn, bill-discarded).
(defn- adopt-background [agent]
  (when-let [run (agent :background)]
    (put agent :background nil)
    (unless (run :outcome)
      (def ch (ev/chan 1))
      (array/push (run :waiters) ch)
      (ev/take ch))
    (def [kind value] (run :outcome))
    (def ctx (agent :context))
    (def fits (and (= kind :ok) (= (get-in run [:plan :base]) (ctx :compaction))
                   (agent :context-budget) (agent :background-percent)
                   (< (compacted-size ctx (run :plan) value)
                      (background-ceiling (agent :context-budget) (agent :background-percent) (agent :keep-recent)))))
    (if fits
      [(run :plan) value]
      (do (bill-discarded agent run) nil))))

(defn- compact [agent reason on-event tokens-before &opt instructions]
  (defn emit [event]
    (when on-event (on-event (merge {:type :compaction :reason reason} event))))
  (emit {:status :start :tokens-before tokens-before})
  (def adopted (if instructions (do (stop-background agent) nil) (adopt-background agent)))
  (def plan (if adopted (adopted 0) (plan-for agent instructions)))
  (def meter @{})
  (if (plan :skip)
    (do (emit {:status :skipped :error (plan :skip)}) {:skipped (plan :skip)})
    (try
      (let [summarized (if adopted (adopted 1) (summarize-compaction plan (summary-completer agent meter)))
            r (commit-compaction (agent :context) plan summarized tokens-before)]
        (emit {:status :done :tokens-before (r :tokens-before) :first-kept (r :first-kept)})
        r)
      ([err] (emit {:status :failed :error (string err)})
             (if (meter :usage) {:failed (string err) :usage (meter :usage)} {:failed (string err)})))))

# A user's /compact (Rust's session command, instructions optional): the session's history
# summarized now, whatever the budget, through the same compaction. Returns compact's result.
(defn compact-agent [agent &named instructions on-event]
  (def r (compact agent :manual on-event nil (when (and instructions (not (empty? (string/trim instructions))))
                                               (string/trim instructions))))
  (sync-context (agent :context))
  r)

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
  (when-let [unbilled (agent :unbilled)] (put agent :unbilled nil) (set total (add-usage total unbilled)))
  (defn compact-if-due []
    (when-let [limit (agent :context-budget)
               tokens (compaction-due ctx limit (request-overhead (agent :system) (specs-of agent)) (agent :keep-recent))]
      (set total (add-usage total ((compact agent :threshold on-event tokens) :usage)))))
  (compact-if-due)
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
        (def r (compact agent :overflow on-event nil))
        (set total (add-usage total (r :usage)))
        (unless (r :first-kept) (set result {:status :error :message message :failure (message :failure)})))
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
  # The settled-turn boundary (Rust's run_at_settled_turn threshold arm): a turn that ended
  # on its own (not cancelled, timed out or failed) compacts when due, or starts the
  # summary in the background past the soft ceiling.
  (when (and (agent :context-budget) (index-of (get result :status :budget) [:complete :length :budget])
             (not (get-in agent [:cancel :cancelled])))
    (compact-if-due)
    (when (and (agent :background-percent) (nil? (agent :background))
               (background-due ctx (agent :context-budget) (agent :background-percent)
                               (request-overhead (agent :system) (specs-of agent)) (agent :keep-recent)))
      (start-background agent)))
  (sync-context ctx)
  (merge (or result {:status :budget}) {:usage (or total (usage)) :steps step}))
