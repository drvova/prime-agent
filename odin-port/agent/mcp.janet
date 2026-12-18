# MCP client (Rust release: pa-core kernel/scheme/mcp). Servers come from the mcpServers
# settings (load-mcp: the global settings.json's and mcp.json's), as in Rust:
#   stdio: {"command": c, "args": [...], "env": {...}, "cwd": dir?}  (type "stdio")
#   http:  {"type": "http", "url": u, "headers": {...}, "bearerTokenEnvVar": NAME}
#   both:  "enabled", "enabledTools", "disabledTools", "startupTimeoutMs", "callTimeoutMs"
# A connection opens on first use: initialize, notifications/initialized, then its tools
# are listed (paged). Stdio servers are native helpers (process.odin) that end with the
# client; their exchanges take turns. HTTP servers speak Streamable HTTP through the
# native transport (transport.odin), so its policy holds: HTTPS except loopback, no
# redirects, limits. Every message is one POST answered with JSON or an SSE stream; the
# session id the server assigns is sent back and released with a DELETE on close.
#
# Credentials: Janet never holds an HTTP server's secret. "bearerTokenEnvVar" (sent as
# "Authorization: Bearer ...") or one header written {"env": NAME, "prefix"?: p} is bound
# natively at startup to the credential "mcp:<server>", the origin of the configured URL
# and that header; the native side alone reads that part of the schema (credentials.odin
# mcp_credential) and hands each server's binding, or why it is refused, to load-mcp
# (native/mcp-servers :credentials); requests here only name the credential. A literal
# value for a credential-carrying header is refused, since Janet would hold it.
#
# OAuth (Rust: pa-core mcp/oauth*.rs): "oauth": true (with no other credential) binds the
# same credential to a token the user's login stores natively (oauth.odin), with Rust's
# "clientId", "callbackPort", "scopes" and "clientSecret" (here only {"env": NAME}). This
# side discovers what is public: RFC 9728 protected-resource metadata (the endpoint's 401
# pointer, else its well-known URL) before the origin's RFC 8414/OIDC metadata, and
# registers a client (RFC 7591) when no clientId is given; the PKCE pair, the state, the
# callback listener, the token exchange, the refresh and the tokens are native. A token
# about to expire is refreshed before a request, and once more when the server refuses
# one (401/403), after the same discovery, which must still match the login's.
#
# Cancellation: a request takes the caller's cancel ({:cancelled bool}, one root turn's).
# When it is set, the request stops waiting, tells the server with
# notifications/cancelled (except for initialize), and raises "cancelled"; the shared
# connection stays open for other sessions.

(def mcp-protocol-version "2025-06-18")
(def- secret-headers ["authorization" "proxy-authorization" "x-api-key" "api-key" "x-goog-api-key" "cookie"])
(def- courtesy-seconds 2)
(def- max-pages 25)
(def- max-sse 16777216)
(def- cancel-poll-seconds 0.05)

(defn- millis [name server key default]
  (def value (server key))
  (cond
    (nil? value) default
    (and (number? value) (pos? value)) (/ value 1000)
    (errorf "MCP server '%s' %s must be positive milliseconds" name key)))

(defn- names-list [name server key]
  (def value (server key))
  (when value
    (unless (and (indexed? value) (all string? value))
      (errorf "MCP server '%s' %s must be a list of tool names" name key))
    value))

# One server's settings, checked; a malformed one raises when it is used.
(defn- server-config [name server credentials]
  (unless (dictionary? server) (errorf "MCP server '%s' must be an object" name))
  (def kind (or (server :type) (if (server :url) "http" "stdio")))
  (def base @{:name name :enabled (not= false (server :enabled))
              :enabled-tools (names-list name server :enabledTools)
              :disabled-tools (names-list name server :disabledTools)
              :startup (millis name server :startupTimeoutMs 20)
              :call (millis name server :callTimeoutMs 60)})
  (case kind
    "stdio"
    (do
      (unless (and (string? (server :command)) (not (empty? (server :command))))
        (errorf "MCP server '%s' needs a command" name))
      # env values are literals, or {"env": NAME} references to this process's variables
      # (Rust's form; a credential bound natively is not in the environment to read).
      (def env @{})
      (when-let [declared (server :env)]
        (unless (dictionary? declared) (errorf "MCP server '%s' env must be an object" name))
        (eachp [k v] declared
          (put env (string k)
               (cond
                 (string? v) v
                 (and (dictionary? v) (string? (v :env)))
                 (or (os/getenv (v :env)) (errorf "the MCP stdio environment reference for '%s' is unavailable" k))
                 (errorf "MCP server '%s' env values are strings or {\"env\": NAME}" name)))))
      (merge-into base {:kind :stdio :command (server :command) :args (or (server :args) [])
                        :env env :cwd (server :cwd)}))
    "http"
    (do
      (def url (server :url))
      (unless (and (string? url) (not (empty? url))) (errorf "MCP server '%s' requires a URL" name))
      (def headers @{})
      (when-let [configured (server :headers)]
        (unless (dictionary? configured) (errorf "MCP server '%s' headers must be an object" name))
        (eachp [header value] configured
          (def header (string header))
          (cond
            (and (dictionary? value) (string? (value :env))) nil # the credential, bound natively
            (not (string? value)) (errorf "MCP server '%s' has a malformed HTTP header '%s'" name header)
            (index-of (string/ascii-lower header) secret-headers)
            (errorf "MCP server '%s' header '%s' carries a secret: name its variable with bearerTokenEnvVar or {\"env\": NAME}" name header)
            (put headers header value))))
      # The credential as the native side read it: {:credential :header :prefix :oauth}.
      (def credential (get credentials name))
      (when-let [why (and credential (credential :error))] (error why))
      (each key [:clientId :scopes]
        (unless (or (nil? (server key)) (string? (server key))) (errorf "MCP server '%s' %s must be a string" name key)))
      (def port (server :callbackPort))
      (unless (or (nil? port) (and (int? port) (<= 1 port 65535)))
        (errorf "MCP server '%s' callbackPort must be between 1 and 65535" name))
      (merge-into base {:kind :http :url url :headers (table/to-struct headers)
                        :auth (when credential {:header (credential :header) :prefix (credential :prefix)})
                        :credential (when credential (credential :credential))
                        :oauth (truthy? (and credential (credential :oauth)))
                        :client-id (server :clientId) :scopes (server :scopes) :callback-port port}))
    (errorf "MCP server '%s' has an unsupported transport %j" name kind)))

