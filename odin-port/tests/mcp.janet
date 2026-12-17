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
