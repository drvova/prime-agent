# Model catalog: per provider cell, metadata for its flagship models (model-fields in
# agent/providers.janet). A curated subset of the Rust catalog
# (crates/pa-ai/src/models_generated.rs); OpenAI and Gemini cache-read prices and
# direct Anthropic/OpenAI/Gemini ids follow the vendors' published list prices.
# :cost is [input output cache-read cache-write] in $ per million tokens.
# Extend it from $PRIME_DATA/providers.jdn (see agent/cli.janet). Rust's live catalog
# refreshes it at runtime and Rust's models.json adds the user's own providers and models
# (both after the snapshot, below).

# Anthropic generations: budget thinking (4.5), effort thinking (4.6+ and 5),
# always-on effort thinking (Fable, Mythos, Opus 5.5).
(def- budget {:reasoning true})
(def- adaptive {:reasoning true :adaptive-thinking true})
(def- always {:reasoning true :adaptive-thinking true :always-thinking true})
(defn- claude [kind context max-output input output]
  (merge kind {:context context :max-output max-output
               :cost [input output (* input 0.1) (* input 1.25)]}))

(def- openai-reasoning {:reasoning true :context 400000 :max-output 128000})

# Rust's per-model thinkingLevelMap (models_generated.rs thinking_levels), the one record of
# which thinking levels a model takes and what each sends (:thinking-levels in model-fields,
# agent/providers.janet): false where Rust has null. Shared shapes first.
(def- cannot-stop {:off false})  # gpt-5, -mini, -nano: from Rust's opencode/github-copilot entries
(def- full-ladder {:off false :minimal false :low "low" :medium "medium" :high "high"
                   :xhigh "xhigh" :max "max"})
(def- high-only {:minimal false :low false :medium false :high "high" :xhigh false :max false})
(def- deepseek-v4 {:minimal false :low false :medium false :high "high" :xhigh "max" :max false})
(def- claude-4-6 {:minimal false :low "low" :medium "medium" :high "high" :xhigh false :max "max"})

(def model-catalog
  {:openai
   {"gpt-5.5" (merge openai-reasoning {:context 1050000 :cost [5 30 0.5 0]})
    "gpt-5.4" (merge openai-reasoning {:context 1050000 :cost [2.5 15 0.25 0]})
    "gpt-5.4-mini" (merge openai-reasoning {:cost [0.75 4.5 0.075 0]})
    "gpt-5.2" (merge openai-reasoning {:cost [1.75 14 0.175 0]})
    "gpt-5.1" (merge openai-reasoning {:cost [1.25 10 0.125 0]})
    "gpt-5" (merge openai-reasoning {:thinking-levels cannot-stop :cost [1.25 10 0.125 0]})
    "gpt-5-mini" (merge openai-reasoning {:thinking-levels cannot-stop :cost [0.25 2 0.025 0]})
    "gpt-5-nano" (merge openai-reasoning {:thinking-levels cannot-stop :cost [0.05 0.4 0.005 0]})
    "gpt-4.1" {:reasoning false :context 1047576 :max-output 32768 :cost [2 8 0.5 0]}
    "gpt-4o" {:reasoning false :context 128000 :max-output 16384 :cost [2.5 10 1.25 0]}
    "gpt-4" {:reasoning false :context 8192 :max-output 8192 :cost [30 60 0 0]}}
   :anthropic
   {"claude-opus-5-5" (merge always {:context 1000000 :max-output 128000 :cost [4 20 0.2 5]})
    "claude-mythos-5" always
    "claude-haiku-5" adaptive
    "claude-fable-5" (merge (claude always 1000000 128000 10 50)
                            {:thinking-levels {:off false :xhigh "xhigh" :max "max"}})
    "claude-opus-5" (claude adaptive 1000000 128000 5 25)
    "claude-sonnet-5" (claude adaptive 1000000 128000 2 10)
    "claude-opus-4-8" (claude adaptive 1000000 128000 5 25)
    "claude-opus-4-7" (claude adaptive 1000000 128000 5 25)
    "claude-opus-4-6" (claude adaptive 1000000 128000 5 25)
    "claude-sonnet-4-6" (claude adaptive 1000000 128000 3 15)
    "claude-opus-4-5" (claude budget 200000 64000 5 25)
    "claude-sonnet-4-5" (claude budget 200000 64000 3 15)
    "claude-haiku-4-5" (claude budget 200000 64000 1 5)}
   :google
   {"gemini-3.1-pro-preview" {:reasoning true :context 1048576 :max-output 65536 :cost [2 12 0.2 0]}
    "gemini-3-flash-preview" {:reasoning true :context 1048576 :max-output 65536 :cost [0.5 3 0.05 0]}
    "gemini-2.5-pro" {:reasoning true :context 1048576 :max-output 65536 :cost [1.25 10 0.125 0]}
    "gemini-2.5-flash" {:reasoning true :context 1048576 :max-output 65536 :cost [0.3 2.5 0.03 0]}
    "gemini-2.5-flash-lite" {:reasoning true :context 1048576 :max-output 65536 :cost [0.1 0.4 0.01 0]}}
   :openrouter
   {"~anthropic/claude-fable-latest" {:reasoning true :context 1000000 :max-output 128000
                                      :cost [10 50 0.25 12.5] :thinking-levels full-ladder}
    "anthropic/claude-opus-4.6" {:reasoning true :context 1000000 :max-output 128000
                                 :cost [5 25 0.5 6.25]}
    "anthropic/claude-sonnet-4.6" {:reasoning true :context 1000000 :max-output 128000
                                   :cost [3 15 0.3 3.75]}
    "openai/gpt-5.5" {:reasoning true :context 1050000 :max-output 128000 :cost [5 30 0.5 0]}
    "google/gemini-3.1-pro-preview" {:reasoning true :context 1048576 :max-output 65536
                                     :cost [2 12 0.2 0]}}
   :prime-inference
   {"anthropic/claude-fable-5" {:reasoning true :context 1000000 :max-output 128000
                                :cost [10 50 1 12.5] :thinking-levels full-ladder}
    "anthropic/claude-opus-4.6" {:reasoning true :context 1000000 :max-output 128000
                                 :cost [5 25 0.5 6.25] :thinking-levels claude-4-6}
    "anthropic/claude-sonnet-4.6" {:reasoning true :context 1000000 :max-output 128000
                                   :cost [3 15 0.3 3.75] :thinking-levels claude-4-6}
    "openai/gpt-5.5" {:reasoning true :context 1050000 :max-output 128000 :cost [5 30 0 0]
                      :thinking-levels {:minimal false :low "low" :medium "medium" :high "high"
                                        :xhigh "xhigh" :max false}}
    "google/gemini-3.1-pro-preview" {:reasoning true :context 1048576 :max-output 65536
                                     :cost [2 12 0 0]
                                     :thinking-levels {:off false :minimal false :low "low"
                                                       :medium "medium" :high "high"
                                                       :xhigh false :max false}}
    "deepseek/deepseek-v4-pro" {:reasoning true :context 1048576 :max-output 384000
                                :cost [1.91 3.83 0 0] :thinking-levels deepseek-v4
                                :thinking-format :deepseek :reasoning-content true}
    "moonshotai/kimi-k2.6" {:reasoning true :context 262144 :max-output 262144
                            :cost [0.95 4 0 0] :thinking-levels high-only
                            :thinking-format :openrouter :reasoning-effort false}
    "z-ai/glm-5.3" {:reasoning true :context 1310720 :max-output 262144 :cost [1.4 4.4 0 0]
                    :thinking-levels {:off false :minimal false :low "low" :medium false
                                      :high "high" :xhigh false :max "max"}
                    :reasoning-effort false}
    "qwen/qwen3-coder" {:reasoning false :context 262144 :max-output 65536
                        :cost [0.975 4.875 0 0]}}
   :deepseek
   {"deepseek-v4-flash" {:reasoning true :context 1000000 :max-output 384000
                         :cost [0.14 0.28 0.0028 0] :thinking-levels deepseek-v4}}
   :groq
   {"llama-3.1-8b-instant" {:reasoning false :context 131072 :max-output 131072 :cost [0.05 0.08 0 0]}}
   :cerebras
   {"gemma-4-31b" {:reasoning true :context 131072 :max-output 40960 :cost [0.99 1.49 0 0]}}
   :xai
   {"grok-4.20-0309-non-reasoning" {:reasoning false :context 1000000 :max-output 30000
                                    :cost [1.25 2.5 0.2 0]}}
   :together
   {"zai-org/GLM-5.3" {:reasoning true :context 1048575 :max-output 131072
                       :cost [1.4 4.4 0.26 0] :developer-role false}}
   :moonshotai
   {"kimi-k2-0711-preview" {:reasoning false :context 131072 :max-output 16384 :cost [0.6 2.5 0.15 0]}}
   :minimax
   {"MiniMax-M2.7" {:reasoning true :context 204800 :max-output 131072 :cost [0.3 1.2 0.06 0.375]}}
   :zai
   {"glm-5.3" {:reasoning true :context 1000000 :max-output 131072 :cost [0 0 0 0]}}})


