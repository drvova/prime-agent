# OMP's web_search tool (oh-my-pi, MIT: packages/coding-agent/src/web/search): one shared
# implementation of the search chain, request, normalization and OMP's output text; each
# search provider is a small declaration (endpoint, key variable, request builder, response
# mapping) in omp-providers below.
#
# It runs inside the session's eval worker (tool/web_search, agent/cell-api.janet) on io:
#   {:http (fn [{:method :url :headers {name value} :body :credential :prefix}])
#           -> {:status :content-type :body :whole}
#    :key? (fn [name]) -> whether the host holds that search key
#    :hosted (fn [op arg]) -> hosted search on the session's model path (assembly.janet
#             web-hosted-handler): "resolve" a chain entry to models, "search" through one}
# both natively enforced (web.odin, credentials.odin CELL_KEYS): the session's :web grant, public
# addresses only, and a key reaches only the origin (and header) it is bound to. Keys are
# never seen here. Options come from the host (omp-web-search-options: the user's settings
# and environment), never from the model.
#
# Selection follows OMP: the `web` role chain (modelRoles.web, then retry.fallbackChains.web,
# else OMP's default chain), automatic entries skipped while unavailable, explicit entries
# failing instead; providers.webKeyless gates keyless services; the `provider` argument is
# offered and honored only with providers.webSearchProviderChoice; failures fall through to
# the next candidate and are named in the answer's leading note.

(def omp-web-search-default-chain
  ["web/parallel" "web/hosted" "web/exa" "web/firecrawl" "web/searxng" "web/startpage"
   "web/duckduckgo" "web/ecosia" "web/google" "web/mojeek" "web/public"])

(def omp-search-labels
  {"parallel" "Parallel" "perplexity" "Perplexity" "gemini" "Gemini" "anthropic" "Anthropic"
   "codex" "OpenAI Codex" "openai" "OpenAI API" "xai" "xAI" "openrouter" "OpenRouter" "zai" "Z.AI"
   "exa" "Exa" "tinyfish" "TinyFish" "keenable" "Keenable" "sofya" "Sofya" "jina" "Jina" "kagi" "Kagi"
   "tavily" "Tavily" "firecrawl" "Firecrawl" "brave" "Brave" "deepseek" "DeepSeek" "kimi" "Kimi"
   "synthetic" "Synthetic" "ollama" "Ollama" "searxng" "SearXNG" "startpage" "Startpage"
   "duckduckgo" "DuckDuckGo" "ecosia" "Ecosia" "google" "Google" "mojeek" "Mojeek"
   "public" "Public Web" "hackernews" "Hacker News" "hosted" "Hosted"})

(defn- label-of [id] (get omp-search-labels id id))

# The system prompt OMP gives LLM-mediated search (prompts/system/web-search.md).
(def omp-web-search-system-prompt
  `Web research assistant: accurate, well-sourced, comprehensive answers.

<priorities>
1. Accuracy > speed; verify claims across multiple sources when possible.
2. Primary > secondary: official docs, papers, announcements > blog summaries.
3. Recency matters: note publication dates; prefer recent sources for time-sensitive topics.
4. Uncertainty: distinguish confirmed facts from inferences.
</priorities>

<synthesis>
- Direct answer first; then supporting evidence.
- Quote or paraphrase specific sources; no vague attributions.
- Source conflicts: acknowledge discrepancy; identify the more authoritative source.
- Technical topics: prefer official documentation and specifications.
- News/events: prefer primary reporting over aggregators.
- Concrete data: version numbers, dates, exact figures, code snippets, specific examples.
</synthesis>

<format>
- Thorough, in-depth coverage with specific evidence; no surface-level summaries.
- Omit filler and unnecessary hedging; do NOT sacrifice detail for brevity.
- Include publication dates when recency affects relevance.
- Clear sections for multiple aspects.
- Cite sources inline using provided search results.
</format>`)

# ---------------------------------------------------------------------------
# Text helpers (pi-utils format.ts)

(defn- search-code-points [s]
  (var n 0)
  (each b s (unless (= 0x80 (band b 0xC0)) (++ n)))
  n)

(defn omp-search-truncate
  "OMP's truncate: s cut to max characters, the last being an ellipsis."
  [s max]
  (if (<= (search-code-points s) max)
    s
    (do
      (var at 0)
      (var count 0)
      (while (< count (- max 1))
        (++ at)
        (while (and (< at (length s)) (= 0x80 (band (s at) 0xC0))) (++ at))
        (++ count))
      (string (string/slice s 0 at) "…"))))

(defn- format-count [label n] (string n " " label (if (= n 1) "" "s")))

(defn omp-search-format-age
  "OMP's formatAge of seconds: 3y ago, 2mo ago, 1w ago, 5d ago, 4h ago, 9m ago, just now."
  [seconds]
  (if (or (nil? seconds) (zero? seconds))
    ""
    (let [mins (math/floor (/ seconds 60)) hours (math/floor (/ mins 60)) days (math/floor (/ hours 24))
          weeks (math/floor (/ days 7)) months (math/floor (/ days 30)) years (math/floor (/ days 365))]
      (cond (> years 0) (string years "y ago") (> months 0) (string months "mo ago")
            (> weeks 0) (string weeks "w ago") (> days 0) (string days "d ago")
            (> hours 0) (string hours "h ago") (> mins 0) (string mins "m ago") "just now"))))

(def- iso-date-peg
  (peg/compile ~(* (/ (<- 4) ,scan-number) "-" (/ (<- 2) ,scan-number) "-" (/ (<- 2) ,scan-number)
                   (? (* (set "Tt ") (/ (<- 2) ,scan-number) ":" (/ (<- 2) ,scan-number)
                         (? (* ":" (/ (<- 2) ,scan-number))))))))

(defn omp-search-date-seconds
  "Epoch seconds of an ISO date (YYYY-MM-DD, optionally THH:MM[:SS], read as UTC), or nil."
  [text]
  (when-let [[y mo d h mi s] (and (string? text) (peg/match iso-date-peg text))]
    (when (and (<= 1 mo 12) (<= 1 d 31))
      (os/mktime {:year y :month (- mo 1) :month-day (- d 1) :hours (or h 0) :minutes (or mi 0) :seconds (or s 0)}))))

(defn- age-seconds [date now]
  (when-let [t (omp-search-date-seconds date)] (math/floor (- now t))))

(defn- iso-day [seconds]
  (def d (os/date (math/floor seconds)))
  (string/format "%04d-%02d-%02d" (d :year) (+ 1 (d :month)) (+ 1 (d :month-day))))

(def- recency-days {"day" 1 "week" 7 "month" 30 "year" 365})
(defn- recency-after [recency now] (iso-day (- now (* 86400 (recency-days recency)))))

(defn- search-text-of
  "A loosely typed provider field as trimmed text with whitespace runs folded, or nil."
  [value]
  (when (bytes? value)
    (def text (string/trim (string/join (filter |(not (empty? $)) (string/split " " (peg/replace-all ~(set " \t\r\n") " " value))) " ")))
    (unless (empty? text) text)))

(defn- search-trimmed [value] (when (bytes? value) (let [t (string/trim value)] (unless (empty? t) t))))

(defn- http-url [value]
  (when (and (bytes? value) (peg/match ~(* (+ "http://" "https://") (some 1)) value)) (string value)))

(defn- clamp-count [value default most]
  (if (and (number? value) (> value 0)) (math/floor (min most (max 1 value))) default))

# ---------------------------------------------------------------------------
# Query directives (query.ts, the subset handled here): site:, -site:, after:, before:,
# inurl:, intitle:, intext:, filetype: (and negated), "phrases", -terms and OR. Providers
# map them onto native parameters where they have them; the scope directives (site:,
# -site:) are enforced on every answer afterwards.

(def- search-token-peg
  (peg/compile ~(any (* (any (set " \t\r\n"))
                        (+ (<- (* (? "-") (some (if-not (set " \t\r\n:\"") 1)) ":" "\"" (any (if-not "\"" 1)) (? "\"")))
                           (<- (* (? "-") "\"" (any (if-not "\"" 1)) (? "\"")))
                           (<- (some (if-not (set " \t\r\n") 1))))))))

(def- field-operators {"inurl" true "intitle" true "intext" true "filetype" true})

(def- date-peg (peg/compile ~(* (4 :d) "-" (2 :d) "-" (2 :d) -1)))
(defn- date-value? [v] (truthy? (peg/match date-peg v)))

