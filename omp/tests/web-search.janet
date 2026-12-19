# OMP's web_search (agent/omp-web-search.janet, web_search.odin): query directives and
# OMP's output text checked in Janet; then a host of its own, started with search keys bound
# to this file's loopback fake providers, searches through them (tests/fixtures/
# web-search-child.janet) while the fakes record what reached them.
(def port (+ 5 (scan-number (or (os/getenv "OMP_TEST_PORT") "18471"))))
(def origin (string "http://127.0.0.1:" port))

# Directives: native filters for engines that have them, operators for those that parse them.
(def q (omp-parse-search-query `rust "async io" site:docs.rs -site:reddit.com after:2024-01-01 -foo OR bar`))
(assert (deep= @["docs.rs"] (q :sites)))
(assert (deep= @["reddit.com"] (q :excluded-sites)))
(assert (= "2024-01-01" (q :after)))
(assert (= `rust "async io" -foo OR bar site:docs.rs -site:reddit.com after:2024-01-01`
           (omp-format-search-query q {:phrases true :negation true :or true :site true :fields true :dates true})))
(assert (= `rust "async io" bar` (omp-format-search-query q {:phrases true})))
(assert (= "plain words" (omp-format-search-query (omp-parse-search-query "plain words") {})))
(assert (= "docs.rs" (omp-format-search-query (omp-parse-search-query "site:docs.rs") {})))

# OMP's formatForLLM: notes, answer, sources with ages and 240-character snippets,
# citations, related questions, search queries.
(def long-snippet (string/repeat "x" 300))
(assert (= (string "Note: one\nAnswer.\n\n## Sources\n2 sources\n[1] A (1d ago)\n    https://a/\n    "
                   (string/repeat "x" 239) "…\n[2] B (2024-01-01)\n    https://b/\n\n## Citations\n1 citation\n"
                   "[1] https://c/\n    https://c/\n    cited\n\n## Related\n1 question\n- why?\nSearch queries: 4\n- q1\n- q2\n- q3")
           (omp-format-search-response
             {:answer "Answer." :sources [{:title "A" :url "https://a/" :snippet long-snippet :age-seconds 90000}
                                          {:title "B" :url "https://b/" :published-date "2024-01-01"}]
              :citations [{:url "https://c/" :cited-text "cited"}] :related ["why?"]
              :search-queries ["q1" "q2" "q3" "q4"]}
             ["one"])))
(assert (= "[1] A\n    https://a/" (omp-format-search-response {:sources [{:title "A" :url "https://a/"}]})))
(assert (= "3y ago" (omp-search-format-age (* 3 366 86400))))
(assert (= 1704153600 (omp-search-date-seconds "2024-01-02")))

# The chain: OMP's default, or the role then its fallbacks; families for the provider argument.
(assert (deep= @["parallel" "hosted" "exa" "firecrawl" "searxng" "startpage" "duckduckgo" "ecosia" "google" "mojeek" "public"]
               (omp-web-search-families {})))
(def chain (omp-web-search-chain {:model-roles-web "web/brave" :retry-fallback-chains-web ["web/tavily" "anthropic/claude-x"]}))
(assert (deep= @[["brave" true] ["tavily" true] ["anthropic" true]] (map |[($ :family) ($ :explicit)] chain)))
(def opts (omp-web-search-options @{"modelRoles" @{"web" "web/kagi"} "providers" @{"webKeyless" false "webSearchProviderChoice" true}}))
(assert (and (= "web/kagi" (opts :model-roles-web)) (= false (opts :providers-web-keyless)) (opts :providers-web-search-provider-choice)))
(assert (and (opts :web-search-enabled) (opts :exa-enabled) (opts :providers-openai-external-web-access)
             (nil? (opts :retry-fallback-chains-web))) "the declared defaults")
(assert (= true ((omp-web-search-options @{"providers" @{"webKeyless" "no"}}) :providers-web-keyless)) "a refused value is the default")

