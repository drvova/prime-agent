# The model catalog and how a session reaches a model's provider.
#
# A catalog entry is data; prices are dollars per million tokens. :api names
# the wire protocol (and so the provider module, see providers.janet); it
# defaults from the provider. A session resolves its provider's endpoint and
# key from its own scope's environment (ANTHROPIC_API_KEY, OPENAI_API_KEY,
# ...), never the process's.

(import ../types :as types)
(import ../std/json :as json)
(import ./turn :as turn)
(import ./catalog :as fallback)

(json/defschema model-spec
  {:id :string :provider :keyword :context :integer
   :max-output :integer :input-price :number :output-price :number
   :api [:opt :string] :name [:opt :string] :base-url [:opt :string]
   :reasoning [:opt :boolean] :input [:opt [:array :string]]
   :cache-read-price [:opt :number] :cache-write-price [:opt :number]
   :headers [:opt [:map :string]] :compat [:opt [:map :any]]})

(def- default-apis {:anthropic "anthropic-messages" :faux "faux"})

(defn- complete
  "A conformed entry with its :api filled in from its provider when absent."
  [entry]
  (def e (model-spec! entry))
  (table/to-struct (merge e (if (e :api) {} {:api (get default-apis (e :provider) "openai-completions")}))))

(def- own
  # The port's own short list.
  [(complete {:id "claude-opus-5-5" :provider :anthropic :context 200000 :max-output 32000
              :input-price 15 :output-price 75 :cache-read-price 1.5 :cache-write-price 18.75
              :reasoning true :input ["text" "image"]})
   (complete {:id "claude-sonnet-5-5" :provider :anthropic :context 200000 :max-output 64000
              :input-price 3 :output-price 15 :cache-read-price 0.3 :cache-write-price 3.75
              :reasoning true :input ["text" "image"]})
   (complete {:id "claude-haiku-5-5" :provider :anthropic :context 200000 :max-output 8192
              :input-price 1 :output-price 5 :cache-read-price 0.1 :cache-write-price 1.25
              :reasoning true :input ["text" "image"]})
   (complete {:id "gpt-4.1" :provider :openai :context 1000000 :max-output 32768
              :input-price 2 :output-price 8 :cache-read-price 0.5 :input ["text" "image"]})
   (complete {:id "faux" :provider :faux :context 100000 :max-output 4096
              :input-price 0 :output-price 0})])

(def compiled
  "The compiled fallback catalog (src/ai/catalog.janet), conformed."
  (map complete fallback/entries))

(def- registered @[])

(def catalog
  ```Built-in models: the port's own short list first, then the live
  catalog's models (src/ai/live-catalog.janet) once one is served, then
  the live prime-inference list (src/ai/prime-inference.janet) once one is
  served, then every compiled fallback entry of a provider neither live
  list carries, then what settings added with `register`.```
  @[;own ;compiled])

(def- served
  # The live lists `catalog` is built from.
  @{:live [] :prime-inference nil})

(defn- rebuild []
  (def prime (served :prime-inference))
  # The live list's prime-inference rows (a bundled snapshot's) give way
  # to the live prime-inference list.
  (def live (if prime (filter |(not= ($ :provider) :prime-inference) (served :live)) (served :live)))
  (def carried (tabseq [e :in live] (e :provider) true))
  (when prime (put carried :prime-inference true))
  (array/clear catalog)
  (array/concat catalog own live (or prime []) (filter |(not (carried ($ :provider))) compiled) registered))

(defn register
  "Add a model to the catalog (validated)."
  [entry]
  (def e (complete entry))
  (array/push registered e)
  (array/push catalog e)
  entry)

(defn built-in?
  "Whether catalog entry `m` is built in (not one settings or a launch registered)."
  [m]
  (nil? (index-of m registered)))

(defn adopt
  ```Register `entry` (a custom model a launch built, possibly back from JSON,
  its provider a string) unless the catalog has its provider and id; returns
  its "<provider>/<id>" reference.```
  [entry]
  (def provider (keyword (entry :provider)))
  (unless (find |(and (= ($ :provider) provider) (= ($ :id) (entry :id))) catalog)
    (register (merge entry {:provider provider})))
  (string provider "/" (entry :id)))

(defn set-live
  ```Serve `entries` (the live catalog's, pinned) in place of the compiled
  rows of the providers they carry. Returns how many models it holds.```
  [entries]
  (put served :live (map complete entries))
  (rebuild)
  (length (served :live)))