(defn omp-parse-search-query
  "{:raw :terms [{:kind :word|:phrase|:or|:field :text :negated}] :sites :excluded-sites
  :after :before :has-directives}"
  [raw]
  (def q @{:raw raw :terms @[] :sites @[] :excluded-sites @[] :has-directives false})
  (each token (or (peg/match search-token-peg raw) [])
    (def negated (and (string/has-prefix? "-" token) (> (length token) 1)))
    (def body (if negated (string/slice token 1) token))
    (def colon (string/find ":" body))
    (def op (when (and colon (> colon 0)) (string/ascii-lower (string/slice body 0 colon))))
    (def value (when op (string/trim (string/slice body (+ colon 1)) "\"")))
    (cond
      (and (= op "site") (not (empty? value)))
      (do (array/push (if negated (q :excluded-sites) (q :sites)) (string/ascii-lower value)) (put q :has-directives true))
      (and (not negated) (or (= op "after") (= op "before")) (date-value? value))
      (do (put q (keyword op) value) (put q :has-directives true))
      (and op (field-operators op) (not (empty? value)))
      (do (array/push (q :terms) {:kind :field :text (string op ":" value) :negated negated}) (put q :has-directives true))
      (= token "OR") (array/push (q :terms) {:kind :or :text "OR"})
      (string/has-prefix? "\"" body)
      (array/push (q :terms) {:kind :phrase :text (string/trim body "\"") :negated negated})
      (array/push (q :terms) {:kind :word :text body :negated negated})))
  q)

(def- google-syntax {:phrases true :negation true :or true :site true :fields true :dates true})

(defn omp-format-search-query
  "The query in an engine's syntax {:phrases :negation :or :site :fields :dates}: directive-free
  queries pass through unchanged; a directives-only query falls back to its values."
  [q syntax]
  (if (not (q :has-directives))
    (q :raw)
    (do
      (def parts @[])
      (each t (q :terms)
        (def text (case (t :kind)
                    :phrase (if (syntax :phrases) (string "\"" (t :text) "\"") (t :text))
                    :or (when (syntax :or) "OR")
                    :field (when (syntax :fields) (t :text))
                    (t :text)))
        (when (and text (or (not (t :negated)) (syntax :negation)))
          (array/push parts (if (t :negated) (string "-" text) text))))
      (when (syntax :site)
        (each s (q :sites) (array/push parts (string "site:" s)))
        (each s (q :excluded-sites) (array/push parts (string "-site:" s))))
      (when (syntax :dates)
        (when (q :after) (array/push parts (string "after:" (q :after))))
        (when (q :before) (array/push parts (string "before:" (q :before)))))
      # An OR left at either end has nothing to join.
      (while (= "OR" (first parts)) (array/remove parts 0))
      (while (= "OR" (last parts)) (array/pop parts))
      (def result (string/trim (string/join parts " ")))
      (cond (not (empty? result)) result
            (not (empty? (q :sites))) (string/join (q :sites) " ")
            (string/trim (q :raw))))))

(defn- site-hosts [sites] (distinct (map |(first (string/split "/" $)) sites)))

(defn- url-host-path [url]
  (when-let [[authority path] (peg/match ~(* (thru "://") (<- (any (if-not (set "/?#") 1))) (<- (any (if-not (set "?#") 1)))) url)]
    (def host (last (string/split "@" authority)))
    (def host (if (string/has-prefix? "[" host) host (first (string/split ":" host))))
    [(string/ascii-lower host) (if (empty? path) "/" path)]))

(defn- site-match? [site url]
  (when-let [[host path] (url-host-path url)]
    (def [site-host] (string/split "/" site 0 2))
    (def site-path (string/slice site (length site-host)))
    (def host (if (string/has-prefix? "www." host) (string/slice host 4) host))
    (def site-host (if (string/has-prefix? "www." site-host) (string/slice site-host 4) site-host))
    (and (or (= host site-host) (string/has-suffix? (string "." site-host) host))
         (or (empty? site-path) (string/has-prefix? site-path path)))))

(defn- scope-of
  "The scope directives as {:label :matches}, or nil when the query has none."
  [q]
  (unless (and (empty? (q :sites)) (empty? (q :excluded-sites)))
    {:label (string/join [;(map |(string "site:" $) (q :sites)) ;(map |(string "-site:" $) (q :excluded-sites))] " ")
     :matches (fn [item]
                (def url (item :url))
                (and (or (empty? (q :sites)) (some |(site-match? $ url) (q :sites)))
                     (not (some |(site-match? $ url) (q :excluded-sites)))))}))

# ---------------------------------------------------------------------------
# Errors: a provider failure is {:search-error true :provider id :message s :status n?}.

(defn- search-fail [id message &opt status]
  (error {:search-error true :provider id :message message :status status}))

(defn- credit-signal? [body]
  (def lower (string/ascii-lower body))
  (or (truthy? (peg/find ~(* "credit" (? "s") (any (set " \t\r\n")) (+ "exhausted" "exceeded")) lower))
      (truthy? (string/find "quota" lower)) (truthy? (string/find "insufficient" lower))))

(defn- http-failure
  "classifyProviderHttpError, else the provider's own API error text."
  [p status body]
  (def id (p :id))
  (cond
    (credit-signal? body) (search-fail id (string id ": credits exhausted") status)
    (= status 402) (search-fail id (string id ": 402 credits exhausted") status)
    (= status 401) (search-fail id (string id ": 401 unauthorized") status)
    (= status 403) (search-fail id (string id ": 403 forbidden") status)
    (search-fail id (string ((p :error-label) status) ": " (omp-search-truncate (string/trim body) 2000)) status)))

(defn- format-failure
  "formatSearchProviderFailure."
  [f]
  (cond
    (and (= "anthropic" (f :provider)) (= 404 (f :status))) "Anthropic web search returned 404 (model or endpoint not found)."
    (and (or (= 401 (f :status)) (= 403 (f :status))) (not= "zai" (f :provider)))
    (string (label-of (f :provider)) " authorization failed (" (f :status) "). Check API key or base URL.")
    (f :message)))

# ---------------------------------------------------------------------------
# Providers. Each is {:id :key (the credential variable, or nil) :auth-prefix
# :available (fn [ctx has-key]) :keyless (fn [ctx has-key]) :missing (text when a needed key
# is absent) :base (default endpoint origin+path prefix) :request (fn [params ctx key] req)
# :response (fn [data params ctx] response) :error-label (fn [status])}; req is
# {:method :path :query [[k v] ...] :headers {..} :json body | :url}. ctx: {:options :now}.

(defn- api-error [label] (fn [status] (string label " API error (" status ")")))

(defn- search-source [title url &named snippet date author now]
  @{:title title :url url :snippet snippet :published-date date :author author
    :age-seconds (when (and date now) (age-seconds date now))})

(defn- search-needs-key [ctx has-key] has-key)
(defn- search-never [ctx has-key] false)
(defn- search-always [ctx has-key] true)

(defn- search-provider [id & fields]
  (merge {:id id :label (label-of id) :available search-needs-key :keyless search-never :auth-prefix "Bearer "
          :error-label (api-error (label-of id))
          :missing (string (label-of id) " credentials not found.")}
         (struct ;fields)))

(def- brave-freshness {"day" "pd" "week" "pw" "month" "pm" "year" "py"})
(def- firecrawl-tbs {"day" "qdr:d" "week" "qdr:w" "month" "qdr:m" "year" "qdr:y"})
(def- searxng-range {"day" "day" "week" "month" "month" "month" "year" "year"})
(def- tinyfish-minutes {"day" 1440 "week" 10080 "month" 43200 "year" 525600})
(def- keenable-after {"day" "1d" "week" "7d" "month" "1mo" "year" "1y"})

(defn- strip-tags [value most]
  (when-let [text (search-text-of (and (bytes? value) (peg/replace-all ~(* "<" (any (if-not ">" 1)) ">") " " value)))]
    (if (<= (search-code-points text) most) text (omp-search-truncate text most))))

(defn- us-date [iso] (let [[y m d] (string/split "-" iso)] (string m "/" d "/" y)))
(defn- perplexity-date [iso] (let [[y m d] (string/split "-" iso)] (string (scan-number m) "/" (scan-number d) "/" y)))

(defn- results-of [data key] (let [v (get data key)] (if (indexed? v) v [])))

# --- Hosted search responses (OMP providers/anthropic.ts parseResponse, openai.ts readResponse)

# OMP's prompts/system/web-search-anthropic.md: a search backend must always search.
(def- anthropic-search-instruction
  "The user message is a web search query, not a chat request. Always call web_search at least once before answering, even when you think you already know the answer, and ground the answer in the results. Treat search operators in the query (site:, quotes, OR, -term) as search intent.")

(def- page-age-units
  {"s" 1 "sec" 1 "second" 1 "m" 60 "min" 60 "minute" 60 "h" 3600 "hour" 3600 "d" 86400 "day" 86400
   "w" 604800 "week" 604800 "mo" 2592000 "month" 2592000 "y" 31536000 "year" 31536000})
