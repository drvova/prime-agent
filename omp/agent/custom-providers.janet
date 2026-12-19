# OMP's providers in this runtime's registry (agent/providers.janet): models.yml providers
# whose api a protocol here speaks become providers (a models.yml entry with a
# standard provider's id replaces that cell's endpoint, as OMP's baseUrl override does), and
# a provider with a key OMP stores (agent.db or models.yml, bound natively as "omp:<id>")
# sends that key, as OMP prefers its stored key over the environment's.
#   models: agent/config.janet load-models; credentials: credential-info of
#   "omp:<id>" (its :source when the host bound a stored key; info-of replaces it in tests).
# Request shaping per provider for an OAuth login (Anthropic's Claude Code fingerprint).
# openai-codex needs none: its catalog cell speaks the Codex dialect of Responses (:options
# {:codex true}) with a bearer token, which adds the token's account headers itself.
(def- oauth-shapes {:anthropic anthropic-oauth-shape})

(defn apply-custom-providers [registry models &opt info-of]
  (default info-of credential-info)
  # The provider's stored OMP key, when the host bound one.
  (defn stored [id]
    (def info (info-of (provider-credential-name id)))
    (when (get info :source) info))
  (each decl (custom-provider-declarations models)
    (def id (decl :id))
    (def current (get-in registry [:providers id]))
    (def credential (when (stored id) (decl :credential)))
    (if current
      (do
        (put (registry :providers) id
             (merge current {:endpoint (decl :endpoint)}
                    (if credential {:credential credential} {})
                    (if (decl :headers) {:headers (merge (or (current :headers) {}) (decl :headers))} {})))
        (define-models registry id (decl :models)))
      (define-provider registry (if credential decl (put (merge decl @{}) :credential nil)))))
  (each id (keys (registry :providers))
    (def cell (get-in registry [:providers id]))
    (def name (provider-credential-name id))
    (when-let [info (stored id)]
      # Standard providers keep their endpoint; their stored OMP key is sent where it is bound.
      (when (and (not= (cell :credential) name) (get (info-of name (cell :endpoint)) :bound))
        (put (registry :providers) id (merge cell {:credential name})))
      # An OAuth login is a bearer token with the provider's own request shaping (the host
      # renews it natively; agent/transport.janet asks before each request).
      (def cell (get-in registry [:providers id]))
      (def shape (get oauth-shapes id))
      (when (and shape (= "oauth" (info :kind)) (= (cell :credential) name))
        (put (registry :providers) id
             (merge cell {:auth {:header "authorization" :prefix "Bearer "}
                          :shape (if-let [own (cell :shape)] (fn [http request] (shape (own http request) request)) shape)})))))
  registry)
