# MCP over stdio: the client, and cells reaching servers through hosted operations.
(def deaf-starts (string (or (os/getenv "TMPDIR") "/tmp") "/prime-mcp-deaf-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
# Builtins only: servers get no PATH. The host expands ${NAME} in arguments; these name no variable.
(def deaf-script
  `echo started >> "$DEAF_STARTS"
  answer() { id=${line#*\"id\":}; id=${id%%[,\}]*}; printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$1"; }
  read line; answer '{"capabilities":{"tools":{}}}'
  read line
  read line; exec 0<&-; answer '{"tools":[{"name":"t","inputSchema":{"type":"object"}}]}'`)
(def servers {:fixture {:command (os/getenv "OMP_BIN") :args ["agent/json.janet" "tests/mcp-server.janet"]
                        :env {:MCP_FIXTURE "configured"}}
              :referenced {:command (os/getenv "OMP_BIN") :args ["agent/json.janet" "tests/mcp-server.janet"]
                           :env {:MCP_FIXTURE {:env "OMP_BIN"}}}
              :unset {:command "true" :env {:MCP_FIXTURE {:env "OMP_MCP_UNSET_VARIABLE"}}}
              :missing {:command "/nonexistent/server"}
              # Lists its tools only after closing its input, so a call's write is what fails.
              :deaf {:command "/bin/sh" :args ["-c" deaf-script] :env {:DEAF_STARTS deaf-starts}}})
(def mcp (new-mcp servers))
(defer (mcp-close mcp)
  (assert (deep= @["deaf" "fixture" "missing" "referenced" "unset"] (mcp-server-names mcp)))
  (assert (= (os/getenv "OMP_BIN") (mcp-call-tool mcp "referenced" "env" {})) "{\"env\": NAME} references resolve")
  (assert (string/find "reference for 'MCP_FIXTURE' is unavailable" (try (mcp-tools mcp "unset") ([e] e))))
  (assert (deep= @["add" "fail" "env" "gate" "hold" "cancelled"] (map |($ :name) (mcp-tools mcp "fixture"))) "pages are followed")
  (assert (deep= @{:sum 5} (mcp-call-tool mcp "fixture" "add" {:a 2 :b 3})))
  (assert (= "configured" (mcp-call-tool mcp "fixture" "env" {})) "configured env reaches the server")
  (assert (string/find "it broke" (try (mcp-call-tool mcp "fixture" "fail" {}) ([e] e))))
  (assert (string/find "has no tool 'nope'" (try (mcp-call-tool mcp "fixture" "nope" {}) ([e] e))))
  (def missing-reason (try (mcp-tools mcp "missing" 5) ([e] e)))
  (assert (string/find "closed its connection" missing-reason) (string/format "%q" missing-reason))
  # A write that finds the server gone reports it as a read does, and the next call reopens it.
  (defer (os/rm deaf-starts)
    (each starts [1 2]
      (def deaf-reason (try (mcp-call-tool mcp "deaf" "t" {} 5) ([e] e)))
      (assert (string/find "MCP server 'deaf' closed its connection" deaf-reason) (string/format "%q" deaf-reason))
      (assert (= starts (length (string/find-all "started" (slurp deaf-starts)))) "the next call reopens it")))
  (assert (string/find "unknown MCP server" (try (mcp-tools mcp "other") ([e] e))))

  # A call waits off the event loop: the server holds its answer until this fiber, still
  # running, has seen the call arrive and opened the gate.
  (def gate (string (or (os/getenv "TMPDIR") "/tmp") "/prime-mcp-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
  (def answered (ev/chan))
  (ev/go (fn [] (ev/give answered (mcp-call-tool mcp "fixture" "gate" {:started (string gate ".started") :go (string gate ".go")}))))
  (var waited 0)
  (while (not (os/stat (string gate ".started")))
    (assert (< (++ waited) 1000) "the call did not arrive")
    (ev/sleep 0.01))
  (spit (string gate ".go") "")
  (assert (= "opened" (ev/take answered)))
  (each suffix [".started" ".go"] (os/rm (string gate suffix)))
  # A cancelled call stops waiting and tells the server; the connection serves on.
  (def cancel @{:cancelled false})
  (def held (ev/chan 1))
  (ev/go (fn [] (ev/give held (try (mcp-call-tool mcp "fixture" "hold" {} 30 cancel) ([e] (string "raised: " e))))))
  # Pipe order makes this deterministic: the call is sent, then its cancellation.
  (put cancel :cancelled true)
  (assert (= "raised: cancelled" (ev/take held)))
  (def told (json-decode (mcp-call-tool mcp "fixture" "cancelled" {})))
  (assert (= 1 (length told)))
  (assert (= "the caller stopped waiting" (get-in told [0 :reason])))
  (assert (deep= @{:sum 4} (mcp-call-tool mcp "fixture" "add" {:a 2 :b 2})))
  # Concurrent calls on one connection take turns.
  (def sums (ev/chan))
  (each n [1 2] (ev/go (fn [] (ev/give sums ((mcp-call-tool mcp "fixture" "add" {:a n :b n}) :sum)))))
  (assert (= 6 (+ (ev/take sums) (ev/take sums))))

  # Cells reach MCP only with shell access, through hosted operations.
  (def owner (open-eval-session :timeout 20 :handlers (mcp-handlers mcp) :limits {:root "." :access :shell}))
  (defer (close-eval-session owner)
    (assert (= "@[\"deaf\" \"fixture\" \"missing\" \"referenced\" \"unset\"]" ((eval-in-session owner `(map |($ :connectionId) (mcp-list :kind "connections"))`) :value)))
    (assert (string/find "name a server" ((eval-in-session owner `(mcp-list)`) :error)))
    (assert (= "6" ((eval-in-session owner `(length (mcp-list "fixture"))`) :value)))
    (assert (= "5" ((eval-in-session owner `((mcp-call "fixture" "add" {:a 2 :b 3}) :sum)`) :value)))
    (assert (string/find "it broke" ((eval-in-session owner `(mcp-call "fixture" "fail")`) :error))))
  (def reader (open-eval-session :timeout 5 :limits {:root "." :access :read}))
  (defer (close-eval-session reader)
    (assert (= "mcp-list: unknown capability request" ((eval-in-session reader `(mcp-list "fixture")`) :error))))
  (each [access granted] [[:shell true] [:write false]]
    (def a (open-agent {:registry (standard-registry) :provider :openai :model "m" :root "." :access access :mcp mcp}))
    (defer ((a :close))
      (assert (= granted (truthy? (get-in a [:session :handlers "mcp-call"]))) (string access)))))

# Each enabled server is a cell (agent/mcp.janet mcp-cell): its tools reach the model in
# the one tool table, a model's call takes eval's path (the hosted mcp-call), /reload
# re-reads the config and re-lists, and /mcp reads the registry.
(assert (= "mcp__fixture_add" (mcp-tool-name "Fixture" "add")))
(assert (= "mcp__my_server_screenshot" (mcp-tool-name "my--Server" "My_Server.screenshot")) "OMP's spelling and prefix strip")
(assert (= "mcp__server_tool" (mcp-tool-name "--" "!")))
(assert (= 64 (length (mcp-tool-name "s" (string/repeat "x" 80)))))
(def cells-dir (string (or (os/getenv "TMPDIR") "/tmp") "/omp-mcp-cells-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(os/mkdir cells-dir)
(def cells-config (string cells-dir "/mcp.json"))
(defn configure [servers] (spit cells-config (json-encode {:mcpServers servers})))
(configure {:fixture (servers :fixture) :off {:command "true" :enabled false} :broken {:command "/nonexistent/server"}})
(def configured (load-mcp-files [cells-config]))
(def rt (new-runtime (standard-registry)))
(def daemon (new-daemon {:registry (rt :registry) :runtime rt :mcp configured}))
(defn command [text]
  (def said @[])
  (daemon-command daemon text |(when (= "text" ($ :type)) (array/push said ($ :delta))))
  (string/join said))
(defer (do (daemon-close daemon) (mcp-close configured) (os/rm cells-config) (os/rmdir cells-dir))
  (def loaded (load-cells rt {:mcp configured}))
  (assert (deep= @[:mcp:fixture] (loaded :order)))
  (assert (string/find "closed its connection" (get-in loaded [:refusals 0 :error])) "a server that does not open is its cell's refusal")
  (def listing (command "/mcp"))
  (each line ["fixture  stdio  " "  6 tools: mcp__fixture_add, mcp__fixture_cancelled, mcp__fixture_env, "
              "broken  stdio  /nonexistent/server  refused: " "off  stdio  true  (disabled)"]
    (assert (string/find line listing) listing))
  # A scripted model: each turn calls the tool, then answers.
  (def requests @[])
  (defn model [request _]
    (array/push requests request)
    (if (= :tool-result (get-in (last (request :messages)) [:role]))
      {:role :assistant :stop :stop :usage (usage) :content [{:type :text :text "done"}]}
      {:role :assistant :stop :tool-use :usage (usage)
       :content [{:type :tool-call :id (string "c" (length requests)) :name "mcp__fixture_add" :arguments {:a 2 :b 3}}]}))
  (defn agent [access]
    (def a (open-agent {:registry (rt :registry) :provider :openai :model "m" :root "." :access access
                        :mcp configured :runtime rt :system "s"}))
    (put (a :agent) :call model)
    a)
  (defn last-result [a] (last (seq [e :in (get-in a [:context :history]) :when (= :tool-result (get-in e [:message :role]))] (e :message))))
  (def a (agent :shell))
  (defer ((a :close))
    ((a :run) "add")
    (def offered (find |(= "mcp__fixture_add" ($ :name)) ((first requests) :tools)))
    (assert offered "the server's tool is in the first request")
    (assert (= "Add" (offered :description)))
    (assert (deep= (freeze (offered :parameters))
                   {:type "object" :properties {:a {:type "number"} :b {:type "number"}} :required ["a" "b"]})
            (string/format "the server's schema without $schema: %j" (offered :parameters)))
    (assert (= "{\"sum\":5}" (get-in (last-result a) [:content 0 :text])) "the call reached the server")
    (assert (nil? ((last-result a) :error)))
    ((a :run) "add" nil "webhook")
    (assert ((last-result a) :error) "an untrusted turn's call is refused")
    (assert (string/find "refused for an untrusted turn" (get-in (last-result a) [:content 0 :text]))
            (get-in (last-result a) [:content 0 :text]))
    # Removed from the config, the server's tools go at /reload, from the next request on.
    (configure {:off {:command "true" :enabled false}})
    (assert (string/find "Reloaded." (command "/reload")))
    (assert (nil? (find |(string/has-prefix? "mcp__" $) (keys (rt :tools)))))
    (array/clear requests)
    ((a :run) "add")
    (assert (nil? (find |(string/has-prefix? "mcp__" ($ :name)) ((first requests) :tools))))
    (assert (string/find "unknown tool mcp__fixture_add" (get-in (last-result a) [:content 0 :text])))
    (assert (= "off  stdio  true  (disabled)" (command "/mcp")))
    # Back in the config, /reload lists it again.
    (configure {:fixture (servers :fixture)})
    (command "/reload")
    (assert (get (rt :tools) "mcp__fixture_add")))
  # MCP needs :shell access: other sessions are not offered the tools.
  (def w (agent :write))
  (defer ((w :close))
    (assert (nil? (get (agent-tools (w :agent)) "mcp__fixture_add")))))

# A server's tool a provider would refuse (its schema not an object schema, a malformed
# required, an oversized description or schema), or whose name another tool took, is
# refused alone: the rest of its server runs, and /mcp and the cell's refusals say why. Of
# colliding names (server a's tool b_c and server a_b's tool c are both mcp__a_b_c; dup and
# Dup) the first server, and the first tool name, keeps it (OMP's stable winner).
(defn listing [tools] (merge (servers :fixture) {:env {:MCP_FIXTURE_TOOLS (json-encode tools)}}))
(def object {:type "object"})
(def checked-config (string cells-dir "-checked.json"))
(spit checked-config
      (json-encode {:mcpServers {:a (listing [{:name "b_c" :inputSchema object}])
                                 :a_b (listing [{:name "c" :inputSchema object} {:name "d" :inputSchema object}])
                                 :checked (listing [{:name "plain" :description "Plain" :inputSchema {:type "object" :properties {:x {:type "string"}}}}
                                                    {:name "untyped" :inputSchema {:properties {}}}
                                                    {:name "bare"}
                                                    {:name "dup" :description "lower" :inputSchema object}
                                                    {:name "Dup" :description "upper" :inputSchema object}
                                                    {:name "scalar" :inputSchema {:type "string"}}
                                                    {:name "listed" :inputSchema [1 2]}
                                                    {:name "nulls" :inputSchema {:type "object" :required [nil]}}
                                                    {:name "props" :inputSchema {:type "object" :properties "x"}}
                                                    {:name "wordy" :description (string/repeat "w" 20000) :inputSchema object}
                                                    {:name "huge" :inputSchema {:type "object" :properties {:x {:description (string/repeat "h" 70000)}}}}])}}))
(def checked (load-mcp-files [checked-config]))
(def crt (new-runtime (standard-registry)))
(defer (do (unload-cells crt) (mcp-close checked) (os/rm checked-config))
  (def loaded (load-cells crt {:mcp checked}))
  (assert (deep= @[:mcp:a :mcp:a_b :mcp:checked] (loaded :order)) (string/format "%q" loaded))
  (assert (deep= @["mcp__a_b_c" "mcp__a_b_d" "mcp__checked_bare" "mcp__checked_dup" "mcp__checked_plain" "mcp__checked_untyped"]
                 (sort (keys (crt :tools)))))
  (assert (= :mcp:a (get-in crt [:tools "mcp__a_b_c" :cell])) "the first server keeps a colliding name")
  (assert (= "upper" (get-in crt [:tools "mcp__checked_dup" :description])) "the first tool name keeps a colliding name")
  (assert (deep= {:type "object" :properties {}} (freeze (get-in crt [:tools "mcp__checked_untyped" :schema]))))
  (assert (deep= {:type "object" :properties {}} (freeze (get-in crt [:tools "mcp__checked_bare" :schema]))))
  (def reasons (seq [r :in (loaded :refusals)] (assert (r :part)) [(r :id) (r :error)]))
  (each [id text] [[:mcp:a_b "tool c: duplicate tool mcp__a_b_c"] [:mcp:checked "tool dup: duplicate tool mcp__checked_dup"]
                   [:mcp:checked "tool scalar: its inputSchema has type \"string\", not \"object\""]
                   [:mcp:checked "tool listed: its inputSchema is not an object"]
                   [:mcp:checked "tool nulls: its inputSchema's required is not a list of strings"]
                   [:mcp:checked "tool props: its inputSchema's properties is not an object"]
                   [:mcp:checked "tool wordy: its description is 20000 bytes (at most 16384)"]
                   [:mcp:checked "tool huge: its inputSchema is "]]
    (assert (find |(and (= id ($ 0)) (string/has-prefix? text ($ 1))) reasons) (string/format "%s missing from %q" text reasons)))
  (assert (= 8 (length reasons)) (string/format "%q" reasons))
  (def report (mcp-report checked crt))
  (each line ["a_b  stdio  " "  1 tools: mcp__a_b_d\n    refused tool c: duplicate tool mcp__a_b_c"
              "    refused tool scalar: its inputSchema has type"]
    (assert (string/find line report) report)))

# OMP's ${NAME} references are expanded natively where the server starts: the config Janet
# holds keeps the templates, and the server gets the values.
(os/setenv "OMP_MCP_FIXTURE_TOKEN" "fixture-token-value")
(def templated (new-mcp {:templated {:command "${OMP_BIN}" :args ["agent/json.janet" "${OMP_MCP_UNSET_DIR:-tests}/mcp-server.janet"]
                                     :env {:MCP_FIXTURE "Bearer ${OMP_MCP_FIXTURE_TOKEN}"}}}))
(defer (mcp-close templated)
  (def config (get-in templated [:servers "templated"]))
  (assert (= "${OMP_BIN}" (config :command)))
  (assert (not (string/find "fixture-token-value" (string/format "%q" templated))) "the variable's value is not in Janet's config")
  (assert (= "Bearer fixture-token-value" (mcp-call-tool templated "templated" "env" {})) "the server gets the expanded value")
  (print "MCP fixtures passed"))
