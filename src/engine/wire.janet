# The one session-event builder: the wire payloads a daemon publishes for a
# session's turns, built from the engine's events (pa-core
# session_engine/wire_events). A daemon calls a session's builder for each
# engine event and publishes what it returns; it never builds a payload of
# its own.
#
# The live context-usage estimate is not an event of its own on the wire: it
# rides the next streamed text, as each flushed message update carries the
# estimate in the Rust engine.
#
# Streamed text travels through a session's coalescer (pa-core wire_events
# `UpdateCoalescer`): a single slot throttled on both edges. A text frame
# that arrives when nothing went out within the interval goes out at once
# (the first token, the first after a pause); the frames behind it merge
# their deltas (the newest frame's other fields win) and wait for the
# trailing edge, one interval after the last send. Every other frame sends
# the parked text first, so the wire's order is unchanged. The interval is
# paced (`FlushPacer`): it shortens while the stream's subscribers keep up
# and backs off when one lags or drops frames, between 16 and 100 ms.

(import ../ai/control :as control)

(defn- context-usage-wire [u]
  {:tokens (u :tokens) :contextWindow (u :context-window) :percent (u :percent)})

(defn make-builder
  ```A session's builder: a function from an engine event to its wire
  payload, or nil for an event that only updates the builder's state.```
  []
  (var usage nil)
  (fn [e]
    (case (e :type)
      :text (if usage
              {:type "text" :delta (e :delta) :contextUsage (context-usage-wire usage)}
              {:type "text" :delta (e :delta)})
      :call {:type "call" :id (e :id) :code (e :code)}
      :result {:type "result" :id (e :id) :status (string (get-in e [:result :status]))
               :value (get-in e [:result :value]) :error (get-in e [:result :error])
               :output (get-in e [:result :output])
               # What attach-image loaded rides the result, for the TUI to draw.
               :images (when-let [xs (get-in e [:result :images])]
                         (map |{:mimeType ($ :mime) :data ($ :data)} xs))}
      :notify {:type "notify" :text (e :text) :ping (e :ping)}
      :compaction {:type "compaction" :phase (string (e :phase)) :replaced (e :replaced)}
      :retry {:type "retry" :attempt (e :attempt) :delay (e :delay) :error (e :error)}
      :retry-end {:type "retry_end" :success (e :success) :attempt (e :attempt) :error (e :error)}
      :todo-update {:type "todo_update" :items (e :items)}
      :context-edit {:type "context_edit" :edit (e :edit)}
      :context-usage (do (set usage e) nil)
      # A settled request's usage is the run's metrics, not a wire event.
      :model-request nil
      {:type (string (e :type))})))

# ------------------------------------------------------------------
# The coalescer and its pacing

(def update-flush-interval-ms "The starting gap between two sent text frames." 50)
(def- min-flush-interval-ms 16)
(def- max-flush-interval-ms 100)
(def lagging-backlog "A subscriber this many frames behind is lagging." 64)

(def- flush-controller-config
  # The controlled rate is flushes a minute (60 000 / interval): clean
  # flushes add 120 a minute each, a lagging subscriber or a dropped frame
  # halves it, a cut ages out after 30 s.
  {:initial-concurrency 1 :min-concurrency 1 :max-concurrency 1
   :initial-rate-per-min (div 60000 update-flush-interval-ms) :min-rate-per-min 600 :max-rate-per-min 3750
   :rate-step-per-min 120 :decrease-keep-pct 50 :latency-keep-pct 100 :latency-rise-pct 300
   :latency-rise-samples 3 :headroom-pct 0 :decrease-spacing-ms 500 :ceiling-ttl-ms 30000})

(defn make-pacer
  "A text-frame flush pacer starting at `now` (milliseconds of any clock)."
  [now]
  @{:controller (control/controller flush-controller-config 0) :seen-drops 0 :started now})

(defn pacer-interval
  "The flush interval (milliseconds) the pacer applies now."
  [p]
  (def rate (max 1 ((control/target (p :controller)) :rate-per-min)))
  (min max-flush-interval-ms (max min-flush-interval-ms (div 60000 rate))))

(defn pacer-observe
  ```Fold one send's view of the stream's subscribers into the pacer at
  `now`: the slowest one's backlog and the frames dropped so far.```
  [p backlog dropped now]
  (def outcome (cond (> dropped (p :seen-drops)) :throttled
                     (>= backlog lagging-backlog) :overloaded
                     :success))
  (put p :seen-drops dropped)
  (control/observe (p :controller) {:outcome outcome} (- now (p :started))))

(defn make-coalescer
  ```A session's text coalescer. `send` publishes a frame; `lag` returns
  the stream's [backlog dropped] after a send (for the pacer); `clock`
  returns milliseconds (default the monotonic clock).```
  [send &named lag clock]
  (def clock (or clock |(* 1000 (os/clock :monotonic))))
  @{:send send :lag lag :clock clock :pending nil :last-flush nil :pacer (make-pacer (clock))})

(defn- flush-pending [c]
  (when-let [frame (c :pending)]
    (put c :pending nil)
    (put c :last-flush ((c :clock)))
    ((c :send) frame)
    (when-let [lag (c :lag)]
      (def [backlog dropped] (lag))
      (pacer-observe (c :pacer) backlog dropped ((c :clock))))))

(defn- due? [c]
  (or (nil? (c :last-flush)) (>= (- ((c :clock)) (c :last-flush)) (pacer-interval (c :pacer)))))

(defn coalesce
  ```Send `frame` through coalescer `c`: a text frame parks (its delta
  joining the parked text) and goes out at once when nothing went out
  within the interval; any other frame sends the parked text first, then
  itself. Returns the milliseconds until the parked text is due (the
  trailing edge, for the caller's flush), or nil when nothing is parked.```
  [c frame]
  (if (= (get frame :type) "text")
    (do
      (put c :pending (if-let [p (c :pending)]
                        (table/to-struct (merge frame {:delta (string (p :delta) (frame :delta))}))
                        frame))
      (when (due? c) (flush-pending c)))
    (do (flush-pending c) ((c :send) frame)))
  (when (c :pending)
    (max 0 (- (+ (c :last-flush) (pacer-interval (c :pacer))) ((c :clock))))))

(defn flush-due
  ```The trailing edge: send the parked text once a full interval passed
  since the last send. Returns the milliseconds until it is due when it
  still waits, else nil.```
  [c]
  (when (c :pending)
    (if (due? c)
      (do (flush-pending c) nil)
      (- (+ (c :last-flush) (pacer-interval (c :pacer))) ((c :clock))))))
