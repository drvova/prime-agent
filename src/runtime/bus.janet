# The event bus: topics, subscribers, and (for durable topics) the store.
#
# Publishing never waits: each subscriber has a bounded channel, and a full
# one loses the event (its :dropped count says how many) rather than slowing
# the publisher; a wire connection then catches up from the store. Durable
# events are appended to the store's one `bus` stream before subscribers see
# them, numbered by one sequence across every topic (1-based), so a client
# that reconnects replays what it missed after the last sequence it saw.
# Live-only topics (`agent/<id>/stream`, `agent/<id>/tool`) are never
# stored: their events carry sequence 0 and have nothing to replay.
#
# The store keeps the newest `max-kept` durable events: once the stream
# holds twice that many, the older half is trimmed (log/trim-stream), and
# sequences go on from where they were; a replay from before the kept window
# starts at its oldest event. Each live stream event (`agent/<id>/stream`)
# is numbered by its session's own counter (`stream-counter`), whoever
# publishes it, as `:sequence` in its data: the number an attach snapshot
# reports as `lastEventSequence`.
#
# A topic pattern is a topic, a prefix ending in "*", or segments where "+"
# stands for any one segment ("agent/+/input").

(import ../log :as log)

(def max-tail "The most events a tail replay returns." 1000)
(def max-kept "The durable events the store keeps at least; twice as many trims the older half." 20000)

(defn make-bus
  "A bus over `store` (nil keeps nothing)."
  [store]
  @{:store store :subs @[] :stream-counters @{} :max-kept max-kept})

(defn matches?
  "Whether `topic` matches `pattern`."
  [pattern topic]
  (cond
    (string/has-suffix? "*" pattern) (string/has-prefix? (string/slice pattern 0 -2) topic)
    (string/find "+" pattern)
    (let [ps (string/split "/" pattern) ts (string/split "/" topic)]
      (and (= (length ps) (length ts))
           (all |(or (= $0 "+") (= $0 $1)) ps ts)))
    (= pattern topic)))

(defn live-only?
  "Whether `topic` is live only: fanned out, never stored."
  [topic]
  (def parts (string/split "/" topic))
  (and (= 3 (length parts)) (= "agent" (parts 0)) (truthy? (index-of (parts 2) ["stream" "tool"]))))

(defn last-seq
  "The sequence number of the newest durable event (0 when there is none)."
  [bus]
  (if-let [st (bus :store)] (log/stream-length st "bus") 0))

(defn stream-counter
  ```Session `id`'s stream counter, @{:n <the newest sequence>}: one per
  session for the bus's life, so a session reopened in the same process goes
  on numbering where it was.```
  [bus id]
  (or (get-in bus [:stream-counters id])
      (let [c @{:n 0}] (put (bus :stream-counters) id c) c)))

(def- stream-topic-peg (peg/compile ~(* "agent/" (<- (some (if-not "/" 1))) "/stream" -1)))

(defn- compact-stored [bus]
  (def st (bus :store))
  (def kept (- (log/stream-length st "bus") (log/stream-base st "bus")))
  (when (>= kept (* 2 (bus :max-kept)))
    (log/trim-stream st "bus" (- kept (bus :max-kept)))))

(defn subscribe
  ```Subscribe to topics matching `pattern`. Returns the subscription; read
  events from its :chan.```
  [bus pattern &opt capacity]
  (def sub @{:pattern pattern :chan (ev/chan (or capacity 1024)) :dropped 0})
  (array/push (bus :subs) sub)
  sub)

(defn unsubscribe "Stop a subscription." [bus sub]
  (put bus :subs (filter |(not= $ sub) (bus :subs)))
  (ev/chan-close (sub :chan)))

(defn publish
  ```Publish `data` on `topic`. Options: :durable (keep it in the store; a
  live-only topic never is), :trust (:owner or :untrusted, default :owner)
  and :source. Returns the event {:topic :seq :data :trust}; :seq is 0 for
  a live-only event.```
  [bus topic data &named durable trust source]
  (def trust (or trust :owner))
  (def data (if-let [m (peg/match stream-topic-peg topic)
                     _ (and (dictionary? data) (nil? (get data :sequence)))]
              (merge data {:sequence ((update (stream-counter bus (first m)) :n inc) :n)})
              data))
  (def seq (if (and durable (bus :store) (not (live-only? topic)))
             (let [n (inc (log/append (bus :store) "bus" {:topic topic :data data :trust trust :source source
                                                           :at (os/time)}))]
               (compact-stored bus)
               n)
             0))
  (def ev {:topic topic :seq seq :data data :trust trust :source source})
  (each sub (bus :subs)
    (when (matches? (sub :pattern) topic)
      (if (ev/full (sub :chan))
        (update sub :dropped inc)
        (ev/give (sub :chan) ev))))
  ev)

(defn- stored-event [i rec]
  {:topic (rec :topic) :seq (inc i) :data (rec :data) :trust (keyword (get rec :trust "owner"))
   :source (rec :source)})

(defn replay
  ```Durable events matching `pattern` after sequence `after` (0: all), up to
  sequence `through` (default: the newest); only that range is read. What
  the store trimmed is gone: the replay starts at its oldest kept event.```
  [bus pattern &opt after through]
  (def st (bus :store))
  (def from (max (or after 0) (log/stream-base st "bus")))
  (def xs (log/read-stream st "bus" from through))
  (seq [i :range [0 (length xs)]
        :let [rec (xs i)]
        :when (matches? pattern (rec :topic))]
    (stored-event (+ from i) rec)))

(def- tail-window "How many stored events a tail reads at a time, newest first." 256)

(defn tail
  ```The newest `count` durable events matching `pattern` (at most max-tail),
  oldest first; the store is read a window at a time from its end.```
  [bus pattern count]
  (def st (bus :store))
  (def want (min count max-tail))
  (def base (log/stream-base st "bus"))
  (def out @[])
  (var hi (log/stream-length st "bus"))
  (while (and (> hi base) (< (length out) want))
    (def lo (max base (- hi tail-window)))
    (def xs (log/read-stream st "bus" lo hi))
    (var i (dec (length xs)))
    (while (and (>= i 0) (< (length out) want))
      (when (matches? pattern ((xs i) :topic)) (array/push out (stored-event (+ lo i) (xs i))))
      (-- i))
    (set hi lo))
  (reverse out))

(defn close-all
  "End every subscription (their readers see the channel close)."
  [bus]
  (each sub (bus :subs) (ev/chan-close (sub :chan)))
  (put bus :subs @[]))
