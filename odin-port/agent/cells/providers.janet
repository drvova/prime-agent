# Built-in provider cells. Each provider declaration names identity, endpoint, credential
# reference, protocol and the narrowest override it needs; model metadata comes from
# agent/catalog.janet. Providers sharing a dialect share its protocol.
#
# A provider exists only as the contribution of a started lifecycle cell
# (agent/lifecycle.janet contribute-provider): the built-in cells below, those of
# providers.jdn (agent/cli.janet) and approved generations (agent/generations.janet), which
# replace a built-in cell of the same id through replace-cell and roll back to it.
# Credentials reach only the origins native policy binds (credentials.odin), whatever cell
# contributed the endpoint.

(def protocols
  {:openai-chat openai-chat :openai-responses openai-responses
   :anthropic-messages anthropic-messages :gemini gemini})

# Endpoints that predate max_completion_tokens.
(defn- max-tokens-field [http _]
  (def body (http :body))
  (when-let [n (body :max_completion_tokens)]
    (put body :max_completion_tokens nil)
    (put body :max_tokens n))
  http)

# Endpoints that reject the store flag (Rust compat supportsStore: false).
(defn- without-store [http _]
  (put (http :body) :store nil)
  http)

# Endpoints that reject the developer role (Rust compat supportsDeveloperRole: false).
(defn- system-role [http _]
  (def body (http :body))
  (def system (first (or (body :messages) [])))
  (when (= "developer" (get system :role))
    (put (body :messages) 0 (merge system {:role "system"})))
  http)

# Endpoints that reject the strict field on tool functions.
(defn- without-strict [http _]
  (when-let [tools ((http :body) :tools)]
    (put (http :body) :tools
         (map |(put-in (thaw $) [:function :strict] nil) tools)))
  http)

(defn- shapes [& fs] (fn [http request] (reduce |($1 $0 request) http fs)))

# Endpoints that reject the store flag and the developer role (Rust: non-standard compat).
(def- non-standard (shapes without-store system-role))

# The request shape a provider's Rust compat object (models.json "compat") asks for: the
# provider-wide keys a Chat endpoint needs (maxTokensField, supportsStore,
# supportsDeveloperRole, supportsStrictMode); the per-model keys are model metadata
# (agent/catalog.janet compat-info). nil when it asks for none.
(defn compat-shape [compat]
  (def fs (seq [[key value f] :in [[:maxTokensField "max_tokens" max-tokens-field]
                                    [:supportsStore false without-store]
                                    [:supportsDeveloperRole false system-role]
                                    [:supportsStrictMode false without-strict]]
                :when (= value (get compat key))]
            f))
  (unless (empty? fs) (shapes ;fs)))

(def provider-declarations
  [{:id :openai :protocol :openai-responses :endpoint "https://api.openai.com/v1"
    :credential "OPENAI_API_KEY"}
   {:id :anthropic :protocol :anthropic-messages :endpoint "https://api.anthropic.com"
    :credential "ANTHROPIC_API_KEY"}
   {:id :google :protocol :gemini :endpoint "https://generativelanguage.googleapis.com/v1beta"
    :credential "GEMINI_API_KEY"}
   {:id :openrouter :protocol :openai-chat :endpoint "https://openrouter.ai/api/v1"
    :credential "OPENROUTER_API_KEY" :headers {"x-title" "Prime"}}
   {:id :prime-inference :protocol :openai-chat :endpoint "https://api.pinference.ai/api/v1"
    :credential "PRIME_API_KEY"
    # Rust sends the team (PRIME_TEAM_ID, agent/catalog.janet prime-team-id) with every request.
    :headers (when-let [team (prime-team-id)] {"x-prime-team-id" team})
    :shape (shapes max-tokens-field non-standard without-strict)}
   {:id :deepseek :protocol :openai-chat :endpoint "https://api.deepseek.com"
    :credential "DEEPSEEK_API_KEY" :shape non-standard}
   {:id :groq :protocol :openai-chat :endpoint "https://api.groq.com/openai/v1"
    :credential "GROQ_API_KEY"}
   {:id :cerebras :protocol :openai-chat :endpoint "https://api.cerebras.ai/v1"
    :credential "CEREBRAS_API_KEY" :shape non-standard}
   {:id :xai :protocol :openai-chat :endpoint "https://api.x.ai/v1" :credential "XAI_API_KEY"
    :shape non-standard}
   {:id :together :protocol :openai-chat :endpoint "https://api.together.ai/v1"
    :credential "TOGETHER_API_KEY"}
   {:id :moonshotai :protocol :openai-chat :endpoint "https://api.moonshot.ai/v1"
    :credential "MOONSHOT_API_KEY"
    :shape (shapes max-tokens-field non-standard without-strict)}
   {:id :minimax :protocol :anthropic-messages :endpoint "https://api.minimax.io/anthropic"
    :credential "MINIMAX_API_KEY"}
   {:id :zai :protocol :anthropic-messages :endpoint "https://api.z.ai/api/anthropic"
    :credential "ZAI_API_KEY"}
   {:id :ollama :protocol :openai-chat :endpoint "http://localhost:11434/v1"}])

