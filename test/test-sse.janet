(use ./harness)
(import ../src/std/sse :as sse)

(deftest events-across-arbitrary-chunk-boundaries
  (def text "retry: 10\n: comment\ndata: a\ndata: b\n\nevent: delta\nid: 7\r\ndata: {\"x\":1}\r\n\r\ndata:z\r\r")
  # Feed one byte at a time: every split must give the same events.
  (def feed (sse/parser))
  (def out @[])
  (each b text (array/concat out (feed (string/from-bytes b))))
  (array/concat out (feed nil))
  (is= @[{:event "message" :data "a\nb" :retry 10}
         {:event "delta" :data "{\"x\":1}" :id "7"}
         {:event "message" :data "z" :id "7"}]
       out))

(deftest unterminated-final-event-flushes-at-eof
  (def chunks @["data: last"])
  (def next-event (sse/events (fn [] (array/pop chunks))))
  (is= {:event "message" :data "last"} (next-event))
  (is (nil? (next-event))))

(report)