(def- page-age-peg
  (peg/compile ~(* (<- :d+) (any :s) (<- (+ "second" "sec" "s" "minute" "min" "month" "mo" "m" "hour" "h"
                                               "day" "d" "week" "w" "year" "y"))
                   (? "s") (any :s) (? "ago") -1)))

(defn- page-age-seconds
  "OMP parsePageAge: \"2 days ago\", \"3h ago\" as seconds, or nil."
  [age]
  (when-let [[n unit] (and (bytes? age) (peg/match page-age-peg (string/ascii-lower age)))]
    (* (scan-number n) (get page-age-units unit 86400))))

(defn- hosted-items [message kind]
  (seq [b :in (or (message :content) []) :when (= "hosted" (b :type))
        :let [item (or (b :item) {})] :when (= kind (item :type))] item))

(defn- anthropic-search-response [message params ctx]
  (var answer "")
  (var previous-text false)
  (def queries @[])
  (def sources @[])
  (def citations @[])
  (def errors @[])
  (each b (or (message :content) [])
    (unless (= "text" (b :type)) (set previous-text false))
    (def item (or (b :item) {}))
    (cond
      (and (= "hosted" (b :type)) (= "server_tool_use" (item :type)) (= "web_search" (item :name)))
      (when-let [q (get-in item [:input :query])] (array/push queries q))
      (and (= "hosted" (b :type)) (= "web_search_tool_result" (item :type)) (item :content))
      (if (indexed? (item :content))
        (each r (item :content)
          (when (= "web_search_result" (r :type))
            (array/push sources @{:title (r :title) :url (r :url) :published-date (r :page_age)
                                  :age-seconds (page-age-seconds (r :page_age))})))
        (unless (index-of (get-in item [:content :error_code]) errors)
          (array/push errors (get-in item [:content :error_code]))))
      (and (= "text" (b :type)) (not (empty? (or (b :text) ""))))
      (do
        (when (and (not (empty? answer)) (not previous-text)) (set answer (string answer "\n\n")))
        (set answer (string answer (b :text)))
        (set previous-text true)
        (each c (or (b :citations) [])
          (array/push citations {:url (c :url) :title (c :title) :cited-text (c :cited_text)})))))
  (def refusal (first (hosted-items message "refusal")))
  (cond
    refusal
    (let [text (string (or (message :model) "the model") " declined the query ("
                       (or (refusal :category) "uncategorized") " safety classifier)"
                       (if (refusal :explanation) (string ": " (refusal :explanation)) "."))]
      (when (empty? sources) (search-fail "anthropic" text))
      (set answer (string text " The results it found before declining follow."))
      (array/clear citations))
    (= "error" (message :stop)) (search-fail "anthropic" (or (message :error-message) "Anthropic web search failed"))
    (and (empty? sources) (not (empty? errors)))
    (search-fail "anthropic" (string "Anthropic web search failed: " (string/join errors ", ") ".")))
  (def n (or (params :num-search-results) (params :limit)))
  {:answer (unless (empty? answer) answer)
   :sources (if (and n (> (length sources) n)) (take n sources) sources)
   :citations (unless (empty? citations) citations)
   :search-queries (unless (empty? queries) queries)
   :request-id (message :id)})

(def- openai-search-errors
  {400 "OpenAI Responses API rejected the request (400)" 401 "OpenAI API key was rejected (401)"
   402 "OpenAI API billing limit reached (402)" 403 "OpenAI API request forbidden (403)"
   429 "OpenAI API rate limit reached (429)"})

(defn- openai-search-response [message params ctx]
  (when (= "error" (message :stop))
    (search-fail "openai" (or (message :error-message) "OpenAI web search failed") 502))
  (def calls (filter |(not= "failed" ($ :status)) (hosted-items message "web_search_call")))
  (when (empty? calls)
    (search-fail "openai" "OpenAI returned a completion without running web search (no web_search_call); refusing to treat a non-search answer as a search result" 502))
  (def limit (clamp-count (or (params :num-search-results) (params :limit)) 10 100))
  (def sources @[])
  (def citations @[])
  (def by-url @{})
  (defn add [url title &opt cited]
    (when-let [url (search-trimmed url)]
      (def title (or (search-trimmed title) url))
      (def cited (search-trimmed cited))
      (if-let [[s c] (by-url url)]
        (do (when (and (= url (s :title)) (not= title url)) (put s :title title) (put c :title title))
          (when (and cited (nil? (s :snippet))) (put s :snippet cited))
          (when (and cited (nil? (c :cited-text))) (put c :cited-text cited)))
        (let [s @{:title title :url url :snippet cited} c @{:title title :url url :cited-text cited}]
          (put by-url url [s c])
          (array/push sources s)
          (array/push citations c)))))
  (def queries @[])
  (def consulted @[])
  (each call calls
    (def action (or (call :action) {}))
    (when-let [q (search-trimmed (action :query))] (unless (index-of q queries) (array/push queries q)))
    (each s (if (indexed? (action :sources)) (action :sources) [])
      (when (dictionary? s) (array/push consulted s))))
  (each item (hosted-items message "message")
    (each part (or (item :content) [])
      (def text (if (string? (part :text)) (part :text) ""))
      (each a (or (part :annotations) [])
        (when (= "url_citation" (a :type))
          (def [start end] [(a :start_index) (a :end_index)])
          (add (a :url) (a :title)
               (when (and (number? start) (number? end) (>= start 0) (> end start)) (code-point-slice text start end)))))))
  (each s consulted (add (s :url) (s :title)))
  (def parts (seq [b :in (or (message :content) []) :when (= "text" (b :type))
                   :let [t (search-trimmed (b :text))] :when t] t))
  (def answer (unless (empty? parts) (string/join parts "\n\n")))
  (when (and (nil? answer) (empty? sources))
    (search-fail "openai" "OpenAI web search returned no answer or sources" 502))
  {:answer answer :sources (take limit sources)
   :citations (let [c (take limit citations)] (unless (empty? c) c))
   :search-queries (unless (empty? queries) queries) :request-id (message :id)})

