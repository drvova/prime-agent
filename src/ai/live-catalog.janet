# The live model catalog (pa-models): the published catalog fetched in the
# background, checked, pinned to the transports this client compiled in,
# cached on disk, and served in place of the compiled rows of the
# providers it carries (models/set-live).
#
# What the catalog can do is select among the compiled transports: an
# entry whose (provider, api, base URL) no compiled entry has is dropped,
# and its headers are the compiled template's, never the catalog's. A
# fetch is bounded (5 s, 8 MiB, no redirects) and revalidates with the
# cached ETag; a failed or unusable answer keeps the last good catalog.
# Refreshes are coalesced (one fetch at a time; callers that arrive while
# it runs get its answer) and, unless forced, at most hourly. `PI_OFFLINE`
# (1, true, yes) turns the network off: the cache serves.
#
# Nothing user-visible waits on any of it: callers start `refresh` on a
# background fiber (`start`), the `/model` picker arms one (`arm`), and the
# catalog read is in memory.
#
# Before the first fetch or cache, the release's bundled snapshot
# (`models.bundled.json` in the package dir: `PI_PACKAGE_DIR`, else the
# standalone executable's dir) serves, then the compiled catalog. The
# prime-inference live list is src/ai/prime-inference.janet's.

(import ../std/http :as http)
(import ../std/json :as json)
(import ../locked_file :as locked-file)
(import ./models :as models)

(def catalog-url
  "The published catalog."
  "https://raw.githubusercontent.com/PrimeIntellect-ai/prime-agent-catalog/main/models/catalog.v1.json")
(def cache-file "The cache's file name in the agent dir." "provider-model-catalog.v1.json")
(def bundled-file "The bundled snapshot's file name in the package dir." "models.bundled.json")
(def refresh-interval-ms (* 60 60 1000))
(def- fetch-timeout 5)
(def- max-bytes (* 8 1024 1024))
(def- max-models 20000)
(def- public-scope "public")

(defn- now-ms [] (math/floor (* 1000 (os/time))))

(defn offline?
  "Whether `PI_OFFLINE` (in `env`, else the process's) turns the catalog's network off."
  [env]
  (def v (or (get env "PI_OFFLINE") (os/getenv "PI_OFFLINE")))
  (truthy? (and v (index-of (string/ascii-lower (string/trim v)) ["1" "true" "yes"]))))

# ------------------------------------------------------------------
# Parsing (pa-models schema.rs, compat.rs)

(def- compat-keys
  {"openai-completions" ["zaiToolStream" "sendSessionAffinityHeaders" "supportsStore" "supportsDeveloperRole"
                         "supportsReasoningEffort" "supportsUsageInStreaming" "maxTokensField"
                         "requiresToolResultName" "requiresAssistantAfterToolResult" "requiresThinkingAsText"
                         "requiresReasoningContentOnAssistantMessages" "thinkingFormat" "cacheControlFormat"
                         "openRouterRouting" "vercelGatewayRouting" "supportsStrictMode" "supportsLongCacheRetention"]
   "openai-responses" ["sendSessionIdHeader" "supportsLongCacheRetention"]
   "openai-codex-responses" ["sendSessionIdHeader" "supportsLongCacheRetention"]
   "azure-openai-responses" ["sendSessionIdHeader" "supportsLongCacheRetention"]
   "anthropic-messages" ["supportsEagerToolInputStreaming" "supportsLongCacheRetention" "requiresThinkingSignature"]})

(defn- strings? [v] (and (indexed? v) (all string? v)))
(defn- object-of? [v check] (and (dictionary? v) (all (fn [[k x]] (check k x)) (pairs v))))

(defn- routing-valid? [key v]
  (case key
    "openRouterRouting"
    (object-of? v (fn [k x]
                    (case k
                      "allow_fallbacks" (boolean? x) "require_parameters" (boolean? x) "zdr" (boolean? x)
                      "enforce_distillable_text" (boolean? x)
                      "data_collection" (truthy? (index-of x ["deny" "allow"]))
                      "order" (strings? x) "only" (strings? x) "ignore" (strings? x) "quantizations" (strings? x)
                      "sort" (or (string? x) (object-of? x (fn [k y] (case k "by" (string? y)
                                                                         "partition" (or (string? y) (= y :null)) false))))
                      "max_price" (object-of? x (fn [k y] (and (index-of k ["prompt" "completion" "image" "audio" "request"])
                                                               (or (number? y) (string? y)))))
                      "preferred_min_throughput" (or (number? x) (object-of? x (fn [k y] (and (index-of k ["p50" "p75" "p90" "p99"]) (number? y)))))
                      "preferred_max_latency" (or (number? x) (object-of? x (fn [k y] (and (index-of k ["p50" "p75" "p90" "p99"]) (number? y)))))
                      false)))
    "vercelGatewayRouting" (object-of? v (fn [k x] (and (index-of k ["only" "order"]) (strings? x))))))

