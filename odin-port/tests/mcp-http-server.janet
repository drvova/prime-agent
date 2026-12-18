# A Streamable HTTP MCP server for tests: (prime-odin agent/json.janet tests/mcp-http-server.janet).
# Paths are endpoints with their own behaviour; close-delimited responses.
#   /json      answers with JSON bodies, no credential
#   /sse       answers with SSE streams (a ping request and a notification before each
#              reply), requires "Authorization: Bearer mcp-secret"
#   /keyed     JSON, requires "X-Fixture-Key: key-secret" and the literal "X-Note: literal"
#   /ready     200; /state: what the server saw, as JSON (never a credential)
# Every MCP endpoint assigns an Mcp-Session-Id at initialize, then requires it and the
# MCP-Protocol-Version header (400 otherwise; 404 for a session it forgot). Tool "hold"
# never answers until the client cancels it (or ~10 s pass); "forget" forgets the session.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))

(def state @{:sessions @{} :next 0 :deleted @[] :pongs 0 :cancelled @[] :held @[]
             # Per endpoint: requests seen and the authorization values seen, as "ok",
             # "absent" or "wrong" (the values themselves are never reported).
             :auth @{} :requests @{} :notes @[] :protocol-missing 0})

(defn- read-request [conn]
  (def buf @"")
  (var head-end nil)
  (while (and (nil? head-end) (:read conn 4096 buf))
    (set head-end (string/find "\r\n\r\n" buf)))
  (when head-end
    (def [start & lines] (string/split "\r\n" (string/slice buf 0 head-end)))
    (def headers @{})
    (each line lines
      (def colon (string/find ":" line))
      (put headers (string/ascii-lower (string/slice line 0 colon)) (string/trim (string/slice line (+ colon 1)))))
    (def size (scan-number (get headers "content-length" "0")))
    (while (< (- (length buf) head-end 4) size) (:read conn 4096 buf))
    (def [method path] (string/split " " start))
    {:method method :path path :headers headers :body (string/slice buf (+ head-end 4))}))

(defn- respond [conn status headers body]
  (:write conn (string "HTTP/1.1 " status "\r\n"
                       ;(seq [[k v] :pairs headers] (string k ": " v "\r\n"))
                       "Connection: close\r\n\r\n" body)))

(def tools [{:name "add" :description "Add two numbers"
             :inputSchema {:type "object" :properties {:a {:type "number"} :b {:type "number"}} :additionalProperties false}}
            {:name "hold" :description "Waits until cancelled" :inputSchema {:type "object"}}
            {:name "forget" :description "Forgets the session" :inputSchema {:type "object"}}
            {:name "odd name!" :description "A name to spell" :inputSchema {:type "object"}}])

(defn- result-of [message session]
  (def params (or (message :params) {}))
  (case (message :method)
    "initialize" {:protocolVersion "2025-06-18" :capabilities {:tools {} :resources {} :prompts {}}
                  :serverInfo {:name "http-fixture" :version "1"}}
    "tools/list" (if (params :cursor) {:tools (array/slice tools 2)} {:tools (array/slice tools 0 2) :nextCursor "2"})
    "tools/call" (let [args (or (params :arguments) {})]
                   (case (params :name)
                     "add" {:content [{:type "text" :text "sum"}] :structuredContent {:sum (+ (args :a) (args :b))}}
                     "forget" (do (put (state :sessions) session nil) {:content [{:type "text" :text "forgotten"}]})
                     "odd name!" {:content [{:type "text" :text "odd"}]}
                     {:error {:code -32602 :message "unknown tool"}}))
    "resources/list" {:resources [{:uri "fixture://readme" :name "readme" :mimeType "text/plain"}]}
    "resources/templates/list" {:resourceTemplates [{:uriTemplate "fixture://{name}" :name "any"}]}
    "resources/read" {:contents [{:uri (params :uri) :mimeType "text/plain" :text (string "contents of " (params :uri))}]}
    "prompts/list" {:prompts [{:name "greet" :arguments [{:name "who" :required true}]}]}
    "prompts/get" {:description "A greeting"
                   :messages [{:role "user" :content {:type "text" :text (string "Hello, " (get-in params [:arguments :who]) "!")}}]}
    {:error {:code -32601 :message "method not found"}}))