# Fake providers: each records its request and answers in its API's shape.
(def requests @{})
(defn- read-request [conn]
  (def buf @"")
  (var head-end nil)
  (while (and (nil? head-end) (:read conn 4096 buf)) (set head-end (string/find "\r\n\r\n" buf)))
  (def [start & lines] (string/split "\r\n" (string/slice buf 0 head-end)))
  (def headers @{})
  (each line lines
    (def colon (string/find ":" line))
    (put headers (string/ascii-lower (string/slice line 0 colon)) (string/trim (string/slice line (+ colon 1)))))
  (def size (scan-number (get headers "content-length" "0")))
  (while (< (- (length buf) head-end 4) size) (:read conn 4096 buf))
  (def [method target] (string/split " " start))
  (def [path query] (string/split "?" target 0 2))
  {:method method :path path :query (or query "") :headers headers :body (string/slice buf (+ head-end 4))})

(def answers
  {"/brave/res/v1/web/search"
   {:web {:results [{:title "Janet <b>Language</b>" :url "https://janet-lang.org/" :description "A <b>Lisp</b>."
                     :extra_snippets ["Small and embeddable."] :age "2 days ago"}
                    {:title "bad" :url "ftp://janet-lang.org/"}
                    {:title "Janet docs" :url "https://janet-lang.org/docs/"}
                    {:title "Third" :url "https://third.example/"}]}}
   "/tavily/search"
   {:answer " Janet is a Lisp. " :request_id "r1"
    :results [{:title "Janet" :url "https://janet-lang.org/" :content "Janet home" :published_date "2020-05-01"}]}
   "/exa/search"
   {:requestId "e1"
    :results [{:title "Fibers" :url "https://janet-lang.org/docs/fibers/" :highlights ["Fibers are"] :summary "Cooperative threads."}
              {:title "Elsewhere" :url "https://example.com/fibers" :highlights ["other"]}]}
   "/perplexity/chat/completions"
   {:id "p1" :model "sonar-pro" :choices [{:message {:role "assistant" :content "Fibers are coroutines [1]."}}]
    :citations ["https://janet-lang.org/docs/fibers/"]
    :search_results [{:title "Fiber docs" :url "https://janet-lang.org/docs/fibers/" :snippet "About fibers"}
                     {:title "Uncited" :url "https://uncited.example/"}]
    :related_questions ["How do fibers yield?" "What is ev?"] :usage {:prompt_tokens 5 :completion_tokens 7}}
   "/kagi/api/v1/search"
   {:meta {:trace "t1"}
    :data {:search [{:url "https://janet-lang.org/" :title "Janet" :snippet "Home"}]
           :news [{:url "https://news.example/janet" :title "Janet 2.0"}]
           :related_search [{:title "janet vs lua"}]
           :direct_answer [{:snippet "Janet is a language."}]}}
   "/searx/search"
   {:results [{:title "Searx hit" :url "https://searx.example/hit" :content " via searx "}] :suggestions ["janet peg"]}})

(def- status-peg (peg/compile ~(* "/status/" (<- (some :d)))))
(defn- answer [conn]
  (def req (read-request conn))
  (put requests (req :path) (array/push (or (requests (req :path)) @[]) req))
  (def status (if-let [[code] (peg/match status-peg (req :path))] code "200"))
  (def body (cond (= status "500") "server exploded"
                  (not= status "200") "nope"
                  (json-encode (or (answers (req :path)) {:error "no such fixture"}))))
  (:write conn (string "HTTP/1.1 " status " X\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: "
                       (length body) "\r\n\r\n" body)))

(def server (net/listen "127.0.0.1" port))
(ev/go (fn [] (net/accept-loop server (fn [conn] (defer (:close conn) (try (answer conn) ([err] (eprint "fake provider: " err))))))))

