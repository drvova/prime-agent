# The MCP client of a session: one connection per configured server, opened
# on first use and reused while the server resolves to the same settings,
# the kept tool catalog, the servers' notifications, and logins.
#
# A session's servers are the settings' `mcpServers` plus the ones a client
# (an ACP editor) supplies for the session, fenced by its owner id:
#   {"name": {"command": "prog", "args": [...], "env": {"VAR": {"env": "NAME"}}}}   stdio
#   {"name": {"url": "https://...", "headers": {...}, "oauth": true}}              streamable HTTP
# with `enabled`, `enabledTools`/`disabledTools`, `startupTimeoutMs` and
# `callTimeoutMs` (milliseconds), and for HTTP `bearerTokenEnvVar`,
# `credentialSource: "static-token"`, `clientId`, `callbackPort`,
# `clientSecret` and `scopes`. A settings entry names variables of the
# session's environment for a stdio server's `env`; a client's entry carries
# literal values. A stdio server starts in the session's directory (or its
# `cwd`) with HOME, PATH and the temp variables of the session's environment
# plus its own, as its own process group, and is killed when the session
# closes. An HTTP server's bearer is a stored credential bound to its
# endpoint (`mcp:<server>` in auth.json, refreshed shortly before it
# expires), or the variable `bearerTokenEnvVar` names.
#
# The catalog (`<agent dir>/mcp-tool-catalog.json`) keeps each server's last
# tool list and instructions under a fingerprint of the settings it was
# listed under, so the next session's kernel defines the server's functions
# and its prompt names them without opening the server.
#
# The service catalog's services are connections too (src/mcp_connections.janet):
# each service with an endpoint, under its id, and each other account its
# connection records name (`acme-2`), opened at the endpoint its verified
# record pins. A user's server owns its name, except a legacy built-in's
# (linear, notion), which its entry can only disable or block. A catalog
# service the user connected (a usable grant or pasted token bound to its
# endpoint, or a public no-login service) is enabled like a declared server.
#
# The kernel reaches the client through the host call "mcp" (src/mcp.janet):
# each reply carries the operation's value or error, the namespace changes
# the calling kernel has not seen and the `[mcp]` lines waiting for the cell.
# The changes are one log for the session, and each kernel (the session's
# and its children's, which share this client) says how much of it it has
# applied, so a server one kernel mounts is defined in every kernel. The
# `[mcp]` lines are one log too, and each kernel says how many of them it has
# printed, so each kernel's cells show every line once and no kernel takes a
# line from another (a child's cell does not swallow its parent's notice).

(import ./std/json :as json)
(import ./std/http :as http)
(import ./std/sha256 :as sha256)
(use ./std/deadline)
(import ./shell :as shell)
(import ./types :as types)
(import ./kernel/processes :as processes)
(import ./auth :as auth)
(import ./mcp :as mcp)
(import ./mcp_oauth :as mcp-oauth)
(import ./mcp_transforms :as transforms)
(import ./mcp_catalog :as mcp-catalog)
(import ./mcp_connections :as connections)

# A stdio server that exits before reading its input leaves a pipe with no
# reader; a write to it must be that server's "closed its connection" error,
# not a SIGPIPE that ends the whole process (as Rust's runtime ignores it).
# A handler, unlike the default action, makes the write fail with EPIPE.
(os/sigaction :pipe (fn [] nil))

(def protocol-version "2025-06-18")
(def default-startup-timeout "Seconds a server has to start and list its tools." 20)
(def default-call-timeout "Seconds one request may take." 60)
(def max-pages "Pages of one listing that are followed." 25)
(def max-searched "Servers a search without a named server opens at most." 8)
(def max-waiting "Resource changes kept for the next cell." 64)
(def max-kept-lines "The [mcp] lines the log keeps for kernels that have not printed them." 256)
(def expiry-skew-ms "A stored token this close to its expiry is refreshed first." 30000)
(def instructions-shown "The most characters of a server's instructions the prompt shows." 2000)
(def catalog-file "mcp-tool-catalog.json")

# ------------------------------------------------------------------
# Failures: a kind (for a search's summary) and a message for the cell.

(def- kind-names
  {:credentials "CredentialsUnavailable" :startup "StartupError" :not-declared "NotDeclared"
   :excluded "Excluded" :timeout "Timeout" :tool "ToolError" :protocol "ProtocolError"
   :invalid "InvalidRequest" :host "HostError" :transform "TransformError"})

(defn- fail [kind & parts] (error @{:mcp-failure kind :message (string ;parts)}))
(defn- failure-kind [err] (when (table? err) (err :mcp-failure)))
(defn- failure-message [err] (if (failure-kind err) (err :message) (string err)))

(defn- ms [secs] (math/round (* 1000 secs)))

(defn- reply-outcome [msg]
  (def e (get msg :error))
  (if (and e (not= e :null))
    (fail :protocol "the MCP server answered with error " (string/format "%j" (get e :code :null)) ": "
          (let [t (get e :message)] (if (string? t) t "no message")))
    (get msg :result :null)))

(defn- server-request-answer
  "The answer to a request a server makes of the client, or nil when `msg` is not one."
  [msg]
  (when (and (dictionary? msg) (string? (msg :method)) (not (nil? (msg :id))) (not= (msg :id) :null))
    (if (= (msg :method) "ping")
      {:jsonrpc "2.0" :id (msg :id) :result {}}
      {:jsonrpc "2.0" :id (msg :id)
       :error {:code -32601 :message (string (msg :method) " is not supported by this client")}})))

(defn- notification? [msg]
  (and (dictionary? msg) (or (nil? (msg :id)) (= (msg :id) :null))))

# ------------------------------------------------------------------
# stdio transport

(def- inherited-env ["HOME" "PATH" "TMPDIR" "TEMP" "TMP" "SystemRoot" "WINDIR"])
(def- stderr-bytes (* 8 1024))
(def- stderr-lines 40)
(def- reason-bytes 1024)

(defn- launch
  "How a stdio server starts: its environment, the values it added (redacted from its stderr), its directory."
  [name config scope]
  (def env @{})
  (each k inherited-env (when-let [v (get-in scope [:env k])] (put env k v)))
  (def declared (config :env))
  (def added @[])
  (when declared
    (unless (dictionary? declared) (fail :invalid "the MCP stdio env must be an object"))
    (eachp [k v] declared
      (def value
        (if (= (config :credentialSource) "acp")
          (if (string? v) v (fail :invalid "an ACP MCP stdio env must contain string values"))
          (let [ref (when (and (dictionary? v) (= 1 (length v))) (get v :env))]
            (unless (string? ref) (fail :invalid "MCP stdio env values must use {\"env\": \"NAME\"} references"))
            (or (get-in scope [:env ref])
                (fail :invalid "the MCP stdio environment reference for '" k "' is unavailable")))))
      (array/push added value)
      (put env (string k) value)))
  {:env (table/to-struct env) :added (tuple/slice added) :cwd (scope :cwd)})

(defn- plain-text
  ```A text as a startup failure shows it: terminal escapes and control
  characters dropped, `private` values redacted, the last lines and bytes.```
  [text private bytes]
  (def out @"")
  (var i 0)
  (def n (length text))
  (while (< i n)
    (def b (text i))
    (++ i)
    (cond
      (= b 27)
      (case (get text i)
        (chr "[") (do (++ i) (while (and (< i n) (not (<= 64 (text i) 126))) (++ i)) (++ i))
        (chr "]") (do (while (and (< i n) (not (index-of (text i) [7 92]))) (++ i)) (++ i)))
      (index-of b [10 13]) (buffer/push out "\n")
      (= b 9) (buffer/push out " ")
      (or (< b 32) (= b 127)) nil
      (buffer/push-byte out b)))
  (var plain (string out))
  (each value private (set plain (string/replace-all value "[REDACTED]" plain)))
  (def lines (filter |(not (empty? $)) (map string/trim (string/split "\n" plain))))
  (def kept (string/join (slice lines (max 0 (- (length lines) stderr-lines))) "\n"))
  (string/slice kept (max 0 (- (length kept) bytes))))

