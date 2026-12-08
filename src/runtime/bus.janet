# The event bus: topics, subscribers, and (for durable topics) the store.
#
# Publishing never waits: each subscriber has a bounded channel, and a full
# one loses the event (its :dropped count says how many) rather than slowing
# the publisher. Durable events are appended to the store under
# bus/<topic> before subscribers see them, numbered by their topic sequence,
# so a client that reconnects can replay what it missed.

(import ../log :as log)

(defn make-bus
  "A bus over `store` (nil keeps nothing)."
  [store]
  @{:store store :subs @[] :seq @{}})

(defn- matches? [pattern topic]
  (if (string/has-suffix? "*" pattern)
    (string/has-prefix? (string/slice pattern 0 -2) topic)
    (= pattern topic)))

(defn subscribe
  ```Subscribe to topics matching `pattern` ("agent/s1/stream", or a prefix
  ending in "*"). Returns the subscription; read events from its :chan.```
  [bus pattern &opt capacity]
  (def sub @{:pattern pattern :chan (ev/chan (or capacity 1024)) :dropped 0})
  (array/push (bus :subs) sub)
  sub)

(defn unsubscribe "Stop a subscription." [bus sub]
  (put bus :subs (filter |(not= $ sub) (bus :subs)))
  (ev/chan-close (sub :chan)))

(defn publish
  ```Publish `data` on `topic`. Options: :durable (keep it in the store).
  Returns the event {:topic :seq :data}; :seq is 0 for a live-only event.```
  [bus topic data &named durable]
  (def seq (if (and durable (bus :store))
             (inc (log/append (bus :store) (string "bus/" topic) data))
             0))
  (def ev {:topic topic :seq seq :data data})
  (each sub (bus :subs)
    (when (matches? (sub :pattern) topic)
      (if (ev/full (sub :chan))
        (update sub :dropped inc)
        (ev/give (sub :chan) ev))))
  ev)

(defn replay
  "Durable events on `topic` after sequence `after` (1-based numbering)."
  [bus topic &opt after]
  (def xs (log/read-stream (bus :store) (string "bus/" topic) (or after 0)))
  (map (fn [i] {:topic topic :seq (+ (or after 0) i 1) :data (xs i)}) (range (length xs))))

(defn close-all
  "End every subscription (their readers see the channel close)."
  [bus]
  (each sub (bus :subs) (ev/chan-close (sub :chan)))
  (put bus :subs @[]))