# --- Rust's catalog rows as model metadata (pa-models schema.rs, compat.rs, pinning.rs) ----

# Rust's api names for the port's protocols: the transports a catalog row or a models.json
# entry can select (any other api is a transport prime-odin does not have).
(def model-apis {"openai-completions" :openai-chat "openai-responses" :openai-responses
                 "anthropic-messages" :anthropic-messages "google-generative-ai" :gemini})

# Rust's thinkingLevelMap as :thinking-levels (a null level is false); nil when the map
# names a level Rust does not have or holds anything but strings and nulls.
(defn thinking-levels-of [m]
  (when (dictionary? m)
    (def out @{})
    (var ok true)
    (eachp [k v] m
      (def level (keyword k))
      (cond
        (not (index-of level thinking-ladder)) (set ok false)
        (= :null v) (put out level false)
        (and (string? v) (<= 1 (utf8-length v) 128)) (put out level v)
        (set ok false)))
    (when ok (table/to-struct out))))

# The per-model compat keys the protocols read (Rust OpenAiCompletionsCompat); the others
# shape a provider's requests (agent/cells/providers.janet compat-shape).
(def- thinking-formats ["openai" "openrouter" "deepseek" "zai" "qwen" "qwen-chat-template"])

(defn compat-info [compat]
  (def out @{})
  (when (dictionary? compat)
    (each [key field] [[:supportsDeveloperRole :developer-role]
                       [:requiresReasoningContentOnAssistantMessages :reasoning-content]
                       [:supportsReasoningEffort :reasoning-effort]]
      (when (boolean? (compat key)) (put out field (compat key))))
    (when (index-of (compat :thinkingFormat) thinking-formats)
      (put out :thinking-format (keyword (compat :thinkingFormat)))))
  out)

# Rust's Anthropic thinking families, by model id (pa-ai anthropic/mod.rs
# is_always_on_adaptive_thinking_model, supports_adaptive_thinking): what a row the snapshot
# above does not describe needs to be asked to think as Rust asks it.
(defn anthropic-thinking [id]
  (defn any-of [fragments] (some |(string/find $ id) fragments))
  (cond
    (any-of ["fable-5" "mythos-5" "mythos-preview" "opus-5-5" "opus-5.5"])
    {:adaptive-thinking true :always-thinking true}
    (any-of ["opus-4-6" "opus-4.6" "opus-5" "opus-4-7" "opus-4.7" "opus-4-8" "opus-4.8"
             "sonnet-4-6" "sonnet-4.6" "sonnet-5" "haiku-5"])
    {:adaptive-thinking true}
    {}))

# Rust's strict entry schema (schema.rs CatalogModelSchema, deny_unknown_fields):
# key -> required?.
(def- entry-keys {:id true :name true :api true :provider true :baseUrl true :reasoning true
                  :input true :cost true :contextWindow true :maxTokens true
                  :thinkingLevelMap false :featured false :compat false})

(def- control-peg (peg/compile ~(to (+ (range "\0\x1f") "\x7f" (* "\xc2" (range "\x80\x9f"))))))

(defn- bounded? [s lo hi] (and (string? s) (<= lo (utf8-length s) hi)))
(defn- text? [s] (and (bounded? s 1 1024) (not (peg/match control-peg s))))
(defn- within? [n lo hi] (and (number? n) (= n n) (<= lo n hi)))

