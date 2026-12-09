# The model a session's one-off passes run on (pa-core
# session_engine/auxiliary_model): a refinement pass goes through the
# `auxiliaryModel` setting so its prompts stay off the session model when
# something cheaper serves.
#
# - Unset (or blank): the cheapest priced model on the session's provider
#   that is cheaper than the session's, reads text, fits the pass and is
#   allowed by `allowedModels`, when its credentials resolve; else the
#   session model.
# - "session", or the session model's own "provider/id": the session model.
# - Any other "provider/id": that model, unless `allowedModels` leaves it
#   out, the catalog does not know it, its credentials do not resolve or its
#   window is smaller than the pass; each of those falls back to the session
#   model with a warning that names the selector only.

(import ../ai/models :as models)
(import ../auth :as auth)
(import ../settings :as settings)

(def session-selector "The `auxiliaryModel` value that keeps every pass on the session model." "session")

(defn- price [m] (+ (get m :input-price 0) (get m :output-price 0)))

(defn- selector-of [m] (string/ascii-lower (string (m :provider) "/" (m :id))))

(defn- reach
  "The target of catalog model `m` for session `s`, or nil when its credentials do not resolve."
  [s m]
  (def id (string (m :provider) "/" (m :id)))
  (def [ok t] (protect (if-let [path (s :auth-file)]
                         (auth/target (s :scope) path id)
                         (models/target (s :scope) id))))
  (when ok t))

(defn resolve
  ```The target a pass for `purpose` runs on in session `s`:
  {:target t :choice :session|:fast|:pinned}. `session-target` is the session
  model's target, the fallback; `required` the pass's request tokens (nil
  when unknown). The session's :auxiliary-model is the setting and its
  :model-allowlist the `allowedModels` pin (settings/model-allowlist).```
  [s purpose session-target &opt required]
  (def session-model (session-target :model))
  (def fallback {:target session-target :choice :session})
  (def allowlist (get s :model-allowlist [:unrestricted]))
  (defn allowed? [selector]
    (case (allowlist 0)
      :unrestricted true
      :allowed (settings/model-allowed? selector (allowlist 1))
      false))
  (defn fits? [m] (or (nil? required) (zero? (get m :context 0)) (>= (m :context) required)))
  (def selector (let [raw (s :auxiliary-model)]
                  (when (string? raw)
                    (def t (string/ascii-lower (string/trim raw)))
                    (unless (empty? t) t))))
  (cond
    (nil? selector)
    (let [candidates (filter |(and (= ($ :provider) (session-model :provider)) (not= ($ :id) (session-model :id))
                                   (index-of "text" (get $ :input ["text"]))
                                   (pos? (price $)) (< (price $) (price session-model))
                                   (fits? $) (allowed? (selector-of $)))
                             models/catalog)
          cheapest (first (sort-by |[(price $) ($ :id)] candidates))
          t (when cheapest (reach s cheapest))]
      (if t {:target t :choice :fast} fallback))
    (or (= selector session-selector) (= selector (selector-of session-model))) fallback
    (let [m (find |(= (selector-of $) selector) models/catalog)
          t (when (and m (allowed? selector) (fits? m)) (reach s m))]
      (if t
        {:target t :choice :pinned}
        (do (eprintf "Warning: auxiliaryModel \"%s\" unusable for %s; using the session model." selector purpose)
          fallback)))))
