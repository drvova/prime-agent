# MCP over stdio: the client, and cells reaching servers through hosted operations.
(def servers {:fixture {:command (os/getenv "PRIME_ODIN") :args ["agent/json.janet" "tests/mcp-server.janet"]
                        :env {:MCP_FIXTURE "configured"}}
              :missing {:command "/nonexistent/server"}})
(def mcp (new-mcp servers))
(defer (mcp-close mcp)
  (assert (deep= @["fixture" "missing"] (mcp-server-names mcp)))
  (assert (deep= @["add" "fail" "env"] (map |($ :name) (mcp-tools mcp "fixture"))) "pages are followed")
  (assert (deep= @{:sum 5} (mcp-call-tool mcp "fixture" "add" {:a 2 :b 3})))
  (assert (= "configured" (mcp-call-tool mcp "fixture" "env" {})) "configured env reaches the server")
  (assert (string/find "it broke" (try (mcp-call-tool mcp "fixture" "fail" {}) ([e] e))))
  (assert (string/find "unknown tool" (try (mcp-call-tool mcp "fixture" "nope" {}) ([e] e))))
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
  # Concurrent calls on one connection take turns.
  (def sums (ev/chan))
  (each n [1 2] (ev/go (fn [] (ev/give sums ((mcp-call-tool mcp "fixture" "add" {:a n :b n}) :sum)))))
  (assert (= 6 (+ (ev/take sums) (ev/take sums))))

  # Cells reach MCP only with shell access, through hosted operations.
  (def owner (open-eval-session :timeout 20 :handlers (mcp-handlers mcp) :limits {:root "." :access :shell}))
  (defer (close-eval-session owner)
    (assert (= "@[\"fixture\" \"missing\"]" ((eval-cell owner `(mcp-list)`) :value)))
    (assert (= "3" ((eval-cell owner `(length (mcp-list "fixture"))`) :value)))
    (assert (= "5" ((eval-cell owner `((mcp-call "fixture" "add" {:a 2 :b 3}) :sum)`) :value)))
    (assert (string/find "it broke" ((eval-cell owner `(mcp-call "fixture" "fail")`) :error))))
  (def reader (open-eval-session :timeout 5 :limits {:root "." :access :read}))
  (defer (close-eval-session reader)
    (assert (= "unknown capability request" ((eval-cell reader `(mcp-list)`) :error))))
  (each [access granted] [[:shell true] [:write false]]
    (def a (open-agent {:registry (standard-registry) :provider :openai :model "m" :root "." :access access :mcp mcp}))
    (defer ((a :close))
      (assert (= granted (truthy? (get-in a [:session :handlers "mcp-call"]))) (string access))))
  (print "MCP fixtures passed"))
