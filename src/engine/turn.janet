# A turn: the user's message bound to `prompt` in the kernel, then model
# requests and `eval` cells in alternation until the model answers without
# code, calls `end-turn`, or the step limit is reached.

(import ../types :as types)
(import ../ai/models :as models)
(import ../auth :as auth)
(import ../ai/providers :as providers)
(import ../ai/billing :as billing)
(import ../kernel/worker :as worker)
(import ../compaction :as compaction)
(import ./compaction-carry :as compaction-carry)
(import ./compaction-files :as compaction-files)
(import ./compaction-refill :as refill)
(import ../spill :as spill)
(import ./retry :as retry)
(import ./cost :as cost)
(import ./todos :as todos)
(import ./goals :as goals)
(import ./context-edits :as context-edits)
(import ./context-thinning :as context-thinning)
(import ./auxiliary-model :as auxiliary)
(import ./compaction-stub :as compaction-stub)
(import ./better :as better)
(import ./image-budget :as image-budget)
(import ./boundary :as boundary)
(import ./digest :as digest)
(import ./loop-guard :as loop-guard)
(import ./stalled-reply :as stalled-reply)
(import ./cache-warming :as cache-warming)
(import ./cache-prefix :as cache-prefix)
(import ../autonomous :as autonomous)
(import ./family :as family)
(import ./auto_refine :as auto-refine)
(import ./refine_flight :as refine-flight)
(import ../ai/endpoint-discovery :as endpoint-discovery)

(defn session-target
  "How the session reaches its model: with its agent dir's stored credentials when it has them, a key its launch gave (:key-overrides, provider -> key) first."
  [s]
  (def t (if-let [path (s :auth-file)]
           (auth/target (s :scope) path (s :model-id) :overrides (s :key-overrides) :pin (s :credential-pin))
           (models/target (s :scope) (s :model-id))))
  # A built-in Chat Completions model whose endpoint is known to serve the
  # Responses route rides that wire (ai/endpoint-discovery), decided at the
  # model's first request in the session, so a running session never
  # switches (pa-core registry: a session's model is resolved once).
  (def m (t :model))
  (unless (get-in s [:wires (m :id)])
    (put-in s [:wires (m :id)] ((if (models/built-in? m) (endpoint-discovery/upgrade-wire m (t :base)) m) :api)))
  (def api (get-in s [:wires (m :id)]))
  (def wired (if (= api (m :api)) t (table/to-struct (merge t {:model (table/to-struct (merge m {:api api}))}))))
  # `geminiExplicitCache: false` reaches every request of the session: the
  # provider then makes no explicit cache entry (pa-core engine.rs).
  (if (= false (s :gemini-explicit-cache)) (table/to-struct (merge wired {:explicit-cache false})) wired))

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

(defn- goal-backoff-wait
  ```Wait out the goal's armed no-progress backoff window, if any: :elapsed
  once it ends, :aborted when the session's retry is aborted, :input when
  a user's turn waits for the session (`:user-input-waiting`, the runtime's
  lane), which cancels the continuation: the user's turn runs instead.```
  [s]
  (def until (get-in s [:goal :backoff-until]))
  (when until (put (s :retry-abort) :aborted false))
  (var outcome (if until nil :elapsed))
  (while (nil? outcome)
    (cond
      (get-in s [:retry-abort :aborted]) (set outcome :aborted)
      (when-let [waiting (s :user-input-waiting)] (waiting)) (set outcome :input)
      (>= (os/clock :monotonic) until) (set outcome :elapsed)
      (ev/sleep (min 0.05 (max 0 (- until (os/clock :monotonic)))))))
  outcome)

(defn- request-view
  ```The messages a request of the session sends: its conversation without
  the failed requests' error rows, thinned, with the context edits and the
  image budget applied.```
  [s]
  # A failed request's error row is the user's to read, never the model's.
  (def answered (filter |(not (and (= ($ :role) :assistant) ($ :error))) (s :messages)))
  # Only the newest re-read files row stays in the request view.
  (def files-rows (filter |(= ($ :custom) compaction-files/custom-type) answered))
  (def thinned
    (context-thinning/thin (if (> (length files-rows) 1)
                             (filter |(or (not= ($ :custom) compaction-files/custom-type) (= $ (last files-rows)))
                                     answered)
                             answered)
                           (get (models/find-model (s :model-id)) :context 0)
                           (s :thinning) (s :spill-dir) (s :preview-noise)))
  # The images the request's provider takes, newest first.
  (first (image-budget/view (context-edits/view (s :context-edits) (thinned :messages))
                            (get (models/find-model (s :model-id)) :api) (s :images-max-in-context))))

