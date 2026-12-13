# The one session-event builder: the wire payloads a daemon publishes for a
# session's turns, built from the engine's events (pa-core
# session_engine/wire_events). A daemon calls a session's builder for each
# engine event and publishes what it returns; it never builds a payload of
# its own.
#
# A turn's model output goes out in the Rust daemon's `session_event`
# shape (engine/agent_events' events, as pa-core's wire_events sends them):
# agent_start, per model step turn_start, message_start/_end of the rows the
# step adds, the reply's message_start (its `assistantMessageEvent` is
# {type: "start"}), message_update frames carrying the reply's snapshot and
# one stream event ({type, delta}: text_*, thinking_*, toolcall_*) and its
# message_end; each cell's tool_execution_start behind that message_end and
# tool_execution_end as it settles (its
# result's own fields in `result.details`: status, result, stdout, error); turn_end {message toolResults};
# agent_end {messages} at the run's end, with the run's :stop (and :error
# when it failed). The context reading rides every conversation row's
# message_end as `contextUsage`: the settled reading (engine/boundary
# `settled-context-usage`, anchored on the last reply's reported usage), and
# each message_update carries the live estimate (that reading grown by the
# reply streamed so far, `estimated`). A snapshot's text blocks are the stream's buffers until
# `settled` turns them into strings as the frame is sent, so a delta costs
# nothing in proportion to the reply.
#
# Streamed updates travel through a session's coalescer (pa-core wire_events
# `UpdateCoalescer`): a single slot throttled on both edges. A delta (or a
# block's start) that arrives when nothing went out within the interval
# goes out at once (the first token, the first after a pause); the updates
# of its kind behind it merge their deltas (the newest frame's snapshot and
# estimate win) and wait for the trailing edge, one interval after the last
# send. Every other frame, a block's end included, sends the parked update
# first, so the wire's order is unchanged. The interval is
# paced (`FlushPacer`): it shortens while the stream's subscribers keep up
# and backs off when one lags or drops frames, between 16 and 100 ms.

(import ../ai/control :as control)
(import ./agent_events :as agent-events)
(import ./boundary :as boundary)

(defn context-usage-wire
  "A context reading {:tokens :context-window :percent :last-request} as the wire's `contextUsage`."
  [u]
  {:tokens (u :tokens) :contextWindow (u :context-window) :percent (u :percent) :lastRequest (u :last-request)})

(defn- result-wire
  # A cell's result as a tool execution's result, as the Rust daemon sends
  # it: its text (what it printed, then its value or error), and its own
  # fields in the details (status, result, stdout, error, the images
  # attach-image loaded, the diffs of the files it wrote and its bash
  # commands).
  [r]
  {:content [{:type "text" :text (string/join (filter |(and $ (not= $ "")) [(r :output) (or (r :error) (r :value))]) "\n")}]
   :details {:status (string (r :status)) :result (r :value) :stdout (r :output) :error (r :error)
             :images (when-let [xs (r :images)] (map |{:mimeType ($ :mime) :data ($ :data)} xs))
             # pa-core kernel_cell: the files the cell wrote, the commands it ran.
             :diffs (r :diffs) :bashCommands (r :bash-commands)}})

