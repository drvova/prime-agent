# Server-Sent Events: an incremental parser (feed it bytes as they arrive)
# and a reader over an HTTP body's chunk function.

(defn parser
  ```Return (feed bytes) -> array of complete events. An event is
  {:event name :data text :id id} (:retry when the server sends one).
  Call (feed nil) at end of stream to flush a final unterminated event.```
  []
  (def pending @"")
  (var data @[])
  (var event nil)
  (var id nil)
  (var retry nil)
  (var any-field false)
  (var skip-lf false)
  (defn dispatch [out]
    (when any-field
      (unless (and (empty? data) (nil? event))
        (array/push out (table/to-struct (merge {:event (or event "message") :data (string/join data "\n")}
                               (if id {:id id} {})
                               (if retry {:retry retry} {}))))))
    (set data @[])
    (set event nil)
    (set retry nil)
    (set any-field false))
  (defn line [l out]
    (cond
      (= l "") (dispatch out)
      (string/has-prefix? ":" l) nil
      (let [i (string/find ":" l)
            field (if i (string/slice l 0 i) l)
            raw (if i (string/slice l (inc i)) "")
            value (if (string/has-prefix? " " raw) (string/slice raw 1) raw)]
        (set any-field true)
        (case field
          "data" (array/push data value)
          "event" (set event value)
          "id" (unless (string/find "\0" value) (set id value))
          "retry" (when-let [n (scan-number value)] (when (int? n) (set retry n)))
          nil))))
  (fn feed [bytes]
    (def out @[])
    (if (nil? bytes)
      (do
        (unless (empty? pending) (line (string pending) out) (buffer/clear pending))
        (dispatch out))
      (do
        (var start 0)
        (def s (string bytes))
        (when (and skip-lf (> (length s) 0) (= (s 0) 10)) (set start 1))
        (set skip-lf false)
        (var i start)
        (while (< i (length s))
          (def b (s i))
          (when (or (= b 10) (= b 13))
            (buffer/push pending (string/slice s start i))
            (line (string pending) out)
            (buffer/clear pending)
            (if (and (= b 13) (< (inc i) (length s)) (= (s (inc i)) 10))
              (++ i)
              (when (and (= b 13) (= (inc i) (length s))) (set skip-lf true)))
            (set start (inc i)))
          (++ i))
        (buffer/push pending (string/slice s start))))
    out))

(defn events
  ```Return a function yielding the next event from a chunk source
  (such as an HTTP response's :next-chunk), or nil at end of stream.```
  [next-chunk]
  (def feed (parser))
  (def queue @[])
  (var done false)
  (fn next-event []
    (while (and (empty? queue) (not done))
      (def chunk (next-chunk))
      (if chunk
        (array/concat queue (feed chunk))
        (do (array/concat queue (feed nil)) (set done true))))
    (unless (empty? queue)
      (def e (first queue))
      (array/remove queue 0)
      e)))
