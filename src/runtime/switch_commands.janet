# A session's live setting switches on the daemon (pa-runtime's
# `daemon/handlers/switches.rs`), by the rules of src/switches.janet:
#
#   session.cycle_model {id direction?}   steps through the scoped list (its
#     entries among the available models) when one is set, else the
#     available models (those whose provider has a key), "forward" or
#     "backward"; fewer than two answer nil. The model is gated by
#     allowedModels, switched with its level (a scoped entry's pinned level,
#     else the running one, clamped to the model), recorded on the session,
#     and the settings' default model follows. Answers {:model {:provider
#     :id} :thinkingLevel :isScoped}.
#   session.set_scoped_models {id scopedModels}  the list for the session's
#     open life
#   session.set_effort {id level}  a level the model takes (clamped)
#   session.cycle_effort {id}      the next level the model takes: {:level},
#     nil for a model that does not think
#   session.set_transport, session.set_steering_mode,
#   session.set_follow_up_mode, session.set_auto_compaction,
#   session.set_auto_retry   write the global settings the session's next
#     turn reads; the steering mode, auto-compaction and auto-retry also
#     switch the running session
#
# A model or level change is a `model_changed` event on the session's
# stream. Not ported: service tiers (no Janet provider sends one).

(import ../settings :as settings)
(import ../switches :as switches)
(import ../auth :as auth)
(import ../ai/models :as models)
(import ./runtime :as runtime)
(import ./bus :as bus)

(defn supported-levels
  ```The thinking levels `model` takes: none for a model that does not
  think; else off through high unless its catalog maps them to null, and
  xhigh and max only when it names them.```
  [model]
  (if (not (model :reasoning))
    []
    (let [m (get model :thinking-levels {})]
      (filter |(let [v (get m (keyword $))]
                 (if (index-of $ ["xhigh" "max"]) (and v (not= v :null)) (not= v :null)))
              settings/thinking-levels))))

(defn- clamp
  "`level` when `model` takes it, else the nearest lower level it takes (else its lowest)."
  [model level]
  (def levels (supported-levels model))
  (cond
    (empty? levels) nil
    (index-of level levels) level
    (let [i (or (index-of level settings/thinking-levels) 0)]
      (or (last (filter |(< (index-of $ settings/thinking-levels) i) levels)) (first levels)))))

(defn- entry-of [rt id]
  (or (get-in rt [:sessions id]) (errorf "session %s is not open" id)))

(defn- level-of [s] (if-let [l (s :thinking-level)] (string l) "off"))

(defn- announce [rt id s]
  (bus/publish (rt :bus) (string "agent/" id "/stream")
               {:type "model_changed" :model (s :model-id) :thinkingLevel (level-of s)}))

(defn- set-level [s model level]
  (def l (clamp model level))
  (put s :thinking-level (when (and l (not= l "off")) (keyword l)))
  l)

(defn available-models
  "The catalog's models whose provider has a key for `scope` (stored or in its environment)."
  [scope auth-file]
  (def has-key @{})
  (filter (fn [m]
            (def p (m :provider))
            (when (nil? (has-key p))
              (put has-key p (and (not= p :faux)
                                  (truthy? (get (try (auth/api-key scope auth-file p) ([_] nil)) :key)))))
            (has-key p))
          models/catalog))

(defn cycle-model
  "session.cycle_model (see above)."
  [rt id direction]
  (def entry (entry-of rt id))
  (def s (entry :session))
  (def scoped (get entry :scoped-models []))
  (def candidates (switches/cycle-candidates scoped (available-models (s :scope) (s :auth-file))))
  (def running (models/find-model (s :model-id)))
  (when-let [next (switches/next-candidate candidates [(string (running :provider)) (running :id)]
                                           (if (= direction "backward") :backward :forward))]
    (def model (next :model))
    # A catalog id two providers share is named with its provider.
    (runtime/set-model rt id (if (= ((models/find-model (model :id)) :provider) (model :provider))
                               (model :id)
                               (string (model :provider) "/" (model :id))))
    (def level (set-level s model (or (next :thinking-level) (level-of s))))
    (def m (settings/open (rt :dir) :cwd ((s :scope) :cwd)))
    (settings/set-default-model-and-provider m (string (model :provider)) (model :id))
    (announce rt id s)
    {:model {:provider (string (model :provider)) :id (model :id)} :thinkingLevel level
     :isScoped (not (empty? scoped))}))

(defn- write-setting [rt id path v]
  (def s ((entry-of rt id) :session))
  (settings/set-global (settings/open (rt :dir) :cwd ((s :scope) :cwd)) path v)
  s)

(defn- need [p k]
  (def v (get p k))
  (when (nil? v) (errorf "missing parameter %s" k))
  v)

(def methods
  "The switch methods."
  @{"session.cycle_model" (fn [rt conn p] (cycle-model rt (need p :id) (p :direction)))
    "session.set_scoped_models"
    (fn [rt conn p]
      (put (entry-of rt (need p :id)) :scoped-models (switches/scoped-models (need p :scopedModels)))
      nil)
    "session.set_effort"
    (fn [rt conn p]
      (def s ((entry-of rt (need p :id)) :session))
      (def level (need p :level))
      (unless (index-of level settings/thinking-levels)
        (error "Invalid thinking level: expected one of off, minimal, low, medium, high, xhigh, max"))
      (def l (set-level s (models/find-model (s :model-id)) level))
      (announce rt (p :id) s)
      {:level l})
    "session.cycle_effort"
    (fn [rt conn p]
      (def s ((entry-of rt (need p :id)) :session))
      (def model (models/find-model (s :model-id)))
      (when-let [l (switches/next-thinking-level (supported-levels model) (level-of s))]
        (set-level s model l)
        (announce rt (p :id) s)
        {:level l}))
    "session.set_transport"
    (fn [rt conn p] (write-setting rt (need p :id) "transport" (switches/transport-setting (need p :transport))) nil)
    "session.set_steering_mode"
    (fn [rt conn p]
      (def mode (switches/queue-mode "set_steering_mode" (need p :mode)))
      (write-setting rt (p :id) "steeringMode" mode)
      (put ((entry-of rt (p :id)) :lane) :steering-mode mode)
      nil)
    "session.set_follow_up_mode"
    (fn [rt conn p]
      (write-setting rt (need p :id) "followUpMode" (switches/queue-mode "set_follow_up_mode" (need p :mode)))
      nil)
    "session.set_auto_compaction"
    (fn [rt conn p]
      (def on (truthy? (p :enabled)))
      (put (write-setting rt (need p :id) "compaction.enabled" on) :auto-compact on)
      nil)
    "session.set_auto_retry"
    (fn [rt conn p]
      (def on (truthy? (p :enabled)))
      (put (write-setting rt (need p :id) "retry.enabled" on) :retry-enabled on)
      nil)})
