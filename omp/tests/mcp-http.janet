# MCP over Streamable HTTP: JSON and SSE replies, sessions, credentials bound natively from
# mcp.json at startup, transport policy, resources/prompts, namespaces and cancellation.
# The checks run in a child host started with its own OMP_DATA (holding mcp.json) and
# the tokens in its environment, so the binding is made exactly as at a real startup.
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))

(defn- fixture-state []
  (def body @"")
  (http-stream {:url (string origin "/state") :method "GET"} (fn [_ chunk] (buffer/push body chunk) nil))
  (json-decode body))

(defn- eventually [what f]
  (var ok nil)
  (for _ 0 500 (unless ok (set ok (f)) (unless ok (ev/sleep 0.01))))
  (assert ok what)
  ok)

(defn- child []
  (def data (os/getenv "OMP_DATA"))
  (def mcp (load-mcp (string data "/mcp.json")))
  # Secrets left the environment at startup; Janet holds only the credential's name.
  (each name ["MCP_FIXTURE_TOKEN" "MCP_FIXTURE_KEY" "OPENAI_API_KEY"] (assert (nil? (os/getenv name)) name))
  (assert (not (string/find "mcp-secret" (string/format "%q" mcp))))
  # The configured URL and headers stay templates in Janet, expanded natively per request.
  (assert (= "http://127.0.0.1:${MCP_FIXTURE_PORT}/keyed" (get-in mcp [:servers "keyed" :url])))
  (assert (deep= {"X-Note" "${MCP_FIXTURE_NOTE}"} (get-in mcp [:servers "keyed" :headers])))
  (assert (get (credential-info "mcp:keyed" (string origin "/keyed")) :bound) "bound to the expanded URL's origin")
  (assert (get (credential-info "mcp:remote" (string origin "/sse")) :bound))
  (assert (get (credential-info "mcp:remote" (string origin "/anything")) :bound) "bound to the origin")
  (assert (not (get (credential-info "mcp:remote" (string "http://localhost:" port "/sse")) :bound)))
  (assert (not (get (credential-info "mcp:stealer" (string origin "/sse")) :bound)) "provider keys are never rebound")
  (assert (not (get (credential-info "mcp:cleartext" "http://example.com/mcp") :bound)))
  # The credential goes only in its bound header.
  (assert (string/find "not allowed" (try (native/http-open {:url (string origin "/sse") :credential "mcp:remote"
                                                              :auth {:header "x-api-key" :prefix ""}})
                                        ([e] e))))
  (defer (mcp-close mcp)
    # SSE replies, with the server's ping answered on the way, the session id and the
    # protocol version sent back on every request.
    (assert (deep= @["add" "hold" "forget" "odd name!"] (map |($ :name) (mcp-tools mcp "remote"))) "pages are followed")
    (assert (deep= @{:sum 5} (mcp-call-tool mcp "remote" "add" {:a 2 :b 3})))
    (assert (string/find "takes no argument 'c'" (try (mcp-call-tool mcp "remote" "add" {:a 1 :c 2}) ([e] e)))
            "a closed schema refuses undeclared arguments before sending")
    (assert (string/find "has no tool" (try (mcp-call-tool mcp "remote" "nope" {}) ([e] e))))
    # JSON replies, no credential.
    (assert (deep= @{:sum 7} (mcp-call-tool mcp "plain" "add" {:a 3 :b 4})))
    (assert (deep= @{:sum 9} (mcp-call-tool mcp "keyed" "add" {:a 4 :b 5})) "a header credential and literal headers")
    (def seen (fixture-state))
    (assert (pos? (seen :pongs)) "the server's ping was answered")
    (assert (zero? (seen :protocol-missing)))
    (assert (= "ok" (get-in seen [:auth :/sse])) "every /sse request carried the bound credential")
    (assert (= "absent" (get-in seen [:auth :/json])) "no credential where none is configured")
    (assert (= "absent" (get-in seen [:auth :/keyed])))
    # Refusals: cleartext remote URLs, unbound credentials, literal secrets, Janet-side retargeting.
    (assert (string/find "URL is not allowed" (try (mcp-tools mcp "cleartext") ([e] e))))
    (assert (string/find "not bound" (try (mcp-tools mcp "stealer") ([e] e))))
    (assert (string/find "credentials for 'unset' are not available" (try (mcp-tools mcp "unset") ([e] e))))
    (assert (string/find "carries a secret" (try (mcp-tools mcp "literal") ([e] e))))
    (def moved (new-mcp {:remote {:type "http" :url (string "http://localhost:" port "/sse") :bearerTokenEnvVar "MCP_FIXTURE_TOKEN"}}))
    (assert (string/find "not bound" (try (mcp-tools moved "remote") ([e] e))) "a changed URL gets no credential")
    (assert (not= "mixed" (get-in (fixture-state) [:auth :/sse])))
    # Resources, templates and prompts.
    (assert (= "fixture://readme" (get-in (mcp-list-operation mcp {:op "list_resources" :server "remote"} 10) [0 :uri])))
    (assert (= "contents of fixture://readme"
               (get-in (mcp-list-operation mcp {:op "read_resource" :server "remote" :uri "fixture://readme"} 10) [:contents 0 :text])))
    (assert (= 1 (length (mcp-list-operation mcp {:op "list_resource_templates" :server "plain"} 10))))
    (assert (= "greet" (get-in (mcp-list-operation mcp {:op "list_prompts" :server "plain"} 10) [0 :name])))
    (assert (= "Hello, Ada!" (get-in (mcp-list-operation mcp {:op "get_prompt" :server "plain" :name "greet" :arguments {:who "Ada"}} 10)
                                     [:messages 0 :content :text])))
    (def found (mcp-list-operation mcp {:op "search_tools" :query "ADD" :limit 5} 10))
    (assert (deep= @["keyed" "plain" "remote"] (sort (map |($ :connectionId) (found :tools)))))
    # A forgotten session ends the connection; the next call opens a new one.
    (mcp-call-tool mcp "plain" "forget" {})
    (assert (string/find "ended the session" (try (mcp-call-tool mcp "plain" "add" {:a 1 :b 1}) ([e] e))))
    (assert (deep= @{:sum 2} (mcp-call-tool mcp "plain" "add" {:a 1 :b 1})))

    # Cancellation: one caller's cancel stops its request and tells the server, while
    # another caller keeps using the same connection.
    (each server ["remote" "plain"]
      (def cancel @{:cancelled false})
      (def done (ev/chan 1))
      (def before (length ((fixture-state) :held)))
      (ev/go (fn [] (ev/give done (try (mcp-call-tool mcp server "hold" {} 30 cancel) ([e] (string "raised: " e))))))
      (eventually "the held call arrived" |(> (length ((fixture-state) :held)) before))
      (def held (last ((fixture-state) :held)))
      (assert (deep= @{:sum 3} (mcp-call-tool mcp server "add" {:a 1 :b 2} 10 @{:cancelled false})) "another caller is served")
      (put cancel :cancelled true)
      (assert (= "raised: cancelled" (ev/take done)))
      (eventually "the server was told" |(find |(and (= held ($ :requestId)) (= "the caller stopped waiting" ($ :reason)))
                                            ((fixture-state) :cancelled)))
      (assert (deep= @{:sum 4} (mcp-call-tool mcp server "add" {:a 2 :b 2})) (string server " still serves")))

    # Cells: namespaces (server/tool) mounted after a cell lists a server, and an agent's
    # cancel stopping its cell's MCP request.
    (def a (open-agent {:registry (standard-registry) :provider :openai :model "m" :root "." :access :shell :mcp mcp}))
    (defer ((a :close))
      (def run (get-in a [:agent :tools "eval" :run]))
      (def listed (run {:code `(length (mcp-list "remote"))`}))
      (assert (string/has-prefix? "4" listed))
      (assert (string/find "[mcp] MCP tools callable as functions now:" listed) listed)
      (assert (string/find "remote/add" listed))
      (assert (string/find "remote/odd-name!" listed) "names are spelled for symbols")
      (assert (= "11" (run {:code `((remote/add :a 5 :b 6) :sum)`})))
      (assert (= "12" (run {:code `((remote/add {:a 5} :b 7) :sum)`})) "an argument struct, keywords winning")
      (assert (string/find "is not an option" (try (run {:code `(remote/add :c 1)`}) ([e] e))))
      (assert (= "odd" (run {:code `(remote/odd-name!)`})))
      (assert (string/find "rows 7" (run {:code `(string "rows " (length (mcp-list :kind "connections")))`})) "no remount, no notice")
      (assert (string/find "needs a server" (try (run {:code `(mcp-list :kind "prompts")`}) ([e] e))))
      (assert (string/find "does not apply" (try (run {:code `(mcp-list "remote" :uri "x")`}) ([e] e))))
      (assert (= "\"contents of fixture://readme\"" (run {:code `(string/format "%j" (get-in (mcp-list "remote" :kind "resources" :uri "fixture://readme") [:contents 0 :text]))`})))
      (def before (length ((fixture-state) :held)))
      (def done (ev/chan 1))
      (ev/go (fn [] (ev/give done (try (run {:code `(mcp-call "remote" "hold")`}) ([e] (string "raised: " e))))))
      (eventually "the cell's call arrived" |(> (length ((fixture-state) :held)) before))
      (def held (last ((fixture-state) :held)))
      ((a :cancel))
      (assert (string/find "cancelled" (ev/take done)))
      (eventually "the cell's request was cancelled" |(find |(= held ($ :requestId)) ((fixture-state) :cancelled)))))
  # Closing releases the sessions.
  (assert (>= (length ((fixture-state) :deleted)) 2) "sessions are released with DELETE")
  (print "MCP HTTP fixtures passed"))