(defn- stdio-transport [name config launch on-notice]
  (def program (config :command))
  (def args (get config :args []))
  (unless (and (string? program) (not (empty? program)) (indexed? args) (all string? args))
    (fail :invalid "MCP server '" name "' requires a command and string args"))
  (def cwd (config :cwd))
  (unless (or (nil? cwd) (string? cwd)) (fail :invalid "MCP server '" name "' cwd must be a string"))
  # Longest first, so a value that contains another is redacted whole.
  (def private (sort-by |(- (length $)) (filter |(>= (length $) 4) [;(launch :added) program ;args ;(if cwd [cwd] [])])))
  (def disclosable (all |(or (empty? $) (>= (length $) 4)) (launch :added)))
  (def dir (or cwd (launch :cwd)))
  (def script (string "cd -- " (shell/sh-quote dir) " && exec "
                      (string/join (map shell/sh-quote [program ;args]) " ")))
  (def setsid (if (os/stat "/usr/bin/setsid") ["/usr/bin/setsid"] []))
  (def proc (try (os/spawn [;setsid "/bin/sh" "-c" script] :e (merge (launch :env) {:in :pipe :out :pipe :err :pipe}))
              ([err] (fail :startup "MCP stdio server '" name "' could not be started: " err))))
  (def pending @{})
  (var next-id 0)
  (var closed false)
  (var ended false)
  (def tail @"")
  (var keeping true)
  (def stderr-done (ev/chan 1))
  (defn gone [] (fail :protocol "MCP server '" name "' closed its connection"))
  (defn send [msg]
    (unless (try (do (ev/write (proc :in) (string (json/encode msg) "\n")) true) ([_] false))
      (gone)))
  # Read stderr to its end, so a chatty server never stalls on a full pipe.
  (ev/go (fn []
           (while (def chunk (try (ev/read (proc :err) 4096) ([_] nil)))
             (when keeping
               (buffer/push tail chunk)
               (when (> (length tail) stderr-bytes)
                 (def cut (- (length tail) stderr-bytes))
                 (buffer/blit tail tail 0 cut)
                 (buffer/popn tail cut))))
           (ev/give stderr-done true))
         nil (ev/chan 1))
  (ev/go
    (fn []
      (def buf @"")
      (forever
        (def chunk (try (ev/read (proc :out) 65536) ([_] nil)))
        (unless chunk (break))
        (buffer/push buf chunk)
        (while (def i (string/find "\n" buf))
          (def line (string/slice buf 0 i))
          (buffer/blit buf buf 0 (inc i))
          (buffer/popn buf (inc i))
          # A line that is not JSON is a server logging to the wrong stream.
          (def msg (try (json/decode line) ([_] nil)))
          (cond
            (not (dictionary? msg)) nil
            (server-request-answer msg) (try (send (server-request-answer msg)) ([_] nil))
            (notification? msg) (on-notice msg)
            (when-let [ch (pending (msg :id))]
              (put pending (msg :id) nil)
              (ev/give ch msg)))))
      (set ended true)
      (each ch pending (ev/give ch :gone))
      (table/clear pending))
    nil (ev/chan 1))
  @{:request
    (fn [method params limit]
      (def id (++ next-id))
      (def ch (ev/chan 1))
      (put pending id ch)
      (when ended (put pending id nil) (gone))
      (send {:jsonrpc "2.0" :id id :method method :params params})
      (def r (within limit |(ev/take ch)))
      (put pending id nil)
      (cond
        (= r :timed-out)
        (do
          (unless (= method "initialize")
            (try (send {:jsonrpc "2.0" :method "notifications/cancelled"
                        :params {:requestId id :reason "the caller stopped waiting"}})
              ([_] nil)))
          (fail :timeout "MCP server '" name "' did not answer " method " within " (ms limit) " ms"))
        (= r :gone) (gone)
        (reply-outcome r)))
    :notify (fn [method limit] (send {:jsonrpc "2.0" :method method}))
    :closed? (fn [] ended)
    :started (fn [] (set keeping false) (buffer/clear tail))
    :startup-failure
    (fn [cause]
      # A server that has just died may not have been read to its end yet.
      (within 0.25 |(ev/take stderr-done))
      (def [reason output] (if disclosable
                             [(plain-text cause private reason-bytes) (plain-text tail private stderr-bytes)]
                             ["details omitted for safe redaction" ""]))
      (fail :startup "MCP stdio server '" name "' failed during startup (" reason ")."
            (if (empty? output) "" (string " Stderr tail:\n" output))))
    :close
    (fn []
      (unless closed
        (set closed true)
        (try (ev/close (proc :in)) ([_] nil))
        # The server leads its own process group (setsid): signal the group.
        (processes/signal-group (proc :pid) "KILL")
        (try (os/proc-kill proc) ([_] nil))
        (try (os/proc-wait proc) ([_] nil))))
    :pid (proc :pid)})

# ------------------------------------------------------------------
# Streamable HTTP transport: one POST per message, answered with a JSON body
# or an event stream that carries the reply. Redirects are not followed.