# servers as configured; credentials, the native side's reading of their credentials
# (native/mcp-servers): a server it does not list sends none.
(defn new-mcp [servers &opt credentials]
  (def configs @{})
  (eachp [name server] (or servers {})
    (def name (string name))
    (put configs name (try (server-config name server (or credentials {})) ([err] {:name name :invalid (string err)}))))
  @{:servers configs :connections @{} :next-id 0 :inventory @{} :versions @{}})

# The one MCP configuration, as read and bound at startup (settings.odin): the mcpServers
# of Rust's global settings.json merged with those of $PRIME_DATA/mcp.json (an entry there
# replaces the settings' entry of the same name). An mcp.json that is not valid JSON fails
# the command, as before; a malformed settings.json contributes no servers (it is warned
# about with the other settings, agent/settings.janet).
(defn load-mcp []
  (def configured (native/mcp-servers))
  (when (configured :error) (error (configured :error)))
  (new-mcp (json-decode (configured :servers)) (configured :credentials)))

(defn mcp-server-names [mcp] (sort (keys (mcp :servers))))

(defn- config-of [mcp name]
  (def config (or (get-in mcp [:servers (string name)]) (errorf "unknown MCP server %s" name)))
  (when (config :invalid) (error (config :invalid)))
  (unless (config :enabled) (errorf "MCP server '%s' is disabled in the settings" name))
  config)

# The answer to a request the server makes of this client: pings, and refusals.
(defn- server-request-answer [message]
  (if (= "ping" (message :method))
    {:jsonrpc "2.0" :id (message :id) :result {}}
    {:jsonrpc "2.0" :id (message :id)
     :error {:code -32601 :message (string (message :method) " is not supported by this client")}}))

(defn- server-request? [message]
  (and (dictionary? message) (string? (message :method)) (not (nil? (message :id)))))

(defn- notice [conn message]
  (when (= "notifications/tools/list_changed" (message :method)) (put conn :stale true)))

(defn- remaining [until] (max 0 (- until (os/clock :monotonic))))
(defn- cancelled? [cancel] (and cancel (cancel :cancelled)))

# --- stdio ---------------------------------------------------------------------------

(defn- stdio-send [conn message]
  (case (native/process-send (conn :process) (string (json-encode (merge {:jsonrpc "2.0"} message)) "\n"))
    :cancelled (error "cancelled")
    :timeout (error "the MCP server is not reading")
    :closed (error "the MCP server is gone")))

# Exchanges on one stdio connection take turns (cells of concurrent sessions share it),
# so each response is read by the request that awaits it; an answer to a request whose
# caller stopped waiting is skipped by the next reader.
(defn- taking-turns [conn f]
  (ev/give (conn :turn) true)
  (defer (ev/take (conn :turn)) (f)))

(var- close-connection nil)

(defn- stdio-exchange [mcp conn method params seconds cancel]
  (def name (conn :name))
  (def id (++ (mcp :next-id)))
  (stdio-send conn {:id id :method method :params params})
  (def until (+ (os/clock :monotonic) seconds))
  (var response nil)
  (while (nil? response)
    # With a cancel to watch, wait in short slices.
    (def slice (if cancel (min cancel-poll-seconds (remaining until)) (remaining until)))
    (def line (native/process-line (conn :process) slice))
    (cond
      (cancelled? cancel)
      (do
        (unless (= method "initialize")
          (try (stdio-send conn {:method "notifications/cancelled"
                                 :params {:requestId id :reason "the caller stopped waiting"}})
            ([_] nil)))
        (error "cancelled"))
      (and (= line :timeout) (pos? (remaining until))) nil
      (keyword? line)
      (do
        (close-connection mcp name)
        (error (case line
                 :timeout (string "MCP server '" name "' did not answer " method " within "
                                  (math/round (* 1000 seconds)) " ms")
                 :cancelled "cancelled"
                 (string "MCP server '" name "' closed its connection"))))
      (let [message (try (json-decode line) ([_] nil))]
        (cond
          (not (dictionary? message)) nil # servers may log non-protocol lines; skip them
          (server-request? message) (stdio-send conn (server-request-answer message))
          (nil? (message :id)) (notice conn message)
          (= id (message :id)) (set response message)))))
  response)