# Rust's is_model_compat: compat keys must belong to the api's schema, with their types.
(def- chat-compat-keys
  ["zaiToolStream" "sendSessionAffinityHeaders" "supportsStore" "supportsDeveloperRole"
   "supportsReasoningEffort" "supportsUsageInStreaming" "maxTokensField" "requiresToolResultName"
   "requiresAssistantAfterToolResult" "requiresThinkingAsText"
   "requiresReasoningContentOnAssistantMessages" "thinkingFormat" "cacheControlFormat"
   "openRouterRouting" "vercelGatewayRouting" "supportsStrictMode" "supportsLongCacheRetention"])
(def- compat-keys
  {"openai-completions" chat-compat-keys
   "openai-responses" ["sendSessionIdHeader" "supportsLongCacheRetention"]
   "openai-codex-responses" ["sendSessionIdHeader" "supportsLongCacheRetention"]
   "azure-openai-responses" ["sendSessionIdHeader" "supportsLongCacheRetention"]
   "anthropic-messages" ["supportsEagerToolInputStreaming" "supportsLongCacheRetention"
                         "requiresThinkingSignature"]})

(defn- compat-valid? [api compat]
  (def allowed (compat-keys api))
  (and allowed (dictionary? compat)
       (all (fn [[k v]]
              (def key (string k))
              (and (index-of key allowed)
                   (if (not= api "openai-completions")
                     (boolean? v)
                     (case key
                       "maxTokensField" (truthy? (index-of v ["max_completion_tokens" "max_tokens"]))
                       "thinkingFormat" (truthy? (index-of v thinking-formats))
                       "cacheControlFormat" (= v "anthropic")
                       "openRouterRouting" (dictionary? v)
                       "vercelGatewayRouting" (dictionary? v)
                       (boolean? v)))))
            (pairs compat))))

(defn- entry-valid? [e]
  (def cost (get e :cost))
  (and (dictionary? e)
       (all (fn [[k required]] (or (not required) (not (index-of (e k) [nil :null])))) (pairs entry-keys))
       (all |(not (nil? (entry-keys $))) (keys e))
       (text? (e :id)) (text? (e :name)) (bounded? (e :api) 1 128) (bounded? (e :provider) 1 128)
       (bounded? (e :baseUrl) 0 2048) (boolean? (e :reasoning))
       (indexed? (e :input)) (<= 1 (length (e :input)) 2) (all |(index-of $ ["text" "image"]) (e :input))
       (dictionary? cost)
       (all |(within? (get cost $) 0 1000000) [:input :output :cacheRead :cacheWrite])
       (int? (e :contextWindow)) (within? (e :contextWindow) 1 100000000)
       (int? (e :maxTokens)) (within? (e :maxTokens) 1 100000000)
       (or (nil? (e :thinkingLevelMap)) (= :null (e :thinkingLevelMap)) (thinking-levels-of (e :thinkingLevelMap)))
       (or (nil? (e :featured)) (= :null (e :featured)) (boolean? (e :featured)))
       (or (nil? (e :compat)) (= :null (e :compat)) (compat-valid? (e :api) (e :compat)))))

# A pinned row's metadata (model-fields, agent/providers.janet).
(defn- row-info [e protocol]
  (def cost (e :cost))
  (merge (if (= protocol :anthropic-messages) (anthropic-thinking (e :id)) {})
         (compat-info (e :compat))
         {:reasoning (e :reasoning) :context (e :contextWindow) :max-output (e :maxTokens)
          :cost [(cost :input) (cost :output) (cost :cacheRead) (cost :cacheWrite)]}
         (if-let [levels (thinking-levels-of (e :thinkingLevelMap))] {:thinking-levels levels} {})))

# Rust's parse_provider_model_catalog for a payload decoded with keep-null: the strict
# envelope (schemaVersion 1, 1 to 20,000 models), invalid entries skipped, a duplicate
# provider/id refused, then pinning: a row is kept only when its provider, api and baseUrl
# are a built-in provider's own (templates: id -> {:protocol :endpoint}), so catalog data
# never introduces a transport or moves one (Prime Inference is the live fetch's, never the
# catalog's). Returns {provider {id info}}; raises Rust's error when nothing survives.
(defn catalog-rows [payload templates]
  (unless (and (dictionary? payload) (= 1 (payload :schemaVersion)) (int? (payload :schemaVersion)))
    (error "Unsupported model catalog schema version"))
  (def models (payload :models))
  (unless (and (indexed? models) (<= 1 (length models) 20000))
    (error "Invalid model catalog model count"))
  (def valid (filter entry-valid? models))
  (def seen @{})
  (each e valid
    (def key [(e :provider) (e :id)])
    (when (seen key) (errorf "Duplicate model catalog entry [%j,%j]" (e :provider) (e :id)))
    (put seen key true))
  (when (empty? valid) (error "Model catalog has no compatible entries"))
  (def rows @{})
  (each e valid
    (def provider (keyword (e :provider)))
    (def template (get templates provider))
    (def protocol (model-apis (e :api)))
    (when (and template (not= provider :prime-inference) protocol
               (= protocol (template :protocol)) (= (e :baseUrl) (template :endpoint)))
      (unless (rows provider) (put rows provider @{}))
      (put-in rows [provider (e :id)] (row-info e protocol))))
  (when (empty? rows) (error "Catalog has no models supported by this client"))
  rows)

