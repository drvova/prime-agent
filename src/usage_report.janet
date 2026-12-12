# The /usage page's two halves (`pa_core::usage_report`), served without a
# session: `spend-history` folds every saved transcript's billed model
# calls by local day and provider/model; `quota-report` reads each stored
# plan credential's provider usage endpoint (src/ai/quota.janet), the
# fetches run together, each bounded, and their cards cached.
#
# A call bills where it ran: each assistant row's own usage (never a child
# attribution's aggregate, so a parent and its children never count one
# call twice) plus the rows that bill a call outside the agent loop
# (compactions, branch summaries, `model_usage` custom rows). A later write
# of an assistant row replaces the earlier one. Each transcript's fold is
# cached on the store by its line count, so a reopened page folds only the
# sessions that grew.

(import ./session :as session)
(import ./transcript :as transcript)
(import ./usage_scan :as usage-scan)
(import ./auth :as auth)
(import ./types :as types)
(import ./ai/quota :as quota)
(import ./std/deadline :as deadline)
(import ./std/json :as json)

(def history-days "The history's day span (the daily rows and the 30-day total)." 30)
(def- day-ms 86400000)
(def- rate-limit-horizon-ms (* 7 day-ms))

(defn date-key
  "The local date (YYYY-MM-DD) of `epoch-ms`."
  [epoch-ms]
  (def d (os/date (math/floor (/ epoch-ms 1000)) true))
  (string/format "%04d-%02d-%02d" (d :year) (inc (d :month)) (inc (d :month-day))))

(defn- recent-dates
  # The last `history-days` local dates, oldest first, stepped from today's
  # local noon so a daylight-saving shift never skips or repeats a date.
  [now-ms]
  (def d (os/date (math/floor (/ now-ms 1000)) true))
  (def noon (- now-ms (* (- (d :hours) 12) 3600000) (* (d :minutes) 60000)))
  (seq [back :down-to [(dec history-days) 0]] (date-key (- noon (* back day-ms)))))

(defn- number-or-0 [x] (if (number? x) x 0))

(defn- call-of
  # One call's usage block as the fields the page sums; nil when it billed nothing.
  [block]
  (def u {:input (number-or-0 (block :input)) :output (number-or-0 (block :output))
          :cache-read (number-or-0 (block :cacheRead)) :cache-write (number-or-0 (block :cacheWrite))
          :cost (number-or-0 (get-in block [:cost :total])) :mode (get-in block [:billing :mode])})
  (when (or (pos? (+ (u :input) (u :output) (u :cache-read) (u :cache-write))) (pos? (u :cost)))
    u))

(def- split-keys
  {"pay_as_you_go" :payAsYouGo "plan" :plan "flat_rate" :flatRate "free" :free "unknown" :unknown})

(defn- zero-totals []
  @{:inputTokens 0 :outputTokens 0 :cacheReadTokens 0 :cacheWriteTokens 0 :cost 0 :requests 0
    :billing (tabseq [k :in [:payAsYouGo :plan :flatRate :free :unknown :unclassified]] k @{:calls 0 :cost 0})})

(defn- add-call [totals u]
  (update totals :inputTokens + (u :input))
  (update totals :outputTokens + (u :output))
  (update totals :cacheReadTokens + (u :cache-read))
  (update totals :cacheWriteTokens + (u :cache-write))
  (update totals :cost + (u :cost))
  (update totals :requests inc)
  (def spend (get-in totals [:billing (get split-keys (u :mode) :unclassified)]))
  (update spend :calls inc)
  (update spend :cost + (u :cost)))

(defn- billed-row
  # The call a non-message row bills: [usage-block provider model], or nil.
  [row]
  (case (row :type)
    "compaction" (when (dictionary? (row :usage)) [(row :usage) (row :provider) (row :modelId)])
    "branch_summary" (when (dictionary? (row :usage)) [(row :usage) (row :provider) (row :modelId)])
    "custom" (let [data (row :data)]
               (when (and (= (row :customType) "model_usage") (dictionary? data) (dictionary? (data :usage))
                          (string? (data :provider)) (string? (data :modelId)))
                 [(data :usage) (data :provider) (data :modelId)]))))