(defn make-builder
  ```A session's builder over `messages` (fn: the session's conversation)
  and `model` (fn: its catalog entry, or nil): @{:begin (fn []) :event (fn
  [engine-event]) :finish (fn [run-end])}, each returning the wire payloads
  it makes, in order. `begin` opens a run, `finish` ends it (`run-end`'s
  :stop and :error ride its agent_end); an event outside a run opens the
  stream it needs without an agent_start.```
  [messages model]
  # The last settled reading, which a streaming reply's estimate grows from,
  # and the window the last :context-usage event named (for a builder
  # without a model).
  (var usage nil)
  (var window nil)
  # The characters of the streaming reply so far (its text, thinking, and
  # calls' names and arguments), which its updates' estimate grows by.
  (var streamed 0)
  # The prompt the streaming reply's request reported ({:input :cache-read
  # :cache-write}, a :prompt-usage event), which its estimate grows from in
  # place of the last reading; nil until the provider reports one.
  (var reported nil)
  (var stream nil)
  (def out @[])
  # The executions the reply's calls start, sent behind its message_end.
  (def starts @[])
  (defn started [] (array/concat out starts) (array/clear starts))
  (defn emit [f]
    (case (f :type)
      # The daemon sends a cell's execution as it starts and settles (the :call and :result events).
      "tool_execution_start" nil
      "tool_execution_end" nil
      "message_start" (array/push out (if (= (get-in f [:message :role]) "assistant")
                                        (do (set streamed 0) (merge f {:assistantMessageEvent {:type "start"}}))
                                        f))
      "message_end" (do (array/push out f)
                      (when (= (get-in f [:message :role]) "assistant") (set reported nil) (started)))
      "message_update" (let [ae (f :assistantMessageEvent)]
                         # A call's name counts once its block starts; a delta by its UTF-8 characters.
                         (when (= (ae :type) "toolcall_start") (+= streamed (length "eval")))
                         (when-let [d (ae :delta)] (+= streamed (count |(not= 0x80 (band $ 0xC0)) d)))
                         # The live estimate (wire_events `streaming_context_usage`): the
                         # prompt this request reported, else the last reading, plus the
                         # reply so far by the chars/4 heuristic (pa-types
                         # `estimate_tokens`), counted as each delta arrives. A reported
                         # prompt is also the request's cache split.
                         (def prompt (if reported
                                       (+ (reported :input) (reported :cache-read) (reported :cache-write))
                                       (get usage :tokens)))
                         (def estimate (when (and usage prompt) (+ prompt (math/ceil (/ streamed 4)))))
                         (array/push out (merge f {:assistantMessageEvent (if (ae :delta) {:type (ae :type) :delta (ae :delta)} {:type (ae :type)})}
                                                (if estimate {:contextUsage {:tokens estimate :contextWindow (usage :context-window)
                                                                             :percent (* 100 (/ estimate (usage :context-window)))
                                                                             :estimated true
                                                                             :lastRequest (if reported
                                                                                            {:input (reported :input) :cacheRead (reported :cache-read)
                                                                                             :cacheWrite (reported :cache-write)}
                                                                                            (usage :last-request))}} {}))))
      (array/push out f)))
  (defn open []
    (set stream (agent-events/make-stream |(or (messages) @[]) (model) emit
                                          (fn [upto]
                                            (if-let [u (boundary/settled-context-usage (array/slice (or (messages) @[]) 0 upto)
                                                                                      (or (get (model) :context) window))]
                                              (do (set usage u) {:contextUsage (context-usage-wire u)})
                                              {}))))
    stream)
  (defn taken [] (def frames (array/slice out)) (array/clear out) frames)
  @{:begin (fn [] (open) ((stream :begin)) (taken))
    :finish (fn [run-end]
              (set reported nil)
              (when stream
                ((stream :finish))
                (set stream nil)
                (when-let [i (find-index |(= ($ :type) "agent_end") out)]
                  (put out i (merge (out i) {:stop (run-end :stop) :error (run-end :error)}))))
              (taken))
    :event
    (fn [e]
      (case (e :type)
        :text (((or stream (open)) :event) e)
        :thinking (((or stream (open)) :event) e)
        # A cell's execution starts behind the reply's message_end (or
        # its own result, whichever the engine sends first).
        :call (do (((or stream (open)) :event) e)
                (array/push starts {:type "tool_execution_start" :toolCallId (e :id) :toolName "eval"
                                    :args {:code (e :code)}}))
        :context-usage (do (set window (e :context-window)) (when stream ((stream :event) e)))
        :prompt-usage (set reported e)
        :result (let [r (e :result)]
                  (started)
                  (array/push out {:type "tool_execution_end" :toolCallId (e :id) :toolName "eval"
                                   :result (result-wire r) :isError (= (r :status) :error)}))
        :notify (array/push out {:type "notify" :text (e :text) :ping (e :ping)})
        :compaction (array/push out {:type "compaction" :phase (string (e :phase)) :replaced (e :replaced) :aborted (e :aborted)})
        :retry (array/push out {:type "retry" :attempt (e :attempt) :delay (e :delay) :error (e :error)})
        :retry-end (array/push out {:type "retry_end" :success (e :success) :attempt (e :attempt) :error (e :error)})
        :todo-update (array/push out {:type "todo_update" :items (e :items)})
        :context-edit (array/push out {:type "context_edit" :edit (e :edit)})
        # A settled request's usage, a guided continuation, a loop guard's
        # nudge and a prefix break are the run's metrics, not wire events.
        :model-request nil
        :continuation nil
        :tool-repeat-nudge nil
        :cache-prefix-break nil
        (array/push out {:type (string (e :type))}))
      (taken))})

(defn settled
  ```Frame `f` as it is sent: a snapshot's buffers (the stream's growing
  text blocks) become strings.```
  [f]
  (if-let [content (get-in f [:message :content])]
    (if (indexed? content)
      (merge f {:message (merge (f :message)
                                {:content (map |(if (dictionary? $)
                                                  (table/to-struct (tabseq [[k v] :pairs $] k (if (buffer? v) (string v) v)))
                                                  $)
                                               content)})})
      f)
    f))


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
  ```Send `frame` through coalescer `c`: a message_update of a delta or a
  block's start parks (its delta joining the parked update of its kind; one
  of another kind sends the parked one first) and goes out at once when
  nothing went out within the interval; any other frame sends the parked
  update first, then itself. Returns the milliseconds until the parked
  update is due (the trailing edge, for the caller's flush), or nil when
  nothing is parked.```
  [c frame]
  (def kind (when (= (get frame :type) "message_update") (get-in frame [:assistantMessageEvent :type])))
  (if (and kind (not (index-of kind ["text_end" "thinking_end" "toolcall_end"])))
    (do
      (def p (c :pending))
      (if (and p (= kind (get-in p [:assistantMessageEvent :type])))
        (put c :pending (merge frame {:assistantMessageEvent
                                      (merge (frame :assistantMessageEvent)
                                             (if-let [d (get-in frame [:assistantMessageEvent :delta])]
                                               {:delta (string (get-in p [:assistantMessageEvent :delta] "") d)}
                                               {}))}))
        (do (flush-pending c) (put c :pending frame)))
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
