# MCP client (Rust release: pa-core kernel/scheme/mcp). Servers come from the mcpServers
# settings, as in Rust:
#   stdio: {"command": c, "args": [...], "env": {...}, "cwd": dir?}  (type "stdio")
#   http:  {"type": "http", "url": u, "headers": {...}, "bearerTokenEnvVar": NAME}
#   both:  "enabled", "enabledTools", "disabledTools", "startupTimeoutMs", "callTimeoutMs"
#   OMP's user mcp.json: "disabledServers", "enabledServers" (load-mcp-files)
#   Not here: the legacy "sse" transport (an error when used); OAuth "auth" blocks are
#   ignored (no stored MCP login is sent).
# Each enabled server is a cell (mcp-cell, at the end): its tools are model tools, listed
# when the cells load and again on /reload. A connection opens when that cell starts, or
# on first use after: initialize, notifications/initialized, then its tools are listed
# (paged). Stdio servers are native helpers (process.odin) that end with the
# client; their exchanges take turns. HTTP servers speak Streamable HTTP through the
# native transport (transport.odin), so its policy holds: HTTPS except loopback, no
# redirects, limits. Every message is one POST answered with JSON or an SSE stream; the
# session id the server assigns is sent back and released with a DELETE on close.
#
# Config files: OMP's (agent/config.janet mcp-files, in OMP's precedence) and then
# $OMP_DATA/mcp.json, the list the host read at startup ((native/mcp-config-files));
# load-mcp-files merges them, the first file defining a server winning. As OMP does,
# ${NAME} and ${NAME:-default} in commands, args, env, cwd, URLs and header values are
# expanded from the environment (variables bound natively are not in it), but natively,
# where the helper is started (native/process-open :expand) or the request is sent
# (native/http-open :expand): the configs here keep the templates, so no variable's
# value (a token in a server's env, say) is held by Janet.
#
# Credentials: Janet never holds an HTTP server's secret. "bearerTokenEnvVar" (sent as
# "Authorization: Bearer ..."), one header written {"env": NAME, "prefix"?: p}, or one
# credential header written "<prefix>${NAME}" (OMP's form) is bound natively at startup
# to the credential "mcp:<server>", the origin of the configured URL and that header
# (credentials.odin); requests here only name the credential. A literal value for a
# credential-carrying header is refused, since Janet would hold it.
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

# A credential header written "<prefix>${NAME}" (credentials.odin mcp_variable_reference).
(def- credential-reference
  (peg/compile ~(* (<- (any (if-not "${" 1))) "${" (<- (* (+ (range "AZ" "az") "_") (any (+ (range "AZ" "az" "09") "_")))) "}" -1)))
(def- reference-headers ["authorization" "x-api-key" "api-key" "x-goog-api-key"])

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
(defn- server-config [name server]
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
      # env values are templates, or {"env": NAME} references to this process's variables
      # (Rust's form; a credential bound natively is not in the environment to read),
      # both resolved natively when the server starts.
      (def env @{})
      (when-let [declared (server :env)]
        (unless (dictionary? declared) (errorf "MCP server '%s' env must be an object" name))
        (eachp [k v] declared
          (put env (string k)
               (cond
                 (string? v) v
                 (and (dictionary? v) (string? (v :env))) {:env (v :env)}
                 (errorf "MCP server '%s' env values are strings or {\"env\": NAME}" name)))))
      (merge-into base {:kind :stdio :command (server :command) :args (or (server :args) [])
                        :env (table/to-struct env) :cwd (server :cwd)}))
    "http"
    (do
      (def url (server :url))
      (unless (and (string? url) (not (empty? url))) (errorf "MCP server '%s' requires a URL" name))
      (def headers @{})
      (def credentials @[])
      (when (server :bearerTokenEnvVar)
        (unless (string? (server :bearerTokenEnvVar))
          (errorf "MCP server '%s' bearerTokenEnvVar must name an environment variable" name))
        (array/push credentials {:header "authorization" :prefix "Bearer "}))
      (when-let [configured (server :headers)]
        (unless (dictionary? configured) (errorf "MCP server '%s' headers must be an object" name))
        (eachp [header value] configured
          (def header (string header))
          (cond
            (and (dictionary? value) (string? (value :env)))
            (array/push credentials {:header (string/ascii-lower header) :prefix (or (value :prefix) "")})
            (not (string? value)) (errorf "MCP server '%s' has a malformed HTTP header '%s'" name header)
            (and (index-of (string/ascii-lower header) reference-headers) (peg/match credential-reference value))
            (array/push credentials {:header (string/ascii-lower header)
                                     :prefix ((peg/match credential-reference value) 0)})
            (index-of (string/ascii-lower header) secret-headers)
            (errorf "MCP server '%s' header '%s' carries a secret: name its variable with bearerTokenEnvVar or {\"env\": NAME}" name header)
            (put headers header value))))
      (when (> (length credentials) 1)
        (errorf "MCP server '%s' takes one credential: bearerTokenEnvVar or one {\"env\": NAME} header" name))
      (merge-into base {:kind :http :url url :headers (table/to-struct headers)
                        :auth (first credentials)
                        :credential (when (first credentials) (string "mcp:" name))}))
    (errorf "MCP server '%s' has an unsupported transport %j" name kind)))

