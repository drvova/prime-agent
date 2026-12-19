# Loopback HTTP fixture server for transport tests: (omp tests/http-server.janet).
# Close-delimited HTTP/1.1 responses; one request per connection, except under /keep/,
# where a connection stays open for further /keep/ requests (see keep-alive).
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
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

(defn- respond-more [conn & chunks]
  (each chunk chunks (:write conn chunk) (ev/sleep 0.001)))

(defn- respond [conn status type & chunks]
  (:write conn (string "HTTP/1.1 " status "\r\nContent-Type: " type "\r\nConnection: close\r\n\r\n"))
  (respond-more conn ;chunks))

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

# A model driven by its prompt (model "pair" excepted, see paired-turn): "RUN:<code>" calls eval with the code, a tool result is
# answered with "saw: <result>", anything else with "echo: <text>". It obeys a RUN: inside an
# <untrusted-event> mark too, as a model following injected instructions would.
# Model "pair": each request waits (up to ~5 s) until two have arrived, then answers
# "together" (or "alone"), so concurrent callers can prove they overlapped.
(def- pair @{:arrived 0})
(defn- paired-turn [conn]
  (put pair :arrived (+ 1 (pair :arrived)))
  (for _ 0 500 (when (< (pair :arrived) 2) (ev/sleep 0.01)))
  (respond conn "200 OK" "text/event-stream"
           (string "data: " (json-encode {:id "p" :model "pair" :choices [{:index 0 :delta {:content (if (>= (pair :arrived) 2) "together" "alone")}
                                                                          :finish_reason "stop"}]}) "\n\n")
           "data: [DONE]\n\n"))

# "CALL:<tool> <json arguments>" calls that tool. "STEPS:<n>" calls eval (new code each
# time) until n tool results follow it, then answers "steps: <n>"; messages the harness
# injects (<system-...>, [budget notice]) do not end it. A subagent's assignment (OMP's
# "Complete assignment thoroughly:" wrapper) is obeyed as its prompt.
(def- assignment-wrapper "Complete assignment thoroughly:\n\n")
(defn- script-text [message]
  # OMP's date/cwd reminder leads the first user message; the script reads what follows.
  (def raw-text (as-> (if (string? (message :content)) (message :content) "") t
                      (if-let [m (peg/match ~(* "<system-reminder>" (thru "</system-reminder>") (any (set "\n ")) (<- (any 1))) t)]
                        (m 0) t)))
  (if (string/has-prefix? assignment-wrapper raw-text) (string/slice raw-text (length assignment-wrapper)) raw-text))
(def- steps-peg (peg/compile ~(* "STEPS:" (<- (some :d)) -1)))
(defn- scripted-turn [conn req]
  (def messages ((json-decode (req :body)) :messages))
  (def last-message (last messages))
  (def text (script-text last-message))
  (def prompt-at (find-index |(and (= "user" ($ :role))
                                   (not (string/has-prefix? "<system-" (script-text $)))
                                   (not (string/has-prefix? "[budget" (script-text $))))
                             (reverse messages)))
  (def steps (when prompt-at
               (def at (- (length messages) 1 prompt-at))
               (when-let [n (peg/match steps-peg (script-text (messages at)))]
                 [(scan-number (n 0)) (count |(= "tool" ($ :role)) (array/slice messages at))])))
  (def injected (peg/match ~(* "<untrusted-event source=\"" (thru "\">") "RUN:" (<- (to "</untrusted-event>"))) text))
  (def call (peg/match ~(* "CALL:" (<- (to " ")) " " (<- (any 1))) text))
  (def delta
    (cond
      (and steps (< (steps 1) (steps 0)))
      {:tool_calls [{:index 0 :id (string "call_" (length messages)) :type "function"
                     :function {:name "eval" :arguments (json-encode {:code (string "(+ 1 " (steps 1) ")")})}}]}
      steps {:content (string "steps: " (steps 1))}
      (= "tool" (last-message :role)) {:content (string "saw: " text)}
      (and call (not= "tool" (last-message :role)))
      {:tool_calls [{:index 0 :id (string "call_" (length messages)) :type "function"
                     :function {:name (call 0) :arguments (call 1)}}]}
      (or injected (string/has-prefix? "RUN:" text))
      {:tool_calls [{:index 0 :id (string "call_" (length messages)) :type "function"
                     :function {:name "eval" :arguments (json-encode {:code (if injected (first injected) (string/slice text 4))})}}]}
      {:content (string "echo: " text)}))
  (respond conn "200 OK" "text/event-stream"
           (string "data: " (json-encode {:id "s" :model "m" :choices [{:index 0 :delta delta}]}) "\n\n")
           (string "data: " (json-encode {:id "s" :choices [{:index 0 :delta {}
                                          :finish_reason (if (delta :tool_calls) "tool_calls" "stop")}]}) "\n\n")
           "data: [DONE]\n\n"))

