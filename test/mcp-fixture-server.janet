# A stdio MCP server for the MCP tests, ported from the Rust kernel's
# `stdio_fixture.sh`: newline-delimited JSON-RPC on stdin and stdout.
#
# usage: janet mcp-fixture-server.janet LOG [crash|mute|where]
#   LOG    receives one line per message handled, in order.
#   crash  complain on stderr and exit before reading anything.
#   mute   log the process id, then read every message and answer none.
#   where  also list a tool `where`, answering the directory it runs in and
#          its FIXTURE_VAR.
#
# The echo tool also acts on two messages before it answers: "touch" sends
# memo://one's update twice, an update of memo://two (never subscribed to)
# and a changed resource list; "relist" says the tools changed, and the tool
# list then has an `added` tool.
(import ../src/std/json :as json)

(def log-path (get (dyn :args) 1))
(def mode (get (dyn :args) 2))

(when (= mode "crash")
  (eprin (string "warming up\n\e[31mfixture: cannot open " log-path "\e[0m\n"))
  (eflush)
  (os/exit 3))

(defn log [line] (spit log-path (string line "\n") :a))
(defn send [msg] (print (json/encode msg)) (flush))

(when (= mode "mute")
  (log (string (os/readlink "/proc/self")))
  (while (file/read stdin :line))
  (os/exit 0))

(defn result [id r] (send {:jsonrpc "2.0" :id id :result r}))
(defn failure [id code message] (send {:jsonrpc "2.0" :id id :error {:code code :message message}}))
(defn text [id t &opt is-error]
  (result id {:content [{:type "text" :text t}] :isError (truthy? is-error)}))
(defn notify [method &opt params]
  (send (if params {:jsonrpc "2.0" :method (string "notifications/" method) :params params}
          {:jsonrpc "2.0" :method (string "notifications/" method)})))
(defn updated [uri] (notify "resources/updated" {:uri uri}))

(var added false)

(while (def line (file/read stdin :line))
  (def m (json/decode line))
  (def id (m :id))
  (def params (get m :params {}))
  (case (m :method)
    "initialize"
    (do (log "initialize")
      (result id {:protocolVersion "2025-06-18"
                  :capabilities {:tools {:listChanged true} :resources {:subscribe true :listChanged true} :prompts {}}
                  :serverInfo {:name "fixture" :version "1"}
                  :instructions "Fixture notes: echo repeats its message."}))
    "notifications/cancelled" (log (string "cancelled " (params :requestId)))
    "notifications/initialized" (log "initialized")
    "tools/list"
    (do (log "tools/list")
      (if (= (params :cursor) "more")
        (result id {:tools [{:name "fail"} {:name "hang"} {:name "shape"} {:name "ask"} {:name "secret"}
                            ;(if added [{:name "added"}] [])
                            ;(if (= mode "where") [{:name "where" :description "Where it runs."}] [])]})
        (result id {:tools [{:name "echo" :description "Echo a message"
                             :inputSchema {:type "object" :properties {:message {:type "string"}} :required ["message"]}}
                            {:name "pid" :description "The server process id"}]
                    :nextCursor "more"})))
    "tools/call"
    (let [tool (params :name) args (get params :arguments {})]
      (log (string "call " tool))
      (case tool
        "echo"
        (do
          (case (args :message)
            "touch" (do (updated "memo://one") (updated "memo://two") (updated "memo://one")
                      (notify "resources/list_changed"))
            "relist" (do (set added true) (notify "tools/list_changed")))
          (text id (args :message)))
        "pid" (text id (string (os/readlink "/proc/self")))
        "fail" (text id "the tool refused" true)
        "added" (text id "added")
        "hang" nil
        "shape" (result id {:content [{:type "text" :text "two rows"}] :structuredContent {:rows 2 :tags ["a" "b"]}})
        "ask"
        (do
          # A request of the client: its answer is the next line.
          (send {:jsonrpc "2.0" :id 900 :method "ping"})
          (def answer (json/decode (file/read stdin :line)))
          (text id (if (and (= (answer :id) 900) (deep= (answer :result) {})) "answered" "ignored")))
        "where" (text id (string (os/cwd) "|" (os/getenv "FIXTURE_VAR")))
        (failure id -32602 "Unknown tool")))
    "resources/list" (do (log "resources/list") (result id {:resources [{:uri "memo://one" :name "one"}]}))
    "resources/templates/list"
    (do (log "resources/templates/list")
      (result id {:resourceTemplates [{:uriTemplate "memo://{name}" :name "memo"}]}))
    "resources/subscribe" (do (log "resources/subscribe") (result id {}))
    "resources/unsubscribe" (do (log "resources/unsubscribe") (result id {}))
    "resources/read"
    (do (log "resources/read")
      (if (= (params :uri) "memo://one")
        (result id {:contents [{:uri "memo://one" :text "the first memo"}]})
        (failure id -32002 "Resource not found")))
    "prompts/list"
    (do (log "prompts/list") (result id {:prompts [{:name "greet" :arguments [{:name "who" :required true}]}]}))
    "prompts/get"
    (do (log "prompts/get")
      (result id {:messages [{:role "user" :content {:type "text" :text (string "Greet " (get-in params [:arguments :who]))}}]}))
    (when id (failure id -32601 "Method not found"))))
