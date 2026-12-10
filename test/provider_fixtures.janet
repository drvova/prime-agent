# Recorded-stream helpers the provider tests share: a recorded SSE body as
# the parsers' input, and a loopback server that answers with one.

(import ../src/std/http :as http)
(import ../src/std/sse :as sse)

(defn sse-events
  "The events of recorded SSE text, in order, as a next-event function (the parsers' fixture input)."
  [text]
  (def feed (sse/parser))
  (def events (array/concat (feed text) (feed nil)))
  (var i 0)
  (fn [] (when (< i (length events)) (++ i) (events (dec i)))))

(defn data-lines "SSE text of bare data lines." [lines]
  (string/join (map |(string "data: " $ "\n\n") lines)))

(defn sse-server
  ```A loopback server answering every request with `text` (status 200, or
  `status`); returns [server seen-requests base-url].```
  [text &opt status headers]
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0
                          (fn [req] (array/push seen req)
                            {:status (or status 200)
                             :headers (or headers {"Content-Type" "text/event-stream"}) :body text})))
  [server seen (string "http://127.0.0.1:" (in (net/localname server) 1))])