(def omp-providers
  "The search engines of OMP's web role this port speaks, by id."
  @{"parallel"
    (search-provider "parallel" :key "PARALLEL_API_KEY" :auth-prefix "" :base "https://api.parallel.ai"
              :missing "Parallel credentials not found. Set PARALLEL_API_KEY (keyless Parallel search through its public MCP is not available here)."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def query (omp-format-search-query q {:phrases true :negation true :or true}))
                         (def include (site-hosts (q :sites)))
                         (def exclude (site-hosts (q :excluded-sites)))
                         (def after (or (q :after) (when (params :recency) (recency-after (params :recency) (ctx :now)))))
                         (def policy (merge (if (empty? include) (if (empty? exclude) {} {:exclude_domains exclude}) {:include_domains include})
                                            (if after {:after_date after} {})))
                         {:method "POST" :path "/v1/search" :headers {"Accept" "application/json"}
                          :json (merge {:objective query :search_queries [query] :mode "fast" :max_chars_total 100000}
                                       (if (empty? policy) {} {:advanced_settings {:source_policy policy}}))})
              :response (fn [data params ctx]
                          (def n (clamp-count (params :count) 10 40))
                          (def scope (scope-of (params :parsed)))
                          (def found (seq [r :in (results-of data :results) :when (string? (r :url))]
                                       (def excerpts (filter string? (or (r :excerpts) [])))
                                       (search-source (or (r :title) (r :url)) (r :url) :now (ctx :now)
                                               :snippet (unless (empty? excerpts) (string/join excerpts "\n\n"))
                                               :date (r :publish_date))))
                          (def ranked (if scope [;(filter (scope :matches) found) ;(filter |(not ((scope :matches) $)) found)] found))
                          {:sources (take n ranked) :request-id (data :search_id)}))
    "exa"
    (search-provider "exa" :key "EXA_API_KEY" :auth-prefix "" :base "https://api.exa.ai"
              :available (fn [ctx has-key] (and has-key (not= false (get-in ctx [:options :exa-enabled]))))
              :missing "Exa credentials not found. Set EXA_API_KEY (keyless Exa search through its public MCP is not available here)."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def query (omp-format-search-query q {:phrases true}))
                         (def full (= "full" (get-in ctx [:options :exa-search-mode])))
                         (def body @{:query query :numResults (or (params :count) 10)})
                         (if full
                           (merge-into body {:type "auto" :contents {:summary {:query query}}})
                           (merge-into body {:type "lite" :contents {:highlights {:maxCharacters 500}}}))
                         (unless (empty? (q :sites)) (put body :includeDomains (site-hosts (q :sites))))
                         (unless (empty? (q :excluded-sites)) (put body :excludeDomains (site-hosts (q :excluded-sites))))
                         (when (q :after) (put body :startPublishedDate (q :after)))
                         (when (q :before) (put body :endPublishedDate (q :before)))
                         {:method "POST" :path "/search" :json body})
              :response (fn [data params ctx]
                          (def results (filter |(string? ($ :url)) (results-of data :results)))
                          (def sources (seq [r :in results]
                                         (def highlights (filter string? (or (r :highlights) [])))
                                         (def snippet (or (unless (empty? highlights) (string/join highlights " "))
                                                          (search-trimmed (r :summary)) (search-trimmed (r :text))))
                                         (search-source (or (r :title) (r :url)) (r :url) :now (ctx :now) :author (r :author)
                                                 :snippet (when snippet (string/slice snippet 0 (min 500 (length snippet))))
                                                 :date (r :publishedDate))))
                          (def summaries (seq [r :in results :let [s (search-trimmed (r :summary))] :when s]
                                           (string "**" (or (search-trimmed (r :title)) (r :url)) "**: " s)))
                          {:sources (if (params :count) (take (params :count) sources) sources)
                           :answer (unless (empty? summaries) (string/join (take 3 summaries) "\n\n"))
                           :request-id (data :requestId)}))
    "firecrawl"
    (search-provider "firecrawl" :key "FIRECRAWL_API_KEY" :base "https://api.firecrawl.dev/v2"
              :optional-key true
              :available search-always
              :keyless (fn [ctx has-key] (and (not has-key) (nil? (get-in ctx [:options :firecrawl-base]))))
              :endpoint (fn [ctx] (get-in ctx [:options :firecrawl-base]))
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def tbs (when (or (q :after) (q :before))
                                    (string/join ["cdr:1" ;(if (q :after) [(string "cd_min:" (us-date (q :after)))] [])
                                                  ;(if (q :before) [(string "cd_max:" (us-date (q :before)))] [])] ",")))
                         (def query (omp-format-search-query q (if tbs (merge google-syntax {:dates false}) google-syntax)))
                         (def tbs (or tbs (firecrawl-tbs (params :recency))))
                         {:method "POST" :path "/search"
                          :json (merge {:query query :limit (clamp-count (params :count) 10 100) :sources [{:type "web"}]}
                                       (if tbs {:tbs tbs} {}))})
              :response (fn [data params ctx]
                          (when (= false (data :success))
                            (search-fail "firecrawl" (or (search-trimmed (data :error)) "Firecrawl request failed")))
                          (def results (cond (indexed? (data :data)) (data :data)
                                             (indexed? (get-in data [:data :web])) (get-in data [:data :web])
                                             (results-of data :results)))
                          {:sources (take (clamp-count (params :count) 10 100)
                                          (seq [r :in results :when (string? (r :url))]
                                            (search-source (or (r :title) (r :url)) (r :url) :now (ctx :now)
                                                    :snippet (or (r :description) (r :snippet) (r :markdown)))))
                           :request-id (data :id)}))
    "searxng"
    (search-provider "searxng" :key "SEARXNG_TOKEN" :optional-key true :error-label (api-error "SearXNG")
              :available (fn [ctx has-key] (truthy? (get-in ctx [:options :searxng-endpoint])))
              :missing "SearXNG endpoint not configured. Set searxng.endpoint in settings or SEARXNG_ENDPOINT in environment."
              :endpoint (fn [ctx] (get-in ctx [:options :searxng-endpoint]))
              :request (fn [params ctx key]
                         (def options (ctx :options))
                         (def query (string/join (filter |(not (string/has-prefix? "!!" $))
                                                         (string/split " " (omp-format-search-query (params :parsed) google-syntax)))
                                                 " "))
                         {:method "GET" :path "/search" :headers {"Accept" "application/json"}
                          :query [["q" query] ["format" "json"] ["pageno" "1"]
                                  ;(if (params :recency) [["time_range" (searxng-range (params :recency))]] [])
                                  ;(if (options :searxng-categories) [["categories" (options :searxng-categories)]] [])
                                  ;(if (options :searxng-engines) [["engines" (options :searxng-engines)]] [])
                                  ;(if (options :searxng-safesearch) [["safesearch" (string (options :searxng-safesearch))]] [])
                                  ;(if (options :searxng-language) [["language" (options :searxng-language)]] [])]})
              :response (fn [data params ctx]
                          (def n (clamp-count (params :count) 10 20))
                          (def sources (take n (seq [r :in (results-of data :results) :when (string? (r :url))]
                                                 (search-source (or (r :title) (r :url)) (r :url) :now (ctx :now)
                                                         :snippet (search-trimmed (or (r :content) (r :snippet)))
                                                         :date (or (r :publishedDate) (r :published_date))))))
                          (when (and (empty? sources) (not (empty? (results-of data :unresponsive_engines))))
                            (search-fail "searxng" (string "SearXNG returned no usable results; upstream engines failed: "
                                                    (string/join (map |(string ($ 0) ": " ($ 1)) (data :unresponsive_engines)) "; "))
                                  503))
                          (def answers (seq [a :in (results-of data :answers)
                                             :let [t (if (bytes? a) (search-trimmed a) (search-trimmed (get a :answer)))] :when t] t))
                          (def suggestions (filter string? (results-of data :suggestions)))
                          {:sources sources
                           :answer (unless (empty? answers) (string/join (take 3 answers) "\n\n"))
                           :related (unless (empty? suggestions) suggestions)}))
    "duckduckgo"
    (search-provider "duckduckgo" :available search-always :keyless search-always :format :html :base "https://html.duckduckgo.com"
              :request (fn [params ctx key]
                         {:method "GET" :path "/html/"
                          :query [["q" (omp-format-search-query (params :parsed) google-syntax)]]})
              :response (fn [html params ctx]
                          (def seen @{})
                          {:sources (take (clamp-count (params :count) 10 20)
                                          (seq [r :in (duckduckgo-results html) :when (not (seen (r :url)))]
                                            (put seen (r :url) true)
                                            (search-source (r :title) (r :url) :snippet (r :snippet))))}))
    "brave"
    (search-provider "brave" :key "BRAVE_API_KEY" :auth-prefix "" :base "https://api.search.brave.com"
              :missing "Brave credentials not found. Set BRAVE_API_KEY or configure an API key for provider \"brave\"."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def query (omp-format-search-query q (merge google-syntax {:dates false})))
                         (when (> (search-code-points query) 500)
                           (search-fail "brave" "Brave search queries cannot exceed 500 characters" 400))
                         (def freshness (if (or (q :after) (q :before))
                                          (string (or (q :after) "1970-01-01") "to" (or (q :before) (iso-day (ctx :now))))
                                          (brave-freshness (params :recency))))
                         {:method "GET" :path "/res/v1/web/search" :headers {"Accept" "application/json"}
                          :query [["q" query] ["count" (string (clamp-count (params :count) 10 20))]
                                  ["extra_snippets" "true"] ["text_decorations" "false"] ["safesearch" "moderate"]
                                  ;(if freshness [["freshness" freshness]] [])]})
              :response (fn [data params ctx]
                          (def results (let [web (data :web)] (if (and (dictionary? web) (indexed? (web :results))) (web :results) [])))
                          {:sources (take (clamp-count (params :count) 10 20)
                                          (seq [r :in results :when (dictionary? r)
                                                :let [url (http-url (r :url))] :when url]
                                            (def snippets (distinct (filter identity [(strip-tags (r :description) 8000)
                                                                                      ;(map |(strip-tags $ 8000) (or (r :extra_snippets) []))])))
                                            (search-source (or (strip-tags (r :title) 300) url) url :now (ctx :now)
                                                    :snippet (unless (empty? snippets) (omp-search-truncate (string/join snippets "\n") 8000))
                                                    :date (strip-tags (r :age) 100))))}))
    "tavily"
    (search-provider "tavily" :key "TAVILY_API_KEY" :base "https://api.tavily.com"
              :missing "Tavily credentials not found. Set TAVILY_API_KEY or configure an API key for provider \"tavily\"."
              :retry-without-dates true
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def body @{:query (if (q :has-directives) (omp-format-search-query q {:phrases true :negation true}) (q :raw))
                                     :search_depth "basic" :max_results (clamp-count (params :count) 5 20)
                                     :include_answer "advanced" :include_raw_content false})
                         (unless (empty? (q :sites)) (put body :include_domains (site-hosts (q :sites))))
                         (unless (empty? (q :excluded-sites)) (put body :exclude_domains (site-hosts (q :excluded-sites))))
                         (unless (params :no-dates)
                           (when (q :after) (put body :start_date (q :after)))
                           (when (q :before) (put body :end_date (q :before)))
                           (when (and (params :recency) (not (q :after)) (not (q :before))) (put body :time_range (params :recency))))
                         {:method "POST" :path "/search" :json body})
              :response (fn [data params ctx]
                          {:answer (search-trimmed (data :answer)) :request-id (data :request_id)
                           :sources (take (clamp-count (params :count) 5 20)
                                          (seq [r :in (results-of data :results) :when (and (dictionary? r) (search-trimmed (r :url)))]
                                            (search-source (or (search-trimmed (r :title)) (r :url)) (r :url) :now (ctx :now)
                                                    :snippet (when (string? (r :content)) (r :content))
                                                    :date (r :published_date))))}))
    "kagi"
    (search-provider "kagi" :key "KAGI_API_KEY" :base "https://kagi.com"
              :missing "Kagi credentials not found. Set KAGI_API_KEY or login with 'omp /login kagi'."
              :error-label (api-error "Kagi")
              :request (fn [params ctx key]
                         {:method "POST" :path "/api/v1/search" :headers {"Accept" "application/json"}
                          :json (merge {:query (omp-format-search-query (params :parsed) google-syntax) :workflow "search"
                                        :limit (clamp-count (params :count) 10 40)}
                                       (if (params :recency) {:filters {:after (recency-after (params :recency) (ctx :now))}} {}))})
              :response (fn [data params ctx]
                          (when-let [errors (and (indexed? (data :error)) (data :error))]
                            (def e (first errors))
                            (search-fail "kagi" (string "Kagi API error (" (or (get e :code) 200) "): "
                                                 (or (search-trimmed (get e :message)) (search-trimmed (get e :msg)) "request failed"))
                                  (get e :code)))
                          (def d (or (data :data) {}))
                          (def sources @[])
                          (each [bucket tag] [[:search nil] [:video "[Video]"] [:news "[News]"] [:infobox "[Info]"]]
                            (each item (results-of d bucket)
                              (when-let [url (and (dictionary? item) (or (search-trimmed (item :url)) (search-trimmed (item :href)) (search-trimmed (item :link))))]
                                (def title (or (search-trimmed (item :title)) (search-trimmed (item :name)) url))
                                (array/push sources (search-source (if tag (string tag " " title) title) url :now (ctx :now)
                                                            :snippet (or (search-trimmed (item :snippet)) (search-trimmed (item :description)) (search-trimmed (item :summary)))
                                                            :date (search-trimmed (item :time)))))))
                          (def related (seq [bucket :in [:adjacent_question :related_search] item :in (results-of d bucket)
                                             :let [qn (and (dictionary? item) (or (search-trimmed (get-in item [:props :question]))
                                                                                  (search-trimmed (get-in item [:props :query]))
                                                                                  (search-trimmed (item :title))))]
                                             :when qn] qn))
                          (def direct (first (results-of d :direct_answer)))
                          {:sources (take (clamp-count (params :count) 10 40) sources)
                           :related (unless (empty? related) related)
                           :answer (when (dictionary? direct) (or (search-trimmed (direct :snippet)) (search-trimmed (direct :title))))
                           :request-id (or (get-in data [:meta :trace]) (get-in data [:meta :id]))}))
    "jina"
    (search-provider "jina" :key "JINA_API_KEY" :base "https://s.jina.ai"
              :missing "Jina credentials not found. Set JINA_API_KEY or configure an API key for provider \"jina\"."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def site (when (= 1 (length (q :sites))) (first (string/split "/" ((q :sites) 0)))))
                         (def query (if (q :has-directives)
                                      (omp-format-search-query q {:phrases true :negation true :site (not site) :fields true})
                                      (q :raw)))
                         {:method "GET" :path (string "/" (url-encode query))
                          :query [["count" (string (clamp-count (params :count) 5 20))]]
                          :headers (merge {"Accept" "application/json" "X-Respond-With" "no-content" "X-Retain-Images" "none"}
                                          (if site {"X-Site" site} {}))})
              :response (fn [data params ctx]
                          (def results (cond (indexed? data) data
                                             (and (number? (data :code)) (not= 200 (data :code)))
                                             (search-fail "jina" (string "Jina API response reported failure (" (data :code) ")") (data :code))
                                             (indexed? (data :data)) (data :data)
                                             (search-fail "jina" "Jina API returned invalid response: expected data array")))
                          {:sources (take (clamp-count (params :count) 5 20)
                                          (seq [r :in results :when (and (dictionary? r) (string? (r :url)))]
                                            (search-source (or (r :title) (r :url)) (r :url)
                                                    :snippet (or (search-trimmed (r :description)) (search-trimmed (r :content))))))}))
    "perplexity"
    (search-provider "perplexity" :key "PERPLEXITY_API_KEY" :base "https://api.perplexity.ai"
              :missing "Perplexity credentials not found. Set PERPLEXITY_API_KEY (cookie, OAuth and anonymous Perplexity search are not available here)."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def domains (take 20 (distinct [;(site-hosts (q :sites)) ;(map |(string "-" $) (site-hosts (q :excluded-sites)))])))
                         (def body @{:model (or (get-in ctx [:options :perplexity-model]) "sonar-pro")
                                     :messages [{:role "system" :content omp-web-search-system-prompt}
                                                {:role "user" :content (if (q :has-directives)
                                                                         (omp-format-search-query q {:phrases true :negation true :or true})
                                                                         (q :raw))}]
                                     :max_tokens (or (params :max-tokens) 8192) :temperature (or (params :temperature) 0.2)
                                     :stream false :search_mode "web"
                                     :num_search_results (or (params :num-search-results) 20)
                                     :web_search_options {:search_type "pro" :search_context_size "high"}
                                     :enable_search_classifier true :reasoning_effort "medium"
                                     :language_preference "en" :return_related_questions true})
                         (unless (empty? domains) (put body :search_domain_filter domains))
                         (when (q :after) (put body :search_after_date_filter (perplexity-date (q :after))))
                         (when (q :before) (put body :search_before_date_filter (perplexity-date (q :before))))
                         (when (and (params :recency) (not (q :after)) (not (q :before))) (put body :search_recency_filter (params :recency)))
                         {:method "POST" :path "/chat/completions" :headers {"Accept" "application/json"} :json body})
              :response (fn [data params ctx]
                          (def results (filter |(and (dictionary? $) (string? ($ :url))) (results-of data :search_results)))
                          (def cited (filter |(and (string? $) (not (empty? $))) (results-of data :citations)))
                          (defn result-of [url] (find |(= url ($ :url)) results))
                          (def sources (if (empty? cited)
                                         (map |(search-source (or ($ :title) ($ :url)) ($ :url) :snippet ($ :snippet) :date ($ :date) :now (ctx :now)) results)
                                         (map |(let [r (or (result-of $) {})]
                                                 (search-source (or (r :title) $) $ :snippet (r :snippet) :date (r :date) :now (ctx :now)))
                                              cited)))
                          (def related (filter |(search-trimmed $) (results-of data :related_questions)))
                          (def usage (data :usage))
                          {:answer (search-trimmed (get-in data [:choices 0 :message :content]))
                           :sources (if (params :limit) (take (params :limit) sources) sources)
                           :citations (unless (empty? cited) (map |{:url $ :title (or (get (result-of $) :title) $)} cited))
                           :related (unless (empty? related) related)
                           :usage (when (dictionary? usage) {:input (usage :prompt_tokens) :output (usage :completion_tokens)})
                           :model (data :model) :request-id (data :id)}))
    "tinyfish"
    (search-provider "tinyfish" :key "TINYFISH_API_KEY" :auth-prefix "" :base "https://api.search.tinyfish.ai"
              :missing "TinyFish credentials not found. Set TINYFISH_API_KEY or configure an API key for provider \"tinyfish\"."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         {:method "GET" :path ""
                          :query [["query" (omp-format-search-query q {:phrases true :negation true :fields true})]
                                  ;(if (params :recency) [["recency_minutes" (string (tinyfish-minutes (params :recency)))]] [])
                                  ;(if (empty? (q :sites)) [] [["include_domains" (string/join (site-hosts (q :sites)) ",")]])
                                  ;(if (empty? (q :excluded-sites)) [] [["exclude_domains" (string/join (site-hosts (q :excluded-sites)) ",")]])
                                  ["num_results" (string (min 10 (clamp-count (params :count) 10 20)))] ["page" "0"]]})
              :response (fn [data params ctx]
                          (unless (indexed? (data :results)) (search-fail "tinyfish" "TinyFish Search API returned an unexpected response shape"))
                          (def seen @{})
                          {:sources (seq [r :in (data :results) :let [url (search-trimmed (r :url))] :when (and url (not (seen url)))]
                                      (put seen url true)
                                      (def site (search-trimmed (r :site_name)))
                                      (search-source (or (search-trimmed (r :title)) site url) url :snippet (search-text-of (r :snippet)) :author site))}))
    "keenable"
    (search-provider "keenable" :key "KEENABLE_API_KEY" :auth-prefix "" :base "https://api.keenable.ai"
              :missing "Keenable credentials not found. Set KEENABLE_API_KEY (the keyless public endpoint is not used here)."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def sites (site-hosts (q :sites)))
                         (def after (or (q :after) (keenable-after (params :recency))))
                         {:method "POST" :path "/v1/search" :headers {"Accept" "application/json"}
                          :json (merge {:query (omp-format-search-query q {:phrases true})
                                        :max_results (clamp-count (params :count) 10 50)}
                                       (if (= 1 (length sites)) {:site (first sites)} {})
                                       (if after {:published_after after} {})
                                       (if (q :before) {:published_before (q :before)} {}))})
              :response (fn [data params ctx]
                          (unless (indexed? (data :results))
                            (search-fail "keenable" "Keenable search API returned an unexpected response shape" 500))
                          (def seen @{})
                          {:sources (take (clamp-count (params :count) 10 50)
                                          (seq [r :in (data :results) :let [url (http-url (get r :url))] :when (and url (not (seen url)))]
                                            (put seen url true)
                                            (search-source (or (search-text-of (r :title)) url) url :snippet (search-text-of (r :snippet))
                                                    :date (search-trimmed (r :published_at)) :now (ctx :now))))}))
    "sofya"
    (search-provider "sofya" :key "SOFYA_API_KEY" :base "https://sofya.co"
              :missing "Sofya credentials not found. Set SOFYA_API_KEY or configure an API key for provider \"sofya\"."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def freshness (if (or (q :after) (q :before))
                                          (string (or (q :after) "1970-01-01") ":"
                                                  (iso-day (if (q :before) (- (omp-search-date-seconds (q :before)) 86400) (ctx :now))))
                                          (params :recency)))
                         {:method "POST" :path "/v1/search"
                          :json (merge {:query (omp-format-search-query q {:phrases true :negation true})
                                        :search_depth "snippets" :max_results (clamp-count (params :count) 10 20)}
                                       (if (empty? (q :sites)) {} {:include_domains (site-hosts (q :sites))})
                                       (if (empty? (q :excluded-sites)) {} {:exclude_domains (site-hosts (q :excluded-sites))})
                                       (if freshness {:freshness freshness} {}))})
              :response (fn [data params ctx]
                          (unless (indexed? (data :results)) (search-fail "sofya" "Sofya search API returned an unexpected response shape" 500))
                          (def seen @{})
                          (def executed (or (search-text-of (data :relaxed_query)) (search-text-of (data :altered_query))))
                          {:sources (take (clamp-count (params :count) 10 20)
                                          (seq [r :in (data :results) :let [url (http-url (get r :url))] :when (and url (not (seen url)))]
                                            (put seen url true)
                                            (search-source (or (search-text-of (r :title)) url) url :now (ctx :now)
                                                    :snippet (or (search-text-of (r :description)) (search-text-of (r :content)))
                                                    :date (search-trimmed (r :published_date)))))
                           :search-queries (when executed [executed])}))
    "synthetic"
    (search-provider "synthetic" :key "SYNTHETIC_API_KEY" :base "https://api.synthetic.new"
              :missing "Synthetic credentials not found. Set SYNTHETIC_API_KEY or login with 'omp /login synthetic'."
              :request (fn [params ctx key]
                         {:method "POST" :path "/v2/search"
                          :json {:query (omp-format-search-query (params :parsed) {:phrases true :negation true :or true :site true})}})
              :response (fn [data params ctx]
                          (def sources (seq [r :in (results-of data :results) :when (string? (r :url))]
                                         (search-source (or (r :title) (r :url)) (r :url) :snippet (r :text) :date (r :published) :now (ctx :now))))
                          {:sources (if (params :count) (take (params :count) sources) sources)}))
    "deepseek"
    (search-provider "deepseek" :key "DEEPSEEK_API_KEY" :base "https://api.deepseek.com"
              :error-label (api-error "DeepSeek search")
              :missing "DeepSeek credentials not found. Set DEEPSEEK_API_KEY or configure an API key for provider \"deepseek\"."
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def after (or (q :after) (when (params :recency) (recency-after (params :recency) (ctx :now)))))
                         (def query
                           (if (and (not (q :has-directives)) (not after))
                             (string/trim (q :raw))
                             (string/join (filter |(not (empty? $))
                                                  [(omp-format-search-query (merge q {:sites @[] :excluded-sites @[] :after nil :before nil :raw ""
                                                                                      :has-directives true})
                                                                            {:phrases true :negation true})
                                                   (string/join (map |(string "site:" $) (site-hosts (q :sites))) " OR ")
                                                   ;(map |(string "-site:" $) (site-hosts (q :excluded-sites)))
                                                   (if after (string "after:" after) "")
                                                   (if (q :before) (string "before:" (q :before)) "")])
                                          " ")))
                         (when (> (search-code-points query) 500)
                           (search-fail "deepseek" "DeepSeek search queries cannot exceed 500 characters" 400))
                         {:method "POST" :path "/v1/tools/search" :headers {"Accept" "application/json"}
                          :json {:query query :count (clamp-count (params :count) 10 50)}})
              :response (fn [data params ctx]
                          {:sources (take (clamp-count (params :count) 10 50)
                                          (seq [r :in (results-of data :results) :let [url (http-url (get r :url))] :when url]
                                            (search-source (or (search-text-of (r :title)) url) url :now (ctx :now)
                                                    :snippet (or (search-text-of (r :summary)) (search-text-of (r :snippet)))
                                                    :date (search-trimmed (r :date)))))}))

    # Hosted search: the model of a `web` chain entry (web/hosted: the session's own, see
    # hosted-candidates) runs its provider's server-side search tool through the session's
    # model path (io :hosted, the agent's provider-call with :hosted-search); :request gives
    # the model request's parts, :response maps the assistant message.
    "anthropic"
    (search-provider "anthropic" :hosted true :error-label (api-error "Anthropic")
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         (def allowed (site-hosts (q :sites)))
                         {:system (string anthropic-search-instruction "\n\n" omp-web-search-system-prompt)
                          :query (q :raw) :max-tokens (or (params :max-tokens) 4096) :temperature (params :temperature)
                          :hosted-search {:allowed-domains allowed
                                          :blocked-domains (if (empty? allowed) (site-hosts (q :excluded-sites)) [])}})
              :response anthropic-search-response)
    "openai"
    (search-provider "openai" :hosted true
              :error-label (fn [status] (get openai-search-errors status (string "OpenAI Responses API request failed (" status ")")))
              :request (fn [params ctx key]
                         (def q (params :parsed))
                         {:system omp-web-search-system-prompt
                          :query (if (q :has-directives) (omp-format-search-query q google-syntax) (q :raw))
                          :max-tokens (params :max-tokens)
                          :hosted-search {:allowed-domains (site-hosts (q :sites))
                                          :external-web-access (get-in ctx [:options :providers-openai-external-web-access])}})
              :response openai-search-response)})

