# A turn: the user's message bound to `prompt` in the kernel, then model
# requests and `eval` cells in alternation until the model answers without
# code, calls `end-turn`, or the step limit is reached.

(import ../ai/models :as models)
(import ../auth :as auth)
(import ../ai/providers :as providers)
(import ../kernel/worker :as worker)
(import ../compaction :as compaction)
(import ../spill :as spill)
(import ./retry :as retry)
(import ./cost :as cost)
(import ./todos :as todos)
(import ./goals :as goals)
(import ./context-edits :as context-edits)
(import ./boundary :as boundary)
(import ./digest :as digest)
(import ./loop-guard :as loop-guard)
(import ./stalled-reply :as stalled-reply)
(import ../autonomous :as autonomous)
(import ../refinement :as refinement)

(defn session-target
  "How the session reaches its model: with its agent dir's stored credentials when it has them."
  [s]
  (if-let [path (s :auth-file)]
    (auth/target (s :scope) path (s :model-id))
    (models/target (s :scope) (s :model-id))))

(def inline-prompt-bytes "Prompts up to this size are also sent inline." 8000)

(defn- result-text [r]
  (def out (get r :output ""))
  (def body
    (case (r :status)
      :ok (r :value)
      :error (string "error: " (r :error))
      :stopped (string "stopped: " (r :error))
      :parked (string "still running as job " (r :job) "; use (job-wait \"" (r :job) "\")")
      (string/format "%q" r)))
  (if (empty? out) body (string out (if (string/has-suffix? "\n" out) "" "\n") body)))

(defn retryable?
  "Whether a model request's error is worth another try (on its first failure)."
  [err]
  (def f (retry/failure-of (string err)))
  (truthy? (and f (not= (f :kind) "context_overflow") (not (retry/permanent-kind? (f :kind) 0 (f :status))))))

(defn- abortable-wait
  ```Wait `delay` seconds; the wait ends early, answering false, when the
  session's retry is aborted.```
  [s delay]
  (def deadline (+ (os/clock :monotonic) delay))
  (var waiting true)
  (while (and waiting (< (os/clock :monotonic) deadline))
    (if (get-in s [:retry-abort :aborted])
      (set waiting false)
      (ev/sleep (min 0.05 delay))))
  waiting)

(defn- request-with-retries
  ```One model request under the session's retry policy. The reply that ends
  it is returned when it succeeded; a failure raises its error.```
  [s target request]
  (put (s :retry-abort) :aborted false)
  (def policy (merge retry/default-policy {:max-retries (s :max-retries) :base-delay (s :retry-base)}
                     (if (= false (s :retry-enabled)) {:enabled false} {})))
  (def r (retry/run-with-retry
           policy
           (fn [kind previous]
             (case kind
               :continue-after-output-limit
               (do (array/push (s :messages) (get-in previous [:message]))
                 (array/push (s :messages) {:role :user :text retry/output-limit-continuation}))
               # A stalled reply stays, behind its hidden guiding row.
               :continue-after-stalled-reply
               (do (array/push (s :messages) (struct ;(kvs (previous :message)) :usage (previous :usage) :model (s :model-id)))
                 (array/push (s :messages) {:role :user :custom stalled-reply/custom-type
                                            :text (stalled-reply/guidance (stalled-reply/of previous))}))
               # The text a dropped stream delivered stays as a settled reply.
               :continue-after-stream-drop
               (do (array/push (s :messages) {:role :assistant :text (previous :partial) :calls [] :model (s :model-id)})
                 (array/push (s :messages) {:role :user :custom "stream_drop_continuation"
                                            :text retry/stream-drop-continuation})))
             (when-let [refusal (cost/admit (s :meter) |((s :on-event) {:type :notify :text $}))]
               (error refusal))
             (def edited (context-edits/view (s :context-edits) (s :messages)))
             # The retry of a stream the loop guard cut carries the nudge, on
             # that one request only: it joins the last user or tool row.
             (def view
               (if (= "repetition_loop" (get-in previous [:failure :kind]))
                 (let [tail (last edited)]
                   (if (and tail (not= (tail :role) :assistant))
                     [;(slice edited 0 -2) (merge tail {:text (string (get tail :text "") "\n\n" retry/repetition-nudge)})]
                     [;edited {:role :user :text retry/repetition-nudge}]))
                 edited))
             # What the attempt streamed, kept for a dropped stream's continuation.
             (def partial @"")
             (var partial-calls 0)
             (def [ok r] (protect (providers/stream-turn target (merge request {:messages view})
                                                         (fn [e]
                                                           (case (e :type)
                                                             :text (buffer/push partial (e :delta))
                                                             :call (++ partial-calls))
                                                           ((s :on-event) e)))))
             (cond
               ok (do (cost/record (s :meter) (models/cost (target :model) (r :usage))) r)
               (retry/failure-of (string r)) {:stop :error :error (string r) :failure (retry/failure-of (string r))
                                              :partial (string partial) :partial-calls partial-calls}
               (error r)))
           (s :on-event)
           |(abortable-wait s $)
           :stalls (s :stalls)))
  (case (r :stop)
    :error (error (r :error))
    :aborted (errorf "retry aborted after: %s" (r :error))
    r))

