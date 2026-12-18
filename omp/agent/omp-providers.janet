# OMP's providers in this runtime's registry (agent/providers.janet): models.yml providers
# whose api a protocol here speaks become provider cells (a models.yml entry with a
# standard provider's id replaces that cell's endpoint, as OMP's baseUrl override does), and
# a provider with a key OMP stores (agent.db or models.yml, bound natively as "omp:<id>")
# sends that key, as OMP prefers its stored key over the environment's.
#   models: agent/omp-config.janet omp-models; credentials: (native/omp-credentials).
(defn omp-apply-providers [registry models credentials]
  (def bound (or (get credentials :providers) {}))
  (each decl (omp-provider-declarations models)
    (def id (decl :id))
    (def current (get-in registry [:providers id]))
    (def credential (when (get bound (string id)) (decl :credential)))
    (if current
      (do
        (put (registry :providers) id
             (merge current {:endpoint (decl :endpoint)}
                    (if credential {:credential credential} {})
                    (if (decl :headers) {:headers (merge (or (current :headers) {}) (decl :headers))} {})))
        (define-models registry id (decl :models)))
      (define-provider registry (if credential decl (put (merge decl @{}) :credential nil)))))
  # Standard providers keep their endpoint; their stored OMP key is sent where it is bound.
  (eachp [name info] bound
    (def id (keyword name))
    (when-let [cell (get-in registry [:providers id])]
      (when (and (not= (cell :credential) (info :credential))
                 (native/credential-bound? (info :credential) (cell :endpoint)))
        (put (registry :providers) id (merge cell {:credential (info :credential)})))))
  registry)