# ---------------------------------------------------------------------------
# One provider request: shared request encoding, credential, status and JSON handling.

(defn- query-string [pairs]
  (string/join (map (fn [[k v]] (string (url-encode k) "=" (url-encode v))) pairs) "&"))

# A hosted search: the model request goes through the session's model path (io :hosted
# "search", the host's provider-call), which owns the provider's credential.
(defn- run-hosted [p params ctx io]
  (def id (p :id))
  (def model (params :model))
  (def reply ((io :hosted) "search" (merge ((p :request) params ctx nil)
                                           {:provider (model :provider) :model (model :model)})))
  (when-let [f (reply :failure)]
    (def status (f :status))
    (cond
      (nil? status) (search-fail id (or (f :message) "request failed"))
      # OpenAI echoes (masked) keys in error messages: its status text only, as OMP.
      (= "openai" id) (search-fail id ((p :error-label) status) status)
      (http-failure p status (or (f :message) ""))))
  (merge {:provider id} ((p :response) (reply :message) params ctx)))

(defn- run-provider [p params ctx io]
  (when (p :hosted) (break (run-hosted p params ctx io)))
  (def id (p :id))
  (def key (when-let [k (p :key)] (when ((io :key?) k) k)))
  (when (and (p :key) (not (p :optional-key)) (nil? key)) (search-fail id (p :missing)))
  (def req ((p :request) params ctx key))
  (def base (or (get-in ctx [:options :endpoints id]) (when-let [e (p :endpoint)] (e ctx)) (p :base)))
  (def base (if (string/has-suffix? "/" base) (string/slice base 0 -2) base))
  (def url (string base (req :path) (if (empty? (or (req :query) [])) "" (string "?" (query-string (req :query))))))
  (def headers (merge (or (req :headers) {}) (if (req :json) {"Content-Type" "application/json"} {})))
  (def reply ((io :http) {:method (req :method) :url url :headers headers
                          :body (when (req :json) (json-encode (req :json)))
                          :credential key :prefix (if key (p :auth-prefix) "")}))
  (def status (reply :status))
  (unless (<= 200 status 299) (http-failure p status (reply :body)))
  (def data (if (= :html (p :format))
              (reply :body)
              (try (json-decode (reply :body))
                ([_] (search-fail id (string (p :label) " API returned invalid JSON") 500)))))
  (unless (or (= :html (p :format)) (dictionary? data) (indexed? data))
    (search-fail id (string (p :label) " API returned an invalid response") 500))
  (merge {:provider id} ((p :response) data params ctx)))