(defn- request-with-retries
  ```One model request under the session's retry policy. The reply that ends
  it is returned when it succeeded; a failure raises its error.```
  [s resolved request]
  # A rejected credential's retry resolves the session's target again.
  (var target resolved)
  (put (s :retry-abort) :aborted false)
  (def policy (merge retry/default-policy {:max-retries (s :max-retries) :base-delay (s :retry-base)}
                     (if (= false (s :retry-enabled)) {:enabled false} {})))
  (def r (retry/run-with-retry
           policy
           (fn [kind previous]
             # A guided continuation, for the run's metrics (telemetry/run_metrics).
             (when (index-of kind [:continue-after-output-limit :continue-after-stalled-reply :continue-after-stream-drop])
               ((s :on-event) {:type :continuation :kind kind}))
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
             # The provider rejected the credential (a 401): its retry drops
             # the token it was sent so the resolution refreshes it once
             # (pa-core session_engine/auto_retry's auth recovery); a second
             # rejection is permanent (engine/retry).
             (when (and (= "auth" (get-in previous [:failure :kind])) (s :auth-file))
               (auth/refresh-rejected (s :auth-file) (get-in target [:model :provider])
                                      :overrides (s :key-overrides) :pin (s :credential-pin))
               (set target (session-target s)))
             (def edited (request-view s))
             # The retry of a stream the loop guard cut carries the nudge, on
             # that one request only: it joins the last user or tool row.
             (def view
               (if (= "repetition_loop" (get-in previous [:failure :kind]))
                 (let [tail (last edited)]
                   (if (and tail (not= (tail :role) :assistant))
                     [;(slice edited 0 -2) (merge tail {:text (string (get tail :text "") "\n\n" retry/repetition-nudge)})]
                     [;edited {:role :user :text retry/repetition-nudge}]))
                 edited))
             # A request that changed the previous one's prefix (engine/cache-prefix).
             (def units (cache-prefix/units (request :system) view))
             (when-let [previous (s :request-prefix)
                        bytes (cache-prefix/broken-bytes previous units)]
               ((s :on-event) {:type :cache-prefix-break :bytes bytes}))
             (put s :request-prefix units)
             # What the attempt streamed, kept for a dropped stream's continuation.
             (def partial @"")
             (var partial-calls 0)
             (def requested (os/clock :monotonic))
             # The cache seam (engine/cache-warming): this request takes the
             # armed warmer down, and once it settles may arm the next.
             (def warmer (s :cache-warmer))
             (def generation (cache-warming/begin-request warmer))
             (var ttl nil)
             (def sent (cache-warming/hinted warmer (target :env)
                                             (merge request {:messages view
                                                             :on-payload |(set ttl (cache-warming/warm-shape $))})))
             (def warm-start ((warmer :clock)))
             (def [ok r] (protect (providers/stream-turn target sent
                                                         (fn [e]
                                                           (case (e :type)
                                                             :text (buffer/push partial (e :delta))
                                                             :call (++ partial-calls))
                                                           ((s :on-event) e)))))
             (when ok (cache-warming/settle warmer generation target sent ttl r warm-start))
             (cond
               ok (let [spent (models/cost (target :model) (r :usage))]
                    (cost/record (s :meter) spent)
                    # The settled request, for the run's metrics (telemetry/run_metrics).
                    ((s :on-event) {:type :model-request :usage (r :usage) :cost spent
                                    :seconds (- (os/clock :monotonic) requested)
                                    :provider (get-in target [:model :provider]) :model (s :model-id)
                                    :window (get-in target [:model :context])})
                    r)
               (retry/failure-of (string r))
               (let [failure (retry/failure-of (string r))]
                 # pa-ai's `record_stream_failure` line: the incident
                 # timeline's provider failures (src/incident/classify.janet).
                 (types/scope-log (s :scope) :error "provider stream failure"
                                  {:component "ai.provider" :provider (string (get-in target [:model :provider]))
                                   :model (s :model-id) :kind (failure :kind) :status (failure :status)
                                   :message (string r)})
                 {:stop :error :error (string r) :failure failure
                  :partial (string partial) :partial-calls partial-calls})
               (error r)))
           (s :on-event)
           |(abortable-wait s $)
           :stalls (s :stalls)))
  (case (r :stop)
    :error (error (r :error))
    :aborted (errorf "retry aborted after: %s" (r :error))
    r))