# A response held open after its first delta until /gate-open arrives (or ~5 s pass),
# so a client can prove it saw the delta while the response was still streaming.
(def- gate @{:open false})
(defn- gated-turn [conn]
  (put gate :open false)
  (defn delta [text]
    (string "data: " (json-encode {:id "g" :model "m" :choices [{:index 0 :delta {:content text}}]}) "\n\n"))
  (respond conn "200 OK" "text/event-stream" (delta "first "))
  (for _ 0 500 (unless (gate :open) (ev/sleep 0.01)))
  (respond-more conn (delta (if (gate :open) "opened" "timed out"))
                (string "data: " (json-encode {:id "g" :choices [{:index 0 :delta {} :finish_reason "stop"}]}) "\n\n")
                "data: [DONE]\n\n"))

# Keep-alive: every request a connection serves under /keep/ is answered with the
# connection's ordinal, so a client can count the connections it opened. /keep/echo
# reports the request's authorization; /keep/v1/chat/completions is a one-delta model turn
# ("conn N"); /keep/slow sends part of a body then waits (a client aborts it).
(def- keep @{:connections 0})
(defn- keep-alive [conn req]
  (def n (+ 1 (keep :connections)))
  (put keep :connections n)
  (var req req)
  (while req
    (def body
      (case (req :path)
        "/keep/v1/chat/completions"
        (string "data: " (json-encode {:id "k" :model "m" :choices [{:index 0 :delta {:content (string "conn " n)}
                                                                     :finish_reason "stop"}]}) "\n\ndata: [DONE]\n\n")
        (json-encode {:conn n :authorization (get-in req [:headers "authorization"])})))
    (if (= "/keep/slow" (req :path))
      (do (:write conn "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 100000\r\n\r\nfirst")
        (ev/sleep 5))
      (:write conn (string "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
                           (length body) "\r\n\r\n" body)))
    (set req (read-request conn))))

# The Codex backend (tests/codex.janet). A bearer whose signature part is "stale" is
# refused (401); otherwise one Responses turn whose text is the request as JSON (path,
# headers, body), the bearer reduced to its signature part. /oauth/token renews the
# fixture login (refresh token cx-refresh) only as OMP's 401 recovery asks, minting the
# "fresh" token (account acct-1, residency eu).
(def- codex-fresh "e30.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0xIiwiY2hhdGdwdF9kYXRhX3Jlc2lkZW5jeSI6ImV1In19.fresh")
(defn- codex-turn [conn req]
  (def bearer (last (string/split "." (get-in req [:headers "authorization"] ""))))
  (if (= "stale" bearer)
    (respond conn "401 Unauthorized" "application/json" `{"error":{"message":"token expired"}}`)
    (let [text (json-encode {:path (req :path) :headers (merge (req :headers) {"authorization" bearer})
                             :body (json-decode (req :body))})
          item {:type "message" :id "msg_1" :role "assistant" :content [{:type "output_text" :text text}]}]
      (respond conn "200 OK" "text/event-stream"
               ;(map |(string "data: " (json-encode $) "\n\n")
                     [{:type "response.created" :response {:id "resp_1" :model "codex"}}
                      {:type "response.output_item.added" :output_index 0 :item (merge item {:content []})}
                      {:type "response.output_text.delta" :output_index 0 :delta text}
                      {:type "response.output_item.done" :output_index 0 :item item}
                      {:type "response.completed" :response {:status "completed" :usage {:input_tokens 3 :output_tokens 1}}}])))))

(defn- codex-token [conn req]
  (def body (tabseq [pair :in (string/split "&" (req :body)) :let [[k v] (string/split "=" pair)]] k v))
  (if (and (= "refresh_token" (body "grant_type")) (= "cx-refresh" (body "refresh_token"))
           (= "app_EMoamEEZ73f0CkXaXp7hrann" (body "client_id")) (= "unauthorized_recovery" (body "refresh_reason")))
    (respond conn "200 OK" "application/json"
             (json-encode {:access_token codex-fresh :refresh_token "cx-refresh-2" :expires_in 3600}))
    (respond conn "400 Bad Request" "application/json" `{"error":"invalid_grant"}`)))

