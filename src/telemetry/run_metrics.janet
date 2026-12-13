# Per-run harness metrics (`pa-core` `session_engine/run_metrics` and the
# run half of `session_engine/telemetry`): what one run (a task's turn, from
# its runner's start to its end) cost in model requests, eval cells, tokens
# and cache, and how it ended; and the session's totals over its runs.
#
# A run's meter folds the engine's events as the session emits them:
# `:model-request` (one settled request: its usage, cost and latency),
# `:retry` (a failed request the policy retries, and the delay it waits),
# `:text`/`:call` (the first model output; the longest gap between two
# stream events of the run, across its requests as pa-core's
# `max_stream_gap_ms`), `:result` (an eval cell's end) and
# `:compaction` (its start and end time its duration; an end says whether
# the provider's own compaction wrote the summary, whether a stub stood in
# for one, and whether the default fast model wrote it; `:idle` a
# background summary committed before a prompt whose cache had expired),
# `:thinking` (the first
# reasoning), `:continuation` (a reply continued behind a guiding row),
# `:tool-repeat-nudge` (the loop guard's note on a repeated cell) and
# `:cache-prefix-break` (a request that changed the previous one's prefix,
# engine/cache-prefix). A failure the stream loop guard cut (its error names
# `repetition_loop`) is a loop-guard trip, and its retry a loop-guard retry.
# An eval cell's duration is the time since the previous request or cell
# ended, since the cells of a reply run one after another right after it.
#
# The cache-read break (pa-core `run_metrics`, the provider's own reading):
# a request whose cache read falls more than `cache-break-tolerance` tokens
# below the previous settled request's whole prompt, of the same provider
# and model, once that provider reported cache activity. The baseline is
# the session's (a run's first request reads the prefix the previous run
# left), and a compaction resets it.
#
# Every value is a count, a token sum, a duration, a ratio or a fixed
# vocabulary word: no prompt, output, cell code or error text (an error
# reaches the properties only as its classified category and subtype).

(import ../engine/errors :as errors)

(def cache-break-tolerance
  "How far a request's cache read may fall below the previous prompt before it counts as a break (providers cache in blocks)."
  1024)

(defn start
  ```A run's meter, started at monotonic time `now` (seconds). `baseline` is
  the session's cache-read baseline (a table it keeps across its runs).```
  [now &opt baseline]
  @{:started now :mark now :first-event nil :first-text nil :first-reasoning nil
    :baseline (or baseline @{}) :compared 0 :read-breaks 0 :last-context nil :compaction-percents @[]
    :cell-max-ms 0 :guard-trips 0 :guard-retries 0 :guard-nudges 0
    :output-limit-continuations 0 :stalled-recoveries 0 :stream-drop-continuations 0
    :native-compactions 0 :prefix-breaks 0 :prefix-break-bytes 0
    :requests 0 :failed-requests 0 :latency-ms 0 :max-latency-ms 0 :cost 0 :usage-complete true
    :input 0 :output 0 :cache-read 0 :cache-write 0
    :cells 0 :cell-errors 0 :cell-ms 0 :retries 0 :error-categories @{}
    :compactions 0 :stub-compactions 0 :idle-compactions 0 :fast-summaries 0 :background-started 0 :background-used 0 :background-discarded 0
    :latencies @[] :retry-wait-ms 0 :last-stream nil :max-gap nil :compaction-started nil :compaction-ms 0})

(def- latency-samples "The most request latencies a run keeps for its median." 10000)

(defn- ms [seconds] (math/round (* 1000 seconds)))

(defn- note-failure [m category]
  (++ (m :failed-requests))
  (put (m :error-categories) category (inc (get-in m [:error-categories category] 0))))

(defn- stream-event
  "A model stream event at `now`: the run's first model event, and the gap since the previous one."
  [m now]
  (unless (m :first-event) (put m :first-event now))
  (when-let [last (m :last-stream)] (put m :max-gap (max (or (m :max-gap) 0) (ms (- now last)))))
  (put m :last-stream now))

(defn- repetition-loop? [err] (truthy? (string/find "(repetition_loop)" (string err))))

(defn- note-cache-read
  "A settled request's usage `u` of `provider`/`model` against the session's cache baseline."
  [m u provider model window]
  (def prompt (+ (get u :input 0) (get u :cache-read 0) (get u :cache-write 0)))
  (when (pos? prompt)
    (def b (m :baseline))
    (def same (and (= (b :provider) provider) (= (b :model) model)))
    (when (and same (b :reports-cache))
      (++ (m :compared))
      (when (< (+ (get u :cache-read 0) cache-break-tolerance) (b :prompt)) (++ (m :read-breaks))))
    (def reports (or (pos? (get u :cache-read 0)) (pos? (get u :cache-write 0)) (and same (b :reports-cache))))
    (table/clear b)
    (merge-into b {:provider provider :model model :prompt prompt :reports-cache reports})
    (put m :last-context (when (and window (pos? window)) (/ (+ prompt (get u :output 0)) window)))))