# A lifecycle cell whose start contributes one provider. A declaration may name its Rust
# compat object (:compat, models.json), which becomes its request shape after its own.
(defn provider-cell [declaration]
  (def shape (compat-shape (declaration :compat)))
  (def d (merge declaration))
  (put d :origin nil)
  (put d :compat nil)
  (when shape (put d :shape (if (d :shape) (shapes (d :shape) shape) shape)))
  (def d (table/to-struct d))
  {:id (d :id) :start (fn [scope _] (contribute-provider scope d))})

(defn- builtin-declaration [d] (merge {:models (get model-catalog (d :id) {})} d))

(def builtin-cells
  (table/to-struct
    (tabseq [d :in provider-declarations]
      (d :id) (provider-cell (builtin-declaration d)))))

# The built-in providers as the model catalog pins rows to them (agent/catalog.janet):
# id -> {:protocol :endpoint :credential}.
(def builtin-templates
  (table/to-struct
    (tabseq [d :in provider-declarations]
      (d :id) {:protocol (d :protocol) :endpoint (d :endpoint) :credential (d :credential)})))

# A models.json declaration of a built-in provider laid over the built-in one: its endpoint,
# credential, auth and compat replace the built-in's, its headers and models add to them.
(defn- overridden [d]
  (def base (builtin-declaration (find |(= (d :id) ($ :id)) provider-declarations)))
  (merge base d {:headers (merge (or (base :headers) {}) (or (d :headers) {}))
                 :models (merge (base :models) (or (d :models) {}))}))

# A runtime whose registry holds the shared protocols and the providers its cells contribute:
# every built-in cell, then one cell per extra declaration (providers.jdn, a new provider id;
# models.json, :origin :models.json, which may also name a built-in provider and is then
# laid over it). (runtime :base) keeps each of these base cells by id, with where it came
# from, so a generation that replaces one is known to replace a provider and rollback
# returns to it; (runtime :declarations) keeps the extra declarations, so validation builds
# the same base.
(defn standard-runtime [&opt declarations]
  (def registry (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol registry id protocol))
  (def runtime (new-runtime registry))
  (put runtime :base @{})
  (put runtime :declarations (tuple ;(or declarations [])))
  (defn origin [d] (or (d :origin) :providers.jdn))
  (def overrides (tabseq [d :in (or declarations [])
                          :when (and (= :models.json (origin d)) (builtin-cells (d :id)))]
                   (d :id) d))
  (each [cell origin] [;(map |(if-let [o (overrides ($ :id))]
                                [(provider-cell (overridden o)) :models.json]
                                [(builtin-cells ($ :id)) :built-in])
                             provider-declarations)
                       ;(seq [d :in (or declarations []) :unless (overrides (d :id))]
                          [(provider-cell d) (origin d)])]
    (assert (nil? (get-in runtime [:cells (cell :id)])) (string "duplicate provider " (cell :id)))
    (declare-cell runtime cell)
    (put (runtime :base) (cell :id) {:cell cell :origin origin})
    (def started (start-cell runtime (cell :id)))
    (assert (nil? (started :error)) (started :error)))
  runtime)

# What a base cell is, for a reviewer: nil when id names none.
(defn base-cell-description [runtime id]
  (when-let [base (get-in runtime [:base id])]
    (string (case (base :origin) :built-in "the built-in" :models.json "the models.json" "the providers.jdn")
            " provider cell " id)))

(defn standard-registry [] ((standard-runtime) :registry))
