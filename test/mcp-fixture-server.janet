# A minimal stdio MCP server the MCP tests start: tools `echo` and `fail`,
# and `where`, which answers the directory and the variable it was started with.
(import ../src/std/json :as json)
(def tools [{:name "echo" :description "Echo text." :inputSchema {:type "object" :properties {:text {:type "string"} :times {:type "integer"}} :required ["text"]}}
            {:name "fail" :description "Always fails." :inputSchema {:type "object" :properties {}}}
            {:name "where" :description "Where it runs." :inputSchema {:type "object" :properties {}}}])
(defn answer [id result] (print (json/encode {:jsonrpc "2.0" :id id :result result})) (flush))
(while (def line (file/read stdin :line))
  (def m (json/decode line))
  (case (m :method)
    "initialize" (answer (m :id) {:protocolVersion "2025-06-18" :capabilities {:tools {}} :serverInfo {:name "fixture"}})
    "tools/list" (answer (m :id) {:tools tools})
    "tools/call"
    (let [a (get-in m [:params :arguments] {})]
      (case (get-in m [:params :name])
        "echo" (answer (m :id) {:content [{:type "text" :text (string/repeat (a :text) (get a :times 1))}]})
        "fail" (answer (m :id) {:content [{:type "text" :text "it broke"}] :isError true})
        "where" (answer (m :id) {:content [{:type "text" :text (string (os/cwd) "|" (os/getenv "FIXTURE_VAR"))}]})))
    nil))