# --- the live catalogs (pa-models fetch.rs, cache.rs, chain.rs, prime_inference.rs;
#     pa-core catalog_chain.rs) ---------------------------------------------------------
#
# Two layers, each Rust's, through one refresh path (refresh-layer): the public catalog and
# the credentialed Prime Inference catalog.
#
# The public one: models/catalog.v1.json of the public catalog repository, unauthenticated
# (accept: application/json, cache-control: no-cache, If-None-Match with the cached ETag), at
# most 5 s and 8 MiB, redirects refused (the native transport never follows one), cached in
# <agent dir>/models/provider-model-catalog.v1.json ({"url","scope":"public","fetchedAt"
# ms,"etag"?,"payload"}); its rows are laid over the curated rows above, model by model (the
# catalog wins on what it states; what only the port records, Anthropic's thinking flags for
# instance, stays).
#
# Prime Inference's (prime_inference.rs): GET https://api.pinference.ai/api/v1/models with
# the Prime Inference credential (PRIME_API_KEY), which the native transport injects as
# "Authorization: Bearer" and sends only to its bound origin (credentials.odin: Janet never
# sees it), and X-Prime-Team-ID from PRIME_TEAM_ID when set; at most 5 s and 2 MiB. Without
# the credential it is not fetched. Cached in <agent dir>/models/prime-inference-models-
# cache.json, same shape, its scope Rust's scope key (native/credential-scope: an HMAC of the
# team keyed by the credential), so a cache of another key or team is not used; a 401 or 403
# clears that scope (snapshot and file). Its rows (prime-rows) replace the curated Prime
# Inference rows (Rust's merge_prime_inference_models; the ones providers.jdn adds stay).
#
# Both: a forced refresh as the daemon starts (serve, chat, tui: Rust's daemon
# startup_refresh), then hourly (spawn_hourly_refresh), each attempt gating that layer's
# next for an hour unless forced, public first; concurrent refreshes of a layer share one
# fetch. PI_OFFLINE=1|true|yes makes no request at all. A cache for another URL or scope, or
# whose payload no longer validates, is not used. A 304 keeps the snapshot (its fetchedAt
# renewed); a failure, a redirect, an oversized or invalid payload keep the last good
# snapshot. Then models.json's models and overrides go over both (Rust: the user's
# models.json wins over the catalog). A refresh that lands while sessions run updates the
# metadata their next requests read; it never changes a session's model.
(def model-catalog-url
  "https://raw.githubusercontent.com/PrimeIntellect-ai/prime-agent-catalog/main/models/catalog.v1.json")
(def catalog-cache-file "models/provider-model-catalog.v1.json")
(def prime-catalog-cache-file "models/prime-inference-models-cache.json")
(def catalog-refresh-seconds 3600)
(def- catalog-fetch-seconds 5)
(def- catalog-max-bytes (* 8 1024 1024))
(def- prime-catalog-max-bytes (* 2 1024 1024))

(defn catalog-offline? []
  (def v (os/getenv "PI_OFFLINE"))
  (truthy? (and v (index-of (string/ascii-lower (string/trim v)) ["1" "true" "yes"]))))

# Rust's Prime Inference team (auth manager: PRIME_TEAM_ID, trimmed; empty is none). The
# port has no stored login, so the environment's is the only one.
(defn prime-team-id []
  (def v (string/trim (or (os/getenv "PRIME_TEAM_ID") "")))
  (unless (empty? v) v))

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

# --- Prime Inference's /models (parse_prime_inference_model_catalog,
#     build_prime_inference_models, prime_inference_reasoning_controls) ---------------------

(defn- present [x] (unless (= :null x) x))
(defn- price? [x] (and (number? x) (= x x) (< (math/abs x) math/inf) (>= x 0)))
(defn- count? [x] (or (nil? (present x)) (and (int? x) (>= x 0))))
(defn- string-set [x]
  (when (indexed? x)
    (def out @[])
    (each s x (when (and (string? s) (not (empty? s)) (not (index-of s out))) (array/push out s)))
    (unless (empty? out) out)))

# One wire item, typed as Rust's serde reads it (nil: the item is dropped).
(defn- prime-entry [item]
  (def pricing (if (dictionary? item) (get item :pricing {}) {}))
  (def specs (if (dictionary? item) (get item :specs {}) {}))
  (def modalities (if (dictionary? specs) (get specs :modalities {}) {}))
  (when (and (dictionary? item) (string? (item :id)) (dictionary? pricing) (dictionary? specs)
             (all |(or (nil? (present (pricing $))) (number? (pricing $)))
                  [:input_usd_per_mtok :output_usd_per_mtok :cache_read_usd_per_mtok :cache_write_usd_per_mtok])
             (count? (specs :context_window)) (count? (specs :max_output_tokens))
             (or (nil? (present (specs :supports_reasoning))) (boolean? (specs :supports_reasoning)))
             (dictionary? modalities)
             (all |(or (nil? (modalities $)) (and (indexed? (modalities $)) (all string? (modalities $)))) [:input :output])
             (or (nil? (present (item :display_name))) (string? (item :display_name))))
    (def id (item :id))
    (def input (present (pricing :input_usd_per_mtok)))
    (def output (present (pricing :output_usd_per_mtok)))
    (def parameters (string-set (present (item :supported_parameters))))
    (def reasoning (when (dictionary? (item :reasoning)) (item :reasoning)))
    (def in-modes (or (modalities :input) []))
    (when (and (text? id) (price? input) (price? output)
               # A route declaring its parameters without "tools" cannot serve a session.
               (or (nil? parameters) (index-of "tools" parameters)))
      (def has-specs (and (present (specs :context_window)) (present (specs :max_output_tokens))
                          (not (nil? (present (specs :supports_reasoning))))
                          (not (empty? in-modes)) (not (empty? (or (modalities :output) [])))))
      (def context (when has-specs (specs :context_window)))
      @{:id id :input input :output output
        :cache-read (when (price? (pricing :cache_read_usd_per_mtok)) (pricing :cache_read_usd_per_mtok))
        :cache-write (when (price? (pricing :cache_write_usd_per_mtok)) (pricing :cache_write_usd_per_mtok))
        :context context
        :max-output (when has-specs (min (specs :max_output_tokens) context))
        :reasoning (when has-specs (specs :supports_reasoning))
        :parameters parameters
        :efforts (when reasoning (string-set (reasoning :supported_efforts)))
        :mandatory (when reasoning (= true (reasoning :mandatory)))})))

# Rust's prime_inference_reasoning_controls: nil when the route declares no parameters (the
# template's levels and dialect stand), else {:effort bool :format kw? :levels map?}.
(defn- reasoning-controls [e]
  (when-let [parameters (e :parameters)]
    (def effort (truthy? (index-of "reasoning_effort" parameters)))
    (def toggle (truthy? (index-of "reasoning" parameters)))
    (def levels
      (cond
        (and effort (e :efforts))
        (merge {:off (if (e :mandatory) false "none")}
               (tabseq [level :in [:minimal :low :medium :high :xhigh :max]]
                 level (if (index-of (string level) (e :efforts)) (string level) false)))
        toggle
        (merge (if (e :mandatory) {:off false} {})
               {:minimal false :low false :medium false :xhigh false :max false :high "high"})))
    {:effort effort
     :format (cond (index-of "enable_thinking" parameters) :zai (and toggle (not effort)) :openrouter)
     :levels (when levels (table/to-struct levels))}))