(defn abort-retry "End a running turn's retry wait." [s] (put (s :retry-abort) :aborted true))

(defn compact
  ```Replace the older part of the conversation with a summary. Returns
  {:replaced n :kept n :summary text}, or nil when there is nothing to cut.```
  [s &named instructions]
  (def msgs (s :messages))
  (def cut (compaction/cut-point msgs (s :compact-keep-tokens)))
  (when (pos? cut)
    ((s :on-event) {:type :compaction :phase :start})
    (def r (compaction/summarize (session-target s) (slice msgs 0 cut)
                                 :instructions instructions :script (s :script)))
    (update (s :usage) :input + (get-in r [:usage :input] 0))
    (update (s :usage) :output + (get-in r [:usage :output] 0))
    (cost/record (s :meter) (models/cost (models/find-model (s :model-id)) (get r :usage {})))
    ((s :on-compact) cut (r :text))
    (put s :messages (compaction/compacted msgs cut (r :text)))
    # A digest the summary took away is delivered again at the new head.
    (when-let [state (s :harness-state)] (digest/deliver (s :messages) (state)))
    ((s :on-event) {:type :compaction :phase :end :replaced cut})
    {:replaced cut :kept (- (length msgs) cut) :summary (r :text)}))

(defn- over-threshold? [s]
  (def window (get-in (models/find-model (s :model-id)) [:context]))
  (> (compaction/estimate-tokens (s :messages) (s :system)) (* (s :compact-threshold) window)))

(defn- run-cells
  ```Run a model message's cells, in order. Returns {:text :stop} when a cell
  ended the turn (:end-turn) or the loop guard cut it (:loop-guard); the
  messages owed after the results (a todo reminder) are pushed after the
  last result.```
  [s msg reminder]
  (def k (s :kernel))
  (var ended nil)
  (var owed nil)
  (var guard-stop false)
  (loop [call :in (msg :calls) :until guard-stop]
    (def r (worker/kernel-eval k (call :code) :timeout (s :cell-timeout)))
    # A dead kernel ends the turn: there is nothing left to run cells on.
    (when-let [why (k :crashed)] (errorf "kernel crashed: %s" why))
    ((s :on-event) {:type :result :id (call :id) :result r})
    (def text (spill/cut (s :spill-dir) (result-text r) (s :transcript-cap)))
    (def guarded (loop-guard/after-cell (s :messages) call text))
    (when (get guarded :stop) (set guard-stop true))
    (array/push (s :messages) {:role :tool :id (call :id)
                               :text (if guarded (guarded :text) text)
                               # What attach-image loaded rides the cell's result.
                               :images (r :images)})
    (when-let [list (r :todo)]
      (unless (deep= list (s :todos))
        (put s :todos list)
        ((s :on-event) {:type :todo-update :items list})))
    (when-let [text (and reminder (todos/cell-finished reminder (s :todos)))]
      (set owed text))
    (when-let [req (r :compact)]
      (boundary/schedule-compaction s (when (string? req) req)))
    (when-let [m (r :end-turn)]
      (set ended (if (empty? m) (msg :text) m))))
  (when owed (array/push (s :messages) {:role :user :text owed :custom "todo_reminder"}))
  (cond ended {:text ended :stop :end-turn}
        guard-stop {:text "" :stop :loop-guard}))