(defn- compat-valid? [api compat]
  (def keys (compat-keys api))
  (and keys
       (all (fn [[k v]]
              (and (index-of k keys)
                   (if (= api "openai-completions")
                     (case k
                       "maxTokensField" (truthy? (index-of v ["max_completion_tokens" "max_tokens"]))
                       "thinkingFormat" (truthy? (index-of v ["openai" "openrouter" "deepseek" "zai" "qwen" "qwen-chat-template"]))
                       "cacheControlFormat" (= v "anthropic")
                       "openRouterRouting" (routing-valid? k v)
                       "vercelGatewayRouting" (routing-valid? k v)
                       (boolean? v))
                     (boolean? v))))
            (pairs compat))))

(defn- text? [v lo hi] (and (string? v) (<= lo (length v) hi)))
(defn- plain-text? [v]
  (and (text? v 1 1024)
       (not (some |(or (<= $ 0x1f) (= $ 0x7f)) v))
       (not (string/find "\xC2\x80" v))
       (not (peg/find ~(* "\xC2" (range "\x80\x9f")) v))))
(defn- count? [v] (and (int? v) (<= 1 v 100000000)))
(defn- price? [v] (and (number? v) (<= 0 v 1000000)))

(def- entry-keys ["id" "name" "api" "provider" "baseUrl" "reasoning" "thinkingLevelMap" "input" "cost"
                  "contextWindow" "maxTokens" "featured" "compat"])

(defn- entry
  # One catalog entry as a model entry, or nil when it is not valid.
  [raw]
  (when (and (dictionary? raw) (all |(index-of $ entry-keys) (keys raw)))
    (def cost (raw "cost"))
    (def levels (get raw "thinkingLevelMap" :null))
    (def compat (get raw "compat" :null))
    (when (and (plain-text? (raw "id")) (plain-text? (raw "name")) (text? (raw "api") 1 128)
               (text? (raw "provider") 1 128) (text? (raw "baseUrl") 0 2048) (boolean? (raw "reasoning"))
               (indexed? (raw "input")) (<= 1 (length (raw "input")) 2)
               (all |(index-of $ ["text" "image"]) (raw "input"))
               (dictionary? cost) (all |(price? (cost $)) ["input" "output" "cacheRead" "cacheWrite"])
               (count? (raw "contextWindow")) (count? (raw "maxTokens"))
               (or (= levels :null)
                   (object-of? levels (fn [k v] (and (index-of k ["off" "minimal" "low" "medium" "high" "xhigh" "max"])
                                                     (or (= v :null) (text? v 1 128))))))
               (or (= compat :null) (and (dictionary? compat) (compat-valid? (raw "api") compat)))
               (or (nil? (raw "featured")) (boolean? (raw "featured"))))
      (table/to-struct
        (merge @{:id (raw "id") :name (raw "name") :api (raw "api") :provider (keyword (raw "provider"))
                 :base-url (raw "baseUrl") :reasoning (raw "reasoning") :input (tuple/slice (raw "input"))
                 :input-price (cost "input") :output-price (cost "output")
                 :cache-read-price (cost "cacheRead") :cache-write-price (cost "cacheWrite")
                 :context (raw "contextWindow") :max-output (raw "maxTokens")}
               (if (= levels :null) {} {:thinking-levels (tabseq [[k v] :pairs levels] (keyword k) v)})
               (if (= compat :null) {} {:compat (tabseq [[k v] :pairs compat] (keyword k) v)}))))))

(defn parse
  ```A v1 catalog payload (decoded with string keys) as model entries; an
  invalid entry is skipped. Raises on a wrong schema version, a model
  count out of bounds, a duplicate (provider, id), or nothing usable.```
  [payload]
  (unless (and (dictionary? payload) (= 1 (payload "schemaVersion")))
    (error "Unsupported model catalog schema version"))
  (def raw (payload "models"))
  (unless (and (indexed? raw) (<= 1 (length raw) max-models)) (error "Invalid model catalog model count"))
  (def seen @{})
  (def out @[])
  (each r raw
    (when-let [e (entry r)]
      (def k [(e :provider) (e :id)])
      (when (seen k) (errorf "Duplicate model catalog entry [%j,%j]" (string (e :provider)) (e :id)))
      (put seen k true)
      (array/push out e)))
  (when (empty? out) (error "Model catalog has no compatible entries"))
  out)

