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

# Endpoints that reject the store flag and the developer role (Rust: non-standard compat).
(defn- non-standard [http _]
  (def body (http :body))
  (put body :store nil)
  (def system (first (body :messages)))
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

# A lifecycle cell whose start contributes one provider.
(defn provider-cell [declaration]
  {:id (declaration :id) :start (fn [scope _] (contribute-provider scope declaration))})

(def builtin-cells
  (table/to-struct
    (tabseq [d :in provider-declarations]
      (d :id) (provider-cell (merge {:models (get model-catalog (d :id) {})} d)))))

# A runtime whose registry holds the shared protocols and the providers its cells contribute:
# every built-in cell, then one cell per extra declaration (providers.jdn, a new provider id).
# (runtime :base) keeps each of these base cells by id, with where it came from, so a
# generation that replaces one is known to replace a provider and rollback returns to it;
# (runtime :declarations) keeps the extra declarations, so validation builds the same base.
(defn standard-runtime [&opt declarations]
  (def registry (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol registry id protocol))
  (def runtime (new-runtime registry))
  (put runtime :base @{})
  (put runtime :declarations (tuple ;(or declarations [])))
  (each [cell origin] [;(map |[(builtin-cells ($ :id)) :built-in] provider-declarations)
                       ;(map |[(provider-cell $) :providers.jdn] (or declarations []))]
    (assert (nil? (get-in runtime [:cells (cell :id)])) (string "duplicate provider " (cell :id)))
    (declare-cell runtime cell)
    (put (runtime :base) (cell :id) {:cell cell :origin origin})
    (def started (start-cell runtime (cell :id)))
    (assert (nil? (started :error)) (started :error)))
  runtime)

# What a base cell is, for a reviewer: nil when id names none.
(defn base-cell-description [runtime id]
  (when-let [base (get-in runtime [:base id])]
    (string (if (= :built-in (base :origin)) "the built-in" "the providers.jdn") " provider cell " id)))

(defn standard-registry [] ((standard-runtime) :registry))