(def home (string (or (os/getenv "TMPDIR") "/tmp") "/omp-web-search-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(os/mkdir home)
(defer (do (:close server) (remove-tree home))
  (def bindings (string/join (map |(string $ "=" origin) ["BRAVE_API_KEY" "TAVILY_API_KEY" "EXA_API_KEY" "PERPLEXITY_API_KEY" "KAGI_API_KEY"]) ";"))
  (def modules (filter |(not (empty? $)) (string/split "\n" (string (slurp "agent/MODULES")))))
  (def child (os/spawn [(os/getenv "OMP_BIN") ;modules "tests/support.janet" "tests/fixtures/web-search-child.janet"]
                       :pe {"PATH" (os/getenv "PATH") "HOME" home "OMP_DATA" (string home "/data")
                            "OMP_SEARCH_ORIGIN" origin "OMP_WEB_ALLOW_LOOPBACK" "yes"
                            "OMP_CREDENTIAL_BINDINGS" bindings
                            "BRAVE_API_KEY" "brave-secret" "TAVILY_API_KEY" "tavily-secret" "EXA_API_KEY" "exa-secret"
                            "PERPLEXITY_API_KEY" "pplx-secret" "KAGI_API_KEY" "kagi-secret"
                            "SEARXNG_ENDPOINT" (string origin "/searx") "SEARXNG_TOKEN" "searx-token"
                            :out :pipe :err :pipe}))
  (def out (string (or (:read (child :out) :all) "")))
  (def err (string (or (:read (child :err) :all) "")))
  (def exit (os/proc-wait child))
  (assert (and (= 0 exit) (string/find "web-search child: ok" out)) (string "child failed:\n" out err))

  (defn first-request [path] (first (or (requests path) (errorf "no request reached %s" path))))
  # Brave: GET with its query parameters; the key only in X-Subscription-Token.
  (def brave (first-request "/brave/res/v1/web/search"))
  (assert (= "GET" (brave :method)))
  (assert (= "q=janet%20lang&count=2&extra_snippets=true&text_decorations=false&safesearch=moderate&freshness=pw" (brave :query))
          (brave :query))
  (assert (= "brave-secret" (get-in brave [:headers "x-subscription-token"])))
  (assert (nil? (get-in brave [:headers "authorization"])))
  # Tavily: POST JSON with a bearer key.
  (def tavily (first-request "/tavily/search"))
  (assert (= "Bearer tavily-secret" (get-in tavily [:headers "authorization"])))
  (assert (deep= @{:query "what is janet" :search_depth "basic" :max_results 3 :include_answer "advanced" :include_raw_content false}
                 (json-decode (tavily :body))) (tavily :body))
  # Exa: x-api-key; site:/after: as includeDomains/startPublishedDate, the query left plain.
  (def exa (first-request "/exa/search"))
  (assert (= "exa-secret" (get-in exa [:headers "x-api-key"])))
  (assert (deep= @{:query "fibers" :numResults 10 :type "lite" :contents @{:highlights @{:maxCharacters 500}}
                   :includeDomains @["janet-lang.org"] :startPublishedDate "2024-01-01"}
                 (json-decode (exa :body))) (exa :body))
  # Perplexity: chat completions with OMP's search options and system prompt.
  (def pplx (json-decode ((first-request "/perplexity/chat/completions") :body)))
  (assert (= "Bearer pplx-secret" (get-in (first-request "/perplexity/chat/completions") [:headers "authorization"])))
  (assert (and (= "sonar-pro" (pplx :model)) (= 100 (pplx :max_tokens)) (= 20 (pplx :num_search_results))
               (= false (pplx :stream)) (= "janet fibers" (get-in pplx [:messages 1 :content]))
               (string/has-prefix? "Web research assistant" (get-in pplx [:messages 0 :content]))))
  # Kagi: bearer key, OMP's v1 search body.
  (def kagi (first-request "/kagi/api/v1/search"))
  (assert (= "Bearer kagi-secret" (get-in kagi [:headers "authorization"])))
  (assert (deep= @{:query "janet" :workflow "search" :limit 10} (json-decode (kagi :body))))
  # SearXNG: JSON format, external bangs stripped, the self-hosted token as a bearer.
  (def searx (first-request "/searx/search"))
  (assert (= "q=janet&format=json&pageno=1" (searx :query)) (searx :query))
  (assert (= "Bearer searx-token" (get-in searx [:headers "authorization"])))
  # Brave's refusal was asked once (then Tavily answered); no key went anywhere else.
  (assert (= 1 (length (requests "/status/401/res/v1/web/search"))))
  (each [path reqs] (pairs requests)
    (each r reqs
      (each [name value] (pairs (r :headers))
        (each secret ["brave-secret" "tavily-secret" "exa-secret" "pplx-secret" "kagi-secret" "searx-token"]
          (when (string/find secret value)
            (assert (or (string/has-prefix? (string "/" (first (string/split "-" secret))) path)
                        (and (= secret "pplx-secret") (string/has-prefix? "/perplexity" path))
                        (and (= secret "searx-token") (string/has-prefix? "/searx" path))
                        (string/has-prefix? "/status/" path))
                    (string secret " reached " path)))))))
  (print "web-search fixtures passed"))