(defn run-turn
  ```Run one user turn to completion. Returns {:text final-text :steps n
  :stop reason}; the conversation keeps every message. A reply while todo
  items are open, or while the goal is active, goes on behind a reminder or
  the goal's continuation. While the session's autonomous run is on, each
  settled reply is followed by the driver's continuation until a gate passes
  or a limit stops it; the stop is the result's :autonomous {:reason :status}.```
  [s user-text]
  (def bind (worker/kernel-eval (s :kernel) (string "(def prompt " (string/format "%j" user-text) ") nil")))
  (unless (= (bind :status) :ok) (errorf "agent: could not bind the prompt: %s" (bind :error)))
  (when-let [state (s :harness-state)] (digest/deliver (s :messages) (state)))
  (array/push (s :messages)
              {:role :user
               :text (if (<= (length user-text) inline-prompt-bytes)
                       user-text
                       (string "(Your " (length user-text) "-byte message is bound to `prompt`.)\n"
                               (string/slice user-text 0 2000) "..."))})
  (def target (session-target s))
  (def window (get-in target [:model :context]))
  (put s :stalls @{:left stalled-reply/max-recoveries})
  (var final nil)
  (var stop nil)
  (var steps 0)
  (var autonomous-stop nil)
  # An untrusted turn may not ask the user, so it is never reminded.
  (def reminder (unless (or (= (get-in s [:scope :trust]) :untrusted) (= (s :turn-trust) :untrusted))
                   (s :todo-reminder)))
  (when reminder (todos/run-started reminder (s :todos)))
  (defn push-context [text kind] (array/push (s :messages) {:role :user :text text :custom kind}))
  (try
    (while (and (not stop) (< steps (s :max-steps)))
      (++ steps)
      (when (and (s :auto-compact) (over-threshold? s)) (compact s))
      (def turn (request-with-retries s target {:system (s :system) :system-prefix-len (s :system-prefix-len) :script (s :script)
                                                :thinking (s :thinking-level)}))
      (update (s :usage) :input + (get-in turn [:usage :input] 0))
      (update (s :usage) :output + (get-in turn [:usage :output] 0))
      (def budget-note (goals/charge (s :goal) (get turn :usage {}) (models/cost (target :model) (get turn :usage {}))))
      # The saved transcript keeps each model message's usage and model.
      (def msg (struct ;(kvs (turn :message)) :usage (turn :usage) :model (s :model-id)))
      (array/push (s :messages) msg)
      (when-let [run (s :autonomous)] (autonomous/account run (turn :usage)))
      ((s :on-event) (merge {:type :context-usage} (boundary/context-usage s window)))
      (if (empty? (msg :calls))
        (if budget-note
          (push-context budget-note "goal_context")
          (if-let [text (and reminder (todos/turn-ended reminder (s :todos) (msg :text)
                                                        :budget-spent (or (cost/spent-out? (s :meter))
                                                                          (= (get-in s [:goal :status]) "budget_limited"))))]
            (push-context text "todo_reminder")
            (if-let [text (goals/continuation (s :goal) msg (s :goal-backoff-base))]
              (do
                # An answer without output continues only after its backoff window.
                (when-let [until (get-in s [:goal :backoff-until])]
                  (put (s :retry-abort) :aborted false)
                  (unless (abortable-wait s (max 0 (- until (os/clock :monotonic))))
                    (error "goal continuation aborted during its backoff window")))
                (push-context text "goal_context"))
              (do (set final (msg :text)) (set stop :answered)))))
        (do
          (when-let [m (run-cells s msg reminder)]
            (set final (m :text))
            (set stop (m :stop)))
          (when budget-note (push-context budget-note "goal_context"))
          # Steers queued while the cells ran join the turn before its next step.
          (when-let [take (and (not stop) (s :take-steers))]
            (each text (take) (array/push (s :messages) {:role :user :text text})))
          (when-let [c (boundary/take-compaction s)]
            (def done (compact s :instructions (c :instructions)))
            (push-context (if done (string "(Compacted: " (done :replaced) " earlier messages summarized.)")
                            "(Nothing to compact yet.)")
                          "compaction_notice"))))
      # A settled reply: the autonomous driver decides what follows it.
      (when-let [run (and stop (s :autonomous))]
        (def follow (autonomous/after-turn run :stop (s :gate-runner)))
        (case (follow :follow)
          :continue (do (set stop nil) (set final nil)
                      (array/push (s :messages) {:role :user :text (follow :text)}))
          :stop (do (set autonomous-stop {:reason (follow :reason) :status (follow :status)})
                  ((s :on-event) {:type :autonomous-stop :reason (follow :reason) :status (follow :status)}))
          :inactive nil)))
    ([err fib]
      # An aborted turn drops the compaction and the refinement it scheduled.
      (put s :pending-compaction nil)
      (put s :pending-refine nil)
      (goals/fail (s :goal) (string err))
      (propagate err fib)))
  # A refinement a cell scheduled runs once the turn has ended; its notice
  # (or its failure) is the conversation's next row.
  (when-let [req (s :pending-refine)]
    (put s :pending-refine nil)
    (defn ask [system user max-tokens]
      (def t (providers/stream-turn target {:system system :max-tokens max-tokens :script (s :script)
                                            :messages [{:role :user :text user}]}))
      (cost/record (s :meter) (models/cost (target :model) (get t :usage {})))
      {:text (get-in t [:message :text] "") :stop (t :stop)})
    (def [ok r] (protect (refinement/run (s :harness-store) (s :messages) (target :model) ask
                                         :instructions (req :instructions) :rollback (req :rollback))))
    (push-context (if ok
                    (string "[refinement: " (r :id) "]\n\n" (refinement/notice-body r))
                    (string "[refinement failed]\n\n" r))
                  "refinement_notice")
    ((s :on-event) (if ok {:type :refinement :result r} {:type :refinement :error (string r)})))
  {:text (or final "") :steps steps :stop (or stop :step-limit) :autonomous autonomous-stop})
