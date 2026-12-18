# MCP client over stdio (newline-delimited JSON-RPC 2.0). Servers are configured as in
# the Rust release's mcpServers settings: {"name": {"command": c, "args": [...],
# "env": {...}, "cwd": dir?}}. A connection opens on first use; processes are native
# helpers (process.odin) that end with the client.

(def mcp-protocol-version "2025-06-18")

(defn new-mcp [servers]
  (each [name server] (pairs (or servers {}))
    (assert (and (string? (server :command)) (not (empty? (server :command))))
            (string "MCP server " name " needs a command")))
  @{:servers (or servers {}) :connections @{} :next-id 0})

# {"mcpServers": {...}} from a settings file, or an empty client when it is absent.
(defn load-mcp [path]
  (new-mcp (when (os/stat path) (get (json-decode (slurp path)) :mcpServers))))

(defn- send [conn message]
  (def sent (native/process-send (conn :process) (string (json-encode (merge {:jsonrpc "2.0"} message)) "\n")))
  (case sent
    :cancelled (error "cancelled")
    :timeout (error "the MCP server is not reading")
    :closed (error "the MCP server is gone")))

(defn- close-connection [mcp name]
  (when-let [conn (get-in mcp [:connections name])]
    (native/process-close (conn :process))
    (put (mcp :connections) name nil)))

# Reads until the response to id, answering the server's own requests on the way.
(defn- await-response [mcp name conn id seconds]
  (def until (+ (os/clock :monotonic) seconds))
  (var response nil)
  (while (nil? response)
    (def line (native/process-line (conn :process) (max 0 (- until (os/clock :monotonic)))))
    (when (keyword? line)
      (close-connection mcp name)
      (error (case line
               :timeout (string "MCP server " name " did not answer in time")
               :cancelled "cancelled"
               (string "MCP server " name " closed its connection"))))
    (def message (try (json-decode line) ([_] nil)))
    (cond
      (not (dictionary? message)) nil # servers may log non-protocol lines; skip them
      (and (message :method) (not (nil? (message :id))))
      (send conn (if (= "ping" (message :method))
                   {:id (message :id) :result {}}
                   {:id (message :id) :error {:code -32601 :message "method not supported by this client"}}))
      (= id (message :id)) (set response message)))
  (when-let [err (response :error)]
    (error (string "MCP server " name ": " (or (err :message) "error"))))
  (response :result))

(defn- exchange [mcp name conn method params seconds]
  (def id (++ (mcp :next-id)))
  (send conn {:id id :method method :params params})
  (await-response mcp name conn id seconds))

# Exchanges on one connection take turns (cells of concurrent subagents share it), so
# each response is read by the request that awaits it.
(defn- taking-turns [conn f]
  (ev/give (conn :turn) true)
  (defer (ev/take (conn :turn)) (f)))

(defn- request [mcp name conn method params seconds]
  (taking-turns conn |(exchange mcp name conn method params seconds)))

(defn- connection [mcp name seconds]
  (or (get-in mcp [:connections name])
      (let [server (or (get-in mcp [:servers name] nil)
                       (get-in mcp [:servers (keyword name)] nil)
                       (error (string "unknown MCP server " name)))
            conn @{:turn (ev/chan 1)
                   :process (native/process-open [(server :command) ;(or (server :args) [])]
                                                 (server :env) (server :cwd))}]
        (put (mcp :connections) name conn)
        (try
          (taking-turns conn
            (fn []
              (put conn :info (exchange mcp name conn "initialize"
                                        {:protocolVersion mcp-protocol-version :capabilities {}
                                         :clientInfo {:name "prime-agent" :version "odin"}} seconds))
              (send conn {:method "notifications/initialized"})))
          ([err] (close-connection mcp name) (error err)))
        conn)))

(defn mcp-server-names [mcp] (sort (map string (keys (mcp :servers)))))

# Every tool the server lists, following pagination.
(defn mcp-tools [mcp name &opt seconds]
  (def seconds (or seconds 30))
  (def conn (connection mcp name seconds))
  (def tools @[])
  (var cursor nil)
  (forever
    (def page (request mcp name conn "tools/list" (if cursor {:cursor cursor} {}) seconds))
    (array/concat tools (or (page :tools) []))
    (set cursor (page :nextCursor))
    (unless (string? cursor) (break)))
  tools)

# The tool's structured content when it has any, else its text, else its content
# blocks. A result the server flags as an error raises with its text.
(defn mcp-call-tool [mcp name tool arguments &opt seconds]
  (def seconds (or seconds 60))
  (def conn (connection mcp name seconds))
  (def result (request mcp name conn "tools/call" {:name tool :arguments (or arguments {})} seconds))
  (def blocks (or (result :content) []))
  (def text (string/join (seq [b :in blocks :when (= "text" (b :type))] (b :text)) "\n"))
  (when (result :isError) (error (string "mcp-call: " name "/" tool ": " text)))
  (cond
    (not (nil? (result :structuredContent))) (result :structuredContent)
    (and (not (empty? blocks)) (all |(= "text" ($ :type)) blocks)) text
    blocks))

(defn mcp-close [mcp]
  (each name (keys (mcp :connections)) (close-connection mcp name)))

# Hosted operations for eval cells; results travel as JSON.
(defn mcp-handlers [mcp]
  {"mcp-list"
   (fn [[server kind tool] seconds]
     (json-encode
       (case (if (empty? kind) "tools" kind)
         "connections" (mcp-server-names mcp)
         "tools" (let [tools (mcp-tools mcp (if (empty? server) (error "mcp-list: a server is required") server) seconds)]
                   (if (empty? tool)
                     tools
                     (or (find |(= tool ($ :name)) tools) (error (string "mcp-list: unknown tool " tool)))))
         (error (string "mcp-list: unknown kind " kind)))))
   "mcp-call"
   (fn [[server tool arguments] seconds]
     (json-encode (mcp-call-tool mcp server tool (json-decode arguments) seconds)))})