(defn abort-retry "End a running turn's retry wait." [s] (put (s :retry-abort) :aborted true))

(defn compaction-settings
  "The session's compaction settings, as compaction/threshold reads them."
  [s]
  {:enabled (s :auto-compact) :threshold-percent (* 100 (s :compact-threshold))
   :keep-recent-tokens (s :compact-keep-tokens) :reserve-tokens (s :compact-reserve-tokens)
   # The stub strategy makes no model call worth starting early.
   :background-percent (unless (= (s :compact-strategy) "stub") (s :compact-background-percent))})

(defn- deliver-digest
  ```Deliver the harness digest (when its state changed) ahead of the prompt
  `user-text` (nil at a compaction). The entries a delivered digest lists
  are offered to the session's reuse ledger off the turn's path.```
  [s user-text]
  (when-let [state (s :harness-state)]
    (def entries (state))
    (def terms (digest/query-terms (s :goal) (s :messages) user-text))
    (when (digest/deliver (s :messages) entries terms)
      (when-let [note (s :note-reuse)]
        # A session's own entries (:scope "local") are not the ledger's.
        (def keys (seq [e :in (digest/shown entries terms) :unless (= (e :scope) "local")]
                    (string "harness/" (e :kind) "/" (e :name))))
        (ev/spawn (note :offered keys))))))

(defn- context-measure
  "[tokens window max-output] of the session's live context."
  [s]
  (def model (models/find-model (s :model-id)))
  # The images the request view keeps, as its provider sizes them.
  [(compaction/estimate-tokens (s :messages) (s :system)
                               :request {:api (get model :api) :max-in-context (s :images-max-in-context)})
   (get model :context 0)
   (min (get model :max-output 32000) 32000)])

(defn- summarizer
  ```The model a compaction summary of `msgs` up to `cut` runs on in session
  `s` (pa-core compact_session): the auxiliary model when its window fits
  the summary's request (engine/auxiliary-model; unset, the cheapest model
  on the session's provider), else the session model. {:target :choice}.```
  [s msgs cut]
  (auxiliary/resolve s "compaction summary" (session-target s)
                     (+ (compaction/estimate-tokens (slice msgs 0 cut)) compaction/summary-max-tokens)))

(defn- drop-background
  "Discard the session's background summary: a run still going is cancelled; one that finished bills the session."
  [s]
  (when-let [b (s :background-compaction)]
    (put s :background-compaction nil)
    (if-let [r (b :result)]
      (when (r :ok) (cost/record (s :meter) (models/cost (b :model) (get-in r [:value :usage] {}))))
      (ev/cancel (b :fiber) "background compaction discarded"))
    ((s :on-event) {:type :compaction :phase :background-discarded})))

(defn- start-background
  ```At a turn boundary past the soft threshold, start the summary of the
  conversation's older part on its own task; the compaction that comes due
  adopts it (`compact`). Nothing waits on it.```
  [s]
  (def [tokens window max-output] (context-measure s))
  (when (and (nil? (s :background-compaction))
             (compaction/background-due? tokens window max-output (compaction-settings s)))
    (def msgs (s :messages))
    (def cut (compaction/cut-point msgs (s :compact-keep-tokens)))
    (when (pos? cut)
      (def routed (summarizer s msgs cut))
      (def b @{:cut cut :head (msgs 0) :done (ev/chan 1) :choice (routed :choice) :model ((routed :target) :model)})
      (put b :fiber (ev/go (fn []
                             (def r (protect (compaction/summarize (routed :target) (slice msgs 0 cut) :script (s :script))))
                             (put b :result {:ok (r 0) :value (r 1)})
                             (ev/give (b :done) true))
                           nil (ev/chan 1)))
      (put s :background-compaction b)
      ((s :on-event) {:type :compaction :phase :background-start}))))