(defn new-mcp [servers]
  (def configs @{})
  (eachp [name server] (or servers {})
    (def name (string name))
    (put configs name (try (server-config name server) ([err] {:name name :invalid (string err)}))))
  @{:servers configs :connections @{} :next-id 0 :inventory @{} :versions @{}})

# {"mcpServers": {...}} from a settings file, or an empty client when it is absent.
(defn load-mcp [path]
  (new-mcp (when (os/stat path) (get (json-decode (slurp path)) :mcpServers))))

# The merged servers of config files in precedence order (the first defining a server
# wins, as OMP's discovery dedupes); absent files are skipped, malformed ones skipped
# with a warning (OMP's behaviour). user: OMP's user config (<agent dir>/mcp.json), whose
# disabledServers and enabledServers lists apply to every file's servers (OMP
# isMcpServerEnabled: the denylist always wins; the allowlist overrides an entry's
# "enabled": false). A disabled server still owns its name.
(defn load-mcp-files [paths &named user]
  (def servers @{})
  (each path paths
    (when (= :file (os/stat path :mode))
      (def parsed (try (json-decode (slurp path)) ([_] nil)))
      (if (dictionary? parsed)
        (eachp [name server] (or (get parsed :mcpServers) {})
          (unless (has-key? servers (string name)) (put servers (string name) server)))
        (eprint "warning: ignoring the malformed MCP config " path))))
  (def lists (when (and user (= :file (os/stat user :mode))) (try (json-decode (slurp user)) ([_] nil))))
  (defn names [key] (let [v (and (dictionary? lists) (lists key))] (if (indexed? v) (filter string? v) [])))
  (def mcp (new-mcp servers))
  (each name (names :enabledServers)
    (when-let [config (get-in mcp [:servers name])] (when (table? config) (put config :enabled true))))
  (each name (names :disabledServers)
    (when-let [config (get-in mcp [:servers name])] (when (table? config) (put config :enabled false))))
  (put mcp :files [paths user])
  mcp)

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

(defn seconds-left "Seconds until an os/clock :monotonic deadline, at least 0." [until]
  (max 0 (- until (os/clock :monotonic))))
(defn- cancelled? [cancel] (and cancel (cancel :cancelled)))

# --- stdio ---------------------------------------------------------------------------

