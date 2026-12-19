# Run by tests/web-search.janet in a host of its own, started with search keys bound to the
# loopback fake providers (OMP_SEARCH_ORIGIN): each search runs as a cell under the session's
# :web grant, through the native web request with the key injected by the host.
(def origin (os/getenv "OMP_SEARCH_ORIGIN"))
(defn at [path] (string origin path))
(def endpoints {"brave" (at "/brave") "tavily" (at "/tavily") "exa" (at "/exa")
                "perplexity" (at "/perplexity") "kagi" (at "/kagi")})

(def web (open-eval-session :timeout 20 :limits {:web true}))
(def evaluate (session-evaluator web))
(defn search [args options]
  (def code (string "(with-dyns [:omp-web-search '" (string/format "%j" (merge {:endpoints endpoints} options))
                    "] (tool/web_search" (string/join (seq [[k v] :pairs args] (string/format " %j %j" k v))) "))"))
  (def reply (eval-in-session web code 60))
  (assert (reply :ok) (string "search failed: " (reply :error)))
  (reply :value))
(defn expect [text & parts]
  (each part parts (assert (string/find part text) (string "expected " (string/format "%j" part) " in:\n" text))))

# One top-level form: a cell's wait suspends the form, and the file's forms run in order.
(do
  # Brave: the result list in OMP's format (age from Brave's own text; tags become spaces, as in OMP).
  (def brave (search {:query "janet lang" :recency "week" :limit 2} {:model-roles-web "web/brave"}))
  (assert (= brave (string "[1] Janet Language (2 days ago)\n    https://janet-lang.org/\n    A Lisp .\nSmall and embeddable.\n"
                           "[2] Janet docs\n    https://janet-lang.org/docs/"))
          brave)

  # Tavily: a synthesized answer, then `## Sources`; ISO dates become ages.
  (expect (search {:query "what is janet" :limit 3} {:model-roles-web "web/tavily"})
          "Janet is a Lisp.\n\n## Sources\n1 source\n[1] Janet (" "y ago)\n    https://janet-lang.org/\n    Janet home")

  # Exa: site:/after: become native filters; the scope filter drops the off-site result.
  (def exa (search {:query "fibers site:janet-lang.org after:2024-01-01"} {:model-roles-web "web/exa"}))
  (expect exa "Note: removed 1 source outside `site:janet-lang.org`; the answer text is unfiltered and may draw on them\n**Fibers**: Cooperative threads.\n\n## Sources\n1 source\n[1] Fibers" "https://janet-lang.org/docs/fibers/")
  (assert (not (string/find "example.com" exa)) exa)

  # Perplexity: answer, sources from its citations, `## Citations` and `## Related`.
  (expect (search {:query "janet fibers" :max_tokens 100} {:model-roles-web "web/perplexity"})
          "Fibers are coroutines [1].\n\n## Sources\n1 source\n[1] Fiber docs\n    https://janet-lang.org/docs/fibers/\n    About fibers"
          "## Citations\n1 citation\n[1] Fiber docs\n    https://janet-lang.org/docs/fibers/"
          "## Related\n2 questions\n- How do fibers yield?\n- What is ev?")

  # Kagi: buckets, related searches and the direct answer.
  (expect (search {:query "janet"} {:model-roles-web "web/kagi"})
          "Janet is a language.\n\n## Sources\n2 sources\n[1] Janet\n    https://janet-lang.org/\n    Home"
          "[2] [News] Janet 2.0\n    https://news.example/janet" "## Related\n1 question\n- janet vs lua")

  # SearXNG, self-hosted (SEARXNG_ENDPOINT): its token is bound to that origin at startup.
  (expect (search {:query "janet !!g"} {:model-roles-web "web/searxng" :searxng-endpoint (at "/searx")})
          "[1] Searx hit\n    https://searx.example/hit\n    via searx" "## Related\n1 question\n- janet peg")

  # Fallback: Brave refuses the key, Tavily answers and the note names the failure.
  (expect (search {:query "janet"} {:model-roles-web "web/brave" :retry-fallback-chains-web ["web/tavily"] :endpoints {"brave" (at "/status/401") "tavily" (at "/tavily")}})
          "Note: answered by Tavily after Brave failed (Brave authorization failed (401). Check API key or base URL)\nJanet is a Lisp.")
  # Every engine failing: OMP's combined error.
  (expect (search {:query "janet"} {:model-roles-web "web/brave" :retry-fallback-chains-web ["web/tavily"]
                                    :endpoints {"brave" (at "/status/500") "tavily" (at "/status/402")}})
          "Error: All web search providers failed: brave: Brave API error (500): server exploded; tavily: tavily: 402 credits exhausted")

  # The automatic chain (OMP's default) runs the first engine with a credential: Parallel has
  # none and hosted search is not here, so Exa answers; keyless engines stay off.
  (expect (search {:query "fibers"} {:providers-web-keyless false}) "**Fibers**: Cooperative threads.")
  # A pinned family only while providers.webSearchProviderChoice is on.
  (expect (search {:query "janet" :provider "tavily"} {:providers-web-search-provider-choice true :model-roles-web "web/brave" :retry-fallback-chains-web ["web/tavily"]})
          "Janet is a Lisp.")
  # Its choices are the chain's families: anything else is refused by the contract.
  (expect ((eval-in-session web `(with-dyns [:omp-web-search {:providers-web-search-provider-choice true :model-roles-web "web/brave"}]
                             (tool/web_search "janet" :provider "kagi"))` 30) :error)
          "invalid field provider")
  (assert (string/find "unknown or null field provider" ((eval-in-session web "(tool/web_search :query \"x\" :provider \"brave\")" 30) :error)))

  # Missing keys: an explicit engine without its key fails (or the chain falls through to the
  # next engine, naming it); an automatic one is skipped.
  (expect (search {:query "janet"} {:model-roles-web "web/jina"}) "Note: answered by Exa after Jina failed")
  (expect (search {:query "janet"} {:model-roles-web "web/jina" :retry-fallback-chains-web []})
          "Error: Jina web search is unavailable. Configure its credentials or select the automatic provider chain.")
  (expect (search {:query "janet"} {:model-roles-web "web/jina" :retry-fallback-chains-web ["web/brave"]})
          "Note: answered by Brave after Jina failed (Jina web search is unavailable")
  (expect (search {:query "janet"} {:model-roles-web "web/startpage" :retry-fallback-chains-web []}) "Error: Startpage web search is not available in omp native (web/startpage)")
  (expect (search {:query "janet"} {:retry-fallback-chains-web [] :providers-web-keyless false}) "Error: No web search model configured.")

  # Natively: a key goes only to its bound origin, only in its header, and only search keys go.
  (expect (search {:query "janet"} {:model-roles-web "web/brave" :endpoints {"brave" (string/replace "127.0.0.1" "localhost" (at "/brave"))}})
          "credential is not bound to origin: BRAVE_API_KEY http://localhost:")
  (defn raw-call [& fields] ((eval-in-session web (string/format "(cap/call ;%j)" (array ;fields)) 30) :error))
  (expect (raw-call "web-api" "GET" (at "/brave") "X-Subscription-Token: mine" "" "BRAVE_API_KEY" "" "1000")
          "header would override the credential")
  (expect (raw-call "web-api" "GET" (at "/brave") "" "" "OMP_TEST_KEY" "" "1000") "not a web search credential: OMP_TEST_KEY")
  (expect (raw-call "web-api" "GET" (at "/brave") "" "" "BRAVE_API_KEY" "x\r\nEvil: 1" "1000") "unsafe credential header")
  (expect (raw-call "web-api" "PUT" (at "/brave") "" "" "" "" "1000") "only GET and POST")
  (expect (raw-call "web-api" "GET" "http://10.1.2.3/" "" "" "" "" "1000") "not on the public internet")
  (assert (= "no" ((eval-in-session web `(cap/call "web-key" "OMP_TEST_KEY")` 30) :value)))
  (assert (= "yes" ((eval-in-session web `(cap/call "web-key" "BRAVE_API_KEY")` 30) :value)))

  # The model tool: the same function through a cell, with the host's options.
  (def tool (worker-tool (web-search-tool {:model-roles-web "web/brave" :endpoints endpoints}) evaluate))
  (assert (= "web_search" (tool :name)))
  (assert (deep= @["query" "recency" "limit" "max_tokens" "temperature" "num_search_results"]
                 (map string (map first (tool :params)))))
  (expect ((tool :run) {:query "janet lang" :limit 1}) "[1] Janet Language (2 days ago)")
  (def choosing (worker-tool (web-search-tool {:providers-web-search-provider-choice true :model-roles-web "web/brave" :retry-fallback-chains-web ["web/tavily"]}) evaluate))
  (assert (deep= {:type "string" :enum ["auto" "brave" "tavily"]} (get (last (choosing :params)) 4)))

  # Untrusted turns and sessions without the web grant are refused, not searched.
  (put web :untrusted true)
  (expect ((eval-in-session web `(tool/web_search "janet")` 30) :error) "refused for an untrusted turn")
  (put web :untrusted false)
  (def offline (open-eval-session :timeout 20 :limits {}))
  (expect ((eval-in-session offline `(with-dyns [:omp-web-search {:model-roles-web "web/brave"}] (tool/web_search "janet"))` 30) :error)
          "refused: this session may not use the web")
  (close-eval-session offline)
  (close-eval-session web)
  (print "web-search child: ok"))