(defn- adopt-background
  ```The background summary the compaction now due takes, {:cut :summary
  :usage}, or nil (it is then summarized in the foreground): none ran, the
  conversation was compacted or replaced since it started, its run failed,
  or the context it would leave is still past the soft threshold.```
  [s]
  (when-let [b (s :background-compaction)]
    (unless (b :result) (ev/take (b :done)))
    (def r (b :result))
    (def msgs (s :messages))
    (def [_ window max-output] (context-measure s))
    (if (and (r :ok) (> (length msgs) (b :cut)) (= (msgs 0) (b :head))
             (not (compaction/background-due?
                    (compaction/estimate-tokens (compaction/compacted msgs (b :cut) (get-in r [:value :text])) (s :system))
                    window max-output (compaction-settings s))))
      (do (put s :background-compaction nil)
        ((s :on-event) {:type :compaction :phase :background-used})
        {:cut (b :cut) :text (get-in r [:value :text]) :usage (get-in r [:value :usage] {})
         :choice (b :choice) :model (b :model)})
      (do (drop-background s) nil))))

(defn compact
  ```Replace the older part of the conversation with a summary, followed by
  what the compaction carries (engine/compaction-carry) and then by a fresh
  view of the files the cut-away cells used last (engine/compaction-files).
  Without instructions it adopts a background summary when one fits.
  Returns {:replaced n :kept n :summary text}, or nil when there is nothing
  to cut. With :adopt-only it only commits a finished background summary
  (idle compaction), never summarizing itself.```
  [s &named instructions adopt-only]
  (def msgs (s :messages))
  # The stub strategy stands the removed rows in for themselves, with no
  # request; instructions ask for a summary.
  (def stub (and (nil? instructions) (= (s :compact-strategy) "stub")))
  (def adopted (if instructions (do (drop-background s) nil) (adopt-background s)))
  (def cut (cond adopted (adopted :cut) adopt-only 0 (compaction/cut-point msgs (s :compact-keep-tokens))))
  (when (pos? cut)
    # A refinement's commit waits until the conversation is replaced.
    (refine-flight/busy s)
    (defer (refine-flight/idle s)
    ((s :on-event) {:type :compaction :phase :start})
    # The provider's own compaction, where the model's provider serves one
    # (`compaction.native`, on by default), runs beside the readable
    # summary; its opaque items replay to this model in the summary's place.
    (def target (session-target s))
    (def native
      (when (and (not stub) (not= false (s :compact-native)) (providers/native-compaction? (target :model)))
        (def ch (ev/chan 1))
        (ev/go (fn [] (ev/give ch (protect (providers/compact-native target (s :system) (slice msgs 0 cut)
                                                                     {:session-id (get-in s [:scope :session-id])}))))
               nil (ev/chan 1))
        ch))
    (def r (or adopted
               (when stub
                 {:text (compaction-stub/stub-summary (slice msgs 0 cut)
                                                      (when (get (msgs 0) :compaction)
                                                        (string/slice ((msgs 0) :text) (length compaction/summary-prefix)))
                                                      (get-in s [:scope :session-id]))
                  :usage {} :model (target :model)})
               (let [routed (summarizer s msgs cut)]
                 (merge (compaction/summarize (routed :target) (slice msgs 0 cut)
                                              :instructions instructions :script (s :script))
                        {:choice (routed :choice) :model ((routed :target) :model)}))))
    (def native-result
      (when native
        (def [ok v] (ev/take native))
        (if ok
          (do (cost/record (s :meter) (get-in v [:cost :total] 0)) v)
          (do ((s :on-event) {:type :compaction :phase :native-failed :error (string v)}) nil))))
    (update (s :usage) :input + (get-in r [:usage :input] 0))
    (update (s :usage) :output + (get-in r [:usage :output] 0))
    (def model (models/find-model (s :model-id)))
    (cost/record (s :meter) (models/cost (r :model) (get r :usage {})))
    (def carried (compaction-carry/carry (s :carried) (slice msgs 0 cut) (s :goal) (s :todos) (model :context)))
    (def text (string (r :text) (compaction-carry/render carried)))
    (put s :carried carried)
    (def native-row (when native-result
                      (table/to-struct (merge (native-result :native)
                                              {:companion (compaction-carry/render carried)}))))
    ((s :on-compact) cut text carried native-row)
    (put s :messages (compaction/compacted msgs cut text))
    (when native-row
      (put (s :messages) 0 (struct ;(kvs ((s :messages) 0)) :native native-row)))
    (when-let [files (compaction-files/row-text (compaction-files/recent-paths (slice msgs 0 cut) (slice msgs cut))
                                                (get-in s [:scope :cwd]) (model :context))]
      (array/push (s :messages) {:role :user :custom compaction-files/custom-type :text files}))
    # A digest the summary took away is delivered again at the new head.
    (deliver-digest s nil)
    (when-let [st (s :auto-refine-state)] (auto-refine/note-compaction st))
    ((s :on-event) {:type :compaction :phase :end :replaced cut :native (truthy? native-row) :summarizer (r :choice)
                    :strategy (if stub :stub :summary)})
    {:replaced cut :kept (- (length msgs) cut) :summary text})))