(defn set-prime-inference
  ```Serve `entries` (the live prime-inference list) in place of the
  compiled prime-inference rows; nil serves the compiled rows again.```
  [entries]
  (put served :prime-inference (when entries (map complete entries)))
  (rebuild)
  (length (or (served :prime-inference) [])))

(defn find-model
  ```A catalog entry by id (the first that has it), or by "<provider>/<id>"
  for a provider's own entry; raises naming the id when unknown.```
  [id]
  (or (find |(= ($ :id) id) catalog)
      (when-let [i (string/find "/" id)]
        (def provider (keyword (string/slice id 0 i)))
        (def model-id (string/slice id (inc i)))
        (find |(and (= ($ :provider) provider) (= ($ :id) model-id)) catalog))
      (errorf "models: unknown model %s" id)))

(def key-env-vars
  ```The scope variables that hold a provider's API key, in priority order.
  A variable's pool form (the name plus `S`, comma-separated keys) serves
  when none is set.```
  {:anthropic ["ANTHROPIC_OAUTH_TOKEN" "ANTHROPIC_API_KEY"]
   :github-copilot ["COPILOT_GITHUB_TOKEN" "GH_TOKEN" "GITHUB_TOKEN"]
   :charm-hyper ["CHARM_HYPER_API_KEY" "HYPER_API_KEY"] :meta ["MODEL_API_KEY" "META_API_KEY"]
   :sakana ["SAKANA_API_KEY" "FUGU_API_KEY"] :umans ["UMANS_AI_CODING_PLAN_API_KEY" "UMANS_AI_API_KEY"]
   :scaleway ["SCW_SECRET_KEY" "SCW_API_KEY"] :openai ["OPENAI_API_KEY"]
   :azure-openai-responses ["AZURE_OPENAI_API_KEY"] :prime-inference ["PRIME_API_KEY"]
   :deepseek ["DEEPSEEK_API_KEY"] :google ["GEMINI_API_KEY"] :google-vertex ["GOOGLE_CLOUD_API_KEY"]
   :groq ["GROQ_API_KEY"] :cerebras ["CEREBRAS_API_KEY"] :xai ["XAI_API_KEY"]
   :openrouter ["OPENROUTER_API_KEY"] :vercel-ai-gateway ["AI_GATEWAY_API_KEY"] :zai ["ZAI_API_KEY"]
   :mistral ["MISTRAL_API_KEY"] :minimax ["MINIMAX_API_KEY"] :minimax-cn ["MINIMAX_CN_API_KEY"]
   :moonshotai ["MOONSHOT_API_KEY"] :moonshotai-cn ["MOONSHOT_API_KEY"] :huggingface ["HF_TOKEN"]
   :fireworks ["FIREWORKS_API_KEY"] :opencode ["OPENCODE_API_KEY"] :opencode-go ["OPENCODE_API_KEY"]
   :kimi-coding ["KIMI_API_KEY"] :cloudflare-workers-ai ["CLOUDFLARE_API_KEY"]
   :cloudflare-ai-gateway ["CLOUDFLARE_API_KEY"] :xiaomi ["XIAOMI_API_KEY"]
   :xiaomi-token-plan-cn ["XIAOMI_TOKEN_PLAN_CN_API_KEY"] :xiaomi-token-plan-ams ["XIAOMI_TOKEN_PLAN_AMS_API_KEY"]
   :xiaomi-token-plan-sgp ["XIAOMI_TOKEN_PLAN_SGP_API_KEY"] :aiand ["AIAND_API_KEY"] :aimlapi ["AIMLAPI_API_KEY"]
   :alibaba-coding-plan ["ALIBABA_CODING_PLAN_API_KEY"] :alibaba-coding-plan-cn ["ALIBABA_CODING_PLAN_CN_API_KEY"]
   :baseten ["BASETEN_API_KEY"] :chutes ["CHUTES_API_KEY"] :deepinfra ["DEEPINFRA_API_KEY"]
   :firepass ["FIREPASS_API_KEY"] :gmi-cloud ["GMI_API_KEY"] :nanogpt ["NANO_GPT_API_KEY"]
   :novita ["NOVITA_API_KEY"] :nvidia ["NVIDIA_API_KEY"] :qianfan ["QIANFAN_API_KEY"]
   :sambanova ["SAMBANOVA_API_KEY"] :siliconflow ["SILICONFLOW_API_KEY"] :siliconflow-cn ["SILICONFLOW_CN_API_KEY"]
   :stepfun ["STEPFUN_API_KEY"] :together ["TOGETHER_API_KEY"] :venice ["VENICE_API_KEY"]
   :zhipu-coding-plan ["ZHIPU_API_KEY"] :minimax-code ["MINIMAX_CODE_API_KEY"]
   :minimax-code-cn ["MINIMAX_CODE_CN_API_KEY"] :synthetic ["SYNTHETIC_API_KEY"]})

