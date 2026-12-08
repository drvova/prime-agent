(use ./harness)
(import ../src/session :as session)
(import ../src/log :as log)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-mcp-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def fixture (string (os/cwd) "/test/mcp-fixture-server.janet"))

(defn http-mcp []
  ```A streamable-HTTP MCP server with one tool, `add`; it answers calls as
  SSE and checks the session id it handed out.```
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (def m (json/decode (req :body)))
                  (def sid (get-in req [:headers "mcp-session-id"]))
                  (cond
                    (nil? (m :id)) {:status 202}
                    (= (m :method) "initialize")
                    {:status 200 :headers {"Content-Type" "application/json" "Mcp-Session-Id" "S1"}
                     :body (json/encode {:jsonrpc "2.0" :id (m :id) :result {:protocolVersion "2025-06-18"}})}
                    (not= sid "S1") {:status 400 :body "no session"}
                    (= (m :method) "tools/list")
                    {:status 200 :headers {"Content-Type" "application/json"}
                     :body (json/encode {:jsonrpc "2.0" :id (m :id)
                                         :result {:tools [{:name "add" :inputSchema {:properties {:a {} :b {}}}}]}})}
                    {:status 200 :headers {"Content-Type" "text/event-stream"}
                     :body (string "event: message\ndata: "
                                   (json/encode {:jsonrpc "2.0" :id (m :id)
                                                 :result {:content [{:type "text"
                                                                     :text (string (+ (get-in m [:params :arguments :a])
                                                                                      (get-in m [:params :arguments :b])))}]}})
                                   "\n\n")}))))
  [server (string "http://127.0.0.1:" (in (net/localname server) 1) "/mcp")])

(deftest mcp-tools-are-kernel-functions
  (def [server url] (http-mcp))
  (def dir (string tmp "/a"))
  (os/mkdir dir)
  (spit (string dir "/settings.json")
        (json/encode {:mcpServers {:fixture {:command (or (dyn *executable*) "janet") :args [fixture]
                                             :env {:FIXTURE_VAR "from-settings"}}
                                   :calc {:url url}
                                   :broken {:command "/nonexistent/server"}}}))
  (def st (log/open (string dir "/agent.wal")))
  (def s (session/open st "m1"
                       {:dir dir :create true :cwd tmp :model "faux"
                        :script @[{:code "(fixture/echo :text \"ab\" :times 2)"}
                                  {:code "(fixture/echo :text \"a\" :bogus 1)"}
                                  {:code "(fixture/fail)"}
                                  {:code "(fixture/where)"}
                                  {:code "(calc/add :a 2 :b 3)"}
                                  {:code "(map |[($ :name) ($ :connected)] ((mcp-list) :servers))"}
                                  {:text "done"}]}))
  (defer (do (session/close s) (:close server))
    (session/turn st s "go")
    (def results (map |($ :text) (filter |(= ($ :role) :tool) (s :messages))))
    (is= "\"abab\"" (results 0))
    (is (string/find "fixture/echo takes no argument bogus" (results 1)) (results 1))
    (is (string/find "mcp: fixture/fail: it broke" (results 2)) (results 2))
    (is= (string/format "%j" (string tmp "|from-settings")) (results 3))
    (is= "\"5\"" (results 4))
    (is= `@[("broken" false) ("calc" true) ("fixture" true)]` (results 5))))

(report)
