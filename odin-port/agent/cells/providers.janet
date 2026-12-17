# Provider cells: identity, endpoint, credential reference, protocol and the
# narrowest override each needs. Model metadata comes from agent/catalog.janet. Providers sharing a dialect share its protocol.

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

(def provider-cells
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

(defn standard-registry []
  (def registry (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol registry id protocol))
  (each cell provider-cells
    (define-provider registry (merge {:models (get model-catalog (cell :id) {})} cell)))
  registry)
