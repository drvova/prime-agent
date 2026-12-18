# Provider cells: identity, endpoint, credential reference, protocol and the
# narrowest override each needs. OMP's catalog (agent/omp-catalog.janet, generated) is the
# source of the providers it covers and their model metadata; OMP's models.yml adds or
# overrides providers (agent/omp-providers.janet). Providers sharing a dialect share its
# protocol.

(def protocols
  {:openai-chat openai-chat :openai-responses openai-responses
   :anthropic-messages anthropic-messages :gemini gemini})

# The provider OMP's catalog does not carry (agent/omp-catalog.janet has the rest).
(def- local-provider-cells
  [{:id :ollama :protocol :openai-chat :endpoint "http://localhost:11434/v1"}])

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
    (define-provider registry cell)
    # Generated catalog metadata is validated by tests/omp-catalog.janet, not per start.
    (merge-into (get-in registry [:models (cell :id)]) (or (catalog-models (cell :id)) {})))
  registry)