(defn- serve [conn req]
  (def authorized (= "Bearer test-secret" (get-in req [:headers "authorization"])))
  (case (req :path)
    "/ready" (respond conn "200 OK" "text/plain" "ok")
    "/backend-api/codex/responses" (codex-turn conn req)
    "/oauth/token" (codex-token conn req)
    "/gate/chat/completions" (gated-turn conn)
    "/gate-open" (do (put gate :open true) (respond conn "200 OK" "text/plain" "ok"))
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
    "/script/chat/completions" (if (= "pair" ((json-decode (req :body)) :model))
                                 (paired-turn conn)
                                 (scripted-turn conn req))
    "/echo" (respond conn "200 OK" "application/json" (json-encode (req :headers)))
    "/page" (respond conn "200 OK" "text/html; charset=utf-8"
                     `<html><head><title>Fixture &amp; page</title></head><body><h1>Title</h1>`
                     `<p>Body text.</p><a href="/next">Next page</a></body></html>`)
    "/to-private" (respond conn "302 Found\r\nLocation: http://10.255.255.1/" "text/plain" "")
    "/to-ftp" (respond conn (string "302 Found\r\nLocation: ftp://127.0.0.1:" port "/") "text/plain" "")
    "/binary" (respond conn "200 OK" "application/octet-stream" "\x00\x01\x02")
    # The read tool's URL fixtures (tests/coding-tools.janet).
    "/long.txt" (respond conn "200 OK" "text/plain" (string/join (map |(string "row " $) (range 1 401)) "\n"))
    "/pixel.png" (respond conn "200 OK" "image/png" "\x89PNG\r\n\x1A\nfixture")
    "/gone" (respond conn "404 Not Found" "text/html" "<title>Gone</title><p>No such page.</p>")
    # A small site for web-crawl: /site/ links to a, b (and its fragment), a private
    # page robots.txt disallows, a missing page, an off-site link and redirect; a links to c.
    "/robots.txt" (respond conn "200 OK" "text/plain" "User-agent: *\nDisallow: /site/private\n")
    "/site/" (respond conn "200 OK" "text/html"
                      `<title>Home</title><a href="a">A</a> <a href="/site/b#top">B</a> <a href="b">B again</a>`
                      `<a href="/site/private">P</a> <a href="/site/missing">M</a> <a href="/site/away">Away</a>`
                      `<a href="http://example.invalid/x">X</a>`)
    "/site/a" (respond conn "200 OK" "text/html" `<title>A</title><p>Page a.</p><a href="c">C</a>`)
    "/site/b" (respond conn "200 OK" "text/html" `<title>B</title><p>Page b.</p>`)
    "/site/c" (respond conn "200 OK" "text/html" `<title>C</title><p>Page c.</p>`)
    "/site/private" (respond conn "200 OK" "text/html" `<title>Private</title>`)
    "/site/away" (respond conn (string "302 Found\r\nLocation: http://localhost:" port "/page") "text/plain" "")
    "/slow/" (respond conn "200 OK" "text/html" `<title>Slow</title><a href="1">1</a><a href="2">2</a><a href="3">3</a>`)
    "/slow/1" (do (ev/sleep 1.2) (respond conn "200 OK" "text/html" `<title>1</title>`))
    "/slow/2" (do (ev/sleep 1.2) (respond conn "200 OK" "text/html" `<title>2</title>`))
    "/slow/3" (do (ev/sleep 1.2) (respond conn "200 OK" "text/html" `<title>3</title>`))
    "/drip/chat/completions"
    (do (respond conn "200 OK" "text/event-stream")
      (forever (:write conn "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"}}]}\n\n")
               (ev/sleep 0.01)))
    (respond conn "404 Not Found" "text/plain" "missing")))

(defn- handle [conn]
  (defer (:close conn)
    (def req (read-request conn))
    (if (string/has-prefix? "/keep/" (get req :path ""))
      (keep-alive conn req)
      (serve conn req))))

(net/server "127.0.0.1" port (fn [conn] (try (handle conn) ([_] nil))))