# The Prime Inference rows of a payload decoded with keep-null (templates: the curated rows,
# id -> info): Rust's parse (no data array, a duplicate id or no entry left refuse the
# payload; an invalid entry is skipped), its build (a row without a template needs the full
# specs; context, output and prices from the entry, else the template; cache prices of an
# anthropic/ row default to 0.1 and 1.25 of the input; reasoning controls from the declared
# parameters, the conservative default for a new row) and its coverage gate (half the
# templates must be among the rows). Returns {id info}.
(defn prime-rows [payload templates]
  (def items (when (dictionary? payload) (payload :data)))
  (unless (indexed? items) (error "Invalid Prime Inference model catalog"))
  (def entries @[])
  (def seen @{})
  (each item items
    (when-let [e (prime-entry item)]
      (when (seen (e :id)) (errorf "Duplicate Prime Inference model %s" (e :id)))
      (put seen (e :id) true)
      (array/push entries e)))
  (when (empty? entries) (error "Prime Inference model catalog is empty"))
  (def by-id (tabseq [[id info] :pairs templates] (string/ascii-lower id) info))
  (def rows @{})
  (var covered 0)
  (each e entries
    (def template (by-id (string/ascii-lower (e :id))))
    (when (or template (and (e :context) (e :max-output) (not (nil? (e :reasoning)))))
      (when template (++ covered))
      (def info (merge (or template {:developer-role false :reasoning-effort false})))
      (def anthropic (string/has-prefix? "anthropic/" (string/ascii-lower (e :id))))
      (def context (or (e :context) (get template :context) 0))
      (def max-output (min (or (e :max-output) (get template :max-output) 0) context))
      (def cost (get template :cost))
      (put info :reasoning (if (nil? (e :reasoning)) (truthy? (get template :reasoning)) (e :reasoning)))
      (put info :context (when (pos? context) context))
      (put info :max-output (when (pos? max-output) max-output))
      (put info :cost [(e :input) (e :output)
                       (or (e :cache-read) (when cost (cost 2)) (if anthropic (* 0.1 (e :input)) 0))
                       (or (e :cache-write) (when cost (cost 3)) (if anthropic (* 1.25 (e :input)) 0))])
      (when-let [controls (reasoning-controls e)]
        (put info :reasoning-effort (controls :effort))
        (put info :thinking-format (controls :format))
        (put info :thinking-levels (controls :levels)))
      (put rows (e :id) (table/to-struct info))))
  (when (< covered (math/ceil (* 0.5 (length templates))))
    (error "Prime Inference catalog coverage gate failed"))
  rows)

# models.json's model layer over a provider's rows: an override's fields replace, its cost
# parts and thinking levels merge into the row's.
(defn- merge-model-info [info patch]
  (def out (merge info patch))
  (when-let [c (patch :cost)]
    (put out :cost (tuple ;(map |(if (nil? $1) $0 $1) (or (info :cost) [0 0 0 0]) c))))
  (when-let [t (patch :thinking-levels)]
    (put out :thinking-levels (merge (or (info :thinking-levels) {}) t)))
  (when (= 0 (out :context)) (put out :context nil))
  out)

# Prime Inference's live rows replace the curated ones (Rust's merge_prime_inference_models);
# what the previous application changed is undone first, so a cleared scope brings the
# curated rows back.
(defn- apply-prime [catalog]
  (def registry (catalog :registry))
  (when-let [models (get-in registry [:models :prime-inference])]
    (each id (or (catalog :prime-applied) []) (put models id nil))
    (eachp [id info] (or (catalog :prime-saved) {}) (put models id info))
    (put catalog :prime-applied nil)
    (put catalog :prime-saved nil)
    (when-let [live (get-in catalog [:prime :snapshot :rows])]
      (def curated (keys (get model-catalog :prime-inference {})))
      (put catalog :prime-saved (tabseq [id :in [;curated ;(keys live)] :when (models id)] id (models id)))
      (each id curated (put models id nil))
      (define-models registry :prime-inference live)
      (put catalog :prime-applied (keys live)))))

# Lays the layers over the registry's providers: the snapshots' rows over the curated ones,
# then models.json's provider-wide model fields, its models and its overrides.
(defn apply-catalog [catalog]
  (def registry (catalog :registry))
  (def custom (or (catalog :custom) {}))
  (defn defined? [p] (get-in registry [:providers p]))
  (eachp [p models] (or (get-in catalog [:snapshot :rows]) {})
    (when (defined? p)
      (define-models registry p (tabseq [[id info] :pairs models] id (merge (get-in model-catalog [p id] {}) info)))))
  (apply-prime catalog)
  (eachp [p fields] (or (custom :provider-info) {})
    (when (defined? p)
      (define-models registry p (tabseq [[id info] :pairs (get-in registry [:models p])] id (merge info fields)))))
  (eachp [p models] (or (custom :models) {})
    (when (defined? p) (define-models registry p models)))
  (eachp [p patches] (or (custom :patches) {})
    (when (defined? p)
      (define-models registry p (tabseq [[id patch] :pairs patches]
                                  id (merge-model-info (or (provider-model registry p id) {}) patch)))))
  catalog)

# A layer's cache is read bounded: twice its fetch's cap leaves room for the payload
# re-encoded (a number may print longer than it was sent); a larger file is not used.
(defn- read-cache [path max-bytes]
  (try
    (with [f (file/open path :rb)]
      (def text (file/read f (+ 1 (* 2 max-bytes))))
      (when (and text (<= (length text) (* 2 max-bytes))) (string text)))
    ([_] nil)))

(defn- read-snapshot [layer]
  (when-let [path (layer :path)
             text (read-cache path (layer :max-bytes))]
    (try
      (let [stored (json-decode text true)]
        (assert (and (dictionary? stored) (= (stored :url) (layer :url)) (= (layer :scope) (stored :scope))
                     (number? (stored :fetchedAt)) (= (stored :fetchedAt) (math/floor (stored :fetchedAt))))
                "the catalog cache belongs to another source or scope")
        {:fetched-at (stored :fetchedAt) :etag (when (string? (stored :etag)) (stored :etag))
         :payload (stored :payload) :rows ((layer :parse) (stored :payload))})
      ([_] nil))))