(defn env-key-pool
  ```The keys a provider's pool variable lists (the key variable plus `S`,
  comma-separated, duplicates dropped), from the first pool that is set.```
  [scope provider]
  (var pool @[])
  (each var-name (get key-env-vars provider [])
    (when (empty? pool)
      (each k (string/split "," (types/scope-getenv scope (string var-name "S") ""))
        (def k (string/trim k))
        (unless (or (empty? k) (index-of k pool)) (array/push pool k)))))
  pool)

(defn env-key
  "A provider's key from the scope's environment, or nil."
  [scope provider]
  (or (some |(let [v (types/scope-getenv scope $)] (unless (empty? (or v "")) v))
            (get key-env-vars provider []))
      (first (env-key-pool scope provider))))

(def- base-env
  {:anthropic ["ANTHROPIC_BASE_URL" "https://api.anthropic.com"]
   :openai ["OPENAI_BASE_URL" "https://api.openai.com/v1"]})

(def- keyless
  ```Providers whose requests may go without a key: Vertex AI falls back to
  an access token (see providers/google.janet), Bedrock to the AWS
  credentials (providers/bedrock.janet).```
  [:google-vertex :amazon-bedrock])

(defn target
  ```How a scope reaches `model-id`: {:model entry :base url :key key :env env
  :key-pool keys} (the provider's pool variable's keys, which admission
  rotates a pooled key through).
  The :faux provider needs no key. `key` (a resolved credential) wins over
  the scope's environment; `base` (a credential's own endpoint, such as a
  Copilot token's) wins over the model's base URL.```
  [scope model-id &named key base]
  (def m (find-model model-id))
  (if (= (m :provider) :faux)
    {:model m :env (scope :env)}
    (let [[base-var default-base] (get base-env (m :provider) [nil nil])
          key (or key (env-key scope (m :provider)))
          vars (get key-env-vars (m :provider) [])]
      (unless (or key (index-of (m :provider) keyless))
        (errorf "models: %s needs %s in the session environment" model-id
                (if (empty? vars) (string "a key for " (m :provider)) (string/join vars " or "))))
      {:model m :key key :env (scope :env) :key-pool (env-key-pool scope (m :provider))
       :base (or base (when base-var (types/scope-getenv scope base-var)) (m :base-url) default-base)})))

(defn cost
  "Dollar cost of a usage record {:input :output :cache-read :cache-write} on a model."
  [m usage]
  ((turn/cost m usage) :total))

(def service-tiers "The service tiers a session may ask for (pa-types' ServiceTier)." ["auto" "default" "flex" "scale" "priority"])

(defn supports-service-tier
  ```Whether model `m`'s provider takes `tier` (pa-types'
  supports_service_tier): "default" everywhere; OpenRouter's Completions
  flex and priority; OpenAI's (and Codex's) Responses auto and scale, and
  priority on the eligible ids, flex too on OpenAI's own.```
  [m tier]
  (def [provider api id] [(string (m :provider)) (m :api) (m :id)])
  (def eligible (or (index-of id ["gpt-5.4" "gpt-5.5" "gpt-5.6" "gpt-6-astra"]) (string/has-prefix? "gpt-5.6-" id)))
  (def openai-responses (and (= provider "openai") (= api "openai-responses")))
  (cond
    (= tier "default") true
    (and (= provider "openrouter") (= api "openai-completions")) (truthy? (index-of tier ["flex" "priority"]))
    (not (or openai-responses (and (= provider "openai-codex") (= api "openai-codex-responses")))) false
    (index-of tier ["auto" "scale"]) true
    (= tier "priority") (truthy? eligible)
    (and (= tier "flex") eligible openai-responses)))

(defn clamp-service-tier
  "`tier` when model `m` takes it, else \"default\"; nil (no preference) stays nil."
  [m tier]
  (cond (nil? tier) nil
        (and m (supports-service-tier m tier)) tier
        "default"))