(defn note
  "Fold engine event `e`, seen at monotonic time `now`, into run meter `m`."
  [m e now]
  (case (e :type)
    :text (do (stream-event m now)
            (unless (m :first-text) (put m :first-text now)))
    :thinking (do (stream-event m now)
                (unless (m :first-reasoning) (put m :first-reasoning now)))
    :call (stream-event m now)
    :model-request
    (let [u (or (e :usage) {}) latency (ms (or (e :seconds) 0))]
      (note-cache-read m u (e :provider) (e :model) (e :window))
      (++ (m :requests))
      (update m :latency-ms + latency)
      (put m :max-latency-ms (max (m :max-latency-ms) latency))
      (when (< (length (m :latencies)) latency-samples) (array/push (m :latencies) latency))
      (update m :cost + (or (e :cost) 0))
      (unless (e :usage) (put m :usage-complete false))
      (each k [:input :output :cache-read :cache-write] (update m k + (get u k 0)))
      (put m :mark now))
    :retry (do (++ (m :retries))
             (when (repetition-loop? (e :error))
               (++ (m :guard-trips))
               (++ (m :guard-retries)))
             (update m :retry-wait-ms + (ms (or (e :delay) 0)))
             (note-failure m ((errors/classify (string (e :error))) :category)))
    :result (let [cell-ms (ms (- now (m :mark)))]
              (++ (m :cells))
              (when (= :error (get-in e [:result :status])) (++ (m :cell-errors)))
              (update m :cell-ms + cell-ms)
              (put m :cell-max-ms (max (m :cell-max-ms) cell-ms))
              (put m :mark now))
    :continuation (case (e :kind)
                    :continue-after-output-limit (++ (m :output-limit-continuations))
                    :continue-after-stalled-reply (++ (m :stalled-recoveries))
                    :continue-after-stream-drop (++ (m :stream-drop-continuations))
                    nil)
    :tool-repeat-nudge (++ (m :guard-nudges))
    :cache-prefix-break (do (++ (m :prefix-breaks)) (update m :prefix-break-bytes + (e :bytes)))
    :compaction (case (e :phase)
                  :start (put m :compaction-started now)
                  :end (do (++ (m :compactions))
                         (when (e :native) (++ (m :native-compactions)))
                         (when (= (e :strategy) :stub) (++ (m :stub-compactions)))
                         (when (= (e :summarizer) :fast) (++ (m :fast-summaries)))
                         # How full the context was, and the cache baseline reset.
                         (when-let [f (m :last-context)] (array/push (m :compaction-percents) (* 100 f)))
                         (put m :last-context nil)
                         (table/clear (m :baseline))
                         (when-let [t (m :compaction-started)]
                           (update m :compaction-ms + (ms (- now t)))
                           (put m :compaction-started nil)))
                  :background-start (++ (m :background-started))
                  :background-used (++ (m :background-used))
                  :background-discarded (++ (m :background-discarded))
                  :idle (++ (m :idle-compactions))
                  nil)
    nil))

(defn- end-reason
  "How a run ended: the turn's stop in the catalog's `end_reason` words."
  [m outcome stop final-text]
  (cond
    (= outcome "aborted") "aborted"
    (= outcome "error") "error"
    (zero? (m :requests)) "unknown"
    (case (keyword stop)
      :answered (if (empty? (or final-text "")) "empty" "stop")
      :end-turn "stop"
      :loop-guard "loop_guard"
      :context-unreducible "context_unreducible"
      :length "length"
      "unknown")))

