# Loopback HTTP fixture server for transport tests: (prime-odin tests/http-server.janet).
# Close-delimited HTTP/1.1 responses; one request per connection.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def fixture (string (slurp "tests/fixtures/openai-chat-reasoning.sse")))

(defn- read-request [conn]
  (def buf @"")
  (var head-end nil)
  (while (and (nil? head-end) (:read conn 4096 buf))
    (set head-end (string/find "\r\n\r\n" buf)))
  (when head-end
    (def head (string/slice buf 0 head-end))
    (def [start & lines] (string/split "\r\n" head))
    (def headers @{})
    (each line lines
      (def colon (string/find ":" line))
      (put headers (string/ascii-lower (string/slice line 0 colon))
           (string/trim (string/slice line (+ colon 1)))))
    (def size (scan-number (get headers "content-length" "0")))
    (while (< (- (length buf) head-end 4) size) (:read conn 4096 buf))
    (def [method path] (string/split " " start))
    {:method method :path path :headers headers :body (string/slice buf (+ head-end 4))}))

(defn- respond [conn status type & chunks]
  (:write conn (string "HTTP/1.1 " status "\r\nContent-Type: " type "\r\nConnection: close\r\n\r\n"))
  (each chunk chunks (:write conn chunk) (ev/sleep 0.001)))

# One tool call, then a text answer quoting the tool result.
(defn- tool-turn [conn req tool arguments prefix]
  (def body (json-decode (req :body)))
  (def result (find |(= "tool" ($ :role)) (body :messages)))
  (def delta (if result
               {:content (string prefix (result :content) ".")}
               {:tool_calls [{:index 0 :id "call_1" :type "function"
                              :function {:name tool :arguments (json-encode arguments)}}]}))
  (respond conn "200 OK" "text/event-stream"
           (string "data: " (json-encode {:id "a" :model "m" :choices [{:index 0 :delta delta}]}) "\n\n")
           (string "data: " (json-encode {:id "a" :choices [{:index 0 :delta {}
                                          :finish_reason (if result "stop" "tool_calls")}]}) "\n\n")
           "data: [DONE]\n\n"))

# A model driven by its prompt: "RUN:<code>" calls eval with the code, a tool result is
# answered with "saw: <result>", anything else with "echo: <text>".
(defn- scripted-turn [conn req]
  (def messages ((json-decode (req :body)) :messages))
  (def last-message (last messages))
  (def text (if (string? (last-message :content)) (last-message :content) ""))
  (def delta
    (cond
      (= "tool" (last-message :role)) {:content (string "saw: " text)}
      (string/has-prefix? "RUN:" text)
      {:tool_calls [{:index 0 :id (string "call_" (length messages)) :type "function"
                     :function {:name "eval" :arguments (json-encode {:code (string/slice text 4)})}}]}
      {:content (string "echo: " text)}))
  (respond conn "200 OK" "text/event-stream"
           (string "data: " (json-encode {:id "s" :model "m" :choices [{:index 0 :delta delta}]}) "\n\n")
           (string "data: " (json-encode {:id "s" :choices [{:index 0 :delta {}
                                          :finish_reason (if (delta :tool_calls) "tool_calls" "stop")}]}) "\n\n")
           "data: [DONE]\n\n"))

(defn- handle [conn]
  (defer (:close conn)
    (def req (read-request conn))
    (def authorized (= "Bearer test-secret" (get-in req [:headers "authorization"])))
    (case (req :path)
      "/ready" (respond conn "200 OK" "text/plain" "ok")
      "/v1/chat/completions"
      (cond
        (not authorized) (respond conn "401 Unauthorized" "application/json"
                                  `{"error":{"message":"Incorrect API key provided"}}`)
        (not= "POST" (req :method)) (respond conn "405 Method Not Allowed" "text/plain" "")
        (respond conn "200 OK" "text/event-stream"
                 ;(seq [i :range [0 (length fixture) 97]]
                    (string/slice fixture i (min (length fixture) (+ i 97))))))
      "/v1/models" (respond conn "200 OK" "application/json"
                            `{"object":"list","data":[{"id":"glm-5.3-flash"},{"id":"glm-5.3"}]}`)
      "/limited/chat/completions"
      (respond conn "429 Too Many Requests" "application/json" `{"error":{"message":"slow down"}}`)
      "/overflow/chat/completions"
      (respond conn "400 Bad Request" "application/json"
               `{"error":{"message":"This model's maximum context length is 8192 tokens"}}`)
      "/redirect/chat/completions"
      (respond conn (string "302 Found\r\nLocation: http://127.0.0.1:" port "/v1/chat/completions")
               "text/plain" "")
      "/cut/chat/completions"
      (respond conn "200 OK" "text/event-stream" (string/slice fixture 0 2000))
      "/agent/chat/completions" (tool-turn conn req "add" {:a 40 :b 2} "The sum is ")
      "/cell/chat/completions" (tool-turn conn req "eval" {:code `(fs-write "made.txt" "made")`} "Cell said: ")
      "/script/chat/completions" (scripted-turn conn req)
      "/echo" (respond conn "200 OK" "application/json" (json-encode (req :headers)))
      "/page" (respond conn "200 OK" "text/html; charset=utf-8"
                       `<html><head><title>Fixture &amp; page</title></head><body><h1>Title</h1>`
                       `<p>Body text.</p><a href="/next">Next page</a></body></html>`)
      "/to-private" (respond conn "302 Found\r\nLocation: http://10.255.255.1/" "text/plain" "")
      "/binary" (respond conn "200 OK" "application/octet-stream" "\x00\x01\x02")
      "/drip/chat/completions"
      (do (respond conn "200 OK" "text/event-stream")
        (forever (:write conn "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"}}]}\n\n")
                 (ev/sleep 0.01)))
      (respond conn "404 Not Found" "text/plain" "missing"))))

(net/server "127.0.0.1" port (fn [conn] (try (handle conn) ([_] nil))))