(defn- store-snapshot [catalog layer snapshot]
  (put layer :snapshot snapshot)
  (when-let [path (layer :path)]
    # Rust keeps its validated snapshot in memory when the write fails; so does this.
    (try
      (do
        (def dir (string/slice path 0 (last (string/find-all "/" path))))
        (os/mkdir (string/slice dir 0 (last (string/find-all "/" dir))))
        (os/mkdir dir)
        (native/write-atomic path (json-encode {:url (layer :url) :scope (layer :scope)
                                                :fetchedAt (snapshot :fetched-at) :etag (snapshot :etag)
                                                :payload (snapshot :payload)})))
      ([_] nil)))
  (apply-catalog catalog))

# Rust's CatalogCache::clear for a revoked scope (a 401 or 403 of a credentialed layer).
(defn- clear-snapshot [catalog layer]
  (put layer :snapshot nil)
  (when-let [path (layer :path)] (when (os/stat path) (try (os/rm path) ([_] nil))))
  (apply-catalog catalog))

# The model catalog of a registry (templates: the built-in providers rows may pin to, id ->
# {:protocol :endpoint :credential}; custom: models.json's model layer, models-json :layer;
# dir: the agent dir, whose caches are read here; url: the public catalog's,
# PRIME_MODEL_CATALOG_URL standing in for tests; prime-url: Prime Inference's /models, for
# tests). The Prime Inference layer exists when its provider's credential is set. Its
# layers are applied at once.
(defn open-model-catalog [registry &named templates custom dir url prime-url]
  (def templates (or templates {}))
  (def catalog @{:registry registry :templates templates :custom custom :scope "public"
                 :max-bytes catalog-max-bytes :parse |(catalog-rows $ templates)
                 :url (or url (os/getenv "PRIME_MODEL_CATALOG_URL") model-catalog-url)
                 :path (when dir (string dir "/" catalog-cache-file))})
  (put catalog :snapshot (read-snapshot catalog))
  (def team (prime-team-id))
  (when-let [prime (templates :prime-inference)
             credential (prime :credential)
             scope (native/credential-scope credential (or team ""))]
    (def prime-templates (get model-catalog :prime-inference {}))
    (def layer @{:scope scope :credential credential :team team :max-bytes prime-catalog-max-bytes
                 :parse |(prime-rows $ prime-templates)
                 :url (or prime-url (string (prime :endpoint) "/models"))
                 :path (when dir (string dir "/" prime-catalog-cache-file))})
    (put layer :snapshot (read-snapshot layer))
    (put catalog :prime layer))
  (apply-catalog catalog))

(defn- fetch-layer [catalog layer]
  (def previous (layer :snapshot))
  (def body @"")
  (var oversize false)
  (def headers @{"accept" "application/json" "cache-control" "no-cache"})
  (when-let [etag (get previous :etag)] (put headers "if-none-match" etag))
  (when-let [team (layer :team)] (put headers "x-prime-team-id" team))
  (def request @{:method "GET" :url (layer :url) :headers headers})
  (when (layer :credential)
    (put request :credential (layer :credential))
    (put request :auth {:header "authorization" :prefix "Bearer "}))
  (def outcome (http-stream request
                            (fn [_ chunk]
                              (buffer/push body chunk)
                              (when (> (length body) (layer :max-bytes)) (set oversize true) :cancel))
                            nil :until (+ (os/clock :monotonic) catalog-fetch-seconds)))
  (def status (outcome :status))
  (def kept (get previous :rows))
  (cond
    (or oversize (outcome :error)) kept
    (= 304 status) (when previous
                     (store-snapshot catalog layer (merge previous {:fetched-at (now-ms)}))
                     kept)
    (and (layer :credential) (index-of status [401 403])) (do (clear-snapshot catalog layer) nil)
    (not (<= 200 status 299)) kept
    (let [payload (try (json-decode (string body) true) ([_] nil))
          rows (when payload (try ((layer :parse) payload) ([_] nil)))]
      (if rows
        (do (store-snapshot catalog layer {:fetched-at (now-ms) :etag (get-in outcome [:headers "etag"])
                                           :payload payload :rows rows})
          rows)
        kept))))

# One layer's refresh (Rust's CatalogCache refresh): the rows now in force, or nil without
# any. Never raises: a failure keeps the last good snapshot.
(defn- refresh-layer [catalog layer force]
  (def kept (get-in layer [:snapshot :rows]))
  (def checked (or (layer :last-attempt) (get-in layer [:snapshot :fetched-at])))
  (def now (now-ms))
  (cond
    (catalog-offline?) kept
    (layer :pending) (let [ch (ev/chan 1)] (array/push (layer :pending) ch) (ev/take ch))
    (and (not force) checked (>= now checked) (< (- now checked) (* 1000 catalog-refresh-seconds))) kept
    (do
      (put layer :last-attempt now)
      (put layer :pending @[])
      (def rows (try (fetch-layer catalog layer) ([_] (get-in layer [:snapshot :rows]))))
      (def waiters (layer :pending))
      (put layer :pending nil)
      (each ch waiters (ev/give ch rows))
      rows)))

# One refresh of both layers, the public one first (Rust's chain): the public rows now in
# force, or nil without any.
(defn refresh-catalog [catalog &named force]
  (def rows (refresh-layer catalog catalog force))
  (when-let [prime (catalog :prime)] (refresh-layer catalog prime force))
  rows)

# The daemon's refreshes: a forced one now, then one an hour, until stop-catalog-refresh.
(defn start-catalog-refresh [catalog]
  (unless (catalog :loop)
    (put catalog :loop
         (ev/spawn
           (def me (fiber/current))
           (defn live? [] (= me (catalog :loop)))
           (try
             (do (refresh-catalog catalog :force true)
               (while (live?)
                 (ev/sleep catalog-refresh-seconds)
                 (when (live?) (refresh-catalog catalog))))
             ([_] nil))))))

(defn stop-catalog-refresh [catalog]
  (when-let [f (catalog :loop)]
    (put catalog :loop nil)
    (ev/cancel f "stopped")))