# --- Streamable HTTP --------------------------------------------------------------------

(defn- login-needed [name]
  (string "MCP credentials for '" name "' are not available: ask the user to log in "
          "((mcp-reload \"" name "\" :login true), or prime-odin mcp login " name ")"))

# A transport refusal without the URL (a URL can carry a credential).
(defn- refusal [name err oauth]
  (def err (string err))
  (cond
    (string/has-prefix? "URL not allowed" err)
    (string "MCP server '" name "' URL is not allowed: HTTPS, or plain HTTP to this machine only")
    (string/has-prefix? "credential is not bound" err)
    (string "MCP server '" name "' credential is not bound to its URL's origin (bound at startup from mcp.json or settings.json)")
    (and oauth (string/has-prefix? "credential is not set" err)) (login-needed name)
    (string/has-prefix? "credential is not set" err)
    (string "MCP credentials for '" name "' are not available: set the variable its configuration names before starting")
    (string "MCP server '" name "': " (first (string/split ":" err)))))

# --- OAuth discovery and registration (public metadata only) -----------------------------

(def- oauth-fetch-seconds 30)

# An absolute http(s) URL's parts (origin without a default port), or nil.
(defn- url-parts [url]
  (when-let [at (and (string? url) (string/find "://" url))]
    (def scheme (string/ascii-lower (string/slice url 0 at)))
    (def rest (string/slice url (+ at 3)))
    (def hash (string/find "#" rest))
    (def rest (if hash (string/slice rest 0 hash) rest))
    (def end (or (find-index |(or (= $ (chr "/")) (= $ (chr "?"))) rest) (length rest)))
    (def authority (string/ascii-lower (string/slice rest 0 end)))
    (def tail (string/slice rest end))
    (def q (string/find "?" tail))
    (def path (if q (string/slice tail 0 q) tail))
    (def default-port (case scheme "https" ":443" "http" ":80"))
    (def host-port (if (and default-port (string/has-suffix? default-port authority))
                     (string/slice authority 0 (- (length authority) (length default-port)))
                     authority))
    (def colon (last (string/find-all ":" host-port)))
    (def host (if (and colon (not (string/has-suffix? "]" host-port))) (string/slice host-port 0 colon) host-port))
    {:scheme scheme :host host :path (if (empty? path) "/" path) :query (when q (string/slice tail (+ q 1)))
     :fragment (truthy? hash) :userinfo (truthy? (string/find "@" authority))
     :origin (string scheme "://" host-port)}))

# An absolute http(s) URL without credentials or a fragment (Rust's validated_https_url);
# which origins may be reached (HTTPS, or plain HTTP to this machine) the native side
# decides wherever the URL is used (transport.odin, oauth.odin).
(defn- oauth-url [value what]
  (def u (url-parts value))
  (unless (and u (not (empty? (u :host))) (not (u :userinfo)) (not (u :fragment))
               (index-of (u :scheme) ["https" "http"]))
    (errorf "%s must be an absolute HTTPS URL without credentials or a fragment" what))
  u)

(defn- canonical-resource [u]
  (if (and (= "/" (u :path)) (nil? (u :query)))
    (u :origin)
    (string (u :origin) (u :path) (if (u :query) (string "?" (u :query)) ""))))

# One request without credentials for server's login or refresh: {:status :headers :body}.
# Where it may connect the native side decides from the server's configuration
# (native/http-open :oauth-server, oauth.odin oauth_policy). A probe (seconds given) ends at
# the first body bytes: an endpoint may answer a GET with an endless stream.
(defn- oauth-fetch [server method url &opt body content-type probe-seconds]
  (def buf @"")
  (def r (http-stream (merge {:method method :url url :oauth-server server
                              :headers (merge {"Accept" "application/json"} (if body {"Content-Type" content-type} {}))}
                             (if body {:body body} {}))
                      (fn [_ data] (buffer/push buf data) (when probe-seconds :stop))
                      nil :until (+ (os/clock :monotonic) (or probe-seconds oauth-fetch-seconds))))
  (when (r :timeout) (errorf "%s did not answer in time" url))
  (when (r :error)
    (errorf "%s could not be reached%s" url
            (if (string/has-prefix? "address not allowed" (r :error)) (string " (" (r :error) ")") "")))
  {:status (r :status) :headers (r :headers) :body (string buf)})

# A JSON metadata document: 200 with an application/json body.
(defn- json-metadata [response url]
  (unless (= 200 (response :status)) (errorf "GET %s failed: %d" url (response :status)))
  (def essence (string/ascii-lower (string/trim (first (string/split ";" (get-in response [:headers "content-type"] ""))))))
  (def value (when (= essence "application/json") (try (json-decode (response :body)) ([_] nil))))
  (unless (dictionary? value) (errorf "GET %s did not return application/json" url))
  value)

(defn- one-slash-less [s] (if (string/has-suffix? "/" s) (string/slice s 0 -2) s))

(defn- strings-of [value] (when (indexed? value) (filter string? value)))