(defn pin
  ```The entries this client can serve: each must name a compiled transport
  (provider, api, base URL), and takes the compiled headers (the exact
  model's, else the transport's). prime-inference is never served from
  the public catalog. Raises when none is left.```
  [entries &opt compiled]
  (def compiled (or compiled models/compiled))
  (def transports (tabseq [m :in compiled] [(m :provider) (m :api) (get m :base-url "")] m))
  (def exact (tabseq [m :in compiled] [(m :provider) (m :id)] m))
  (def out
    (seq [e :in entries
          :when (not= (e :provider) :prime-inference)
          :let [transport (transports [(e :provider) (e :api) (e :base-url)])]
          :when transport]
      (def headers (or (get (exact [(e :provider) (e :id)]) :headers) (transport :headers)))
      (table/to-struct (merge e (if headers {:headers headers} {})))))
  (when (empty? out) (error "Catalog has no models supported by this client"))
  out)

# ------------------------------------------------------------------
# Fetching (pa-models fetch.rs)

(defn fetch
  ```GET the catalog at `url`, revalidating with `etag`: {:not-modified
  true} on a 304, else {:body :etag}. Raises on a redirect, a failing
  status, a body over `limit` bytes (default 8 MiB), a timeout or a
  transport failure. `headers` are sent besides the catalog's own.```
  [url etag env &named headers limit]
  (def max-bytes (or limit max-bytes))
  (defn run []
    (def res (http/open "GET" url {:headers (merge {"accept" "application/json" "cache-control" "no-cache"}
                                                   (if etag {"if-none-match" etag} {}) (or headers {}))
                                   :proxy (http/proxy-for env (http/parse-url url))}))
    (defer ((res :close))
      (def status (res :status))
      (cond
        (= status 304) {:not-modified true}
        (<= 300 status 399) (error "Catalog request refused a redirect")
        (not (<= 200 status 299)) (errorf "Catalog request failed with status %d" status)
        (when-let [n (scan-number (get-in res [:headers "content-length"] ""))] (> n max-bytes))
        (error "Catalog is too large")
        (let [body @""]
          (while (def chunk ((res :next-chunk)))
            (buffer/push body chunk)
            (when (> (length body) max-bytes) (error "Catalog is too large")))
          {:body (string body) :etag (get-in res [:headers "etag"])}))))
  (def [ok r] (protect (ev/with-deadline fetch-timeout (run))))
  (cond
    ok r
    (index-of (string r) ["Catalog request refused a redirect" "Catalog is too large"]) (error r)
    (string/has-prefix? "Catalog request failed with status" (string r)) (error r)
    (errorf "Catalog request failed: %s" r)))

# ------------------------------------------------------------------
# The cache and its refresh (pa-models cache.rs, chain.rs)

(defn make
  ```A live catalog over the agent dir `dir` (the cache file's home; nil
  keeps no cache file). Options: :url (default the published catalog),
  :fetcher (in place of `fetch`).```
  [dir &named url fetcher]
  @{:url (or url catalog-url) :path (when dir (string dir "/" cache-file)) :fetch (or fetcher fetch)
    :snapshot nil :loaded false :pending nil :last-attempt nil})

(defn- load-cache
  # The cache file's snapshot, read once; one for another URL or scope, or
  # one that no longer parses, is not served.
  [cat]
  (unless (cat :loaded)
    (put cat :loaded true)
    (when-let [path (cat :path)]
      (def [ok snapshot]
        (protect
          (let [stored (json/decode (slurp path) :string)]
            (when (and (= (stored "url") (cat :url)) (= (stored "scope") public-scope))
              {:fetched-at (stored "fetchedAt") :etag (stored "etag") :payload (stored "payload")
               :models (pin (parse (stored "payload")))}))))
      (when (and ok snapshot) (put cat :snapshot snapshot))))
  (get-in cat [:snapshot :models]))

(defn models-of
  "The live catalog's pinned models (from memory or its cache file), or nil."
  [cat]
  (load-cache cat))

(defn- store [cat snapshot]
  (put cat :snapshot snapshot)
  (when-let [path (cat :path)]
    # Losing the cache costs a fetch at the next start, nothing more.
    (protect (locked-file/write-private
               path (json/encode-string (table/to-struct
                                          (merge @{"url" (cat :url) "scope" public-scope
                                                   "fetchedAt" (snapshot :fetched-at) "payload" (snapshot :payload)}
                                                 (if (snapshot :etag) {"etag" (snapshot :etag)} {}))))))))