# --- Rust's models.json (pa-core models/custom.rs, registry.rs) ----------------------------
#
# <agent dir>/models.json, read natively at startup without its secrets (settings.odin,
# native/models-config: each provider's "apiKey" is the name of the credential it is bound
# as, "models:<provider>", sent only to the origins this file names for that provider
# (credentials.odin); a key naming another binding's variable, a "!command" key and headers
# that would carry a credential are refused there and named here). Only the agent dir's
# file exists, as in Rust: no project file adds a provider or moves one.
#
# As Rust: comments and trailing commas are allowed; a value of the wrong type anywhere, or a
# failed check of Rust's validate_config (with Rust's message), and the whole file is ignored
# with a warning (built-ins only). A provider the port does not have needs "baseUrl",
# "apiKey" and an "api" (provider or model level); a provider without models must set one of
# baseUrl, headers, compat, auth, modelOverrides; contextWindow and maxTokens cannot be 0.
# What it becomes (builtins: the built-in provider declarations, id -> declaration):
#   - a new provider: a provider cell (origin :models.json, like a providers.jdn one) on the
#     protocol its api names (model-apis), its baseUrl the endpoint, its headers and compat
#     (agent/cells/providers.janet compat-shape) its own, its models their metadata;
#   - a built-in provider: its baseUrl, headers, compat and apiKey laid over the built-in
#     cell; its models added to (or replacing) the built-in's; its modelOverrides merged into
#     the rows they name, whatever layer those come from (agent/catalog.janet apply-catalog).
#     A baseUrl without an apiKey of its own keeps the built-in's credential, which native
#     policy does not send there (Rust would send it): warned here, refused per request. So
#     does an apiKey the native side refused (one with no baseUrl to be sent to, for one).
# A value the registry's model contract refuses (a maxTokens of 0, a negative cost, in a
# model or an override) ignores the whole file too (checked-model).
# A model: name and input are not used; reasoning (default false), thinkingLevelMap, cost
# (missing parts 0; none, no cost), contextWindow (none: unknown) and maxTokens (default
# 16,384; a stated one is sent whole, past the 32k default cap, :max-tokens-explicit).
# Not ported (warned, the rest of the file still applies): "auth" descriptors (the
# provider is skipped), per-model "headers", a model whose api or baseUrl differs from its
# provider's (one protocol and endpoint per provider; the model is skipped), apis
# prime-odin does not speak (the provider is skipped).
# Returns {:declarations [..] :layer {:models {p {id info}} :patches {p {id patch}}
# :provider-info {p info}}}.
(def- provider-name-peg (peg/compile ~(* (some (+ (range "az" "AZ" "09") (set "-_."))) -1)))

(defn- invalid-models-json [why] (error (string "Invalid models.json: " why)))

# serde's view of the document: a field of the wrong type fails the whole file; null is
# an unset Option.
(defn- typed [where value check what]
  (unless (or (nil? value) (= :null value) (check value))
    (invalid-models-json (string where ": expected " what)))
  (unless (= :null value) value))

(defn- string-map? [x] (and (dictionary? x) (all string? (values x))))
(defn- level-map? [x] (and (dictionary? x) (all (fn [v] (or (string? v) (= :null v))) (values x))))
(defn- number-map? [x] (and (dictionary? x) (all (fn [v] (or (number? v) (= :null v))) (values x))))
(defn- string-list? [x] (and (indexed? x) (all string? x)))
(defn- u64? [x] (and (int? x) (>= x 0)))

(defn- model-fields-of [where m]
  (unless (dictionary? m) (invalid-models-json (string where ": expected an object")))
  (def out @{})
  (each [key check what] [[:id string? "a string"] [:name string? "a string"] [:api string? "a string"]
                          [:baseUrl string? "a string"] [:reasoning boolean? "a boolean"]
                          [:thinkingLevelMap level-map? "a map of strings or nulls"]
                          [:input string-list? "a list of strings"]
                          [:cost number-map? "an object of numbers"]
                          [:contextWindow u64? "a non-negative integer"] [:maxTokens u64? "a non-negative integer"]
                          [:headers string-map? "a map of strings"]]
    (when-let [v (typed (string where "." key) (m key) check what)] (put out key v)))
  (when (dictionary? (m :compat)) (put out :compat (m :compat)))
  out)

(defn- provider-fields-of [name config]
  (def where (string "providers." name))
  (unless (dictionary? config) (invalid-models-json (string where ": expected an object")))
  (def out @{})
  (each [key check what] [[:name string? "a string"] [:baseUrl string? "a string"]
                          [:apiKey string? "a string"] [:api string? "a string"]
                          [:headers string-map? "a map of strings"] [:authHeader boolean? "a boolean"]
                          [:models indexed? "a list"] [:modelOverrides dictionary? "an object"]]
    (when-let [v (typed (string where "." key) (config key) check what)] (put out key v)))
  (when (and (config :compat) (not= :null (config :compat))) (put out :compat (config :compat)))
  (when (and (config :auth) (not= :null (config :auth))) (put out :auth true))
  (put out :models (seq [[i m] :pairs (or (out :models) [])] (model-fields-of (string where ".models[" i "]") m)))
  (put out :modelOverrides (tabseq [[id o] :pairs (or (out :modelOverrides) {})]
                             (string id) (model-fields-of (string where ".modelOverrides." id) o)))
  out)

# Rust's validate_config (its messages), over the typed document.
(defn- validate-models-json [providers builtin?]
  (eachp [name p] providers
    (def models (p :models))
    (if (empty? models)
      (unless (or (p :baseUrl) (p :headers) (p :compat) (p :auth) (not (empty? (p :modelOverrides))))
        (errorf "Provider %s: must specify \"baseUrl\", \"headers\", \"compat\", \"auth\", \"modelOverrides\", or \"models\"." name))
      (unless (builtin? name)
        (unless (p :baseUrl) (errorf "Provider %s: \"baseUrl\" is required when defining custom models." name))
        (unless (or (p :apiKey) (p :auth)) (errorf "Provider %s: \"apiKey\" is required when defining custom models." name))))
    (each m models
      (unless (or (p :api) (m :api) (builtin? name))
        (errorf "Provider %s, model %s: no \"api\" specified. Set at provider or model level." name (or (m :id) "")))
      (when (empty? (or (m :id) "")) (errorf "Provider %s: model missing \"id\"" name))
      (when (= 0 (m :contextWindow)) (errorf "Provider %s, model %s: invalid contextWindow" name (m :id)))
      (when (= 0 (m :maxTokens)) (errorf "Provider %s, model %s: invalid maxTokens" name (m :id))))))

