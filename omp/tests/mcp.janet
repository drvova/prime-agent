# MCP over stdio: the client, and cells reaching servers through hosted operations.
(def servers {:fixture {:command (os/getenv "OMP_BIN") :args ["agent/json.janet" "tests/mcp-server.janet"]
                        :env {:MCP_FIXTURE "configured"}}
              :referenced {:command (os/getenv "OMP_BIN") :args ["agent/json.janet" "tests/mcp-server.janet"]
                           :env {:MCP_FIXTURE {:env "OMP_BIN"}}}
              :unset {:command "true" :env {:MCP_FIXTURE {:env "OMP_MCP_UNSET_VARIABLE"}}}
              :missing {:command "/nonexistent/server"}})
(def mcp (new-mcp servers))
(defer (mcp-close mcp)
  (assert (deep= @["fixture" "missing" "referenced" "unset"] (mcp-server-names mcp)))
  (assert (= (os/getenv "OMP_BIN") (mcp-call-tool mcp "referenced" "env" {})) "{\"env\": NAME} references resolve")
  (assert (string/find "reference for 'MCP_FIXTURE' is unavailable" (try (mcp-tools mcp "unset") ([e] e))))
  (assert (deep= @["add" "fail" "env" "gate" "hold" "cancelled"] (map |($ :name) (mcp-tools mcp "fixture"))) "pages are followed")
  (assert (deep= @{:sum 5} (mcp-call-tool mcp "fixture" "add" {:a 2 :b 3})))
  (assert (= "configured" (mcp-call-tool mcp "fixture" "env" {})) "configured env reaches the server")
  (assert (string/find "it broke" (try (mcp-call-tool mcp "fixture" "fail" {}) ([e] e))))
  (assert (string/find "has no tool 'nope'" (try (mcp-call-tool mcp "fixture" "nope" {}) ([e] e))))
  (assert (string/find "closed its connection" (try (mcp-tools mcp "missing" 5) ([e] e))))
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
    (assert (= "@[\"fixture\" \"missing\" \"referenced\" \"unset\"]" ((eval-cell owner `(map |($ :connectionId) (mcp-list :kind "connections"))`) :value)))
    (assert (string/find "name a server" ((eval-cell owner `(mcp-list)`) :error)))
    (assert (= "6" ((eval-cell owner `(length (mcp-list "fixture"))`) :value)))
    (assert (= "5" ((eval-cell owner `((mcp-call "fixture" "add" {:a 2 :b 3}) :sum)`) :value)))
    (assert (string/find "it broke" ((eval-cell owner `(mcp-call "fixture" "fail")`) :error))))
  (def reader (open-eval-session :timeout 5 :limits {:root "." :access :read}))
  (defer (close-eval-session reader)
    (assert (= "mcp-list: unknown capability request" ((eval-cell reader `(mcp-list "fixture")`) :error))))
  (each [access granted] [[:shell true] [:write false]]
    (def a (open-agent {:registry (standard-registry) :provider :openai :model "m" :root "." :access access :mcp mcp}))
    (defer ((a :close))
      (assert (= granted (truthy? (get-in a [:session :handlers "mcp-call"]))) (string access)))))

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