# Authorization-server metadata checked against its issuer (Rust authorization_server_metadata).
(defn- as-metadata [value issuer exact]
  (def advertised (value :issuer))
  (unless (string? advertised) (errorf "Authorization server metadata for %s is missing its issuer" issuer))
  (if exact
    (unless (= (one-slash-less advertised) (one-slash-less issuer))
      (errorf "Authorization server metadata issuer does not exactly match %s" issuer))
    (let [a (oauth-url advertised "Authorization server metadata issuer")
          e (oauth-url issuer "Authorization server issuer")]
      (unless (and (= (a :origin) (e :origin)) (nil? (a :query)))
        (errorf "Origin authorization server metadata issuer must stay on %s" (e :origin)))))
  (def authorize (value :authorization_endpoint))
  (def token (value :token_endpoint))
  (unless (and (string? authorize) (string? token))
    (errorf "Authorization server metadata for %s is missing required endpoints" issuer))
  (oauth-url authorize "Authorization endpoint")
  (oauth-url token "Token endpoint")
  (def registration (value :registration_endpoint))
  (unless (nil? registration) (oauth-url registration "Registration endpoint"))
  {:issuer advertised :authorization-endpoint authorize :token-endpoint token
   :registration-endpoint registration :scopes (strings-of (value :scopes_supported))})

# RFC 8414, then pathful OIDC metadata, for one issuer (a 404 tries the next).
(defn- discover-as [server issuer exact]
  (def u (oauth-url issuer "Authorization server issuer"))
  (when (u :query) (error "Authorization server issuer must not contain a query string"))
  (def path (if (= "/" (u :path)) "" (string/trimr (u :path) "/")))
  (def candidates [(string (u :origin) "/.well-known/oauth-authorization-server" path)
                   (string (u :origin) path "/.well-known/openid-configuration")])
  (var last-error "")
  (var found nil)
  (each candidate candidates
    (unless found
      (try
        (let [r (oauth-fetch server "GET" candidate)]
          (unless (= 404 (r :status)) (set found (as-metadata (json-metadata r candidate) issuer exact))))
        ([err] (set last-error (string err))))))
  (or found (errorf "Could not discover OAuth metadata for %s. Tried %s. Last error: %s"
                    issuer (string/join candidates ", ") last-error)))

# How the declared resource associates with the endpoint: "exact" or "origin"; anything
# else fails closed (Rust resource_audience_mode).
(defn- audience-mode [endpoint declared]
  (def r (oauth-url declared "Protected-resource resource"))
  (def same (= (r :origin) (endpoint :origin)))
  (cond
    (and same (= (r :path) (endpoint :path)) (= (r :query) (endpoint :query))) "exact"
    (and same (= "/" (r :path)) (nil? (r :query))) "origin"
    (errorf "Protected-resource metadata resource does not match the configured endpoint %s or its origin"
            (canonical-resource endpoint))))

(defn- resource-metadata [value endpoint]
  (def declared (value :resource))
  (unless (string? declared) (error "Protected-resource metadata is invalid"))
  (def servers (value :authorization_servers))
  (unless (and (indexed? servers) (not (empty? servers)))
    (error "Protected-resource metadata has no authorization_servers"))
  (each issuer servers
    (unless (string? issuer) (error "Protected-resource metadata has an invalid authorization server"))
    (oauth-url issuer "Authorization server issuer"))
  (audience-mode endpoint declared)
  {:resource declared :servers servers :scopes (strings-of (value :scopes_supported))})

(defn- resource-metadata-url [u]
  (string (u :origin) "/.well-known/oauth-protected-resource" (if (= "/" (u :path)) "" (u :path))
          (if (u :query) (string "?" (u :query)) "")))