(defn- compaction-due? [s]
  (def [tokens window max-output] (context-measure s))
  (compaction/should-compact? tokens window max-output (compaction-settings s)))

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
    (def r (worker/kernel-eval k (call :code) :timeout (s :cell-timeout) :announce true))
    # A dead kernel ends the turn: there is nothing left to run cells on.
    (when-let [why (k :crashed)] (errorf "kernel crashed: %s" why))
    # What the cell asked to run once it ended (a reload's skill sources).
    (when-let [after (s :after-cell)]
      (put s :after-cell nil)
      (after))
    ((s :on-event) {:type :result :id (call :id) :result r})
    (def text (spill/cut (s :spill-dir) (result-text r) (s :transcript-cap)))
    (def guarded (loop-guard/after-cell (s :messages) call text))
    (when (get guarded :stop) (set guard-stop true))
    (when (get guarded :nudged) ((s :on-event) {:type :tool-repeat-nudge}))
    (array/push (s :messages) {:role :tool :id (call :id)
                               :text (if guarded (guarded :text) text)
                               # A failed cell is marked, for what a compaction carries.
                               :error (when (= (r :status) :error) true)
                               # What attach-image loaded rides the cell's result.
                               :images (r :images)
                               # The files it wrote and the commands it ran, as its
                               # card and the changes panel read them.
                               :details (when (or (r :diffs) (r :bash-commands))
                                          {:diffs (r :diffs) :bashCommands (r :bash-commands) :result (r :value)})})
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
  or a limit stops it; the stop is the result's :autonomous {:reason :status}.
  `images` ride the user message ({:data :mime}).```
  [s user-text &opt images]
  (def bind (worker/kernel-eval (s :kernel) (string "(def prompt " (string/format "%j" user-text) ") nil")))
  (unless (= (bind :status) :ok) (errorf "agent: could not bind the prompt: %s" (bind :error)))
  # Idle compaction (pa-core compaction_background): a background summary
  # written while the last turn's prompt cache was warm commits before a
  # prompt that finds that cache expired, so the prompt writes the smaller
  # context; a summary still running is left alone.
  (when (and (get-in s [:background-compaction :result]) (cache-warming/expired? (s :cache-warmer))
             (compact s :adopt-only true))
    ((s :on-event) {:type :compaction :phase :idle}))
  (deliver-digest s user-text)
  # Rows owed since the last turn (an acceptance round's record) come first.
  (when-let [owed (s :owed-rows)]
    (array/concat (s :messages) owed)
    (array/clear owed))
  (better/arm s user-text)
  (array/push (s :messages)
              {:role :user
               :images (unless (empty? (or images [])) images)
               :text (if (<= (length user-text) inline-prompt-bytes)
                       user-text
                       (string "(Your " (length user-text) "-byte message is bound to `prompt`.)\n"
                               (string/slice user-text 0 2000) "..."))})
  (def target (session-target s))
  (def window (get-in target [:model :context]))
  (put s :stalls @{:left stalled-reply/max-recoveries})
  (def refill-guard (refill/make-guard))
  (var final nil)
  (var stop nil)
  (var steps 0)
  (var autonomous-stop nil)
  # An untrusted turn may not ask the user, so it is never reminded.
  (def reminder (unless (or (= (get-in s [:scope :trust]) :untrusted) (= (s :turn-trust) :untrusted))
                   (s :todo-reminder)))
  (when reminder (todos/run-started reminder (s :todos)))
  (defn push-context [text kind] (array/push (s :messages) {:role :user :text text :custom kind}))
  # A refinement's commit waits until this turn ends.
  (refine-flight/busy s)
  (try
    (while (and (not stop) (< steps (s :max-steps)))
      (++ steps)
      # Automatic compaction, unless it keeps refilling the context: then
      # the turn ends with what to do.
      (def unreducible
        (when (compaction-due? s)
          (or (refill/before-compaction refill-guard (refill/requests-since-compaction (s :messages)))
              (do (compact s)
                # The messages' own estimate, the prompt left out, so a stop is never a near miss.
                (def [_ window max-output] (context-measure s))
                (def t (compaction/threshold window max-output (compaction-settings s)))
                (refill/after-compaction refill-guard (and (pos? t) (>= (compaction/estimate-tokens (s :messages)) t)))))))
      (if unreducible
        (let [text (refill/messages unreducible)]
          (push-context text refill/custom-type)
          (set final text)
          (set stop :context-unreducible))
        (do
      (def turn (try (request-with-retries s target {:system (s :system) :system-prefix-len (s :system-prefix-len) :script (s :script)
                                                     :thinking (s :thinking-level)
                                                     # The session names its requests (a provider's cache key, the
                                                     # websocket connection it keeps) and its transport setting.
                                                     :session-id (get-in s [:scope :session-id]) :transport (s :transport)
                                                     # The session's tier preference, as its model takes it.
                                                     :service-tier (models/clamp-service-tier (target :model) (s :service-tier))})
                  ([err fib]
                    # A failed request leaves its error as the turn's
                    # assistant row (an abort leaves none).
                    (unless (= err "aborted")
                      (array/push (s :messages) {:role :assistant :text "" :calls [] :error (string err) :model (s :model-id)}))
                    (propagate err fib))))
      (update (s :usage) :input + (get-in turn [:usage :input] 0))
      (update (s :usage) :output + (get-in turn [:usage :output] 0))
      (def budget-note (goals/charge (s :goal) (get turn :usage {}) (models/cost (target :model) (get turn :usage {}))))
      # The saved transcript keeps each model message's usage and model, the
      # usage stamped with how the call is paid for once the session knows its
      # agent dir's credentials (unarmed, it stays unclassified).
      (def billed (when-let [path (s :auth-file)]
                    (def m (target :model))
                    (billing/stamp m (target :base)
                                   (billing/credential-kind (get (auth/load path) (string (m :provider))) (target :key))
                                   (models/cost m (get turn :usage {})))))
      (def msg (struct ;(kvs (turn :message)) :model (s :model-id)
                       :usage (if billed (merge (get turn :usage {}) {:billing billed}) (turn :usage))))
      (array/push (s :messages) msg)
      (when-let [run (s :autonomous)] (autonomous/account run (turn :usage)))
      ((s :on-event) (merge {:type :context-usage} (or (boundary/context-usage s (target :model)) {})))
      (if (empty? (msg :calls))
        (if budget-note
          (push-context budget-note "goal_context")
          (if-let [text (and reminder (todos/turn-ended reminder (s :todos) (msg :text)
                                                        :budget-spent (or (cost/spent-out? (s :meter))
                                                                          (= (get-in s [:goal :status]) "budget_limited"))))]
            (push-context text "todo_reminder")
            (if (and (= (get-in s [:goal :status]) "active") (family/unsettled? (s :family)))
              # Sub-agents still running hold the goal's continuation: the
              # turn ends, and their settling delivers it
              # (take-owed-continuation; goal_driver's owed continuation).
              (do (put (s :goal) :owed-for-rlm-work true) (set final (msg :text)) (set stop :answered))
              # An answer without output continues only after its backoff
              # window; a user's turn waiting cancels the continuation, which
              # then was never sent (nor counted).
              (if-let [text (and (goals/continuation-due? (s :goal) msg (s :goal-backoff-base))
                                 (case (goal-backoff-wait s)
                                   :aborted (error "goal continuation aborted during its backoff window")
                                   :input nil
                                   :elapsed (goals/mint (s :goal))))]
                (push-context text "goal_context")
                (do (set final (msg :text)) (set stop :answered))))))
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
      # A settled reply: the autonomous driver decides what follows it,
      # unless sub-agents still running hold it (a goal's owed continuation
      # owns the wake-up; `autonomous/hold-for-rlm-work` decides nothing
      # until they settle).
      (when-let [run (and stop (not (get-in s [:goal :owed-for-rlm-work])) (s :autonomous))]
        (unless (and (family/unsettled? (s :family)) (autonomous/hold-for-rlm-work run))
          (def follow (autonomous/after-turn run :stop (s :gate-runner)))
          (case (follow :follow)
            # The threshold arm's held continuation (turn/continuation.rs
            # ThresholdDue) is this loop's own: a conversation past its
            # threshold compacts at the top of the step that sends the
            # continuation, and the cut keeps the newest user row, so the
            # continuation follows the summary.
            :continue (do (set stop nil) (set final nil)
                        (array/push (s :messages) {:role :user :text (follow :text)}))
            :stop (do (set autonomous-stop {:reason (follow :reason) :status (follow :status)})
                    ((s :on-event) {:type :autonomous-stop :reason (follow :reason) :status (follow :status)}))
            :inactive nil))))))
    ([err fib]
      # An aborted turn drops the compaction and the refinement it scheduled.
      (put s :pending-compaction nil)
      (put s :pending-refine nil)
      (refine-flight/idle s)
      (goals/fail (s :goal) (string err))
      (propagate err fib)))
  (refine-flight/idle s)
  # A pass a cell scheduled and the automatic review its gates arm start on
  # tasks of their own and commit at the next idle boundary
  # (engine/refine_flight): the turn returns now.
  (refine-flight/start s target (request-view s))
  # The settled turn is the boundary where a background summary may start,
  # and where armed acceptance checks run.
  (start-background s)
  (better/after-turn s)
  {:text (or final "") :steps steps :stop (or stop :step-limit) :autonomous autonomous-stop})

(defn take-owed-continuation
  ```The continuation the settled sub-agents of `s` were holding, once: the
  goal's (minted now, as its continuation would have been), else the
  autonomous run's (decided now from the last settled reply, its gates
  included; dropped while a goal is active, whose own continuation owns the
  wake-up). Returns its text, the next turn's prompt, or nil. Nothing is
  taken while a sub-agent still runs. A goal's continuation is returned
  after its backoff window.```
  [s]
  (def g (s :goal))
  (def run (s :autonomous))
  (cond
    (family/unsettled? (s :family)) nil
    (g :owed-for-rlm-work)
    (do (put g :owed-for-rlm-work nil)
      (when-let [msg (find |(= ($ :role) :assistant) (reverse (s :messages)))]
        # A reply without output armed the backoff window: the continuation
        # waits it out, as the in-turn one does, and is minted only for a
        # goal still active then (goal_driver mints nothing inside the
        # window); a user's turn waiting takes its place.
        (when (and (goals/continuation-due? g msg (s :goal-backoff-base))
                   (= :elapsed (goal-backoff-wait s)))
          (goals/mint g))))
    (= true (get run :awaits-rlm-work))
    # Taken while its gates run (they may yield): a second settle takes
    # nothing, and a headless run (main) still sees it owed until the
    # follow-up is queued.
    (do (put run :awaits-rlm-work :taking)
      (defer (put run :awaits-rlm-work nil)
        (unless (= (g :status) "active")
          (def follow (autonomous/after-turn run :stop (s :gate-runner)))
          (when (= (follow :follow) :continue) (follow :text)))))))