(defn- observed-rate-limit
  # A rate-limited assistant message's {:provider :observedAtMs :resetsAtMs}:
  # its provider_stream_failure diagnostic with HTTP 429 or kind rate_limit.
  [message at-ms]
  (def details (when-let [ds (message :diagnostics)]
                 (when (indexed? ds)
                   (get (find |(and (dictionary? $) (= ($ :type) "provider_stream_failure")) ds) :details))))
  (when (and (dictionary? details) (string? (message :provider))
             (or (= 429 (details :status)) (= "rate_limit" (details :kind))))
    (def wait (details :retryAfterMs))
    {:provider (message :provider) :observedAtMs at-ms
     :resetsAtMs (when (number? wait) (+ at-ms wait))}))

(defn- name-or-unknown [x] (if (and (string? x) (not (empty? x))) x "unknown"))

(defn- fold-transcript
  # One transcript's fold: {:calls [[date provider model usage] ...]
  # :rate-limits {provider observed} :latest-modes {[provider model] [at-ms mode]}}.
  [lines]
  (def assistant @[])
  (def assistant-at @{})
  (def billed @[])
  (def rate-limits @{})
  (def latest-modes @{})
  (each line lines
    (when-let [row (transcript/parse-row line)]
      (def row-ms (transcript/iso-ms (row :timestamp)))
      (if-let [[block provider model] (billed-row row)]
        (when row-ms
          (def two (and (string? provider) (not (empty? provider)) (string? model) (not (empty? model))))
          (array/push billed [(date-key row-ms) (if two provider "unknown") (if two model "unknown") block]))
        (when-let [m (row :message)
                   _ (and (= (row :type) "message") (dictionary? m) (= (m :role) "assistant"))
                   at-ms (if (number? (m :timestamp)) (math/floor (m :timestamp)) row-ms)]
          (when-let [seen (observed-rate-limit m at-ms)]
            (when (<= (get-in rate-limits [(seen :provider) :observedAtMs] 0) at-ms)
              (put rate-limits (seen :provider) seen)))
          (when (dictionary? (m :usage))
            (def key [(date-key at-ms) (name-or-unknown (m :provider)) (name-or-unknown (m :model))])
            (def model-key [(key 1) (key 2)])
            (when (<= (get-in latest-modes [model-key 0] 0) at-ms)
              (put latest-modes model-key [at-ms (get-in m [:usage :billing])]))
            (def entry [;key (m :usage)])
            (def id (row :id))
            (if-let [at (and (string? id) (assistant-at id))]
              (put assistant at entry)
              (do (when (string? id) (put assistant-at id (length assistant)))
                (array/push assistant entry))))))))
  {:calls (seq [[date provider model block] :in [;assistant ;billed]
                :let [u (call-of block)] :when u]
            [date provider model u])
   :rate-limits rate-limits :latest-modes latest-modes})

(defn- folds-of
  # Every saved session's fold, from the store's cache while its line count
  # holds. The transcripts that grew are folded together on a thread of
  # their own, so the scan never holds the daemon's loop: its other clients
  # and sessions run while it parses.
  [store]
  (unless (store :usage-report) (put store :usage-report @{}))
  (def cache (store :usage-report))
  (def rows (seq [rec :in (session/list-sessions store)
                  :let [id (rec :id) lines (session/lines store id) known (cache id)]]
              (if (and known (= (known 0) (length lines))) [id nil (known 1)] [id lines nil])))
  (def misses (seq [[id lines] :in rows :when lines] [id lines]))
  (unless (empty? misses)
    (def done (ev/thread-chan 1))
    (ev/thread (fn [] (ev/give done (try [:ok (seq [[id lines] :in misses] [id (length lines) (fold-transcript lines)])]
                                      ([err] [:error (string err)]))))
               nil :n)
    (def [status folded] (ev/take done))
    (when (= status :error) (errorf "usage: the spend scan failed: %s" folded))
    (each [id n fold] folded (put cache id [n fold])))
  (seq [[id _ fold] :in rows] (or fold ((cache id) 1))))

(defn- frozen [totals]
  (struct ;(kvs totals) :billing (tabseq [[k v] :pairs (totals :billing)] k (table/to-struct v))))

