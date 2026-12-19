# Shared test helpers.
(defn fails? [f] (try (do (f) false) ([err] true)))
(defn read-fixture [name] (string (slurp (string "tests/fixtures/" name))))
(defn feed-all [stream text &opt step]
  (def events @[])
  (def n (or step (length text)))
  (loop [i :range [0 (length text) n]]
    (array/concat events (stream-feed stream (string/slice text i (min (length text) (+ i n))))))
  events)