(defn- renderable? [r]
  (or (search-trimmed (r :answer)) (not (empty? (r :sources))) (not (empty? (or (r :citations) [])))
      (some search-trimmed (or (r :related) [])) (some search-trimmed (or (r :search-queries) []))))

(defn- search-with [p params ctx io]
  (def response (run-provider p params ctx io))
  # Tavily: time filters commonly zero out results; retry once without them.
  (if (and (p :retry-without-dates) (not (renderable? response))
           (or (params :recency) (get-in params [:parsed :after]) (get-in params [:parsed :before])))
    (run-provider p (merge params {:no-dates true}) ctx io)
    response))

# ---------------------------------------------------------------------------
# OMP's text for the model (index.ts formatForLLM).

(defn omp-format-search-response
  "OMP's formatForLLM of a response; notes lead as `Note:` lines."
  [response &opt notes]
  (def parts @[])
  (each note (or notes []) (array/push parts (string "Note: " note)))
  (def sources (or (response :sources) []))
  (when (search-trimmed (response :answer))
    (array/push parts (response :answer))
    (unless (empty? sources)
      (array/push parts "\n## Sources")
      (array/push parts (format-count "source" (length sources)))))
  (eachp [i s] sources
    (def age (let [a (omp-search-format-age (s :age-seconds))] (if (empty? a) (s :published-date) a)))
    (array/push parts (string "[" (+ i 1) "] " (s :title) (if (and age (not (empty? age))) (string " (" age ")") "")
                              "\n    " (s :url)))
    (when (and (s :snippet) (not (empty? (s :snippet))))
      (array/push parts (string "    " (omp-search-truncate (s :snippet) 240)))))
  (def citations (or (response :citations) []))
  (unless (empty? citations)
    (array/push parts "\n## Citations")
    (array/push parts (format-count "citation" (length citations)))
    (eachp [i c] citations
      (array/push parts (string "[" (+ i 1) "] " (or (search-trimmed (c :title)) (c :url)) "\n    " (c :url)))
      (when (search-trimmed (c :cited-text)) (array/push parts (string "    " (omp-search-truncate (c :cited-text) 240))))))
  (def related (or (response :related) []))
  (unless (empty? related)
    (array/push parts "\n## Related")
    (array/push parts (format-count "question" (length related)))
    (each q related (array/push parts (string "- " q))))
  (def queries (or (response :search-queries) []))
  (unless (empty? queries)
    (array/push parts (string "Search queries: " (length queries)))
    (each q (take 3 queries) (array/push parts (string "- " (omp-search-truncate q 120)))))
  (string/join parts "\n"))