(defn- parent []
  (def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/mcp-http-server.janet"] :p))
  (defer (do (os/proc-kill server) (os/proc-wait server))
    (eventually "fixture server did not start"
                |(= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
    (def data (string (or (os/getenv "TMPDIR") "/tmp") "/prime-mcp-http-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
    (os/mkdir data)
    (defer (do (os/rm (string data "/mcp.json")) (os/rmdir data))
      (spit (string data "/mcp.json")
            (json-encode {:mcpServers
                          {:remote {:type "http" :url (string origin "/sse") :bearerTokenEnvVar "MCP_FIXTURE_TOKEN"}
                           :plain {:type "http" :url (string origin "/json")}
                           :keyed {:url "http://127.0.0.1:${MCP_FIXTURE_PORT}/keyed"
                                   :headers {:X-Fixture-Key {:env "MCP_FIXTURE_KEY"} :X-Note "${MCP_FIXTURE_NOTE}"}}
                           :cleartext {:type "http" :url "http://example.com/mcp" :bearerTokenEnvVar "MCP_FIXTURE_TOKEN"}
                           :unset {:type "http" :url (string origin "/sse") :bearerTokenEnvVar "MCP_FIXTURE_UNSET"}
                           :stealer {:type "http" :url (string origin "/sse") :bearerTokenEnvVar "OPENAI_API_KEY"}
                           :literal {:type "http" :url (string origin "/sse") :headers {:Authorization "Bearer mcp-secret"}}}}))
      (def env (merge (os/environ) {"OMP_DATA" data "MCP_HTTP_CHILD" "1" "MCP_FIXTURE_TOKEN" "mcp-secret"
                                    "MCP_FIXTURE_KEY" "key-secret" "OPENAI_API_KEY" "sk-provider"
                                    "MCP_FIXTURE_PORT" port "MCP_FIXTURE_NOTE" "literal"}))
      (def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
      (def status (os/execute [(os/getenv "OMP_BIN") ;modules "tests/support.janet" "tests/mcp-http.janet"] :pe env))
      (assert (= 0 status) "the child's checks failed")
      (def seen (fixture-state))
      (assert (= "ok" (get-in seen [:auth :/sse])) "the provider key never reached the fixture"))))

(if (os/getenv "MCP_HTTP_CHILD") (child) (parent))