(defn spend-history
  ```The page's spend half at `now-ms` over every saved session of `store`:
  {:today :last7Days :last30Days :allTime} totals, :daily (the last 30 local
  days, oldest first, each {:date :totals}), :models (per provider and model,
  highest all-time cost first, then most tokens), :rateLimits (the latest
  rate-limited response per provider in the last 7 days) and :sessions.
  Totals are {:inputTokens :outputTokens :cacheReadTokens :cacheWriteTokens
  :cost :requests :billing}, :billing the calls and cost per billing mode.```
  [store now-ms]
  (def folds (folds-of store))
  (def dates (recent-dates now-ms))
  (def today (last dates))
  (def week-start (dates (- (length dates) 7)))
  (def month-start (first dates))
  (def spans [:today :last7Days :last30Days :allTime])
  (def history (tabseq [k :in spans] k (zero-totals)))
  (def daily (tabseq [d :in dates] d (zero-totals)))
  (def models @{})
  (def rate-limits @{})
  (def latest-modes @{})
  (each fold folds
    (eachp [k latest] (fold :latest-modes)
      (when (<= (get-in latest-modes [k 0] 0) (latest 0)) (put latest-modes k latest)))
    (each [date provider model u] (fold :calls)
      (unless (models [provider model])
        (put models [provider model] (merge @{:provider provider :model model}
                                            (tabseq [k :in spans] k (zero-totals)))))
      (def row (models [provider model]))
      # Dates compare as YYYY-MM-DD strings; a future-dated call (clock skew)
      # counts in every span it is not older than.
      (each [inside k] [[(= date today) :today] [(>= date week-start) :last7Days]
                        [(>= date month-start) :last30Days] [true :allTime]]
        (when inside (add-call (history k) u) (add-call (row k) u)))
      (when-let [day (daily date)] (add-call day u)))
    (eachp [provider seen] (fold :rate-limits)
      (when (and (<= (- now-ms (seen :observedAtMs)) rate-limit-horizon-ms)
                 (<= (get-in rate-limits [provider :observedAtMs] 0) (seen :observedAtMs)))
        (put rate-limits provider seen))))
  (defn tokens [t] (+ (t :inputTokens) (t :outputTokens) (t :cacheReadTokens) (t :cacheWriteTokens)))
  (def model-rows
    (sort (seq [[k row] :pairs models]
            (def mode (get-in latest-modes [k 1]))
            (struct ;(kvs row) ;(if mode [:mode mode] [])
                    ;(mapcat |[$ (frozen (row $))] spans)))
          (fn [a b] (if (= (get-in a [:allTime :cost]) (get-in b [:allTime :cost]))
                      (> (tokens (a :allTime)) (tokens (b :allTime)))
                      (> (get-in a [:allTime :cost]) (get-in b [:allTime :cost]))))))
  (struct ;(mapcat |[$ (frozen (history $))] spans)
          :daily (seq [d :in dates] {:date d :totals (frozen (daily d))})
          :models model-rows
          :rateLimits (sort-by |($ :provider) (values rate-limits))
          :sessions (length folds)))

(defn session-spend
  ```The calls session `id` of `store` billed, from its own transcript, as
  the history's totals {:inputTokens :outputTokens :cacheReadTokens
  :cacheWriteTokens :cost :requests :billing} (`usage.session`), with
  :subagents, its sub-agents' spend the transcript's `child_usage_attributed`
  rows carry ({:inputTokens :outputTokens :cacheReadTokens :cacheWriteTokens
  :cost}, each row once, pa-core's `usage_host` `subagent_spend`), and
  :totalCost, its own and theirs.```
  [store id]
  (def totals (zero-totals))
  (def lines (session/lines store id))
  (each [_ _ _ u] ((fold-transcript lines) :calls) (add-call totals u))
  (def scan (usage-scan/scanner))
  (each line lines (when-let [row (transcript/parse-row line)] (usage-scan/fold-row scan row)))
  (def child (scan :child))
  (def subagents {:inputTokens (child :input) :outputTokens (child :output) :cacheReadTokens (child :cacheRead)
                  :cacheWriteTokens (child :cacheWrite) :cost (get-in child [:cost :total])})
  (struct ;(kvs (frozen totals)) :subagents subagents :totalCost (+ (totals :cost) (subagents :cost))))

# ------------------------------------------------------------------
# The day's spend (`usage_report::today`)