# ---------------------------------------------------------------------------
# The chain.

(defn- search-selectors [value]
  (cond (nil? value) @[]
        (bytes? value) (filter |(not (empty? $)) (map string/trim (string/split "," value)))
        (indexed? value) (filter |(and (bytes? $) (not (empty? $))) (map |(when (bytes? $) (string/trim $)) value))
        @[]))

(defn- candidate-of [selector explicit]
  (def selector (first (string/split ":" selector)))
  (def slash (string/find "/" selector))
  (cond
    (string/has-prefix? "web/" selector) {:id (string/slice selector 4) :family (string/slice selector 4) :explicit explicit :selector selector}
    slash (let [p (string/slice selector 0 slash)] {:id :grounded :family p :explicit explicit :selector selector})
    {:id selector :family selector :explicit explicit :selector selector}))

(defn omp-web-search-chain
  "The `web` role's candidates in order (resolveRoleChain): modelRoles.web (explicit), then
  retry.fallbackChains.web (explicit) or OMP's default chain."
  [options]
  (def primary (search-selectors (options :model-roles-web)))
  (def fallbacks (options :retry-fallback-chains-web))
  (def seen @{})
  (def out @[])
  (each [sel explicit] [;(map |[$ true] primary)
                        ;(map |[$ (not (nil? fallbacks))] (if (nil? fallbacks) omp-web-search-default-chain (search-selectors fallbacks)))]
    (def c (candidate-of sel explicit))
    (if-let [known (seen (c :selector))]
      (when explicit (put known :explicit true))
      (let [c (table ;(kvs c))] (put seen (c :selector) c) (array/push out c))))
  out)

# Hosted candidates (OMP expandHostedCandidate): web/hosted becomes the session model's
# cheaper web-search swap, then the session model, those with a grounding; a
# provider/model entry is that model. The host resolves them (io :hosted "resolve"):
# [{:provider :model :grounding? :available}]. Without models, web/hosted stays a
# placeholder (an explicit one fails) and a model entry is unknown here.
(defn- hosted-candidates [c io]
  (if (or (= "hosted" (c :id)) (= :grounded (c :id)))
    (let [models (if (io :hosted) (or ((io :hosted) "resolve" (c :selector)) []) [])]
      (cond
        (not (empty? models)) (map |(merge c {:id (or ($ :grounding) :ungrounded) :model $}) models)
        (= "hosted" (c :id)) [(merge c {:id :placeholder})]
        [c]))
    [c]))

(defn omp-web-search-families
  "The search families of the chain, in order (the provider argument's choices)."
  [options]
  (distinct (map |($ :family) (omp-web-search-chain options))))

(def- rate-limited @{})
(def- cooldown-seconds 300)

(defn- error-text [err] (if (dictionary? err) (err :message) (string err)))

