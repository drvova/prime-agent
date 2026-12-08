# MCP: the Model Context Protocol client.
#
# A session's MCP servers come from the settings' `mcpServers`:
#   {"name": {"command": "prog", "args": [...], "env": {...}}}   stdio
#   {"name": {"url": "https://...", "headers": {...}}}           streamable HTTP
# The manager lives on the host side of the session (the kernel thread holds
# no process or socket); cells reach it through host calls. A stdio server
# starts in the session's directory with the session's environment plus its
# own, as its own process group, and is killed when the session closes.
# Every listed tool is also a kernel function `server/tool` taking keyword
# arguments; an argument its input schema does not list is refused before
# the call is sent.

(use ./dsl)
(import ./std/json :as json)
(import ./std/http :as http)
(import ./shell :as shell)

(def protocol-version "2025-06-18")
(def call-timeout "Seconds an MCP request may take." 120)

# ------------------------------------------------------------------
# Transports: each is {:request (fn [method params]) :notify (fn [method params]) :close (fn [])}

(defn- rpc-error [server method e]
  (errorf "mcp: %s %s: %s" server method (or (get e :message) (string/format "%j" e))))

(defn- stdio-transport [name spec scope]
  (def argv [(spec :command) ;(get spec :args [])])
  (def script (string "cd -- " (shell/sh-quote (scope :cwd)) " && exec "
                      (string/join (map shell/sh-quote argv) " ")))
  (def setsid (if (os/stat "/usr/bin/setsid") ["/usr/bin/setsid"] []))
  (def env (merge (scope :env) (tabseq [[k v] :pairs (get spec :env {})] (string k) v) {:in :pipe :out :pipe :err :pipe}))
  (def proc (os/spawn [;setsid "/bin/sh" "-c" script] :e env))
  (def pending @{})
  (var next-id 0)
  (var closed false)
  # Drain stderr so a chatty server cannot stall on a full pipe.
  (ev/go (fn [] (while (ev/read (proc :err) 65536)) nil) nil (ev/chan 1))
  (ev/go
    (fn []
      (def buf @"")
      (forever
        (def chunk (ev/read (proc :out) 65536))
        (unless chunk (break))
        (buffer/push buf chunk)
        (while (def i (string/find "\n" buf))
          (def line (string/slice buf 0 i))
          (buffer/blit buf buf 0 (inc i))
          (buffer/popn buf (inc i))
          (def msg (try (json/decode line) ([_] nil)))
          (when-let [id (and (dictionary? msg) (msg :id))]
            (when-let [ch (pending id)]
              (put pending id nil)
              (ev/give ch msg)))))
      (each ch pending (ev/give ch {:error {:message "the server exited"}})))
    nil (ev/chan 1))
  (defn send [msg] (ev/write (proc :in) (string (json/encode msg) "\n")))
  {:request (fn [method params]
              (def id (++ next-id))
              (def ch (ev/chan 1))
              (put pending id ch)
              (send {:jsonrpc "2.0" :id id :method method :params (or params {})})
              (def r (ev/with-deadline call-timeout (ev/take ch)))
              (if (r :error) (rpc-error name method (r :error)) (r :result)))
   :notify (fn [method params] (send {:jsonrpc "2.0" :method method :params (or params {})}))
   :close (fn []
            (unless closed
              (set closed true)
              (try (ev/close (proc :in)) ([_] nil))
              (try (os/execute ["/bin/kill" "-KILL" (string "-" (proc :pid))] :p {:out :pipe :err :pipe}) ([_] nil))
              (try (os/proc-kill proc) ([_] nil))
              (try (os/proc-wait proc) ([_] nil))))})

(defn- sse-result [body id]
  (var found nil)
  (each line (string/split "\n" body)
    (when (string/has-prefix? "data:" line)
      (def msg (try (json/decode (string/trim (string/slice line 5))) ([_] nil)))
      (when (and (dictionary? msg) (= (msg :id) id)) (set found msg))))
  found)

(defn- http-transport [name spec scope]
  (def url (spec :url))
  (var session-id nil)
  (var next-id 0)
  (defn post [msg]
    (def r (http/request "POST" url
                         {:timeout call-timeout
                          :proxy (http/proxy-for (scope :env) (http/parse-url url))
                          :headers (merge {"Content-Type" "application/json"
                                           "Accept" "application/json, text/event-stream"
                                           "MCP-Protocol-Version" protocol-version}
                                          (if session-id {"Mcp-Session-Id" session-id} {})
                                          (get spec :headers {}))
                          :body (json/encode msg)}))
    (when-let [sid (get-in r [:headers "mcp-session-id"])] (set session-id sid))
    r)
  {:request (fn [method params]
              (def id (++ next-id))
              (def r (post {:jsonrpc "2.0" :id id :method method :params (or params {})}))
              (unless (<= 200 (r :status) 299) (errorf "mcp: %s %s: HTTP %d" name method (r :status)))
              (def body (string (r :body)))
              (def msg (if (string/find "event-stream" (get-in r [:headers "content-type"] ""))
                         (sse-result body id)
                         (json/decode body)))
              (unless msg (errorf "mcp: %s %s: no response" name method))
              (if (msg :error) (rpc-error name method (msg :error)) (msg :result)))
   :notify (fn [method params] (post {:jsonrpc "2.0" :method method :params (or params {})}) nil)
   :close (fn [] nil)})

# ------------------------------------------------------------------
# The manager