(defn- drive [cat env]
  # One fetch; the models it serves, or the last good ones.
  (def previous (cat :snapshot))
  (def [ok got] (protect ((cat :fetch) (cat :url) (get previous :etag) env)))
  (cond
    (not ok) (get previous :models)
    (got :not-modified)
    (when previous
      (def snapshot (merge previous {:fetched-at (now-ms)}))
      (store cat snapshot)
      (snapshot :models))
    (let [[parsed payload] (protect (json/decode (got :body) :string))
          [pinned served] (if parsed (protect (pin (parse payload))) [false nil])]
      (if pinned
        (do (store cat {:fetched-at (now-ms) :etag (got :etag) :payload payload :models served})
            served)
        (get previous :models)))))

(defn refresh
  ```Refresh the catalog and serve it (models/set-live); returns the models
  served, or nil when there are none. Offline, the cache serves. Unless
  `force`, a catalog checked within the hour is not fetched again. A
  refresh that starts while one runs waits for that one's answer.```
  [cat env &named force]
  (def cached (load-cache cat))
  (def result
    (cond
      (offline? env) cached
      (cat :pending) (let [ch (ev/chan 1)] (array/push (cat :pending) ch) (ev/take ch))
      (and (not force)
           (when-let [at (or (cat :last-attempt) (get-in cat [:snapshot :fetched-at]))]
             (<= 0 (- (now-ms) at) (dec refresh-interval-ms))))
      cached
      (do
        (put cat :last-attempt (now-ms))
        (def waiters @[])
        (put cat :pending waiters)
        (def [ok served] (protect (drive cat env)))
        (put cat :pending nil)
        (each ch waiters (ev/give ch (when ok served)))
        (unless ok (error served))
        served)))
  (when result (models/set-live result))
  result)

(defn package-dir
  ```The release's package dir: `PI_PACKAGE_DIR` (in `env`, else the
  process's) when set, else the standalone executable's dir (through a
  launcher symlink), else nil.```
  [env]
  (def named (or (get env "PI_PACKAGE_DIR") (os/getenv "PI_PACKAGE_DIR")))
  (cond
    (and named (not (empty? named))) named
    (dyn :prime-agent-standalone)
    (when-let [exe (os/realpath (dyn *executable*))]
      (string/slice exe 0 (last (string/find-all "/" exe))))))

(defn bundled
  ```The bundled snapshot's pinned models in `dir` (see `package-dir`), or nil
  when there is none or it does not load (the compiled catalog then
  serves). Its public prime-inference entries join, and the compiled
  prime-inference entries it lacks, so onboarding works before the first
  credentialed fetch.```
  [dir]
  (when dir
    (def [ok models]
      (protect
        (let [entries (parse (json/decode (slurp (string dir "/" bundled-file)) :string))
              prime (filter |(and (= ($ :provider) :prime-inference) (= ($ :api) "openai-completions")
                                  (= ($ :base-url) "https://api.pinference.ai/api/v1")
                                  (not (let [id (string/ascii-lower ($ :id))]
                                         (or (string/has-prefix? "internal/" id) (string/has-prefix? "dev/" id)
                                             (string/find ":" id)))))
                            entries)
              held (tabseq [e :in prime] (e :id) true)]
          [;(pin entries) ;prime
           ;(filter |(and (= ($ :provider) :prime-inference) (not (held ($ :id)))) models/compiled)])))
    (when ok models)))

(defn arm
  ```The `/model` picker's background refresh, coalesced: one cycle at a
  time with at most one queued behind it, so concurrent picker opens cost
  one cycle. `gate` is a table the caller keeps; `cycle` runs one refresh
  (given whether it is forced); `changed` is called when a cycle changes
  the served catalog. Returns at once and never raises.```
  [gate cycle changed &named force]
  (if (gate :in-flight)
    (put gate :queued true)
    (do
      (put gate :in-flight true)
      (ev/go (fn []
               (var forced force)
               (var going true)
               (while going
                 (def before (array/slice models/catalog))
                 (protect (cycle forced))
                 (unless (deep= before models/catalog) (protect (changed)))
                 (if (gate :queued)
                   (do (put gate :queued false) (set forced false))
                   (set going false)))
               (put gate :in-flight false))
             nil (ev/chan 1))))
  nil)

(defn start
  ```On a background fiber: serve the cached catalog, refresh it at once
  (forced, as at startup) and then hourly, until `stop` (a channel) is
  closed or given a value. Without a cache the bundled snapshot in
  `bundle-dir` serves first. Nothing waits on it and it never raises.```
  [cat env stop &opt bundle-dir]
  (ev/go (fn []
           (let [[ok cached] (protect (load-cache cat))
                 first-served (if (and ok cached) cached (bundled bundle-dir))]
             (when first-served (models/set-live first-served)))
           (protect (refresh cat env :force true))
           (while (not (first (protect (ev/with-deadline (/ refresh-interval-ms 1000) (ev/take stop)))))
             (protect (refresh cat env))))
         nil (ev/chan 1)))