(defn finish
  ```The `agent run completed` metrics of run meter `m`, ended with `outcome` ("success", "error" or "aborted"), the turn's
  `stop` and final text, or the run's `error` (a failed run's last request
  failed when its error classifies as a known failure); `run-index` is the
  run's place among its session's runs (1 for the first).```
  [m &named outcome stop final-text error run-index]
  (def failure (when (and error (= outcome "error")) (errors/classify (string error))))
  (when (and failure (not= "unknown" (failure :subtype)))
    (note-failure m (failure :category)))
  # The stream loop guard's cut that ended the run (not retried again).
  (when (and failure (repetition-loop? error)) (++ (m :guard-trips)))
  (def prompt (+ (m :input) (m :cache-read) (m :cache-write)))
  (def props
    @{:model_call_count (+ (m :requests) (m :failed-requests))
      :successful_model_call_count (m :requests)
      :model_error_count (m :failed-requests)
      :retry_count (m :retries)
      :model_latency_ms (m :latency-ms)
      :max_model_latency_ms (m :max-latency-ms)
      :tool_call_count (m :cells)
      :tool_error_count (m :cell-errors)
      :eval_cell_count (m :cells)
      :eval_cell_duration_ms (m :cell-ms)
      :input_tokens (m :input)
      :output_tokens (m :output)
      :cache_read_tokens (m :cache-read)
      :cache_write_tokens (m :cache-write)
      :total_tokens (+ prompt (m :output))
      :compaction_count (m :compactions)
      :background_compaction_started_count (m :background-started)
      :background_compaction_used_count (m :background-used)
      :background_compaction_discarded_count (m :background-discarded)
      :stub_compaction_count (m :stub-compactions)
      :idle_compaction_count (m :idle-compactions)
      :fast_model_summary_count (m :fast-summaries)
      :end_reason (end-reason m outcome stop final-text)
      :tool_duration_ms (m :cell-ms)
      :retry_wait_ms (m :retry-wait-ms)
      :compaction_duration_ms (m :compaction-ms)
      :native_compaction_count (m :native-compactions)
      :loop_guard_trip_count (m :guard-trips)
      :loop_guard_retry_count (m :guard-retries)
      :loop_guard_tool_repeat_nudge_count (m :guard-nudges)
      :output_limit_continuation_count (m :output-limit-continuations)
      :stalled_reply_recovery_count (m :stalled-recoveries)
      :stream_drop_continuation_count (m :stream-drop-continuations)
      :cache_prefix_break_count (m :prefix-breaks)
      :cache_prefix_break_bytes (m :prefix-break-bytes)})
  # The per-tool aggregates (pa-core's `tool_<category>_*`): the model's one
  # tool, `eval`, is the `scheme` category pa-telemetry names the kernel
  # tool by; a run without a cell has none.
  (when (pos? (m :cells))
    (put props :tool_scheme_call_count (m :cells))
    (put props :tool_scheme_error_count (m :cell-errors))
    (put props :tool_scheme_duration_ms (m :cell-ms))
    (put props :tool_scheme_max_duration_ms (m :cell-max-ms)))
  (when (pos? (m :compared)) (put props :cache_read_break_count (m :read-breaks)))
  (unless (empty? (m :compaction-percents))
    (put props :compaction_context_percent_min (min ;(m :compaction-percents)))
    (put props :compaction_context_percent_max (max ;(m :compaction-percents))))
  (when-let [t (m :first-reasoning)] (put props :first_reasoning_ms (ms (- t (m :started)))))
  (when run-index (put props :run_index run-index))
  (when-let [gap (m :max-gap)] (put props :max_stream_gap_ms gap))
  (unless (empty? (m :latencies))
    (def sorted (sorted (m :latencies)))
    (put props :model_latency_p50_ms (sorted (div (dec (length sorted)) 2))))
  (eachp [category n] (m :error-categories) (put props (keyword "error_" category "_count") n))
  (when-let [t (m :first-event)] (put props :first_model_event_ms (ms (- t (m :started)))))
  (when-let [t (m :first-text)]
    (put props :visible_ttft_ms (ms (- t (m :started))))
    (put props :run_to_first_text_ms (ms (- t (m :started)))))
  (when (pos? prompt) (put props :cache_hit_percent (* 100 (/ (m :cache-read) prompt))))
  (when (pos? (m :requests))
    (put props :usage_complete (m :usage-complete))
    (when (and (m :usage-complete) (pos? (m :cost))) (put props :estimated_cost_usd (m :cost))))
  (when failure (put props :error_subtype (failure :subtype)) (put props :error_category (failure :category)))
  (table/to-struct props))

(defn totals "A session's run totals, before its first run." []
  @{:prompt_count 0 :run_count 0 :successful_run_count 0 :failed_run_count 0 :aborted_run_count 0
    :tool_call_count 0 :compaction_count 0 :model_call_count 0 :retry_count 0 :model_error_count 0
    :input_tokens 0 :output_tokens 0 :cache_read_tokens 0 :cache_write_tokens 0 :total_tokens 0})

(defn add-run
  "Add one finished run (its `trigger`, `outcome` and `finish` metrics) to session totals `t`."
  [t trigger outcome metrics]
  (++ (t :run_count))
  (when (= trigger "prompt") (++ (t :prompt_count)))
  (case outcome
    "success" (++ (t :successful_run_count))
    "aborted" (++ (t :aborted_run_count))
    (++ (t :failed_run_count)))
  (each k [:tool_call_count :compaction_count :model_call_count :retry_count :model_error_count
           :input_tokens :output_tokens :cache_read_tokens :cache_write_tokens :total_tokens]
    (update t k + (metrics k)))
  t)