(defn day-ledger
  ```The day ledger of `store`'s agent dir, for `costLimits.perDay`
  (engine/cost): {:spent-today (fn [] dollars) :record (fn [dollars]) :day
  {:date :scanned :since-scan :scan-started :scan-error}}.
  Today's spend is the spend history's own `today` total, scanned once per
  local day (the first read of a day starts the scan and answers at once
  with what it has), plus what this process billed since that scan began.
  A call billed while the scan reads its transcript may count twice (an
  over-count, never a missed call); a failed scan is kept as the day's
  :scan-error and runs again at the next read. Every runtime on one store
  shares it.```
  [store]
  # Kept on the store, never in a module table: a kernel thread's start
  # copies what the module tables reach, and a closed store's file cannot be.
  (or (store :day-ledger)
      (let [ledger @{:date nil}]
        (defn current []
          (def date (date-key (math/floor (* 1000 (os/clock :realtime)))))
          (unless (= date (ledger :date))
            (merge-into ledger {:date date :scanned 0 :since-scan 0 :scan-started false}))
          ledger)
        (def l {:spent-today
                (fn []
                  (def day (current))
                  (unless (day :scan-started)
                    # The scan reads what the transcripts hold from here on.
                    (merge-into day {:scan-started true :since-scan 0})
                    (def date (day :date))
                    (ev/go (fn []
                             (def [ok r] (protect (spend-history store (math/floor (* 1000 (os/clock :realtime))))))
                             (when (= date (ledger :date))
                               # A failed scan is kept on the ledger and runs again at the next read.
                               (if ok
                                 (merge-into ledger {:scanned (get-in r [:today :cost]) :scan-error nil})
                                 (merge-into ledger {:scan-started false :scan-error (string r)}))))
                           nil (ev/chan 1)))
                  (+ (day :scanned) (day :since-scan)))
                :record (fn [cost] (update (current) :since-scan + cost))
                :day ledger})
        (put store :day-ledger l)
        l)))

# ------------------------------------------------------------------
# Quotas

(def quota-providers "The plan providers whose own usage endpoint the page reads." ["anthropic" "openai-codex" "github-copilot" "synthetic"])
(def quota-cache-ttl-ms "A fresh card serves from the cache this long." (* 5 60000))
(def failed-quota-cache-ttl-ms "A failed card is retried sooner." 30000)
(def quota-base-url-var "Points every provider's usage origin at one host (a test's loopback server)." "PRIME_AGENT_QUOTA_BASE_URL")

(defn- quota-credential
  # The stored plan credential of `provider`: {:token [:enterprise-domain]},
  # {:unusable reason}, or nil when it has none with a usage endpoint.
  [scope path stored provider]
  (def credential (stored provider))
  (def kind (get credential "type"))
  (case provider
    "github-copilot"
    # The GitHub OAuth token is the refresh token: the Copilot API token in
    # `access` does not open the GitHub REST route.
    (when (and (= kind "oauth") (string? (credential "refresh")))
      {:token (credential "refresh") :enterprise-domain (credential "enterpriseUrl")})
    "synthetic"
    # The plan is sold on an API key, stored or from the environment.
    (when-let [k (auth/api-key scope path provider)] {:token (k :key)})
    # anthropic and openai-codex: an OAuth sign-in, or (Anthropic) a Claude
    # OAuth token pasted into the API-key slot; a plain API key has no plan.
    (when (or (= kind "oauth")
              (and (= provider "anthropic") (= kind "api_key") (string? (credential "key"))
                   (string/has-prefix? "sk-ant-oat" (credential "key"))))
      (def [ok k] (protect (auth/api-key scope path provider)))
      (if (and ok k) {:token (k :key)} {:unusable "the stored sign-in has expired; run /login"}))))

(def accounts-file
  ```The named credentials beside each provider's default slot (`auth::accounts`):
  {"version": 1, "providers": {"<provider>": [{"id", "label", "addedAt", "credential"}]}}.```
  "auth-accounts.json")

(defn named-credentials
  ```The named credentials of each provider in agent dir `dir`: provider ->
  [{"id" "label" "credential"} ...]. An absent or unreadable file shows the
  default slots alone, as /logout reports it.```
  [dir]
  (def path (string dir "/" accounts-file))
  (def document (when (os/stat path) (try (json/decode (slurp path) :string) ([_] nil))))
  (def providers (when (and (dictionary? document) (number? (document "version")) (<= (document "version") 1))
                   (document "providers")))
  (if (dictionary? providers)
    (tabseq [[p xs] :pairs providers :when (indexed? xs)]
      p (filter |(and (dictionary? $) (string? ($ "id")) (string? ($ "label")) (dictionary? ($ "credential"))) xs))
    @{}))

(defn- named-quota-credential
  # A named credential's usage token, {:unusable reason} for an expired
  # sign-in (its refresh belongs to the session that pins it), or nil for a
  # kind with no subscription usage endpoint.
  [provider credential now-ms]
  (def kind (credential "type"))
  (cond
    (and (index-of provider ["anthropic" "openai-codex"]) (= kind "oauth"))
    (if (and (number? (credential "expires")) (< now-ms (credential "expires")) (string? (credential "access")))
      {:token (credential "access")}
      {:unusable "the stored sign-in has expired; a session pinned to it refreshes it"})
    (and (= provider "anthropic") (= kind "api_key") (string? (credential "key"))
         (string/has-prefix? "sk-ant-oat" (credential "key")))
    {:token (credential "key")}
    (and (= provider "github-copilot") (= kind "oauth") (string? (credential "refresh")))
    {:token (credential "refresh") :enterprise-domain (credential "enterpriseUrl")}
    (and (= provider "synthetic") (= kind "api_key") (string? (credential "key")))
    {:token (credential "key")}))

