# Provider cells: identity, endpoint, credential reference, protocol and the
# narrowest override each needs. OMP's catalog (agent/omp-catalog.janet, generated) is the
# source of the providers it covers and their model metadata; agent/catalog.janet holds
# metadata for the local cells. Providers sharing a dialect share its protocol.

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

# Providers OMP's catalog does not carry (agent/omp-catalog.janet has the rest); their
# shapes stand in for the catalog's compat flags.
(def local-provider-cells
  [{:id :prime-inference :protocol :openai-chat :endpoint "https://api.pinference.ai/api/v1"
    :credential "PRIME_API_KEY"
    :shape (shapes max-tokens-field non-standard without-strict)}
   {:id :ollama :protocol :openai-chat :endpoint "http://localhost:11434/v1"}])

# Narrow additions to catalog cells.
(def- catalog-overrides
  {:openrouter {:headers {"x-title" "omp"}}})

(defn provider-cells
  "Every standard provider cell: OMP's catalog, then the local ones."
  []
  [;(map |(merge $ (get catalog-overrides ($ :id) {})) (catalog-cells)) ;local-provider-cells])

(defn standard-registry []
  (def registry (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol registry id protocol))
  (each cell (provider-cells)
    (define-provider registry (merge {:models (get model-catalog (cell :id) {})} cell))
    # Generated catalog metadata is validated by tests/omp-catalog.janet, not per start.
    (merge-into (get-in registry [:models (cell :id)]) (or (catalog-models (cell :id)) {})))
  registry)
