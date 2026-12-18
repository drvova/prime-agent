# A Streamable HTTP MCP server for tests: (prime-odin agent/json.janet tests/mcp-http-server.janet).
# Paths are endpoints with their own behaviour; close-delimited responses.
#   /json      answers with JSON bodies, no credential
#   /sse       answers with SSE streams (a ping request and a notification before each
#              reply), requires "Authorization: Bearer mcp-secret"
#   /keyed     JSON, requires "X-Fixture-Key: key-secret" and the literal "X-Note: literal"
#   /ready     200; /state: what the server saw, as JSON (never a credential, except
#              :issued, the OAuth tokens it gave out, for leak checks)
#   /oauth-mcp JSON, requires a bearer token the OAuth server below issued (401 with a
#              WWW-Authenticate resource_metadata pointer otherwise); its protected-resource
#              metadata names the authorization server at http://localhost:<port>/as, a
#              different origin from http://127.0.0.1:<port>
#   /as/...    the OAuth server: RFC 8414 metadata, dynamic registration, /as/authorize (the
#              "browser": answers with the redirect address as its body, and a Location),
#              /as/token (authorization_code with PKCE S256, refresh_token, rotating the
#              refresh token); a pre-registered client "pre-registered" with the secret
#              "client-secret-value". /oauth/control?expires=N sets expires_in for the next
#              login's token; /oauth/revoke invalidates every access token issued so far.
# Every MCP endpoint assigns an Mcp-Session-Id at initialize, then requires it and the
# MCP-Protocol-Version header (400 otherwise; 404 for a session it forgot). Tool "hold"
# never answers until the client cancels it (or ~10 s pass); "forget" forgets the session.
# MCP_FIXTURE_PORT=0 listens on a free port and prints "port N" first.
(var port (or (os/getenv "MCP_FIXTURE_PORT") (os/getenv "PRIME_TEST_PORT") "18471"))

(def state @{:sessions @{} :next 0 :deleted @[] :pongs 0 :cancelled @[] :held @[]
             # Per endpoint: requests seen and the authorization values seen, as "ok",
             # "absent" or "wrong" (the values themselves are never reported).
             :auth @{} :requests @{} :notes @[] :protocol-missing 0
             :oauth @{:registered 0 :logins 0 :refreshes 0 :failures @[] :issued @[] :expires 3600
                      :secret-checked 0 :bearer-elsewhere 0 :scopes @[] :resources @[]}})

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