# The resource_metadata pointer of a WWW-Authenticate header, unescaped.
(defn- header-resource-metadata [value]
  (when (string? value)
    (def lower (string/ascii-lower value))
    (var found nil)
    (each at (string/find-all "resource_metadata" lower)
      (when (and (nil? found) (or (zero? at) (index-of (get value (- at 1)) (string/bytes ", 	
"))))
        (when-let [m (peg/match ~(* (any (set " 	")) "=" (any (set " 	")) `"`
                                    (% (any (+ (* `\` (<- 1)) (<- (if-not (set `"\`) 1))))) `"`)
                                value (+ at (length "resource_metadata")))]
          (set found (first m)))))
    found))

# What a login or refresh starts from (Rust discover): protected-resource metadata, else
# the endpoint origin's authorization server.
(defn- oauth-discover [server url]
  (def endpoint (oauth-url url "MCP endpoint"))
  # The probe carries no credential.
  (def probe (try (oauth-fetch server "GET" url nil nil 5) ([_] nil)))
  (def pointer (when probe (header-resource-metadata (get-in probe [:headers "www-authenticate"]))))
  (when pointer (oauth-url pointer "resource_metadata"))
  (def candidate (or pointer (resource-metadata-url endpoint)))
  (def response (oauth-fetch server "GET" candidate))
  (if (and (= 404 (response :status)) (nil? pointer))
    {:metadata (discover-as server (endpoint :origin) false)}
    (let [protected (resource-metadata (json-metadata response candidate) endpoint)
          issuer (first (protected :servers))]
      {:metadata (discover-as server issuer true) :protected protected :resource (protected :resource)
       :issuer issuer :audience-mode (audience-mode endpoint (protected :resource))})))

# RFC 7591 registration of a public client; its id.
(defn- oauth-register [server endpoint label scope callback-port]
  (def body (merge {:client_name (string "Prime Agent (" label ")")
                    :redirect_uris (native/oauth-redirect-uris callback-port)
                    :grant_types ["authorization_code" "refresh_token"] :response_types ["code"]
                    :token_endpoint_auth_method "none"}
                   (if (empty? scope) {} {:scope scope})))
  (def r (oauth-fetch server "POST" endpoint (json-encode body) "application/json"))
  (unless (<= 200 (r :status) 299) (errorf "POST %s failed: %d" endpoint (r :status)))
  (def value (try (json-decode (r :body)) ([_] (errorf "POST %s returned invalid JSON" endpoint))))
  (def id (when (dictionary? value) (value :client_id)))
  (unless (and (string? id) (not (empty? id)))
    (errorf "Dynamic client registration at %s returned no client_id" endpoint))
  id)


# Starts the user's login to a server: discovery, registration when needed, then the native
# side's PKCE, state and listener. The handle finishes it where the user is asked (a cell's
# "mcp-login" capability, or the terminal, native/oauth-login-terminal).
(defn- login-begin [config name]
  (def d (oauth-discover name (config :url)))
  (def metadata (d :metadata))
  # SEP-835: the configured scopes, else the protected resource's.
  (def scope (or (config :scopes) (when-let [s (get-in d [:protected :scopes])] (string/join s " ")) ""))
  (def client-id
    (or (config :client-id)
        (if-let [registration (metadata :registration-endpoint)]
          (oauth-register name registration name scope (config :callback-port))
          (errorf "%s does not support dynamic client registration and no clientId was configured. Set a pre-registered client id for this server." name))))
  (native/oauth-begin {:server name :authorization-endpoint (metadata :authorization-endpoint)
                       :token-endpoint (metadata :token-endpoint) :client-id client-id :scope scope
                       :resource (d :resource) :issuer (d :issuer) :audience-mode (d :audience-mode)
                       :callback-port (config :callback-port)
                       # Google issues a refresh token only for offline access, on consent.
                       :offline (= "https://accounts.google.com" (metadata :issuer))}))

(defn mcp-login-begin [mcp name]
  (def config (config-of mcp name))
  (unless (config :oauth)
    (errorf "MCP server '%s' does not log in with OAuth (\"oauth\": true in mcp.json, without another credential)" name))
  (login-begin config name))

# Refreshes the server's login natively once the current discovery is known to match it.
(defn- oauth-refresh [config force]
  (def d (oauth-discover (config :name) (config :url)))
  (native/oauth-refresh (config :credential)
                        {:token-endpoint (get-in d [:metadata :token-endpoint]) :resource (d :resource)
                         :issuer (d :issuer) :audience-mode (d :audience-mode)}
                        force))

(defn- refreshed [config force]
  (try (oauth-refresh config force)
    ([err] (error (string (login-needed (config :name)) "; the refresh failed: " err)))))

# Runs an HTTP exchange with a usable token: one about to expire is refreshed first, and a
# refusal (401/403) refreshes it once more before the exchange is tried again.
(defn- authorized [conn f]
  (def config (conn :config))
  (if (not (config :oauth))
    (f)
    (do
      (case (native/oauth-status (config :credential))
        :valid nil
        :expiring (refreshed config false)
        (error (login-needed (config :name))))
      (try (f)
        ([err fib]
          (if (and (string? err) (string/find "refused the credentials" err))
            (do (refreshed config true) (f))
            (propagate err fib)))))))

(defn- http-open [conn method body]
  (def config (conn :config))
  (def headers (merge (config :headers)
                      {"Accept" "application/json, text/event-stream"}
                      (if body {"Content-Type" "application/json"} {})
                      (if (conn :session) {"Mcp-Session-Id" (conn :session)} {})
                      (if (conn :protocol) {"MCP-Protocol-Version" (conn :protocol)} {})))
  (try
    (native/http-open (merge {:method method :url (config :url) :headers headers}
                             (if body {:body body} {})
                             (if (config :credential) {:credential (config :credential) :auth (config :auth)} {})))
    ([err] (error (refusal (conn :name) err (config :oauth))))))

# A message whose answer nobody waits for (a notification, an answer to the server, the
# session's release), given at most seconds; the status, or nil when it failed.
(defn- http-courtesy [conn method message seconds]
  (def r (try (http-stream (http-open conn method (when message (json-encode message))) (fn [&] nil)
                           nil :until (+ (os/clock :monotonic) seconds))
           ([_] nil)))
  (when (and r (not (r :error))) (r :status)))

(defn- http-check-status [conn status]
  (def name (conn :name))
  (cond
    (index-of status [401 403])
    (errorf "MCP server '%s' refused the credentials (HTTP %d)" name status)
    (and (= status 404) (conn :session))
    (do (put conn :ended true)
      (errorf "MCP server '%s' ended the session; call again to reconnect" name))
    (not (<= 200 status 299)) (errorf "MCP server '%s' answered HTTP %d" name status)))

# One request: a POST whose response is a JSON body (one message or a batch) or an SSE
# stream carrying the reply. Requests the server makes on the way are answered;
# notifications are heard. :cancelled or :timeout when the caller stopped waiting.
(defn- http-exchange [mcp conn method params seconds cancel]
  (def id (++ (mcp :next-id)))
  (def body @"")
  (def sse (new-sse max-sse))
  (var streamed false)
  (var reply nil)
  (defn settle [message]
    (cond
      (not (dictionary? message)) nil # a keep-alive or other non-JSON event
      (server-request? message) (http-courtesy conn "POST" (server-request-answer message) courtesy-seconds)
      (nil? (message :id)) (notice conn message)
      (= id (message :id)) (set reply message)))
  (def outcome
    (http-stream (http-open conn "POST" (json-encode {:jsonrpc "2.0" :id id :method method :params params}))
                 (fn [_ data]
                   (if streamed
                     (each event (sse-feed sse data) (settle (try (json-decode (event :data)) ([_] nil))))
                     (buffer/push body data))
                   (when reply :stop))
                 cancel
                 :until (+ (os/clock :monotonic) seconds)
                 :on-head (fn [status headers]
                            (http-check-status conn status)
                            (when-let [session (headers "mcp-session-id")] (put conn :session session))
                            (set streamed (truthy? (string/find "text/event-stream" (get headers "content-type" "")))))))
  (when (or (outcome :cancelled) (outcome :timeout))
    # The protocol forbids cancelling initialize; anything else is told it was abandoned.
    (unless (= method "initialize")
      (ev/go (fn [] (try (http-courtesy conn "POST" {:jsonrpc "2.0" :method "notifications/cancelled"
                                                     :params {:requestId id :reason "the caller stopped waiting"}}
                                        courtesy-seconds)
                      ([_] nil)))))
    (if (outcome :cancelled)
      (error "cancelled")
      (errorf "MCP server '%s' did not answer %s within %d ms" (conn :name) method (math/round (* 1000 seconds)))))
  (when (outcome :error)
    (errorf "MCP server '%s' could not be reached: %s" (conn :name) (outcome :error)))
  (unless (or reply streamed)
    (def decoded (try (json-decode body) ([_] nil)))
    (each message (if (indexed? decoded) decoded [decoded]) (settle message)))
  (or reply
      (errorf "MCP server '%s' %s before replying to %s" (conn :name)
              (if streamed "ended its stream" "sent no reply") method)))

# --- connections ------------------------------------------------------------------------

(set close-connection
  (fn [mcp name]
    (when-let [conn (get-in mcp [:connections name])]
      (put (mcp :connections) name nil)
      (put conn :retired true)
      (case (conn :kind)
        :stdio (native/process-close (conn :process))
        :http (when (conn :session)
                (try (http-courtesy conn "DELETE" nil courtesy-seconds) ([_] nil)))))))

(defn- exchange [mcp conn method params seconds cancel]
  (def response
    (if (= :stdio (conn :kind))
      (stdio-exchange mcp conn method params seconds cancel)
      (authorized conn |(http-exchange mcp conn method params seconds cancel))))
  (when-let [err (response :error)]
    (errorf "MCP server '%s': %s" (conn :name) (or (err :message) "error")))
  (or (response :result) {}))

(defn- notify [conn method seconds]
  (if (= :stdio (conn :kind))
    (stdio-send conn {:method method})
    (unless (http-courtesy conn "POST" {:jsonrpc "2.0" :method method} seconds)
      (errorf "MCP server '%s' could not be reached" (conn :name)))))

# Whether settings let the tool be seen and called.
(defn- allows? [config tool]
  (and (or (nil? (config :enabled-tools)) (index-of tool (config :enabled-tools)))
       (not (and (config :disabled-tools) (index-of tool (config :disabled-tools))))))

# held: the caller already holds the connection's turn (the handshake).
(defn- request [mcp conn method params seconds cancel &opt held]
  (if (and (= :stdio (conn :kind)) (not held))
    (taking-turns conn |(exchange mcp conn method params seconds cancel))
    (exchange mcp conn method params seconds cancel)))

# Every entry of a paged listing (at most max-pages pages).
(defn- listing [mcp conn method key seconds cancel &opt held]
  (def entries @[])
  (var cursor nil)
  (for _ 0 max-pages
    (def page (request mcp conn method (if cursor {:cursor cursor} {}) seconds cancel held))
    (array/concat entries (or (page key) []))
    (set cursor (page :nextCursor))
    (unless (string? cursor) (break)))
  entries)

# The server's tools as last listed; a new inventory moves the server's version, which
# remounts its namespace in each session.
(defn- refresh-tools [mcp conn seconds cancel &opt held]
  (def tools (if (get-in conn [:info :capabilities :tools])
               (listing mcp conn "tools/list" :tools seconds cancel held)
               @[]))
  (put conn :tools tools)
  (put conn :stale false)
  (def name (conn :name))
  (unless (deep= tools (get-in mcp [:inventory name]))
    (put (mcp :inventory) name tools)
    (put (mcp :versions) name (+ 1 (get-in mcp [:versions name] 0))))
  tools)

(defn- open-connection [mcp name config seconds cancel]
  (def conn @{:name name :config config :kind (config :kind) :turn (ev/chan 1)})
  (when (= :stdio (config :kind))
    (put conn :process (native/process-open [(config :command) ;(config :args)] (config :env) (config :cwd))))
  (put (mcp :connections) name conn)
  (try
    (taking-turns conn
      (fn []
        (def info (exchange mcp conn "initialize"
                            {:protocolVersion mcp-protocol-version :capabilities {}
                             :clientInfo {:name "prime-agent" :version "odin"}} seconds cancel))
        (put conn :info info)
        (when (string? (info :protocolVersion)) (put conn :protocol (info :protocolVersion)))
        (notify conn "notifications/initialized" seconds)
        (refresh-tools mcp conn seconds cancel true)
        (put conn :ready true)))
    ([err] (close-connection mcp name) (error err)))
  conn)

# The open connection to a server, opened (and its tools listed) when needed.
(defn- connection [mcp name seconds cancel]
  (def name (string name))
  (def config (config-of mcp name))
  (def open (get-in mcp [:connections name]))
  (when (and open (open :ended)) (close-connection mcp name))
  (if-let [conn (get-in mcp [:connections name])]
    (do
      # Another caller is opening it: wait for its handshake.
      (unless (conn :ready) (taking-turns conn (fn [])))
      (unless (conn :ready) (errorf "MCP server '%s' failed to start" name))
      conn)
    (open-connection mcp name config (min seconds (config :startup)) cancel)))

(defn- call-seconds [conn seconds] (min (or seconds 60) (get-in conn [:config :call])))

(defn- connected [mcp name seconds cancel]
  (def conn (connection mcp name (or seconds 30) cancel))
  (when (conn :stale) (refresh-tools mcp conn (call-seconds conn seconds) cancel))
  conn)

# The tools settings allow, each {name, description, inputSchema}.
(defn mcp-tools [mcp name &opt seconds cancel]
  (def conn (connected mcp name seconds cancel))
  (filter |(allows? (conn :config) ($ :name)) (conn :tools)))

(defn- describe-tool [conn tool]
  (def described (or (find |(= tool ($ :name)) (conn :tools))
                     (errorf "MCP server '%s' has no tool '%s'" (conn :name) tool)))
  (unless (allows? (conn :config) tool)
    (errorf "MCP tool '%s' is disabled for server '%s'" tool (conn :name)))
  described)

(defn mcp-describe-tool [mcp name tool &opt seconds cancel]
  (describe-tool (connected mcp name seconds cancel) tool))

# Keywords that let an object schema take properties beyond the ones it lists.
(def- open-schema-keywords [:patternProperties :unevaluatedProperties :propertyNames :dependentSchemas
                            :allOf :anyOf :oneOf :if :$ref])

# The properties a closed schema declares (an argument outside them is refused before
# the call is sent, as in Rust), or nil when the schema is open.
(defn- declared-properties [schema]
  (def properties (get schema :properties))
  (when (dictionary? properties)
    (def extra (get schema :additionalProperties))
    (when (cond
            (= false extra) true
            (nil? extra) (and (not (empty? properties)) (not (some |(not (nil? (get schema $))) open-schema-keywords)))
            false)
      (map string (keys properties)))))

# The tool's structured content when it has any, else its text, else its content
# blocks. A result the server flags as an error raises with its text.
(defn mcp-call-tool [mcp name tool arguments &opt seconds cancel]
  (def conn (connected mcp name seconds cancel))
  (def described (describe-tool conn tool))
  (def arguments (or arguments {}))
  (when-let [declared (declared-properties (described :inputSchema))]
    (eachk key arguments
      (unless (index-of (string key) declared)
        (errorf "tool %s takes no argument '%s'; it takes %s" tool key
                (if (empty? declared) "none" (string/join (sort (array ;declared)) ", "))))))
  (def result (request mcp conn "tools/call" {:name tool :arguments arguments} (call-seconds conn seconds) cancel))
  (def blocks (or (result :content) []))
  (def text (string/join (seq [b :in blocks :when (string? (b :text))] (b :text)) "\n"))
  (when (result :isError) (error (if (empty? text) "the MCP tool returned an error" text)))
  (cond
    (not (nil? (result :structuredContent))) (result :structuredContent)
    (and (not (empty? blocks)) (all |(= "text" ($ :type)) blocks)) text
    blocks))

# Closes one server's connection, or every one; the next call opens it again. A request
# in flight on a closed stdio connection fails; HTTP requests in flight finish.
(defn mcp-reload [mcp &opt name]
  (if name
    (do (config-of mcp name) (close-connection mcp (string name)))
    (each name (keys (mcp :connections)) (close-connection mcp name))))

(defn mcp-close [mcp] (mcp-reload mcp))

# --- hosted operations ------------------------------------------------------------------

(def- max-searched 8)

(defn- search-tools [mcp payload seconds cancel]
  (def needle (string/ascii-lower (string/trim (string (payload :query)))))
  (def limit (or (payload :limit) 20))
  (unless (and (int? limit) (<= 1 limit 50)) (error "limit: is an integer from 1 to 50"))
  (defn matching [name tools room]
    (take room (seq [t :in tools
                     :when (some |(and (string? (t $)) (string/find needle (string/ascii-lower (t $)))) [:name :description])]
                 {:connectionId name :name (t :name) :description (t :description)})))
  (if-let [server (payload :connection_id)]
    (let [tools (matching server (mcp-tools mcp server seconds cancel) limit)]
      {:tools tools :searched [server] :unavailable [] :truncated (>= (length tools) limit)})
    (let [open (sort (keys (mcp :connections)))
          tools @[] searched @[] unavailable @[]]
      (each name (take max-searched open)
        (try
          (do (array/concat tools (matching name (mcp-tools mcp name seconds cancel) (- limit (length tools))))
            (array/push searched name))
          ([err] (if (= err "cancelled") (error err)
                   (array/push unavailable {:connectionId name :error "the connection could not be opened or searched"})))))
      {:tools tools :searched searched :unavailable unavailable
       :truncated (or (>= (length tools) limit) (> (length open) max-searched))})))

(defn- connection-rows [mcp]
  (seq [name :in (mcp-server-names mcp)]
    (def config (get-in mcp [:servers name]))
    {:connectionId name
     :transport (if (= :http (config :kind)) "http" "stdio")
     :status (cond (config :invalid) "error"
                   (not (config :enabled)) "disabled"
                   (get-in mcp [:connections name :ready]) "connected"
                   "not_connected")}))

(defn- status-rows [mcp servers seconds cancel]
  (seq [server :in servers]
    (try {:server server :tools (map |($ :name) (mcp-tools mcp server seconds cancel)) :error nil}
      ([err] (if (= err "cancelled") (error err) {:server server :tools [] :error (string err)})))))

(defn- server-request [mcp payload method params seconds cancel]
  (def conn (connected mcp (or (payload :server) (error "a server is required")) seconds cancel))
  (request mcp conn method params (call-seconds conn seconds) cancel))

(defn- server-listing [mcp payload method key seconds cancel]
  (def conn (connected mcp (or (payload :server) (error "a server is required")) seconds cancel))
  (listing mcp conn method key (call-seconds conn seconds) cancel))

# One operation of a cell's mcp-list (named as Rust's kernel names them).
(defn mcp-list-operation [mcp payload seconds &opt cancel]
  (case (payload :op)
    "list_tools" (mcp-tools mcp (payload :server) seconds cancel)
    "describe_tool" (mcp-describe-tool mcp (payload :server) (payload :tool) seconds cancel)
    "search_tools" (search-tools mcp payload seconds cancel)
    "list_resources" (server-listing mcp payload "resources/list" :resources seconds cancel)
    "list_resource_templates" (server-listing mcp payload "resources/templates/list" :resourceTemplates seconds cancel)
    "read_resource" (server-request mcp payload "resources/read" {:uri (payload :uri)} seconds cancel)
    "list_prompts" (server-listing mcp payload "prompts/list" :prompts seconds cancel)
    "get_prompt" (server-request mcp payload "prompts/get" {:name (payload :name) :arguments (or (payload :arguments) {})} seconds cancel)
    "list_connections" (connection-rows mcp)
    "status" (status-rows mcp (payload :servers) (min seconds (/ (or (payload :timeout_ms) 10000) 1000)) cancel)
    (errorf "unknown operation %j" (payload :op))))

# Hosted operations for eval cells; payloads and results travel as JSON. cancel is the
# turn's cancel: a cancelled turn's MCP requests stop (see the top of this file).
(defn mcp-handlers [mcp &opt cancel]
  {"mcp-list" (fn [[payload] seconds] (json-encode (mcp-list-operation mcp (json-decode payload) seconds cancel)))
   "mcp-call"
   (fn [[payload] seconds]
     (def p (json-decode payload))
     (json-encode (mcp-call-tool mcp (p :server) (p :tool) (p :arguments) seconds cancel)))
   # With :login, the login's first half (agent/cell-api.janet finishes it): a handle,
   # or why it could not start.
   "mcp-reload"
   (fn [[payload] _]
     (def p (json-decode payload))
     (if (p :login)
       (json-encode (try {:login (mcp-login-begin mcp (p :server))}
                      ([err] {:server (p :server) :status "failed" :message (string "the login did not start: " err)})))
       (do (mcp-reload mcp (p :server)) "null")))})

# --- namespaces -------------------------------------------------------------------------

(def- name-char (peg/compile '(set "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-!?*+<>=")))
(defn- spelled [text] (string/join (map |(if (peg/match name-char (string/from-bytes $)) (string/from-bytes $) "-") text)))
(def- keyword-name (peg/compile '(* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") (set "_-"))) -1)))
(def- max-keywords 64)

# The functions a server's tools become in a cell, `server/tool` (names spelled as in
# Rust: characters outside ASCII letters, digits and _-!?*+<>= become -), each
# {:symbol s :tool t :options [property ...] :doc d}. A tool whose name collides after
# that is left out (mcp-call reaches it), as is a server whose name does not start a
# Janet symbol.
(defn mcp-namespace [mcp name]
  (def prefix (spelled name))
  (def seen @{})
  (if (or (empty? prefix) (not (peg/match '(+ (range "az" "AZ") "_") prefix)))
    @[]
    (seq [tool :in (get-in mcp [:inventory name] [])
          :let [config (get-in mcp [:servers name])
                symbol (string prefix "/" (spelled (string (tool :name))))]
          :when (and (string? (tool :name)) (allows? config (tool :name)) (not (seen symbol)))]
      (put seen symbol true)
      (def properties (get-in tool [:inputSchema :properties]))
      {:symbol symbol :tool (tool :name)
       :options (take max-keywords (filter |(peg/match keyword-name $)
                                           (sort (map string (keys (if (dictionary? properties) properties {}))))))
       :doc (string symbol " (MCP tool " (tool :name) " of " name ")\n\n" (or (tool :description) ""))})))
