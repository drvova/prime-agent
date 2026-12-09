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
# A topic pattern is a topic, a prefix ending in "*", or segments where "+"
# stands for any one segment ("agent/+/input").

(import ../log :as log)

(def max-tail "The most events a tail replay returns." 1000)

(defn make-bus
  "A bus over `store` (nil keeps nothing)."
  [store]
  @{:store store :subs @[]})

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
  (if-let [st (bus :store)] (length (log/read-stream st "bus")) 0))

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
  (def seq (if (and durable (bus :store) (not (live-only? topic)))
             (inc (log/append (bus :store) "bus" {:topic topic :data data :trust trust :source source
                                                  :at (os/time)}))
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
  sequence `through` (default: the newest).```
  [bus pattern &opt after through]
  (def from (or after 0))
  (def xs (log/read-stream (bus :store) "bus" from))
  (def upto (- (or through (+ from (length xs))) from))
  (seq [i :range [0 (min upto (length xs))]
        :let [rec (xs i)]
        :when (matches? pattern (rec :topic))]
    (stored-event (+ from i) rec)))

(defn tail
  "The newest `count` durable events matching `pattern` (at most max-tail), oldest first."
  [bus pattern count]
  (def xs (log/read-stream (bus :store) "bus"))
  (def out @[])
  (var i (dec (length xs)))
  (while (and (>= i 0) (< (length out) (min count max-tail)))
    (when (matches? pattern ((xs i) :topic)) (array/push out (stored-event i (xs i))))
    (-- i))
  (reverse out))

(defn close-all
  "End every subscription (their readers see the channel close)."
  [bus]
  (each sub (bus :subs) (ev/chan-close (sub :chan)))
  (put bus :subs @[]))