# --- the OAuth server ---------------------------------------------------------------------
(def- clients @{"pre-registered" {:secret "client-secret-value" :redirects :any}})
(def- codes @{})
(def- access-tokens @{}) # token -> valid
(def- refresh-tokens @{}) # token -> client
(def- b64 "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

(defn- base64url [bytes]
  (def out @"")
  (var bits 0)
  (var n 0)
  (each b bytes
    (set bits (bor (blshift bits 8) b))
    (+= n 8)
    (while (>= n 6)
      (-= n 6)
      (buffer/push out (b64 (band (brshift bits n) 63)))))
  (when (pos? n) (buffer/push out (b64 (band (blshift bits (- 6 n)) 63))))
  (string out))

(defn- s256 [verifier]
  (def hex (native/sha256 verifier))
  (base64url (seq [i :range [0 (length hex) 2]] (scan-number (string/slice hex i (+ i 2)) 16))))

(defn- unescape [s]
  (peg/match ~(% (any (+ (* "%" (/ (<- 2) ,|(string/from-bytes (scan-number $ 16)))) (/ "+" " ") (<- 1)))) s))

(defn- form [text]
  (def out @{})
  (each pair (string/split "&" (or text ""))
    (def eq (string/find "=" pair))
    (when eq (put out (first (unescape (string/slice pair 0 eq))) (first (unescape (string/slice pair (+ eq 1)))))))
  out)

(defn- query-of [path] (if-let [q (string/find "?" path)] (form (string/slice path (+ q 1))) @{}))

(defn- json-reply [conn status value] (respond conn status {"Content-Type" "application/json"} (json-encode value)))

(defn- origin [host] (string "http://" host ":" port))

(defn- issue [client resource expires]
  (def n (length (get-in state [:oauth :issued])))
  (def access (string "at-" n "-" (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))
  (def refresh (string "rt-" n "-" (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))
  (put access-tokens access true)
  (put refresh-tokens refresh {:client client :resource resource})
  (array/push (get-in state [:oauth :issued]) access refresh)
  {:access_token access :token_type "Bearer" :refresh_token refresh :expires_in expires})

(defn- token-endpoint [conn req]
  (def p (form (req :body)))
  (def client (clients (p "client_id")))
  (defn refuse [why]
    (array/push (get-in state [:oauth :failures]) why)
    (json-reply conn "400 Bad Request" {:error "invalid_grant" :error_description why}))
  (when (and client (client :secret))
    (if (= (client :secret) (p "client_secret"))
      (update-in state [:oauth :secret-checked] inc)
      (break (refuse "client secret"))))
  (case (p "grant_type")
    "authorization_code"
    (let [grant (codes (p "code"))]
      (put codes (p "code") nil)
      (cond
        (nil? grant) (refuse "unknown code")
        (not= (grant :client) (p "client_id")) (refuse "client")
        (not= (grant :redirect) (p "redirect_uri")) (refuse "redirect_uri")
        (not= (grant :resource) (p "resource")) (refuse "resource")
        (not= (grant :challenge) (s256 (or (p "code_verifier") ""))) (refuse "pkce")
        (do (update-in state [:oauth :logins] inc)
          (json-reply conn "200 OK" (issue (p "client_id") (p "resource") (get-in state [:oauth :expires]))))))
    "refresh_token"
    (let [grant (refresh-tokens (p "refresh_token"))]
      (cond
        (nil? grant) (refuse "unknown refresh token")
        (not= (grant :client) (p "client_id")) (refuse "client")
        (not= (grant :resource) (p "resource")) (refuse "resource")
        (do (put refresh-tokens (p "refresh_token") nil) # rotated
          (update-in state [:oauth :refreshes] inc)
          (json-reply conn "200 OK" (issue (p "client_id") (p "resource") 3600)))))
    (refuse "grant type")))

(defn- authorize [conn req]
  (def q (query-of (req :path)))
  (def client (clients (q "client_id")))
  (def redirect (q "redirect_uri"))
  (cond
    (nil? client) (json-reply conn "400 Bad Request" {:error "unknown client"})
    (not (or (= :any (client :redirects)) (index-of redirect (client :redirects))))
    (json-reply conn "400 Bad Request" {:error "unregistered redirect_uri"})
    (not (and (= "code" (q "response_type")) (= "S256" (q "code_challenge_method")) (q "code_challenge") (q "state")))
    (json-reply conn "400 Bad Request" {:error "PKCE S256 and state are required"})
    (let [code (string "code-" (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))
          location (string redirect "?code=" code "&state=" (q "state"))]
      (array/push (get-in state [:oauth :scopes]) (q "scope"))
      (array/push (get-in state [:oauth :resources]) (q "resource"))
      (put codes code {:client (q "client_id") :redirect redirect :challenge (q "code_challenge") :resource (q "resource")})
      (respond conn "302 Found" {"Location" location "Content-Type" "text/plain"} location))))

(def- oauth-paths ["/.well-known/oauth-protected-resource/oauth-mcp" "/.well-known/oauth-authorization-server/as"
                   "/as/register" "/as/authorize" "/as/token" "/oauth/control" "/oauth/revoke"])

(defn- oauth [conn req path]
  (case (first (string/split "?" path))
    "/.well-known/oauth-protected-resource/oauth-mcp"
    (json-reply conn "200 OK" {:resource (string (origin "127.0.0.1") "/oauth-mcp")
                               :authorization_servers [(string (origin "localhost") "/as")]
                               :scopes_supported ["mcp.read" "mcp.write"]})
    "/.well-known/oauth-authorization-server/as"
    (let [as (string (origin "localhost") "/as")]
      (json-reply conn "200 OK" {:issuer as :authorization_endpoint (string as "/authorize")
                                 :token_endpoint (string as "/token") :registration_endpoint (string as "/register")}))
    "/as/register"
    (let [body (json-decode (req :body))]
      (update-in state [:oauth :registered] inc)
      (def id (string "client-" (get-in state [:oauth :registered])))
      (put clients id {:redirects (body :redirect_uris)})
      (json-reply conn "201 Created" {:client_id id}))
    "/as/authorize" (authorize conn req)
    "/as/token" (token-endpoint conn req)
    "/oauth/control" (do (put-in state [:oauth :expires] (scan-number ((query-of path) "expires")))
                       (respond conn "200 OK" {} "ok"))
    "/oauth/revoke" (do (eachk token access-tokens (put access-tokens token false))
                      (respond conn "200 OK" {} "ok"))))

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
  (def bearer (when-let [a (h "authorization")] (when (string/has-prefix? "Bearer " a) (string/slice a 7))))
  (def auth-ok
    (case endpoint
      "/sse" (= "Bearer mcp-secret" (h "authorization"))
      "/keyed" (and (= "key-secret" (h "x-fixture-key")) (= "literal" (h "x-note")))
      "/oauth-mcp" (true? (access-tokens bearer))
      true))
  (def seen (cond (nil? (h "authorization")) "absent"
                  (= endpoint "/oauth-mcp") (if auth-ok "ok" (if (nil? (access-tokens bearer)) "wrong" "revoked"))
                  (= "Bearer mcp-secret" (h "authorization")) "ok" "wrong"))
  (update-in state [:auth endpoint] |(if (and $ (not= $ seen) (not= endpoint "/oauth-mcp")) "mixed" seen))
  (when (= endpoint "/oauth-mcp") (update-in state [:seen-oauth] |(array/push (or $ @[]) seen)))
  (def session (h "mcp-session-id"))
  (cond
    (and (not auth-ok) (= endpoint "/oauth-mcp"))
    (respond conn "401 Unauthorized"
             {"Content-Type" "application/json"
              "WWW-Authenticate" (string `Bearer error="invalid_token", resource_metadata="`
                                         (origin "127.0.0.1") `/.well-known/oauth-protected-resource/oauth-mcp"`)}
             `{"error":"unauthorized"}`)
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
      (cond
        (index-of path ["/json" "/sse" "/keyed" "/oauth-mcp"]) (mcp conn req path)
        (index-of (first (string/split "?" path)) oauth-paths)
        (do (when (get-in req [:headers "authorization"]) (update-in state [:oauth :bearer-elsewhere] inc))
          (oauth conn req path))
        (respond conn "404 Not Found" {} "missing")))))

(def server (net/listen "127.0.0.1" port))
(when (= port "0")
  (set port (string ((net/localname server) 1)))
  (print "port " port)
  (flush))
(ev/go (fn [] (net/accept-loop server (fn [conn] (try (handle conn) ([_] nil))))))
