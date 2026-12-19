# A stdio MCP server for tests: (omp agent/json.janet tests/mcp-server.janet).
# Logs a non-protocol line, pings the client before answering, and pages its tools.
# $MCP_FIXTURE_TOOLS (JSON), when set, is its tool list instead, listed on one page.
(defn send [message] (print (json-encode (merge {:jsonrpc "2.0"} message))) (flush))
(def listed (when-let [t (os/getenv "MCP_FIXTURE_TOOLS")] (json-decode t)))
(def tools [{:name "add" :description "Add" :inputSchema {:$schema "http://json-schema.org/draft-07/schema#" :type "object"
                                                           :properties {:a {:type "number"} :b {:type "number"}} :required ["a" "b"]}}
            {:name "fail" :description "Always fails" :inputSchema {:type "object"}}
            {:name "env" :description "Reads MCP_FIXTURE" :inputSchema {:type "object"}}
            {:name "gate" :description "Answers once a file appears" :inputSchema {:type "object"}}
            {:name "hold" :description "Never answers" :inputSchema {:type "object"}}
            {:name "cancelled" :description "The cancellations received" :inputSchema {:type "object"}}])
(print "starting fixture server")
(flush)
(var pinged false)
(def cancelled @[])
(while (def line (file/read stdin :line))
  (def message (json-decode line))
  (def id (message :id))
  (case (message :method)
    "initialize" (do
                   (send {:id "srv-ping" :method "ping"})
                   (send {:method "notifications/message" :params {:level "info" :data "hello"}})
                   (send {:id id :result {:protocolVersion "2025-06-18" :capabilities {:tools {}}
                                          :serverInfo {:name "fixture" :version "1"}}}))
    "tools/list" (cond
                   listed (send {:id id :result {:tools listed}})
                   (get-in message [:params :cursor])
                   (send {:id id :result {:tools (array/slice tools 2)}})
                   (send {:id id :result {:tools (array/slice tools 0 2) :nextCursor "p2"}}))
    "tools/call" (let [args (get-in message [:params :arguments])]
                   (case (get-in message [:params :name])
                     "add" (send {:id id :result {:content [{:type "text" :text "sum"}]
                                                  :structuredContent {:sum (+ (args :a) (args :b))}}})
                     "fail" (send {:id id :result {:isError true :content [{:type "text" :text "it broke"}]}})
                     # Marks its arrival, then answers once the client opens the gate.
                     "gate" (do
                              (spit (args :started) "")
                              (var waited 0)
                              (while (and (not (os/stat (args :go))) (< (++ waited) 500)) (os/sleep 0.01))
                              (send {:id id :result {:content [{:type "text" :text (if (os/stat (args :go)) "opened" "closed")}]}}))
                     # Never answered: the client cancels it (notifications/cancelled).
                     "hold" nil
                     "cancelled" (send {:id id :result {:content [{:type "text" :text (json-encode cancelled)}]}})
                     "env" (send {:id id :result {:content [{:type "text" :text (or (os/getenv "MCP_FIXTURE") "unset")}]}})
                     (send {:id id :error {:code -32602 :message "unknown tool"}})))
    "notifications/cancelled" (array/push cancelled (message :params))
    nil (when (= id "srv-ping") (set pinged true))
    nil))
