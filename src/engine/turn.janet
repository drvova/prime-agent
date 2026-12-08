# A turn: the user's message bound to `prompt` in the kernel, then model
# requests and `eval` cells in alternation until the model answers without
# code, calls `end-turn`, or the step limit is reached.

(import ../ai/models :as models)
(import ../ai/providers :as providers)
(import ../kernel/worker :as worker)
(import ../compaction :as compaction)
(import ../spill :as spill)
(import ./retry :as retry)
(import ./cost :as cost)
(import ./todos :as todos)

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

(defn- request-with-retries
  ```One model request under the session's retry policy. The reply that ends
  it is returned when it succeeded; a failure raises its error.```
  [s target request]
  (put (s :retry-abort) :aborted false)
  (def policy (merge retry/default-policy {:max-retries (s :max-retries) :base-delay (s :retry-base)}))
  (def r (retry/run-with-retry
           policy
           (fn [kind previous]
             (when (= kind :continue-after-output-limit)
               (array/push (s :messages) (get-in previous [:message]))
               (array/push (s :messages) {:role :user :text retry/output-limit-continuation}))
             (when-let [refusal (cost/admit (s :meter) |((s :on-event) {:type :notify :text $}))]
               (error refusal))
             (def [ok r] (protect (providers/stream-turn target (merge request {:messages (s :messages)})
                                                         (s :on-event))))
             (cond
               ok (do (cost/record (s :meter) (models/cost (target :model) (r :usage))) r)
               (retry/failure-of (string r)) {:stop :error :error (string r) :failure (retry/failure-of (string r))}
               (error r)))
           (s :on-event)
           (fn [delay]
             # The wait ends early, and the turn with it, when the retry is aborted.
             (def deadline (+ (os/clock :monotonic) delay))
             (var waiting true)
             (while (and waiting (< (os/clock :monotonic) deadline))
               (if (get-in s [:retry-abort :aborted])
                 (set waiting false)
                 (ev/sleep (min 0.05 delay))))
             waiting)))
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
    (def r (compaction/summarize (models/target (s :scope) (s :model-id)) (slice msgs 0 cut)
                                 :instructions instructions :script (s :script)))
    (update (s :usage) :input + (get-in r [:usage :input] 0))
    (update (s :usage) :output + (get-in r [:usage :output] 0))
    (cost/record (s :meter) (models/cost (models/find-model (s :model-id)) (get r :usage {})))
    ((s :on-compact) cut (r :text))
    (put s :messages (compaction/compacted msgs cut (r :text)))
    ((s :on-event) {:type :compaction :phase :end :replaced cut})
    {:replaced cut :kept (- (length msgs) cut) :summary (r :text)}))

(defn- over-threshold? [s]
  (def window (get-in (models/find-model (s :model-id)) [:context]))
  (> (compaction/estimate-tokens (s :messages) (s :system)) (* (s :compact-threshold) window)))

(defn run-turn
  ```Run one user turn to completion. Returns {:text final-text :steps n
  :stop reason}; the conversation keeps every message.```
  [s user-text]
  (def k (s :kernel))
  (def bind (worker/kernel-eval k (string "(def prompt " (string/format "%j" user-text) ") nil")))
  (unless (= (bind :status) :ok) (errorf "agent: could not bind the prompt: %s" (bind :error)))
  (array/push (s :messages)
              {:role :user
               :text (if (<= (length user-text) inline-prompt-bytes)
                       user-text
                       (string "(Your " (length user-text) "-byte message is bound to `prompt`.)\n"
                               (string/slice user-text 0 2000) "..."))})
  (def target (models/target (s :scope) (s :model-id)))
  (var final nil)
  (var stop nil)
  (var steps 0)
  # An untrusted turn may not ask the user, so it is never reminded.
  (def reminder (unless (= (get-in s [:scope :trust]) :untrusted) (s :todo-reminder)))
  (when reminder (todos/run-started reminder (s :todos)))
  (while (and (not stop) (< steps (s :max-steps)))
    (++ steps)
    (when (and (s :auto-compact) (over-threshold? s)) (compact s))
    (def turn (request-with-retries s target {:system (s :system) :messages (s :messages)
                                              :script (s :script)}))
    (update (s :usage) :input + (get-in turn [:usage :input] 0))
    (update (s :usage) :output + (get-in turn [:usage :output] 0))
    (def msg (turn :message))
    (array/push (s :messages) msg)
    (if (empty? (msg :calls))
      (if-let [text (and reminder (todos/turn-ended reminder (s :todos) (msg :text)
                                                    :budget-spent (cost/spent-out? (s :meter))))]
        (array/push (s :messages) {:role :user :text text :custom "todo_reminder"})
        (do (set final (msg :text)) (set stop :answered)))
      (do
        (var owed nil)
        (each call (msg :calls)
          (def r (worker/kernel-eval k (call :code) :timeout (s :cell-timeout)))
          # A dead kernel ends the turn: there is nothing left to run cells on.
          (when-let [why (k :crashed)] (errorf "kernel crashed: %s" why))
          ((s :on-event) {:type :result :id (call :id) :result r})
          (array/push (s :messages) {:role :tool :id (call :id)
                                     :text (spill/cut (s :spill-dir) (result-text r) (s :transcript-cap))})
          (when-let [list (r :todo)]
            (unless (deep= list (s :todos))
              (put s :todos list)
              ((s :on-event) {:type :todo-update :items list})))
          (when-let [text (and reminder (todos/cell-finished reminder (s :todos)))]
            (set owed text))
          (when-let [req (r :compact)]
            (def c (compact s :instructions (when (string? req) req)))
            (array/push (s :messages) {:role :user :text (if c (string "(Compacted: " (c :replaced) " earlier messages summarized.)") "(Nothing to compact yet.)")}))
          (when-let [m (r :end-turn)]
            (set final (if (empty? m) (msg :text) m))
            (set stop :end-turn)))
        # A reminder follows the cells' results, never between a call and its result.
        (when owed
          (array/push (s :messages) {:role :user :text owed :custom "todo_reminder"})))))
  {:text (or final "") :steps steps :stop (or stop :step-limit)})