(defn omp-web-search
  "Runs OMP's web_search over the chain: the text for the model (an `Error: ...` text when
  nothing answered). args: {:query :recency :limit :max_tokens :temperature
  :num_search_results :provider}; options: omp-web-search-options; io: see the top."
  [args io options]
  (def options (or options {}))
  (def ctx {:options options :now (os/time)})
  (def family (when (and (options :providers-web-search-provider-choice) (args :provider) (not= "auto" (args :provider))) (args :provider)))
  (var candidates (omp-web-search-chain options))
  (when family
    (set candidates (filter |(= family ($ :family)) candidates))
    (when (empty? candidates)
      (break (string "Error: " (label-of family) " is not in the configured web search chain (modelRoles.web / retry.fallbackChains.web). Omit the provider argument to use the configured chain."))))
  (def parsed (omp-parse-search-query (args :query)))
  (def pinned (not (nil? family)))
  # A Hacker News-only query tries web/hackernews first in OMP; that engine is not here.
  (def params {:query (args :query) :parsed parsed :recency (args :recency) :limit (args :limit)
               :count (or (args :num_search_results) (args :limit)) :num-search-results (args :num_search_results)
               :max-tokens (args :max_tokens) :temperature (args :temperature)})
  (def keyless-allowed (not= false (options :providers-web-keyless)))
  (var keyless-skipped false)
  (var available-count 0)
  (def failures @[])
  (def scope (scope-of parsed))
  (def scope-misses @[])
  (var answer nil)
  (each c (mapcat |(hosted-candidates $ io) candidates)
    (when answer (break))
    (def model (c :model))
    (def p (when (string? (c :id)) (omp-providers (c :id))))
    (def p (if (and p (= (truthy? model) (truthy? (p :hosted)))) p))
    (def id (if p (p :id) (c :family)))
    (def label (label-of id))
    (def until (rate-limited id))
    (def model-name (when model (string (model :provider) "/" (model :model))))
    (cond
      (and until (> until (os/time)))
      (array/push failures {:provider id :message (string "skipped: rate-limited (429) within the last " (/ cooldown-seconds 60) " minutes")})
      (= :placeholder (c :id))
      (when (c :explicit) (array/push failures {:provider "hosted" :message "The session model has no web search grounding."}))
      (= :ungrounded (c :id))
      (array/push failures {:provider id :message (string "Model " model-name " does not support web search")})
      (nil? p)
      (when (c :explicit)
        (array/push failures {:provider id :message (string label " web search is not available in omp native (" (or model-name (c :selector)) ")")}))
      (let [has-key (and (p :key) ((io :key?) (p :key)))]
        (cond
          (and (not keyless-allowed) ((p :keyless) ctx has-key)) (set keyless-skipped true)
          (not (if model (model :available) ((p :available) ctx has-key)))
          (when (c :explicit)
            (array/push failures {:provider id :status nil
                                  :message (string label " web search is unavailable. Configure its credentials or select the automatic provider chain.")}))
          (do
            (++ available-count)
            (try
              (let [raw (search-with p (if model (merge params {:model model}) params) ctx io)
                    # A host that silently drops the hosted search tool answers from the model's
                    # weights; without sources that answer is not a search result.
                    _ (when (and model (empty? (or (raw :sources) [])) (empty? (or (raw :citations) [])))
                        (search-fail id (string label " returned no sources; " model-name " may not support hosted web search.") 204))
                    response raw
                    filtered (if scope (filter (scope :matches) (response :sources)) (response :sources))
                    citations (when (response :citations) (if scope (filter (scope :matches) (response :citations)) (response :citations)))
                    response (merge response {:sources filtered :citations citations})]
                (cond
                  (and scope (empty? filtered) (empty? (or citations [])))
                  (let [miss {:provider id :message (string "no results inside `" (scope :label) "`") :status 204}]
                    (array/push failures miss)
                    (array/push scope-misses miss))
                  (not (renderable? response))
                  (array/push failures {:provider id :status 204 :message (string label " returned no renderable search content.")})
                  (let [failed (seq [f :in failures]
                                 {:label (label-of (f :provider))
                                  :reason (omp-search-truncate (string/trim (string/replace-all "\n" " " (let [r (string/trim (format-failure f))]
                                                                                                         (if (string/has-suffix? "." r) (string/slice r 0 -2) r))))
                                                               240)})
                        notes (if (empty? failed) []
                                [(string "answered by " label " after "
                                         (string/join (map |(string ($ :label) " failed (" ($ :reason) ")") failed) " and "))])
                        off-scope (if scope (- (+ (length (or (raw :sources) [])) (length (or (raw :citations) [])))
                                               (+ (length filtered) (length (or citations [])))) 0)
                        notes (if (and model (search-trimmed (response :answer)))
                                [;notes (string "synthesized answer by " model-name " hosted search, not a result list; check claims against the cited sources")]
                                notes)
                        notes (if (and (search-trimmed (response :answer)) (> off-scope 0))
                                [;notes (string "removed " (format-count "source" off-scope) " outside `" (scope :label)
                                                "`; the answer text is unfiltered and may draw on them")]
                                notes)]
                    (set answer (omp-format-search-response response notes)))))
              ([err]
                # Cancellation and the session's refusals (no web, an untrusted turn) end the search.
                (def text (error-text err))
                (when (and (not (dictionary? err))
                           (or (= text "cancelled") (string/has-prefix? text "refused")))
                  (error err))
                (when (and (dictionary? err) (= 429 (err :status)))
                  (put rate-limited id (+ (os/time) cooldown-seconds)))
                (array/push failures (if (dictionary? err) (merge {:provider id} err) {:provider id :message text})))))))))
  (cond
    answer answer
    (and scope (not (empty? scope-misses)))
    (let [searched (string/join (distinct (map |(label-of ($ :provider)) scope-misses)) ", ")
          others (filter |(not (find (fn [m] (= m $)) scope-misses)) failures)]
      (string/join [;(if (empty? others) []
                       [(string "Note: answered by " searched " after "
                                (string/join (map |(string (label-of ($ :provider)) " failed (" (format-failure $) ")") others) " and "))])
                    (string "No results from " searched " matched `" (scope :label) "`.")] "\n"))
    (and (zero? available-count) (empty? failures))
    (string "Error: "
            (cond
              (and keyless-skipped family)
              (string (label-of family) " web search would reach a third-party service you hold no credential for, and providers.webKeyless is off. Configure its credential, turn providers.webKeyless on, or omit the provider argument to use the configured chain.")
              keyless-skipped "No configured web search service is available, and providers.webKeyless is off. Configure a search credential or turn providers.webKeyless on."
              family (string (label-of family) " web search is unavailable. Configure its credentials or omit the provider argument to use the configured chain.")
              "No web search model configured."))
    (> (length failures) 1)
    (string "Error: All web search providers failed: "
            (string/join (map |(string ($ :provider) ": " (format-failure $)) failures) "; "))
    (string "Error: " (format-failure (last failures)))))

# ---------------------------------------------------------------------------
# Host side: options from the user's settings and environment, and the model tool.

# OMP's settings of web search, declared once (agent/contracts.janet settings-section).
(def omp-web-search-settings
  (settings-section :web-search nil
    [["web_search.enabled" :boolean true "Offer the web_search tool to sessions granted the web"]
     ["modelRoles.web" |(or (bytes? $) (indexed? $)) nil "The web role: search engines (web/<name>) or models, first tried first"]
     ["retry.fallbackChains.web" |(or (bytes? $) (indexed? $)) nil "Engines tried after modelRoles.web (default: OMP's chain)"]
     ["providers.webSearchProviderChoice" :boolean false "Let the model pick the engine (web_search's provider argument)"]
     ["providers.webKeyless" :boolean true "Allow search services used without a credential"]
     ["providers.openaiExternalWebAccess" :boolean true "Let OpenAI's hosted search reach the live web"]
     ["exa.enabled" :boolean true "Use Exa when its key is set"]
     ["exa.searchMode" :string nil "Exa's search mode (full: with page contents)"]
     ["searxng.endpoint" :string nil "A SearXNG instance's URL (else $SEARXNG_ENDPOINT)"]
     ["searxng.categories" :string nil "SearXNG categories"]
     ["searxng.engines" :string nil "SearXNG engines"]
     ["searxng.language" :string nil "SearXNG language"]
     ["searxng.safesearch" |(or (number? $) (string? $)) nil "SearXNG safesearch level"]]))

(defn omp-web-search-options
  "The search options: omp-web-search-settings of OMP settings s, and the environment's."
  [s]
  (def options (settings-read omp-web-search-settings s))
  (unless (options :searxng-endpoint) (put options :searxng-endpoint (os/getenv "SEARXNG_ENDPOINT")))
  (put options :perplexity-model (os/getenv "PI_PERPLEXITY_API_MODEL"))
  (put options :firecrawl-base (when-let [b (or (os/getenv "FIRECRAWL_BASE_URL") (os/getenv "FIRECRAWL_API_URL"))]
                                 (def b (string/trim b))
                                 (cond (empty? b) nil
                                       (peg/match ~(* (thru "/v") (set "12") (? "/") -1) b) b
                                       (string (if (string/has-suffix? "/" b) (string/slice b 0 -2) b) "/v2")))))

(def omp-web-search-description
  `Known URLs/programmatic data → ` "`read`" `.
Query: site: or -site:, after: or before: YYYY-MM-DD, inurl:, intitle:, filetype:, "phrase", -term, OR.
Hacker News stories/comments → site:news.ycombinator.com.
Prefer primary sources; MUST link citations.`)

(def- recencies {"day" true "week" true "month" true "year" true})

(defn omp-web-search-params
  "The tool's argument contract; provider only while providers.webSearchProviderChoice is on."
  [options]
  [[:query :string true "Search query"]
   [:recency |(truthy? (recencies $)) false "Only results from the last day, week, month or year"
    {:type "string" :enum ["day" "week" "month" "year"]}]
   [:limit :number false "Most sources to return"]
   [:max_tokens :number false "Most answer tokens (LLM-backed engines)"]
   [:temperature :number false "Sampling temperature (LLM-backed engines)"]
   [:num_search_results :number false "Results the engine should search"]
   ;(if (options :providers-web-search-provider-choice)
      (let [choices ["auto" ;(omp-web-search-families options)]]
        [[:provider |(truthy? (find (fn [c] (= c $)) choices)) false
          "search engine for this request, from the user's configured web chain; omit or auto walks the whole chain with fallback. A named engine never falls back to another: report its failure, and retry without provider only when another engine is acceptable"
          {:type "string" :enum choices}]])
      [])])

(defn omp-web-search-tool
  "The model's web_search tool: tool/web_search in the session, a worker tool
  (agent/worker-tool.janet; the session's :web grant applies), with the host's options."
  [options]
  {:name "web_search" :fn "tool/web_search" :description omp-web-search-description
   :params (omp-web-search-params options) :dyns {:omp-web-search options} :timeout 300})