# A model definition's metadata (Rust load_custom_models), the provider's compat applied.
(defn- definition-info [m protocol provider-compat]
  (def info (merge (if (= protocol :anthropic-messages) (anthropic-thinking (m :id)) {})
                   (compat-info provider-compat)
                   {:reasoning (truthy? (m :reasoning)) :max-output (or (m :maxTokens) 16384)}))
  (when (pos? (or (m :contextWindow) 0)) (put info :context (m :contextWindow)))
  (when (m :maxTokens) (put info :max-tokens-explicit true))
  (when-let [c (m :cost)]
    (put info :cost (tuple ;(map |(let [v (c $)] (if (number? v) v 0)) [:input :output :cacheRead :cacheWrite]))))
  (when-let [levels (thinking-levels-of (m :thinkingLevelMap))] (put info :thinking-levels levels))
  info)

# A modelOverrides entry as a patch (Rust apply_model_override): only what it states.
(defn- override-patch [o]
  (def patch (compat-info (o :compat)))
  (when (boolean? (o :reasoning)) (put patch :reasoning (o :reasoning)))
  (when-let [levels (thinking-levels-of (o :thinkingLevelMap))] (put patch :thinking-levels levels))
  (when (o :contextWindow) (put patch :context (o :contextWindow)))
  (when (o :maxTokens) (put patch :max-output (o :maxTokens)) (put patch :max-tokens-explicit true))
  (when-let [c (o :cost)]
    (put patch :cost (tuple ;(map |(let [v (c $)] (when (number? v) v)) [:input :output :cacheRead :cacheWrite]))))
  patch)

# What the file makes of a model must pass the registry's own contract (agent/providers.janet
# model-fields, which define-models checks): checked here, so a value out of range (a
# maxTokens of 0 in an override, a negative cost) ignores the file with a warning instead
# of stopping every command where the registry takes it. A patch is checked as it lays
# over a row (merge-model-info).
(defn- checked-model [where info]
  (try (contract-decode model-fields info)
    ([err] (invalid-models-json (string where ": " err))))
  info)

(defn models-json [builtins]
  (def native (native/models-config))
  (def empty-config {:declarations [] :layer {}})
  (def path (or (native :path) "models.json"))
  (each d (native :dropped)
    (warn-once (string "models.json: provider " d ": a header that would carry a credential is ignored (give the provider an \"apiKey\")")))
  (cond
    (native :error) (do (warn-once (string "models.json: " (native :error) "; it is ignored")) empty-config)
    (nil? (native :text)) empty-config
    (try
      (do
        (def root (json-decode (native :text) true))
        (unless (dictionary? root) (invalid-models-json "expected an object"))
        (def raw (typed "providers" (root :providers) dictionary? "an object"))
        (def providers (tabseq [[name config] :pairs (or raw {})] (string name) (provider-fields-of name config)))
        (defn builtin? [name] (truthy? (builtins (keyword name))))
        (validate-models-json providers builtin?)
        (def declarations @[])
        (def layer @{:models @{} :patches @{} :provider-info @{}})
        (eachp [name p] providers
          (def id (keyword name))
          (def builtin (builtins id))
          (defn skip [why] (warn-once (string "models.json: provider " name " is ignored: " why)))
          (def protocol (if builtin (builtin :protocol) (model-apis (p :api))))
          (def credential (get-in native [:credentials name]))
          (cond
            (p :auth) (skip "\"auth\" descriptors (token exchange, OAuth sign-in) are not ported")
            (not (peg/match provider-name-peg name)) (skip "its name is not a provider id (letters, digits, '-', '_', '.')")
            (and (not builtin) (empty? (p :models))) nil
            (nil? protocol) (skip (string "its api " (p :api) " is not one prime-odin speaks ("
                                          (string/join (sort (keys model-apis)) ", ") ")"))
            (do
              # A key the native side refused is not used: a built-in provider keeps its own
              # credential (its environment variable), a new one has none it may send.
              (def refused (get credential :error))
              (def own-key (and (p :apiKey) (not (and builtin refused))))
              (when refused
                (warn-once (string "models.json: provider " name ": its apiKey is not used: " refused
                                   (if (and builtin (builtin :credential))
                                     (string "; it keeps the built-in credential " (builtin :credential))
                                     ""))))
              (def endpoint (or (p :baseUrl) (get builtin :endpoint)))
              (when (and builtin (p :baseUrl) (not own-key) (builtin :credential)
                         (not (native/credential-bound? (builtin :credential) (p :baseUrl))))
                (warn-once (string "models.json: provider " name ": its baseUrl is not an origin its credential "
                                   (builtin :credential) " is sent to; give it its own \"apiKey\"")))
              (def models @{})
              (each m (p :models)
                (cond
                  (and (m :api) (not= protocol (model-apis (m :api))))
                  (warn-once (string "models.json: provider " name ", model " (m :id) " is ignored: its api differs from its provider's"))
                  (and (m :baseUrl) (not= (m :baseUrl) endpoint))
                  (warn-once (string "models.json: provider " name ", model " (m :id) " is ignored: its baseUrl differs from its provider's"))
                  (do
                    (when (m :headers) (warn-once (string "models.json: provider " name ", model " (m :id) ": per-model headers are not ported")))
                    (put models (m :id) (checked-model (string "provider " name ", model " (m :id))
                                                       (definition-info m protocol (p :compat)))))))
              (def patches (tabseq [[mid o] :pairs (p :modelOverrides)]
                             mid (do (when (o :headers) (warn-once (string "models.json: provider " name ", model " mid ": per-model headers are not ported")))
                                   (def patch (override-patch o))
                                   (checked-model (string "provider " name ", modelOverrides." mid) (merge-model-info {} patch))
                                   patch)))
              (def declaration @{:id id :origin :models.json :models models})
              (unless builtin (put declaration :protocol protocol))
              (when (p :baseUrl) (put declaration :endpoint (p :baseUrl)))
              (when own-key (put declaration :credential (p :apiKey)))
              (when (p :headers) (put declaration :headers (p :headers)))
              (when (p :authHeader) (put declaration :auth {:header "authorization" :prefix "Bearer "}))
              (when (dictionary? (p :compat)) (put declaration :compat (p :compat)))
              (array/push declarations (table/to-struct declaration))
              (unless (empty? models) (put-in layer [:models id] models))
              (unless (empty? patches) (put-in layer [:patches id] patches))
              (def wide (compat-info (p :compat)))
              (when (and builtin (not (empty? wide))) (put-in layer [:provider-info id] wide)))))
        {:declarations declarations :layer layer})
      ([err] (warn-once (string "models.json: " err "\n\nFile: " path "; it is ignored")) empty-config))))