(defn manager
  "An MCP manager for a session `scope` over `servers` (the settings' map)."
  [scope servers]
  @{:scope scope :specs (table/to-struct (tabseq [[k v] :pairs (or servers {})] (string k) v))
    :conns @{} :errors @{}})

(defn- connect [m name]
  (or (get-in m [:conns name])
      (let [spec (or (get-in m [:specs name]) (errorf "mcp: no server named %s" name))
            t ((if (spec :url) http-transport stdio-transport) name spec (m :scope))]
        (try
          (do
            ((t :request) "initialize" {:protocolVersion protocol-version :capabilities {}
                                        :clientInfo {:name "prime-agent" :version "0"}})
            ((t :notify) "notifications/initialized" {})
            (def tools (get ((t :request) "tools/list" {}) :tools []))
            (def conn @{:transport t :tools (tuple/slice tools)})
            (put (m :conns) name conn)
            (put (m :errors) name nil)
            conn)
          ([err] ((t :close)) (put (m :errors) name (string err)) (error err))))))

(defn connect-all
  "Connect every configured server; a failing one is recorded, not raised."
  [m]
  (eachk name (m :specs) (try (connect m name) ([_] nil)))
  m)

(defn inventory
  "What `mcp-list` shows: {:servers [...] :tools [...]}."
  [m]
  {:servers (tuple/slice
              (map (fn [name]
                     {:name name :connected (truthy? (get-in m [:conns name]))
                      :error (get-in m [:errors name])
                      :transport (if (get-in m [:specs name :url]) "http" "stdio")})
                   (sort (keys (m :specs)))))
   :tools (tuple/slice
            (mapcat (fn [[name conn]]
                      (map |{:server name :name ($ :name) :description (get $ :description "")
                             :params (tuple/slice (sort (keys (get-in $ [:inputSchema :properties] {}))))
                             :required (tuple/slice (get-in $ [:inputSchema :required] []))}
                           (conn :tools)))
                    (sort-by first (pairs (m :conns)))))})

(defn- check-args [server tool-spec args]
  (def schema (get tool-spec :inputSchema {}))
  (def props (get schema :properties {}))
  (eachk k args
    (unless (has-key? props k)
      (errorf "mcp: %s/%s takes no argument %s (it takes: %s)" server (tool-spec :name) k
              (string/join (sort (map string (keys props))) ", "))))
  (each r (get schema :required [])
    (unless (has-key? args (keyword r))
      (errorf "mcp: %s/%s needs argument %s" server (tool-spec :name) r))))

(defn call
  ```Call `tool` on `server` with `args` (a struct). Returns the text of its
  content, or {:content [...] :structured ...} when it is not all text; a tool
  error raises its text.```
  [m server tool args]
  (def conn (connect m server))
  (def spec (or (find |(= ($ :name) tool) (conn :tools))
                (errorf "mcp: %s has no tool %s" server tool)))
  (check-args server spec args)
  (def r (((conn :transport) :request) "tools/call" {:name tool :arguments args}))
  (def content (get r :content []))
  (def texts (map |($ :text) (filter |(= ($ :type) "text") content)))
  (def text (string/join texts "\n"))
  (when (get r :isError) (errorf "mcp: %s/%s: %s" server tool text))
  (cond
    (r :structuredContent) {:content content :structured (r :structuredContent)}
    (= (length texts) (length content)) text
    {:content content}))

(defn close "Stop every server." [m]
  (each conn (m :conns) (((conn :transport) :close)))
  (table/clear (m :conns)))

(defn reload
  "Reconnect every server; returns the inventory."
  [m]
  (close m)
  (table/clear (m :errors))
  (connect-all m)
  (inventory m))

(defn handle
  "Serve a kernel host call; :unhandled when it is not an MCP call."
  [m op payload]
  (case op
    "mcp.list" (inventory m)
    "mcp.call" (call m (payload :server) (payload :tool) (or (payload :args) {}))
    "mcp.reload" (reload m)
    :unhandled))

(defn- lisp-name [s] (string/replace-all "_" "-" s))

(defn kernel-source
  ```Janet source defining a `server/tool` function per listed tool, each
  passing its keyword arguments to `mcp-call` (which checks them).```
  [m]
  (def out @"")
  (each t ((inventory m) :tools)
    (buffer/push out
      (string/format "(defn %s/%s %j\n  [& kvs] (mcp-call %j %j ;kvs))\n"
                     (lisp-name (t :server)) (lisp-name (t :name)) (string (t :description)) (t :server) (t :name))))
  (string out))

# ------------------------------------------------------------------
# Kernel tools

(def-tool mcp-list
  "The MCP servers (connected or not, with their errors) and their tools."
  {:effect :read}
  []
  ((ctx :host-call) "mcp.list" {}))

(def-tool mcp-call
  ```Call an MCP tool with keyword arguments: (mcp-call "server" "tool" :path "x").
  The generated `server/tool` functions call this.```
  {:effect :exec}
  [server :string tool :string & args]
  (when (odd? (length args)) (errorf "mcp-call: arguments come in :name value pairs"))
  (def m @{})
  (loop [[k v] :in (partition 2 args)]
    (unless (keyword? k) (errorf "mcp-call: expected a keyword argument name, got %q" k))
    (when (has-key? m k) (errorf "mcp-call: argument %s given twice" k))
    (put m k v))
  ((ctx :host-call) "mcp.call" {:server server :tool tool :args (table/to-struct m)}))

(def-tool mcp-reload
  "Reconnect every MCP server and return the new inventory."
  {:effect :exec}
  []
  ((ctx :host-call) "mcp.reload" {}))