(defn- reply-to [message session]
  (def r (result-of message session))
  (if (r :error) {:jsonrpc "2.0" :id (message :id) :error (r :error)} {:jsonrpc "2.0" :id (message :id) :result r}))

(defn- sse [message] (string "event: message\ndata: " (json-encode message) "\n\n"))

(defn- hold [conn message session streamed]
  (def id (message :id))
  (array/push (state :held) id)
  (when streamed
    (:write conn "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n: open\n\n"))
  (var waited 0)
  (while (and (not (find |(= id ($ :requestId)) (state :cancelled))) (< (++ waited) 1000)) (ev/sleep 0.01))
  # The answer to an abandoned request goes out anyway; the client skips it.
  (if streamed
    (:write conn (sse {:jsonrpc "2.0" :id id :result {:content [{:type "text" :text "late"}]}}))
    (respond conn "200 OK" {"Content-Type" "application/json"}
             (json-encode {:jsonrpc "2.0" :id id :result {:content [{:type "text" :text "late"}]}}))))

(defn- mcp [conn req endpoint]
  (update-in state [:requests endpoint] |(+ 1 (or $ 0)))
  (def h (req :headers))
  (def auth-ok
    (case endpoint
      "/sse" (= "Bearer mcp-secret" (h "authorization"))
      "/keyed" (and (= "key-secret" (h "x-fixture-key")) (= "literal" (h "x-note")))
      true))
  (def seen (cond (nil? (h "authorization")) "absent" (= "Bearer mcp-secret" (h "authorization")) "ok" "wrong"))
  (update-in state [:auth endpoint] |(if (and $ (not= $ seen)) "mixed" seen))
  (def session (h "mcp-session-id"))
  (cond
    (not auth-ok) (respond conn "401 Unauthorized" {"Content-Type" "application/json"} `{"error":"unauthorized"}`)
    (= "DELETE" (req :method))
    (do (array/push (state :deleted) session) (put (state :sessions) session nil) (respond conn "200 OK" {} ""))
    (let [message (json-decode (req :body))
          initialize (= "initialize" (message :method))]
      (cond
        (and (not initialize) (nil? session)) (respond conn "400 Bad Request" {} "no session")
        (and (not initialize) (not ((state :sessions) session))) (respond conn "404 Not Found" {} "unknown session")
        # A response from the client (the answer to a ping during initialize comes
        # before a version is negotiated).
        (nil? (message :method))
        (do (when (string/has-prefix? "srv-ping" (string (message :id))) (++ (state :pongs)))
          (respond conn "202 Accepted" {} ""))
        (and (not initialize) (not= "2025-06-18" (h "mcp-protocol-version")))
        (do (++ (state :protocol-missing)) (respond conn "400 Bad Request" {} "protocol version"))
        (nil? (message :id))
        (do (when (= "notifications/cancelled" (message :method)) (array/push (state :cancelled) (message :params)))
          (respond conn "202 Accepted" {} ""))
        (= "hold" (get-in message [:params :name])) (hold conn message session (= endpoint "/sse"))
        (let [session (if initialize (string "s-" (++ (state :next))) session)
              headers (if initialize {"Mcp-Session-Id" session} {})]
          (when initialize (put (state :sessions) session true))
          (if (= endpoint "/sse")
            (do
              (respond conn "200 OK" (merge headers {"Content-Type" "text/event-stream"})
                       (string ": keep-alive\n\n"
                               (sse {:jsonrpc "2.0" :id (string "srv-ping-" (message :id)) :method "ping"})
                               (sse {:jsonrpc "2.0" :method "notifications/message" :params {:level "info" :data "hi"}})))
              (ev/sleep 0.01)
              (:write conn (sse (reply-to message session))))
            (respond conn "200 OK" (merge headers {"Content-Type" "application/json"})
                     (json-encode (reply-to message session)))))))))

(defn- handle [conn]
  (defer (:close conn)
    (def req (read-request conn))
    (def path (req :path))
    (case path
      "/ready" (respond conn "200 OK" {} "ok")
      "/state" (respond conn "200 OK" {"Content-Type" "application/json"}
                        (json-encode (merge state {:sessions (keys (state :sessions))})))
      (if (index-of path ["/json" "/sse" "/keyed"])
        (mcp conn req path)
        (respond conn "404 Not Found" {} "missing")))))

(net/server "127.0.0.1" port (fn [conn] (try (handle conn) ([_] nil))))