(defn- fetch-card [provider credential origin now-ms env timeout]
  (def token (credential :token))
  (def fetch
    (case provider
      "anthropic" |(quota/anthropic-quota (or origin quota/anthropic-usage-base-url) token :env env)
      "openai-codex" |(quota/openai-codex-quota (or origin quota/openai-codex-usage-base-url) token now-ms :env env)
      "github-copilot" |(quota/github-copilot-quota (or origin (quota/github-api-base-url (credential :enterprise-domain)))
                                                    token :env env)
      "synthetic" |(quota/synthetic-quota (or origin quota/synthetic-quota-base-url) token :env env)))
  (def [ok r] (protect (deadline/within timeout fetch)))
  (def state (cond
               (not ok) {:kind "failed" :error (string r)}
               (= r :timed-out) {:kind "failed" :error "the usage endpoint did not answer in time"}
               {:kind "windows" :windows (r :windows)}))
  (struct :provider provider :source "provider" :fetchedAtMs now-ms :state state
          ;(if (credential :account) [:account (get-in credential [:account :label])] [])
          ;(if (and ok (dictionary? r) (r :plan)) [:plan (r :plan)] [])))

(def- quota-cache @{})

(defn quota-report
  ```The page's quota half: {:providers [card ...]}, a card per stored plan
  credential of agent dir `dir`: each provider's default slot, then its
  named credentials (auth-accounts.json), each card then naming its
  credential's label as :account (`default` for the slot) ({:provider
  :plan :account :source :fetchedAtMs :state}, :state {:kind "windows" :windows} or {:kind "failed" :error}),
  fetched together, each bounded. A card within its cache time serves from
  the cache unless `refresh` (the page's refresh key); a failure stays on
  its own card. Never a credential in the reply. `timeout` bounds each fetch
  (default: the transport's own bound plus slack, so it fires only on a
  transport that ignores its bound).```
  [dir scope now-ms &named refresh timeout]
  (def path (auth/auth-path dir))
  (def stored (auth/load path))
  (def origin (let [o (types/scope-getenv scope quota-base-url-var)]
                (when (and o (not (empty? (string/trim o)))) o)))
  # Each provider's default slot, then its named credentials, a card each;
  # with any named one, every card names its credential (`default` for the slot).
  (def named (named-credentials dir))
  (def credentials
    (mapcat (fn [p]
              (def accounts (get named p []))
              (def default-account (unless (empty? accounts) {:id "default" :label "default"}))
              [;(if-let [c (quota-credential scope path stored p)] [[p (merge c {:account default-account})]] [])
               ;(seq [a :in accounts :let [c (named-quota-credential p (a "credential") now-ms)] :when c]
                  [p (merge c {:account {:id (a "id") :label (a "label")}})])])
            quota-providers))
  (def results (ev/chan (length credentials)))
  (eachp [i [provider credential]] credentials
    (ev/go (fn []
             # Keyed by what the fetch reads: the credential's token and the
             # origin the calling scope points at, so a session whose scope
             # sees another key or origin never gets another's card.
             (def key [dir provider (get-in credential [:account :id]) origin (hash (credential :token))])
             (def cached (quota-cache key))
             (def ttl (if (= "failed" (get-in cached [:state :kind])) failed-quota-cache-ttl-ms quota-cache-ttl-ms))
             (ev/give results
                      [i (cond
                           (credential :unusable)
                           (struct :provider provider :source "provider" :fetchedAtMs now-ms
                                   :state {:kind "failed" :error (credential :unusable)}
                                   ;(if (credential :account) [:account (get-in credential [:account :label])] []))
                           (and cached (not refresh) (< (- now-ms (cached :fetchedAtMs)) ttl)) cached
                           (let [card (fetch-card provider credential origin now-ms (scope :env)
                                                  (or timeout (+ quota/request-timeout 2)))]
                             (put quota-cache key card)
                             card))]))
           nil (ev/chan 1)))
  (def cards (array/new-filled (length credentials)))
  (repeat (length credentials) (let [[i card] (ev/take results)] (put cards i card)))
  {:providers (tuple/slice cards)})