(defn- stdio-send [conn message]
  (case (native/process-send (conn :process) (string (json-encode (merge {:jsonrpc "2.0"} message)) "\n"))
    :cancelled (error "cancelled")
    :timeout (errorf "MCP server '%s' is not reading" (conn :name))
    # Gone, whether a write or a read finds it first: one report, and the next use reopens it.
    :closed (do (put conn :ended true)
              (errorf "MCP server '%s' closed its connection" (conn :name)))))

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
    (def slice (if cancel (min cancel-poll-seconds (seconds-left until)) (seconds-left until)))
    (def line (native/process-line (conn :process) slice))
    (cond
      (cancelled? cancel)
      (do
        (unless (= method "initialize")
          (try (stdio-send conn {:method "notifications/cancelled"
                                 :params {:requestId id :reason "the caller stopped waiting"}})
            ([_] nil)))
        (error "cancelled"))
      (and (= line :timeout) (pos? (seconds-left until))) nil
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

# A transport refusal without the URL (a URL can carry a credential).
(defn- refusal [name err]
  (def err (string err))
  (cond
    (string/has-prefix? "URL not allowed" err)
    (string "MCP server '" name "' URL is not allowed: HTTPS, or plain HTTP to this machine only")
    (string/has-prefix? "credential is not bound" err)
    (string "MCP server '" name "' credential is not bound to its URL's origin (bound at startup from mcp.json)")
    (string/has-prefix? "credential is not set" err)
    (string "MCP credentials for '" name "' are not available: set the variable mcp.json names before starting")
    (string "MCP server '" name "': " (first (string/split ":" err)))))

# The configured URL and headers go as templates, expanded natively; the protocol's own
# headers (the server's session id among them) as they are, winning over configured ones.
(defn- http-open [conn method body]
  (def config (conn :config))
  (def headers (merge {"Accept" "application/json, text/event-stream"}
                      (if body {"Content-Type" "application/json"} {})
                      (if (conn :session) {"Mcp-Session-Id" (conn :session)} {})
                      (if (conn :protocol) {"MCP-Protocol-Version" (conn :protocol)} {})))
  (def templates (tabseq [[k v] :pairs (config :headers) :unless (has-key? headers k)] k v))
  (try
    (native/http-open (merge {:method method :url (config :url) :headers headers
                              :header-templates templates :expand true}
                             (if body {:body body} {})
                             (if (config :credential) {:credential (config :credential) :auth (config :auth)} {})))
    ([err] (error (refusal (conn :name) err)))))

# A message whose answer nobody waits for (a notification, an answer to the server, the
# session's release), given at most seconds; the status, or nil when it failed.
(defn- http-courtesy [conn method message seconds]
  (when-let [id (try (http-open conn method (when message (json-encode message))) ([_] nil))]
    (defer (native/http-close id)
      (def until (+ (os/clock :monotonic) seconds))
      (var r (native/http-read id))
      (while (and (not (r :done)) (pos? (seconds-left until)))
        (native/http-wait id)
        (set r (native/http-read id)))
      (when (and (r :done) (not (r :error))) (r :status)))))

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
  (def transfer (http-open conn "POST" (json-encode {:jsonrpc "2.0" :id id :method method :params params})))
  (def until (+ (os/clock :monotonic) seconds))
  (def body @"")
  (def sse (new-sse max-sse))
  (var streamed nil)
  (var reply nil)
  (var outcome nil)
  (defn settle [message]
    (cond
      (not (dictionary? message)) nil # a keep-alive or other non-JSON event
      (server-request? message) (http-courtesy conn "POST" (server-request-answer message) courtesy-seconds)
      (nil? (message :id)) (notice conn message)
      (= id (message :id)) (set reply message)))
  (defer (native/http-close transfer)
    (while (and (nil? reply) (nil? outcome))
      (def r (native/http-read transfer))
      (def data (r :data))
      (cond
        (cancelled? cancel) (set outcome :cancelled)
        (r :cancelled) (set outcome :cancelled)
        (zero? (seconds-left until)) (set outcome :timeout)
        (do
          (when (and (nil? streamed) (or (r :done) (not (empty? data))))
            (unless (r :error) (http-check-status conn (r :status)))
            (when-let [session (get-in r [:headers "mcp-session-id"])] (put conn :session session))
            (set streamed (truthy? (string/find "text/event-stream" (get-in r [:headers "content-type"] "")))))
          (if streamed
            (each event (sse-feed sse data) (settle (try (json-decode (event :data)) ([_] nil))))
            (buffer/push body data))
          (when (and (nil? reply) (r :done))
            (when (r :error)
              (errorf "MCP server '%s' could not be reached: %s" (conn :name) (r :error)))
            (unless streamed
              (def decoded (try (json-decode body) ([_] nil)))
              (each message (if (indexed? decoded) decoded [decoded]) (settle message)))
            (when (nil? reply)
              (errorf "MCP server '%s' %s before replying to %s" (conn :name)
                      (if streamed "ended its stream" "sent no reply") method)))
          # An idle transfer sleeps until its sockets have activity (at most a wait
          # slice, so a cancel or the deadline is still seen).
          (when (and (nil? reply) (empty? data) (not (r :done))) (native/http-wait transfer))))))
  (when outcome
    # The protocol forbids cancelling initialize; anything else is told it was abandoned.
    (unless (= method "initialize")
      (ev/go (fn [] (try (http-courtesy conn "POST" {:jsonrpc "2.0" :method "notifications/cancelled"
                                                     :params {:requestId id :reason "the caller stopped waiting"}}
                                        courtesy-seconds)
                      ([_] nil)))))
    (if (= outcome :cancelled)
      (error "cancelled")
      (errorf "MCP server '%s' did not answer %s within %d ms" (conn :name) method (math/round (* 1000 seconds)))))
  reply)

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
      (http-exchange mcp conn method params seconds cancel)))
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
    (put conn :process (native/process-open [(config :command) ;(config :args)] (config :env) (config :cwd) {:expand true})))
  (put (mcp :connections) name conn)
  (try
    (taking-turns conn
      (fn []
        (def info (exchange mcp conn "initialize"
                            {:protocolVersion mcp-protocol-version :capabilities {}
                             :clientInfo {:name "omp" :version "native"}} seconds cancel))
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

# /reload (agent/user-cells.janet reload-cells): every connection closes and the files
# load-mcp-files read are read again, so the servers' cells start on the files as they are.
(defn mcp-reread [mcp]
  (mcp-reload mcp)
  (when-let [[paths user] (mcp :files)]
    (put mcp :servers ((load-mcp-files paths :user user) :servers))))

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
   "mcp-reload"
   (fn [[payload] _]
     (def p (json-decode payload))
     (when (p :login) (error "login: is not available here: give the server a bearerTokenEnvVar in mcp.json"))
     (mcp-reload mcp (p :server))
     "null")})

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

# --- cells ------------------------------------------------------------------------------

# OMP's model-facing name of a server's tool (mcp/tool-bridge.ts createMCPToolName):
# mcp__<server>_<tool>, each part lowercased with every run of characters outside a-z and
# 0-9 made one "_" and trimmed of "_" ("server" or "tool" when nothing is left), the
# server's part dropped from the front of the tool's. A name over 64 characters keeps 55
# and a hash of the whole (OMP's hash is Bun's, not reproduced here).
(defn- name-part [text fallback]
  (def part (string/trim (peg/replace-all '(some (if-not (range "az" "09") 1)) "_" (string/ascii-lower text)) "_"))
  (if (empty? part) fallback part))

(defn mcp-tool-name [server tool]
  (def s (name-part server "server"))
  (def t (name-part tool "tool"))
  (def name (string "mcp__" s "_" (if (string/has-prefix? (string s "_") t) (string/slice t (+ 1 (length s))) t)))
  (if (<= (length name) 64) name (string (string/slice name 0 55) "_" (string/slice (native/digest :sha256 name) 0 8))))

(defn mcp-cell-id [name] (keyword "mcp:" name))

# What one tool of a server adds to every request of a :shell session is capped (OMP has no
# cap; its largest built-in tool description is about 3 KB, its largest schema 2 KB).
(def- max-tool-description 16384)
(def- max-tool-schema 65536)

(defn- strings? [x] (and (indexed? x) (all string? x)))

# A server's tool as the model's tool's description and input schema, or an error saying
# why it cannot be one: a provider refuses every request of a session offered a tool whose
# schema is not an object schema. The schema is the server's inputSchema without its
# top-level $schema (OMP's normalizeSchemaForMCP), typed "object" when it has no type (as
# OMP treats it; no inputSchema: one without properties); its properties must be an
# object, its required a list of strings, and the description (else "MCP tool from
# <server>") and the encoded schema within the caps above.
(defn- tool-declaration [server tool]
  (def given (get tool :inputSchema))
  (unless (or (nil? given) (dictionary? given)) (error "its inputSchema is not an object"))
  (def schema (merge {:type "object"} (if given (tabseq [[k v] :pairs given :unless (= k :$schema)] k v) {:properties {}})))
  (unless (= "object" (schema :type)) (errorf "its inputSchema has type %j, not \"object\"" (schema :type)))
  (unless (or (nil? (schema :properties)) (dictionary? (schema :properties))) (error "its inputSchema's properties is not an object"))
  (unless (or (nil? (schema :required)) (strings? (schema :required))) (error "its inputSchema's required is not a list of strings"))
  (def description (if (string? (tool :description)) (tool :description) (string "MCP tool from " server)))
  (when (> (length description) max-tool-description)
    (errorf "its description is %d bytes (at most %d)" (length description) max-tool-description))
  (def size (length (json-encode schema)))
  (when (> size max-tool-schema) (errorf "its inputSchema is %d bytes encoded (at most %d)" size max-tool-schema))
  [description schema])

# A configured server as a cell of the one lifecycle (agent/lifecycle.janet). Starting it
# (when cells load, and on /reload) opens the server and lists its tools; each becomes the
# model tool mcp-tool-name names, with tool-declaration's description and schema. The tool
# runs tool/mcp in the calling session's worker (agent/worker-api.janet), the same path as
# (mcp-call server tool args) in eval: the hosted mcp-call, which a session hosts only with
# :shell access (the tool is offered only there) and the native gate refuses for an
# untrusted turn. Stopping the cell removes its tools; a server that does not open or list
# is the cell's refusal. A tool that tool-declaration refuses, or whose model name is taken
# (two tools' names collide: the one listed first, servers in name order and each server's
# tools in name order, keeps it; OMP's stable winner), is refused alone
# (lifecycle refuse-contribution): /mcp and the cell's refusals show why.
(defn- mcp-cell [mcp name]
  {:id (mcp-cell-id name) :description (string "MCP server " name)
   :start (fn [scope _]
            (def config (config-of mcp name))
            (each tool (sort-by |($ :name) (filter |(string? ($ :name)) (mcp-tools mcp name (config :startup))))
              (try
                (let [[description schema] (tool-declaration name tool)]
                  (contribute-tool scope
                    {:name (mcp-tool-name name (tool :name)) :hosted "mcp-call" :timeout (+ (config :startup) (config :call))
                     :description description :schema schema
                     :worker (string/format "(tool/mcp %j %j args)" name (tool :name))}))
                ([err] (refuse-contribution scope (string "tool " (tool :name) ": " err))))))})

# The cells of the enabled servers, as the loader's last origin (agent/user-cells.janet
# load-cells); a disabled or malformed server is no cell (/mcp shows it).
(defn mcp-cell-sources [mcp]
  (seq [name :in (mcp-server-names mcp) :when (get-in mcp [:servers name :enabled])]
    {:path (string "mcpServers." name) :name name :origin :mcp :load |(mcp-cell mcp name)}))

# /mcp: each configured server, and what the cell registry holds of it: its cell's tools
# and, below them, the tools it refused, or its refusal.
(defn mcp-report [mcp runtime]
  (def names (if mcp (mcp-server-names mcp) []))
  (if (empty? names)
    "No MCP servers configured."
    (string/join
      (seq [name :in names :let [c (get-in mcp [:servers name]) id (mcp-cell-id name)]]
        (def refusals (filter |(= id ($ :id)) (get-in runtime [:loaded :refusals] [])))
        (def refused (find |(not ($ :part)) refusals))
        (def skipped (seq [r :in refusals :when (r :part)] (string "\n    refused " (r :error))))
        (def tools (sort (seq [[n t] :pairs (runtime :tools) :when (= id (t :cell))] n)))
        (string name "  "
                (if (c :invalid)
                  (string "invalid: " (c :invalid))
                  (string (c :kind) "  " (or (c :url) (c :command))
                          (cond (not (c :enabled)) "  (disabled)"
                                refused (string "  refused: " (refused :error))
                                (get-in runtime [:active id])
                                (string "  " (length tools) " tools" (if (empty? tools) "" (string ": " (string/join tools ", ")))
                                        ;skipped)
                                "  (not loaded)")))))
      "\n")))