(defn- http-transport [name config bearer on-notice open log]
  (def url (config :url))
  (unless (and (string? url) (not (empty? url))) (fail :invalid "MCP server '" name "' requires a URL"))
  (def configured (config :headers))
  (unless (or (nil? configured) (dictionary? configured))
    (fail :invalid "MCP server '" name "' headers must be an object"))
  (def headers @{})
  (eachp [k v] (or configured {})
    (unless (string? v) (fail :invalid "MCP server '" name "' has a malformed HTTP header '" k "'"))
    (put headers (string k) v))
  # The bearer goes in last: a configured Authorization never wins.
  (when bearer
    (each k (keys headers) (when (= (string/ascii-lower k) "authorization") (put headers k nil)))
    (put headers "Authorization" (string "Bearer " bearer)))
  (var session nil)
  (var protocol nil)
  (var next-id 0)
  (var ended false)
  (defn post [msg &opt method]
    (open (or method "POST") url
          {:headers (merge headers {"Accept" "application/json, text/event-stream"}
                           (if msg {"Content-Type" "application/json"} {})
                           (if session {"Mcp-Session-Id" session} {})
                           (if protocol {"MCP-Protocol-Version" protocol} {}))
           :body (when msg (json/encode msg))}))
  (defn courtesy
    "Send `msg` without waiting on it: a server that cannot take it carries on."
    [msg]
    (ev/go (fn []
             (def r (within 2 (fn [] (def res (post msg)) ((res :close)) true)))
             (unless (= r true) (log :debug "mcp: a courtesy message was not delivered" {:server name})))
           nil (ev/chan 1)))
  (defn exchange [id method params]
    (def res (try (post {:jsonrpc "2.0" :id id :method method :params params})
               ([err] (fail :protocol "MCP server '" name "' could not be reached: " err))))
    (defer ((res :close))
      (def status (res :status))
      (when (index-of status [401 403])
        (fail :credentials "MCP server '" name "' refused the credentials (HTTP " status "). Ask the user to connect it (/mcp login " name ")."))
      (when (and (= status 404) session)
        (set ended true)
        (fail :protocol "MCP server '" name "' ended the session; call again to reconnect"))
      (unless (<= 200 status 299) (fail :protocol "MCP server '" name "' answered HTTP " status))
      (when-let [sid (get-in res [:headers "mcp-session-id"])] (set session sid))
      # The reply among a response's messages; a request the server makes on the way is answered.
      (defn settle [messages]
        (var reply nil)
        (each msg messages
          (cond
            (not (dictionary? msg)) nil
            (server-request-answer msg) (courtesy (server-request-answer msg))
            (notification? msg) (on-notice msg)
            (= (msg :id) id) (set reply @[(reply-outcome msg)])))
        reply)
      (if (string/find "text/event-stream" (get-in res [:headers "content-type"] ""))
        (do
          (def buf @"")
          (def data @"")
          (var reply nil)
          (var open-stream true)
          (while (and open-stream (nil? reply))
            (def chunk ((res :next-chunk)))
            (if (nil? chunk)
              (set open-stream false)
              (buffer/push buf chunk))
            (var i (string/find "\n" buf))
            (while (and i (nil? reply))
              (def line (string/trimr (string/slice buf 0 i) "\r"))
              (buffer/blit buf buf 0 (inc i))
              (buffer/popn buf (inc i))
              (cond
                (string/has-prefix? "data:" line)
                (let [rest (string/slice line 5)]
                  (unless (empty? data) (buffer/push data "\n"))
                  (buffer/push data (if (string/has-prefix? " " rest) (string/slice rest 1) rest)))
                (empty? line)
                (let [event (try (json/decode data) ([_] nil))]
                  (buffer/clear data)
                  # An event that is not JSON (a keep-alive) is skipped.
                  (when event (set reply (settle [event])))))
              (set i (string/find "\n" buf))))
          (if reply (first reply)
            (fail :protocol "MCP server '" name "' ended its stream before replying to " method)))
        (let [body (string (http/read-all (res :next-chunk)))
              v (try (json/decode body) ([_] nil))
              reply (settle (if (indexed? v) v [v]))]
          (if reply (first reply) (fail :protocol "MCP server '" name "' sent no reply to " method))))))
  @{:request
    (fn [method params limit]
      (def id (++ next-id))
      (def r (within limit |(exchange id method params)))
      (when (= r :timed-out)
        (unless (= method "initialize")
          (courtesy {:jsonrpc "2.0" :method "notifications/cancelled"
                     :params {:requestId id :reason "the caller stopped waiting"}}))
        (fail :timeout "MCP server '" name "' did not answer " method " within " (ms limit) " ms"))
      r)
    :notify
    (fn [method limit]
      (def r (within limit (fn [] (def res (post {:jsonrpc "2.0" :method method})) ((res :close)) true)))
      (when (= r :timed-out) (fail :timeout "MCP server '" name "' did not take " method " within " (ms limit) " ms")))
    :negotiated (fn [version] (when (string? version) (set protocol version)))
    :closed? (fn [] ended)
    :close
    (fn []
      (unless ended
        (set ended true)
        # The session is released; a server that cannot take it lets it expire.
        (when session
          (def r (within 2 (fn [] (def res (post nil "DELETE")) ((res :close)) true)))
          (unless (= r true) (log :debug "mcp: the session was not released" {:server name})))))})

# ------------------------------------------------------------------
# The catalog

(defn catalog-path "Where an agent dir keeps the MCP tool catalog." [dir] (string dir "/" catalog-file))

(defn read-catalog
  ```Every server's kept entry in agent dir `dir`, by server name:
  {:fingerprint :tools :instructions}. An unreadable catalog is empty.```
  [dir]
  (def path (catalog-path dir))
  (def doc (when (os/stat path) (try (json/decode (slurp path)) ([_] nil))))
  (def servers (get doc :servers))
  (if (dictionary? servers)
    (tabseq [[k v] :pairs servers :when (dictionary? v)]
      (string k) {:fingerprint (v :fingerprint) :tools (tuple/slice (get v :tools [])) :instructions (v :instructions)})
    @{}))

(defn record-catalog
  ```Keep `entry` as `server`'s, replacing what was kept; whether it changed.
  The file is replaced atomically.```
  [dir server entry]
  (def all (read-catalog dir))
  (if (deep= (all server) entry)
    false
    (do
      (put all server entry)
      (def path (catalog-path dir))
      (def tmp (string path ".tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
      (spit tmp (json/encode {:servers all}))
      (os/rename tmp path)
      true)))

# ------------------------------------------------------------------
# The manager

(defn- named-servers [servers]
  (table/to-struct (tabseq [[k v] :pairs (or servers {})] (string k) v)))

(defn manager
  ```An MCP client for a session `scope` over `servers` (the settings' map).
  Options: :agent-dir (the catalog and auth.json; none keeps nothing),
  :open (fn [method url opts] -> std/http `open`'s response: every HTTP
  request goes through it), :login-ui (fn [server url]: show the user a
  login's authorization URL; without it a login is unavailable) and
  :refresh (fn [server config stored] -> credential, refreshing a stored
  OAuth credential; mcp_oauth's by default), :read-servers (fn [] ->
  the settings' map now: a reload reads it again), :pool (the shared stdio
  servers' table its embedder gives every session's manager; without one
  the manager shares with no other).```
  [scope servers &named agent-dir open login-ui refresh read-servers pool]
  (def open (or open (fn [method url opts]
                       (http/open method url (merge opts {:proxy (http/proxy-for (scope :env) (http/parse-url url))})))))
  (def kept (if agent-dir (read-catalog agent-dir) @{}))
  @{:scope scope :specs (named-servers servers) :client-specs @{} :client-owner nil :pool (or pool @{})
    :agent-dir agent-dir :open open :login-ui login-ui :read-servers read-servers
    :refresh (or refresh (fn [server config stored]
                           (mcp-oauth/refresh open {:server server :label server :url (config :url)
                                                    :client-id (config :clientId) :client-secret (config :clientSecret)}
                                              stored)))
    :conns @{} :locks @{} :errors @{}
    # The transports of the servers still starting.
    :starting @{}
    # Per server waiting on a login: the channel a pasted code goes to.
    :pastes @{}
    # Per server: the tools its namespace was last defined from.
    :defined @{}
    :kept kept
    # Every namespace change, in order: [server :define tools] or [server :remove].
    :changes @[]
    # The [mcp] lines; :lines-base counts the ones dropped from its front.
    :lines @[] :lines-base 0
    :updates @{:subscribed @{} :waiting @{} :queued 0 :dropped 0 :stale @{}}})


(defn- log [m level text data] (types/scope-log (m :scope) level text data))

(def- reserved-ids (tabseq [e :in mcp-catalog/builtins :when (e :legacyBuiltin)] (e :server) true))

(defn- auth-file [m] (when (m :agent-dir) (string (m :agent-dir) "/auth.json")))

(defn- credentials [m] (if-let [path (auth-file m)] (auth/load path) {}))

(defn- catalog
  ```The service catalog as this session resolves it, kept until a reload,
  login, logout or install: {:resolved (mcp_catalog `resolve`)
  :integrations (mcp_connections `integrations`)}.```
  [m]
  (or (m :catalog)
      (let [resolved (mcp-catalog/resolve (m :agent-dir) (get-in m [:scope :env] {}))
            state {:resolved resolved
                   :integrations (connections/integrations (resolved :services) (resolved :records) (m :specs))}]
        (put m :catalog state)
        state)))

(defn- spec-of
  ```What `name` is declared as: a client's server, else a legacy built-in's
  catalog connection, else the user's server, else a catalog connection;
  a blocked catalog connection is none.```
  [m name]
  (defn integration [] (when-let [i (get-in (catalog m) [:integrations name])] (unless (i :blocked) (i :config))))
  (or (get-in m [:client-specs name])
      (if (reserved-ids name)
        (integration)
        (or (get-in m [:specs name]) (integration)))))

(defn- server-config
  "What `name` resolves to: its configuration with its :type, or the failure that says why not."
  [m name]
  (def spec (spec-of m name))
  (when (or (not (dictionary? spec)) (empty? spec))
    (fail :not-declared "MCP server '" name "' is not declared in the user's settings"))
  (when (= (spec :enabled) false) (fail :excluded "MCP server '" name "' is disabled"))
  (merge {:type (if (spec :url) "http" "stdio")} spec))

(defn- current-kept
  ```The catalog's entries still current: each server's whose settings are
  the ones it was listed under (a changed configuration lists it again).```
  [m]
  (tabseq [[name entry] :pairs (m :kept)
           :let [[ok config] (protect (server-config m name))]
           :when (and ok (= (entry :fingerprint) (sha256/digest (json/encode config))))]
    name entry))

(defn kept
  ```The namespaces the session's kernel defines as it starts, from the
  catalog's current entries: the first changes of the manager's log,
  [[server :define tools] ...]. Called once, on a manager no call has used.```
  [m]
  (def entries (current-kept m))
  (each name (sort (keys entries))
    (def tools ((entries name) :tools))
    (put (m :defined) name tools)
    (array/push (m :changes) [name :define tools]))
  (tuple/slice (m :changes)))

(defn- stored-credential [m name url]
  (when-let [path (auth-file m)
             c (get (auth/load path) (string "mcp:" name))]
    (when (and (dictionary? c) (= (get c "endpoint") url)) c)))

(defn- unavailable [name]
  (fail :credentials "MCP credentials for '" name "' are not available. Ask the user to connect it (/mcp login "
        name "); do not ask them to set environment variables."))

(defn- resolve-settings
  ```What `name` resolves to right now: its configuration and, for an HTTP
  server, the bearer it is sent (a stored token about to expire is refreshed
  first); for a stdio server, its launch.```
  [m name]
  (def config (server-config m name))
  (def scope (m :scope))
  (cond
    (= (config :type) "stdio") {:config config :launch (launch name config scope)}
    (not= (config :type) "http") {:config config}
    # A client's server carries its own headers.
    (= (config :credentialSource) "acp") {:config config}
    (= (config :credentialSource) "static-token")
    # A pasted token is a literal: it has no refresh, and is never a variable name.
    (let [bearer (string/trim (string (get (stored-credential m name (config :url)) "bearer" "")))]
      (if (empty? bearer) (unavailable name) {:config config :bearer bearer}))
    (let [variable (config :bearerTokenEnvVar)
          from-env (string/trim (string (if variable (get-in scope [:env variable] "") "")))
          bearer
          (if (and (config :oauth) (empty? from-env))
            (let [stored (stored-credential m name (config :url))
                  expires (get stored "expires")
                  now (math/floor (* 1000 (os/time)))
                  stored (if (and (number? expires) (<= expires (+ now expiry-skew-ms)))
                           (let [[ok fresh] (protect ((m :refresh) name config stored))]
                             (unless ok
                               (log m :warn "mcp: a credential refresh failed" {:server name :error (string fresh)})
                               (fail :host "could not refresh the MCP credentials for '" name "'"))
                             (auth/set-credential (auth-file m) (string "mcp:" name) fresh)
                             fresh)
                           stored)]
              (string/trim (string (or (get stored "access") (get stored "key") ""))))
            from-env)]
      (when (and (empty? bearer) (or (config :oauth) variable)) (unavailable name))
      {:config config :bearer (unless (empty? bearer) bearer)})))

# --- Notifications and the lines they leave for the next cell

# List a server's tools again (defined with the connections below).
(var- relist nil)

(defn- hear [m server msg]
  (def u (m :updates))
  (def full (>= (u :queued) max-waiting))
  (defn waiting [] (or (get-in u [:waiting server])
                       (let [w @{:resources @{} :listed false}] (put (u :waiting) server w) w)))
  (case (msg :method)
    "notifications/resources/updated"
    (let [uri (get-in msg [:params :uri])]
      (when (and (string? uri) (get-in u [:subscribed server uri])
                 (not (get-in u [:waiting server :resources uri])))
        (if full (update u :dropped inc)
          (do (update u :queued inc) (put ((waiting) :resources) uri true)))))
    "notifications/resources/list_changed"
    (unless (get-in u [:waiting server :listed])
      (if full (update u :dropped inc)
        (do (update u :queued inc) (put (waiting) :listed true))))
    # Listed again in the background, so the next cell is told of the change.
    "notifications/tools/list_changed"
    (do (put (u :stale) server true)
      (ev/go (fn [] (try (relist m server)
                         ([err] (log m :warn "mcp: a relist failed" {:server server :error (failure-message err)}))))
             nil (ev/chan 1)))
    nil))

(defn- update-lines [m]
  (def u (m :updates))
  (def out @[])
  (each server (sort (keys (u :waiting)))
    (def w (get-in u [:waiting server]))
    (each uri (sort (keys (w :resources)))
      (array/push out (string/format "[mcp] %s: resource %s changed; read it again with (mcp-list %j :kind \"resources\" :uri %j)\n"
                                     server uri server uri)))
    (when (w :listed)
      (array/push out (string/format "[mcp] %s: its resource list changed; (mcp-list %j :kind \"resources\") lists it\n" server server))))
  (when (pos? (u :dropped))
    (array/push out (string/format "[mcp] %d more resource changes were not kept; read the resources you subscribed to again\n" (u :dropped))))
  (table/clear (u :waiting))
  (put u :queued 0)
  (put u :dropped 0)
  out)

# --- Namespaces

(defn- define-namespace [m server tools]
  (def before (get-in m [:defined server]))
  (unless (deep= before tools)
    (def fs (mcp/functions server tools))
    (unless (empty? fs)
      (def forms (string/join (mcp/listed server fs mcp/call-form) ", "))
      (array/push (m :lines)
                  (if before
                    (string "[mcp] " server " changed its tools; from the next cell its functions are: " forms "\n")
                    (string "[mcp] " server " is mounted: call its tools as functions from the next cell: " forms "\n"))))
    (put (m :defined) server tools)
    (array/push (m :changes) [server :define tools])))

(defn- retire-namespace [m server]
  (when (get-in m [:defined server])
    (put (m :defined) server nil)
    (array/push (m :lines) (string "[mcp] " server " is no longer configured: its functions now raise\n"))
    (array/push (m :changes) [server :remove])))

# --- Connections

(defn- allows? [config tool]
  (defn listed [k] (when (indexed? (config k)) (truthy? (index-of tool (config k)))))
  (and (not= false (listed :enabledTools)) (not (listed :disabledTools))))

(defn- tools-of "The tools a connection's settings let be seen and called." [conn]
  (filter |(allows? (get-in conn [:settings :config]) ($ :name)) (conn :tools)))

(defn- described [listed]
  # Each tool as {:name :description :inputSchema}; one listed twice keeps its last listing.
  (def out @[])
  (each t listed
    (when-let [name (and (dictionary? t) (string? (t :name)) (t :name))]
      (def entry {:name name :description (let [d (t :description)] (if (string? d) d ""))
                  :inputSchema (let [s (t :inputSchema)] (if (dictionary? s) s {}))})
      (if-let [i (find-index |(= ($ :name) name) out)] (put out i entry) (array/push out entry))))
  out)

(defn- request [conn method params]
  (((conn :transport) :request) method params (conn :call-timeout)))

(defn- list-all
  "Every entry of a paginated listing, following the server's cursors; never a partial one."
  [conn method key]
  (def server (conn :server))
  (def entries @[])
  (def followed @{})
  (var cursor nil)
  (var done false)
  (for _ 0 max-pages
    (unless done
      (def page (request conn method (if cursor {:cursor cursor} {})))
      (def found (get page key))
      (when (indexed? found) (array/concat entries found))
      (def next (get page :nextCursor))
      (if (or (nil? next) (= next :null))
        (set done true)
        (do
          (unless (and (string? next) (not (empty? next)))
            (fail :protocol "MCP server '" server "' returned a malformed pagination cursor for " method))
          (when (followed next) (fail :protocol "MCP server '" server "' repeated a pagination cursor for " method))
          (put followed next true)
          (set cursor next)))))
  (unless done (fail :protocol "MCP server '" server "' paginated beyond the pages that are followed for " method))
  entries)

(defn- open-connection [m name settings on-notice]
  (def config (settings :config))
  (defn seconds [key default]
    (def v (config key))
    (cond
      (or (nil? v) (= v :null)) default
      (and (number? v) (pos? v)) (/ v 1000)
      (fail :invalid "MCP server '" name "' " key " must be positive milliseconds")))
  (def startup (seconds :startupTimeoutMs default-startup-timeout))
  (def call-timeout (seconds :callTimeoutMs default-call-timeout))
  (def [valid result-transforms] (protect (transforms/configured name config)))
  (unless valid (fail :invalid result-transforms))
  (def t (if (= (config :type) "http")
           (http-transport name config (settings :bearer) on-notice (m :open) |(log m $0 $1 $2))
           (stdio-transport name config (settings :launch) on-notice)))
  (def conn @{:server name :settings settings :transport t :call-timeout call-timeout :tools @[]
              :transforms result-transforms})
  # A session that closes while the server starts stops it at once (close).
  (put (m :starting) t true)
  (def [done r] (protect (within startup
                 (fn []
                   (def hello (request conn "initialize"
                                       {:protocolVersion protocol-version :capabilities {}
                                        :clientInfo {:name "prime-agent" :version "0"}}))
                   (put conn :subscribable (= true (get-in hello [:capabilities :resources :subscribe])))
                   (put conn :instructions (let [i (get hello :instructions)] (when (string? i) i)))
                   (when-let [negotiated (t :negotiated)] (negotiated (get hello :protocolVersion)))
                   ((t :notify) "notifications/initialized" call-timeout)
                   (described (list-all conn "tools/list" :tools))))))
  (put (m :starting) t nil)
  (def [ok listed]
    (cond
      (not done) [false r]
      (= r :timed-out)
      [false @{:mcp-failure :timeout :message (string "MCP server '" name "' did not finish starting within " (ms startup) " ms")}]
      [true r]))
  (if ok
    (do (when-let [started (t :started)] (started)) (put conn :tools listed) conn)
    (do
      (def failure (if (t :startup-failure)
                     (try ((t :startup-failure) (failure-message listed)) ([err] err))
                     listed))
      ((t :close))
      (error failure))))

# --- The process's shared stdio servers (pool.rs)
#
# Sessions that resolve a stdio server to the same configuration and launch
# (its environment and directory) hold one running server between them. A
# shared connection keeps its holders (managers) and each one's notice
# handler: what the server says reaches every holder, and each keeps what
# concerns it (a resource update only a manager subscribed to it). A resource
# subscription reaches the server from its first subscriber and ends with its
# last. The server is closed when its last holder lets it go; one that died
# is held by no new session, whose open starts a fresh one. An HTTP server, a
# client's (ACP) server and an entry with `"shared": false` are never shared.

#
# The pool is the manager's :pool, a table its embedder (the runtime) gives
# every session's manager: per key, @{:lock (one-slot channel) :conn the
# open shared connection}. It is never module state: a kernel thread's start
# copies what the module cache reaches, and a live server's fibers cannot be.

(defn- one-slot-lock [] (def l (ev/chan 1)) (ev/give l true) l)

(defn- hold-connection
  ```Manager `m`'s connection to `name` as `settings` resolve it: its own,
  or a hold on the shared server of the same configuration and launch
  (joined while it runs, else started).```
  [m name settings]
  (def config (settings :config))
  (def on-notice |(hear m name $))
  (if (or (nil? (settings :launch)) (= (config :credentialSource) "acp") (= (config :shared) false))
    (open-connection m name settings on-notice)
    (let [key (sha256/digest (json/encode {:server name :config config :launch (settings :launch)}))
          pool (m :pool)
          entry (or (pool key) (let [e @{:lock (one-slot-lock)}] (put pool key e) e))]
      (ev/take (entry :lock))
      (defer (ev/give (entry :lock) true)
        (def running (entry :conn))
        (if (and running (not (((running :transport) :closed?))))
          (do (put (running :holders) m on-notice) running)
          (let [holders @{m on-notice}
                c (open-connection m name settings (fn [msg] (each heard (values holders) (heard msg))))]
            (put c :holders holders)
            (put c :subscribers @{})
            (put c :pool-key key)
            (put entry :conn c)
            c))))))

(defn- release-connection
  "Manager `m` lets `conn` go: its own is closed; a shared one ends with its last holder."
  [m conn]
  (if-let [holders (conn :holders)]
    (do
      (put holders m nil)
      (eachp [uri subscribed] (conn :subscribers)
        (put subscribed m nil)
        (when (empty? subscribed) (put (conn :subscribers) uri nil)))
      (when (empty? holders)
        (when (= conn (get-in m [:pool (conn :pool-key) :conn])) (put (m :pool) (conn :pool-key) nil))
        (((conn :transport) :close))))
    (((conn :transport) :close))))

(defn- close-server [m name]
  (when-let [conn (get-in m [:conns name])]
    (put (m :conns) name nil)
    (release-connection m conn)))

(defn- connect
  ```The open connection to `name`: reused while the server resolves to the
  settings it was opened with, else opened again. A server that said its
  tools changed lists them again first. A listing defines the server's
  namespace and is kept in the catalog.```
  [m name]
  (def settings (try (resolve-settings m name)
                  ([err] (put (m :errors) name (failure-message err)) (error err))))
  (def held (get-in m [:conns name]))
  (def serves (and held (not (((held :transport) :closed?))) (deep= (held :settings) settings)))
  (def listed
    (cond
      (and serves (get-in m [:updates :stale name]))
      (do
        (put (get-in m [:updates :stale]) name nil)
        (def [ok r] (protect (described (list-all held "tools/list" :tools))))
        (unless ok (close-server m name) (error r))
        (put held :tools r)
        (tools-of held))
      serves nil
      (do
        (close-server m name)
        # A server opened again forgot its subscriptions.
        (put (get-in m [:updates :subscribed]) name nil)
        (put (get-in m [:updates :stale]) name nil)
        (when (m :closed) (fail :host "the session's MCP client is closed"))
        (def [ok c] (protect (hold-connection m name settings)))
        (put (m :errors) name (unless ok (failure-message c)))
        (unless ok (error c))
        # A session closed while the server started does not keep it.
        (when (m :closed) (release-connection m c) (fail :host "the session's MCP client is closed"))
        (put (m :conns) name c)
        (tools-of c))))
  (def conn (get-in m [:conns name]))
  (when listed
    (def tools (tuple/slice listed))
    (define-namespace m name tools)
    (when-let [dir (m :agent-dir)]
      (def entry {:fingerprint (sha256/digest (json/encode (settings :config))) :tools tools
                  :instructions (conn :instructions)})
      (put (m :kept) name entry)
      (try (record-catalog dir name entry)
        ([err] (log m :warn "mcp: the tool catalog was not saved" {:error (string err)})))))
  conn)

(defn- with-server
  ```Run (f conn) on `name`'s open connection: a session's calls to one
  server run one at a time. The lock is a one-slot channel holding its
  token, which parks the fibers that wait on it (an `ev/lock` is a thread
  mutex: fibers of one thread all pass it). A waiter takes the token: one
  cancelled while it waits (a timed-out `within`) takes nothing, where a
  cancelled `ev/give` would still leave its item and hold the lock for good.```
  [m name f]
  (def lock (or (get-in m [:locks name])
                (let [l (ev/chan 1)] (ev/give l true) (put (m :locks) name l) l)))
  (ev/take lock)
  (defer (ev/give lock true) (f (connect m name))))

(set relist (fn [m server] (with-server m server tools-of)))

(defn- tool-of [conn tool]
  (def d (find |(= ($ :name) tool) (conn :tools)))
  (unless d (fail :not-declared "MCP server '" (conn :server) "' has no tool '" tool "'"))
  (unless (allows? (get-in conn [:settings :config]) tool)
    (fail :excluded "MCP tool '" tool "' is disabled for server '" (conn :server) "'"))
  d)

(def- open-schema-keywords
  [:patternProperties :unevaluatedProperties :propertyNames :dependentSchemas :allOf :anyOf :oneOf :if :$ref])

(defn- call-tool
  ```Call `tool` and return its structured content when it has any, else its
  text, else its content blocks, reshaped by the server's result transforms
  unless `raw` asks for it as returned. A schema that lists its properties
  and opens no other door is the whole of what the tool reads: an argument
  outside it is refused before the call is sent.```
  [conn tool arguments raw]
  (def schema ((tool-of conn tool) :inputSchema))
  (def props (schema :properties))
  (def extra (schema :additionalProperties))
  (def closed (and (dictionary? props)
                   (cond
                     (= extra false) true
                     (nil? extra) (and (not (empty? props)) (all |(nil? (schema $)) open-schema-keywords))
                     false)))
  (when closed
    (def accepted (sort (map string (keys props))))
    (eachk k arguments
      (unless (index-of (string k) accepted)
        (fail :invalid (mcp/undeclared tool "argument" |(string/format "%j" $) (string k) accepted)))))
  (def r (request conn "tools/call" {:name tool :arguments arguments}))
  (def content (get r :content))
  (def texts (if (indexed? content) (filter string? (map |(get $ :text) (filter dictionary? content))) []))
  (def text (unless (empty? texts) (string/join texts "\n")))
  (when (= true (get r :isError)) (fail :tool (or text "the MCP tool returned an error")))
  (def structured (get r :structuredContent))
  (def returned
    (cond
      (and structured (not= structured :null)) structured
      text text
      (and (indexed? content) (not (empty? content))) content
      r))
  (if (or raw (empty? (conn :transforms)))
    returned
    (let [[ok v] (protect (transforms/apply-transforms (conn :transforms) returned))]
      (if ok v (fail :transform "MCP server '" (conn :server) "' tool '" tool "': result transform " v)))))

(defn- named [payload key]
  (def v (get payload key))
  (unless (and (string? v) (not (empty? (string/trim v))))
    (fail :invalid (string/replace "-" "_" (string key)) " must be a non-empty string"))
  v)

(defn- bounded [payload key maximum]
  (def v (get payload key))
  (unless (and (int? v) (<= 1 v maximum))
    (fail :invalid (string/replace "-" "_" (string key)) " must be an integer between 1 and " maximum))
  v)

(defn- matching [conn needle limit]
  (take limit
        (seq [t :in (tools-of conn)
              :when (some |(string/find needle (string/ascii-lower (string (t $)))) [:name :description])]
          {:connectionId (conn :server) :name (t :name) :description (t :description)})))

(defn- enabled-servers
  "Configured servers not disabled and the catalog connections the user connected, sorted."
  [m]
  (def stored (credentials m))
  (def connected (seq [[name i] :pairs (get (catalog m) :integrations)
                       :when (and (connections/generic-name? name) (not (get-in i [:service :legacyBuiltin]))
                                  (nil? (get-in m [:specs name])) (connections/authed? i stored))]
                   name))
  (sort (filter |(not= false (get (spec-of m $) :enabled))
                (distinct [;(filter |(not (reserved-ids $)) (keys (m :specs))) ;(keys (m :client-specs)) ;connected]))))

(def- search-summaries
  {:credentials "credentials for this connection are not available; the user must connect it"
   :startup "the MCP server failed during startup" :not-declared "the connection is not declared"
   :excluded "settings exclude this connection" :timeout "opening the connection timed out"})

(defn- begin-login [m server]
  (def ui (m :login-ui))
  (if-not ui
    {:status "unavailable"
     :message (string "this run cannot show a login: ask the user to run /mcp login " server " in Prime Agent")}
    (let [config (server-config m server)]
      (unless (and (= (config :type) "http") (config :oauth))
        (errorf "MCP server '%s' does not sign in with OAuth" server))
      (unless (auth-file m) (errorf "no agent dir keeps the credentials of '%s'" server))
      (when (get-in m [:pastes server]) (errorf "a login to '%s' is already waiting" server))
      # What the user pastes (the redirect URL from a browser elsewhere) arrives here.
      (def paste (ev/chan 1))
      (put (m :pastes) server paste)
      (def credential
        (defer (put (m :pastes) server nil)
          (mcp-oauth/login (m :open)
                           {:server server :label server :url (config :url)
                            :client-id (config :clientId) :callback-port (config :callbackPort)
                            :client-secret (config :clientSecret) :scopes (config :scopes)}
                           {:progress |(log m :info "mcp: login" {:server server :step $})
                            :auth |(ui server $) :manual paste})))
      (auth/set-credential (auth-file m) (string "mcp:" server) credential)
      {:status "logged_in"})))

(defn- plugin-cards
  "The service catalog's cards for this session: its servers, credentials and PATH."
  [m]
  (def scope (m :scope))
  (mcp-catalog/cards ((catalog m) :resolved)
                     (merge (m :specs) (m :client-specs))
                     (credentials m)
                     (get scope :env {})
                     (fn [program]
                       (some |(= :file (os/stat (string $ "/" program) :mode))
                             (string/split ":" (get-in scope [:env "PATH"] ""))))))

(defn- dispatch [m operation payload]
  (defn listing [method key] (with-server m (named payload :server) |(list-all $ method key)))
  (case operation
    "list_tools" (with-server m (named payload :server) |(tuple/slice (tools-of $)))
    "describe_tool" (let [tool (named payload :tool)] (with-server m (named payload :server) |(tool-of $ tool)))
    "call_tool"
    (let [tool (named payload :tool) arguments (get payload :arguments {})]
      (with-server m (named payload :server) |(call-tool $ tool arguments (payload :raw))))
    "list_resources" (listing "resources/list" :resources)
    "list_resource_templates" (listing "resources/templates/list" :resourceTemplates)
    "list_prompts" (listing "prompts/list" :prompts)
    "read_resource"
    (let [uri (named payload :uri)] (with-server m (named payload :server) |(request $ "resources/read" {:uri uri})))
    # Subscribed before it is read, so no update falls between.
    "subscribe_resource"
    (let [server (named payload :server) uri (named payload :uri)]
      (with-server m server
                   (fn [conn]
                     (unless (conn :subscribable) (fail :invalid "MCP server '" server "' offers no resource subscriptions"))
                     # A shared server is asked once, by the resource's first subscriber.
                     (if-let [shared (conn :subscribers)]
                       (let [holders (or (shared uri) (let [t @{}] (put shared uri t) t))
                             first-one (empty? holders)]
                         (put holders m true)
                         (when first-one
                           (def [ok err] (protect (request conn "resources/subscribe" {:uri uri})))
                           (unless ok (put holders m nil) (error err))))
                       (request conn "resources/subscribe" {:uri uri}))
                     (def subscribed (get-in m [:updates :subscribed]))
                     (unless (subscribed server) (put subscribed server @{}))
                     (put (subscribed server) uri true)
                     (request conn "resources/read" {:uri uri}))))
    "unsubscribe_resource"
    (let [server (named payload :server) uri (named payload :uri)]
      (when-let [uris (get-in m [:updates :subscribed server])] (put uris uri nil))
      (with-server m server
                   (fn [conn]
                     (unless (conn :subscribable) (fail :invalid "MCP server '" server "' offers no resource subscriptions"))
                     # A shared server's subscription ends with its last subscriber.
                     (if-let [holders (get-in conn [:subscribers uri])]
                       (do
                         (put holders m nil)
                         (when (empty? holders)
                           (put (conn :subscribers) uri nil)
                           (request conn "resources/unsubscribe" {:uri uri})))
                       (unless (conn :subscribers) (request conn "resources/unsubscribe" {:uri uri})))
                     nil)))
    "get_prompt"
    (let [name (named payload :name)]
      (with-server m (named payload :server)
                   |(request $ "prompts/get" {:name name :arguments (get payload :arguments {})})))
    "search_tools"
    (let [needle (string/ascii-lower (string/trim (named payload :query)))
          limit (bounded payload :limit 50)]
      (if-let [server (payload :server)]
        (let [tools (with-server m server |(matching $ needle limit))]
          {:truncated (>= (length tools) limit) :tools tools :searched [server] :unavailable []})
        (let [servers (enabled-servers m) tools @[] searched @[] unavailable @[]]
          (each server (take max-searched servers)
            (def [ok r] (protect (with-server m server |(matching $ needle (- limit (length tools))))))
            (if ok
              (do (array/concat tools r) (array/push searched server))
              (let [kind (failure-kind r)]
                (array/push unavailable
                            {:connectionId server
                             :error (string (get kind-names kind "HostError") ": "
                                            (get search-summaries kind "the connection could not be opened or searched"))}))))
          {:truncated (or (>= (length tools) limit) (> (length servers) max-searched))
           :tools (tuple/slice tools) :searched (tuple/slice searched) :unavailable (tuple/slice unavailable)})))
    "list_plugins"
    (let [status (payload :connection-status)]
      (unless (index-of status [nil "connected" "not_connected"])
        (fail :invalid "connection_status must be \"connected\" or \"not_connected\""))
      (mcp-catalog/page (plugin-cards m) status (payload :cursor) (bounded payload :limit 200)))
    "search_plugins"
    {:plugins (mcp-catalog/search (plugin-cards m) (named payload :query) (bounded payload :limit 50))}
    "list_connections"
    (let [catalog-rows (mcp-catalog/connection-rows ((catalog m) :resolved) (m :specs) (credentials m))
          listed (tabseq [r :in catalog-rows] (r :connectionId) true)]
      (sort-by |($ :connectionId)
               (array/concat
                 (seq [r :in catalog-rows] (merge r {:error (get-in m [:errors (r :connectionId)])}))
                 (seq [server :in (distinct [;(filter |(not (reserved-ids $)) (keys (m :specs))) ;(keys (m :client-specs))])
                       :unless (and (listed server) (not (get-in m [:client-specs server])))
                       :let [spec (spec-of m server)]]
                   (table/to-struct
                     @{:connectionId server :transport (if (get spec :url) "http" "stdio")
                       :status (cond (= false (get spec :enabled)) "disabled" (get-in m [:conns server]) "connected" "not_connected")
                       :source (if (get-in m [:client-specs server]) "client" "settings")
                       :error (get-in m [:errors server])})))))
    # The servers are opened and listed at once. Without :timeout-ms each is
    # bounded by its own startup timeout (the background listing's case).
    "status"
    (let [limit (when (payload :timeout-ms) (/ (bounded payload :timeout-ms 600000) 1000))
          servers (get payload :servers [])
          rows (array/new-filled (length servers))
          done (ev/chan (length servers))]
      (eachp [i server] servers
        (ev/go (fn []
                 (def [ok r] (protect (if limit
                                        (within limit (fn [] (with-server m server tools-of)))
                                        (with-server m server tools-of))))
                 (put rows i
                      (cond
                        (not ok) {:server server :error (string (get kind-names (failure-kind r) "HostError") ": " (failure-message r))}
                        (= r :timed-out) {:server server :error (string "Timeout: no tool listing within " (ms limit) " ms")}
                        {:server server :tools (map |{:name ($ :name) :description ($ :description)} r)}))
                 (ev/give done true))
               nil (ev/chan 1)))
      (repeat (length servers) (ev/take done))
      rows)
    "login"
    (let [server (named payload :server)
          outcome (fn [status message] {:server server :status status :message message})
          [ok r] (protect (begin-login m server))]
      (cond
        (not ok)
        (do (log m :warn "mcp: a login did not complete" {:server server :error (failure-message r)})
          (outcome "failed" (string "the login did not complete; ask the user to run /mcp login " server " in Prime Agent")))
        (= (r :status) "unavailable") (outcome "unavailable" (r :message))
        # A connection opened before the credential existed is not the one to keep.
        (do (close-server m server) (put (m :errors) server nil) (put m :catalog nil)
          (outcome "logged_in" (string "logged in to " server)))))
    "reload"
    (let [server (when (payload :server) (named payload :server))]
      (when-let [read (m :read-servers)] (put m :specs (named-servers (read))))
      (put m :catalog nil)
      (each name (if server [server] (keys (m :conns))) (close-server m name))
      # A namespace whose server the settings no longer declare, or disable, is retired.
      (each name (if server [server] (keys (m :defined)))
        (def [ok err] (protect (server-config m name)))
        (when (and (not ok) (index-of (failure-kind err) [:not-declared :excluded]))
          (retire-namespace m name)))
      nil)
    (fail :invalid "unknown MCP operation: " operation)))

(defn- told
  ```Bring the waiting resource lines into the log (bounded: the oldest go
  first) and answer {:lines the log :lines-base its first line's number}.```
  [m]
  (array/concat (m :lines) (update-lines m))
  (def over (- (length (m :lines)) max-kept-lines))
  (when (pos? over)
    (array/remove (m :lines) 0 over)
    (update m :lines-base + over))
  {:lines (tuple/slice (m :lines)) :lines-base (m :lines-base)})

(defn lines-end "The number the next [mcp] line gets: where a new kernel starts printing." [m]
  (+ (m :lines-base) (length (m :lines))))

(defn handle
  ```Serve a kernel host call; :unhandled when it is not "mcp". The payload's
  :seen is how many of the log's namespace changes the calling kernel has
  applied, :lines-seen how many [mcp] lines it has printed. The reply:
  {:value} or {:error}, with the :namespaces changes it has not, :seen the
  log's length, the :notice lines it has not printed and :lines-seen.```
  [m call payload]
  (if (= call "mcp")
    (let [[ok v] (protect (dispatch m (get payload :operation) (get payload :payload {})))
          log (m :changes)
          r @{:namespaces (tuple/slice log (min (get payload :seen 0) (length log))) :seen (length log)}]
      (merge-into r (mcp/unprinted (told m) (get payload :lines-seen 0)))
      (if ok (put r :value v) (put r :error (failure-message v)))
      (table/to-struct r))
    :unhandled))

(defn set-client-servers
  ```Replace the servers a client supplies the session, fenced by its owner
  id: while one owner's servers are in, another owner's are refused, and an
  empty list from the owner clears them (from anyone else it changes
  nothing). `servers`: [{:name :command :args :cwd :env} or {:name :url
  :headers}], with literal env values and headers. Returns {:changed :servers}.```
  [m owner servers]
  (when (empty? (or owner "")) (error "ACP MCP owner id is required"))
  (def fence (m :client-owner))
  (def names (fn [] (sort (keys (m :client-specs)))))
  (cond
    (and (empty? servers) (not= fence owner)) {:changed false :servers (names)}
    (and (not (empty? servers)) fence (not= fence owner)) (error "ACP MCP configuration is owned by another client")
    (let [next @{}]
      (each s servers
        (def name (get s :name))
        (unless (and (string? name) (not (empty? name))) (error "an ACP MCP server needs a name"))
        (when (next name) (errorf "Duplicate ACP MCP server: %s" name))
        (put next name (merge (table/to-struct (tabseq [[k v] :pairs s :unless (= k :name)] k v))
                              {:credentialSource "acp"})))
      (def changed (not (deep= next (m :client-specs))))
      (when changed
        (each name (distinct [;(keys next) ;(keys (m :client-specs))]) (close-server m name))
        (put m :client-specs next)
        (put m :client-owner (unless (empty? servers) owner)))
      {:changed changed :servers (names)})))

(defn prompt-section
  ```The MCP part of the system prompt's tail: the enabled servers, each the
  catalog keeps named with its functions at `detail` (`mcpPromptDocs`:
  "catalog", the default, names them; "full" adds their options and the
  first line of each description; "off" names none), the others with how to
  discover theirs, and the instructions each server gave; "" with no server.```
  [m &opt detail]
  (def detail (or detail "catalog"))
  (def servers (enabled-servers m))
  (def kept (current-kept m))
  (defn form [f]
    (if (= detail "full")
      (let [summary (string/trim (first (string/split "\n" (f :description))))
            summary (string/slice summary 0 (min 120 (length summary)))]
        (if (empty? summary) (mcp/call-form f) (string (mcp/call-form f) ": " summary)))
      (f :name)))
  (if (empty? servers)
    ""
    (let [listed (seq [s :in servers
                       :let [fs (mcp/functions s (get-in kept [s :tools] []))]
                       :unless (or (= detail "off") (empty? fs))]
                   [s (if (= detail "full")
                        (string "`" s "`:\n  - " (string/join (mcp/listed s fs form) "\n  - "))
                        (string "`" s "`: " (string/join (mcp/listed s fs form) ", ")))])
          lines @["# MCP servers" ""
                  "MCP servers are reached through the kernel's `mcp-*` functions."
                  (string "Enabled MCP servers: " (string/join (map |(string "`" $ "`") servers) ", ") ".")]]
      (each s servers
        (unless (find |(= ($ 0) s) listed)
          (array/push lines (string/format "For `%s`, first discover its tools with `(mcp-list %j)`, then call one with `(mcp-call %j \"<tool>\" {:argument value})`." s s s))))
      (unless (empty? listed)
        (array/push lines "These servers' tools are kernel functions, called with the tool's arguments as options: `(server/tool :argument value ...)`; `(mcp-list \"server\")` gives a tool's schema, and a server mounted or changed later is announced by an `[mcp]` line in the cell's output.")
        (each [_ line] listed (array/push lines (string "- " line))))
      (each s servers
        (when-let [text (get-in kept [s :instructions])]
          (def text (string/trim text))
          (unless (empty? text)
            (array/push lines (string "Instructions from `" s "`:")
                        (if (> (length text) instructions-shown) (string (string/slice text 0 instructions-shown) "…") text)))))
      (string/join lines "\n"))))

(defn login
  ```Log the user in to `server` (an OAuth HTTP server) and wait:
  {:server :status :message}, status "logged_in", "unavailable" (no login
  can be shown here) or "failed".```
  [m server]
  (dispatch m "login" {:server server}))

(defn paste-login
  ```Give a waiting login to `server` what the user pasted: the redirect URL
  their browser ended on (or its code); nil cancels the login.```
  [m server text]
  (def paste (or (get-in m [:pastes server]) (errorf "no login to '%s' is waiting" server)))
  (ev/give paste text)
  true)

(defn logout
  ```Forget the stored credential of `server` and its connection record (the
  endpoint pin) and close its connection: the next call needs a login
  again. Returns whether a credential was stored.```
  [m server]
  (unless (m :agent-dir) (errorf "no agent dir keeps the credentials of '%s'" server))
  (def stored (connections/remove-connection (m :agent-dir) server))
  (put m :catalog nil)
  (close-server m server)
  stored)

(defn paste-prompt
  ```What the paste prompt for catalog service `server` asks (pa-cli
  mcp_login `paste_inner`): "Paste the <credential> for <server>:"; raises
  for a service the catalog does not resolve or one that does not collect
  exactly one credential.```
  [m server]
  (def e (or (find |(= ($ :server) server) (get-in (catalog m) [:resolved :services]))
             (errorf "%s is not a resolved MCP service." server)))
  (def pasted (or (connections/paste-credential e)
                  (errorf "%s does not collect a single credential; it is not pasteable." server)))
  (string "Paste the " (connections/field-prompt-label e (pasted :field)) " for " server ":"))

(defn install-token
  ```Install `token`, pasted for the catalog service `server` that collects
  one (mcp_connections `install-static-token`): stored bound to the
  service's endpoint, verified, kept as its record; the session then
  dispatches it. {:endpoint :verified :toolCount :error}.```
  [m server token]
  (unless (m :agent-dir) (errorf "no agent dir keeps the credentials of '%s'" server))
  (def e (or (find |(= ($ :server) server) (get-in (catalog m) [:resolved :services]))
             (errorf "%s is not a resolved MCP service." server)))
  (def outcome (connections/install-static-token (m :agent-dir) (m :open) e token))
  (put m :catalog nil)
  (close-server m server)
  (put (m :errors) server nil)
  outcome)

(defn connections-view
  ```The /mcp page: each configured server (the settings' and a client's),
  sorted: {:connectionId :transport :status :source :error :tools (how many
  the open connection lists, else the catalog keeps) :login ("oauth",
  "token" or "none") :credential (whether one is stored) :waiting (a
  login waits for its paste)}.```
  [m]
  (def kept (current-kept m))
  (def stored (if-let [path (auth-file m)] (auth/load path) {}))
  (seq [row :in (dispatch m "list_connections" {})
        :let [server (row :connectionId) spec (spec-of m server)
              conn (get-in m [:conns server])]]
    (merge row
           {:tools (cond conn (length (tools-of conn)) (kept server) (length (get-in kept [server :tools])))
            :login (cond (get spec :oauth) "oauth" (= (get spec :credentialSource) "static-token") "token" "none")
            :credential (not (nil? (get stored (string "mcp:" server))))
            :waiting (not (nil? (get-in m [:pastes server])))})))

(defn between-cells
  ```What a kernel's next cell is sent with (src/mcp.janet's before-cell):
  {:changes the whole namespace log :lines the [mcp] line log :lines-base}.
  Each kernel prints the lines past its own count.```
  [m]
  (merge {:changes (tuple/slice (m :changes))} (told m)))

(defn settle
  ```Open and list every enabled server at once, each within its own startup
  timeout (the background listing a session starts with, so tool discovery
  is warm by its first turn; a cell that reaches a server first joins its
  open): the status rows, [{:server :tools} or {:server :error}].```
  [m]
  (dispatch m "status" {:servers (enabled-servers m)}))

(defn close
  "Stop every server; nothing opens one afterwards."
  [m]
  (put m :closed true)
  (each t (keys (m :starting)) ((t :close)))
  (each name (keys (m :conns)) (close-server m name)))
