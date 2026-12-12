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
#     :id} :thinkingLevel :serviceTier :isScoped}.
#   session.set_service_tier {id serviceTier}  the session's tier preference
#     (auto default flex scale priority), and the settings' default when its
#     model takes it; its next request carries the preference clamped to
#     the model (models/clamp-service-tier)
#   session.set_scoped_models {id scopedModels}  the list for the session's
#     open life
#   session.set_effort {id level unlisted}  a level the model takes
#     (clamped); with unlisted a standard level its catalog entry does not
#     list is applied as asked (pa-tui's unlisted levels), and the session's
#     levels list it until a rebuild. Answers {:level :unlisted}, :unlisted
#     when the model's entry does not list it
#   session.cycle_effort {id}      the next level the model takes: {:level},
#     nil for a model that does not think
#   session.set_transport, session.set_steering_mode,
#   session.set_follow_up_mode, session.set_auto_compaction,
#   session.set_auto_retry   write the global settings the session's next
#     turn reads; the steering mode, auto-compaction and auto-retry also
#     switch the running session
#
# A model or level change is a `model_changed` event on the session's
# stream; a change of the active service tier (a tier set, or a model
# cycled to one that takes another) is `service_tier_changed`.
#
# What the TUI's pickers and settings menu read and write beside them:
#
#   session.model_catalog {id}  the /model picker's catalog: {:models [{:provider
#     :id :ref :name :api :contextWindow :maxTokens :reasoning :input :cost
#     :billing :thinkingLevels}] :configuredProviders :current :thinkingLevel
#     :recentModels :favoriteModels :scopedModels :defaultModel :accounts};
#     a model's :ref is what session.set_model takes for it; its :billing
#     how its calls are paid for (pa-tui's billing class): "plan" under a
#     stored sign-in (an OAuth credential), "free" for the faux provider,
#     else "pay_as_you_go" when the catalog prices it, else "unknown";
#     :accounts names each provider's named credentials (auth-accounts.json:
#     provider -> [label], never a credential), :accountChoices the same as
#     [{:id :label}] for each provider holding several credentials (what
#     session.create's `credential` takes) and
#     :sessionAccounts the account this session is pinned to (provider -> label);
#     the answer never waits on the network: it arms the catalog's background
#     refresh (runtime/arm-catalog), and a refresh that changes the catalog
#     publishes `runtime/models` (the old model_catalog_changed)
#   settings.set_default_model {provider model}  the default for new sessions
#   settings.set_favorite_models {favorites}     the favorites (provider/id keys)
#   session.settings {id}  the values the /settings menu's rows show (and the
#     web search providers it offers)
#   session.set_setting {id path value}  one of `menu-settings`, written to the
#     global file (the session's next turn or the next daemon reads it)

(import ../settings :as settings)
(import ../session :as session)
(import ../switches :as switches)
(import ../auth :as auth)
(import ../ai/models :as models)
(import ../usage_report :as usage-report)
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

(defn- model-ref
  "What session.set_model takes for catalog entry `model`: its id, with its provider when two providers share it."
  [model]
  (if (= ((models/find-model (model :id)) :provider) (model :provider))
    (model :id)
    (string (model :provider) "/" (model :id))))

(defn- tier-moved
  "The old `service_tier_changed` event when the active tier moved from `before` to `after`."
  [rt id before after]
  (unless (= before after)
    (bus/publish (rt :bus) (string "agent/" id "/stream") {:type "service_tier_changed" :serviceTier (or after "auto")})))

(defn set-service-tier
  ```session.set_service_tier: `tier` becomes the session's preference, and
  the settings' default when its model takes it; the active tier (the
  preference its model takes) is what its next request carries.```
  [rt id tier]
  (unless (index-of tier models/service-tiers) (error "set_service_tier requires a serviceTier"))
  (def s ((entry-of rt id) :session))
  (def model (models/find-model (s :model-id)))
  (def preference (s :service-tier))
  (put s :service-tier tier)
  (unless (= preference tier)
    # The transcript keeps the requested tier (not the clamped one), so a
    # rebuild or a reopen keeps it (session/open reads the newest row).
    (array/push (s :custom-entries) {:row {:type "service_tier_change" :serviceTier tier}})
    (session/save-new-messages (rt :store) s)
    (when (models/supports-service-tier model tier)
      (settings/set-global (settings/open (rt :dir) :cwd ((s :scope) :cwd)) "defaultServiceTier" tier)))
  (tier-moved rt id (models/clamp-service-tier model preference) (models/clamp-service-tier model tier))
  nil)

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
    (runtime/set-model rt id (model-ref model))
    (def level (set-level s model (or (next :thinking-level) (level-of s))))
    (def m (settings/open (rt :dir) :cwd ((s :scope) :cwd)))
    (settings/set-default-model-and-provider m (string (model :provider)) (model :id))
    (announce rt id s)
    (def tier (models/clamp-service-tier model (s :service-tier)))
    (tier-moved rt id (models/clamp-service-tier running (s :service-tier)) tier)
    {:model {:provider (string (model :provider)) :id (model :id)} :thinkingLevel level
     :serviceTier (or tier "auto") :isScoped (not (empty? scoped))}))

(defn model-catalog
  "session.model_catalog (see above)."
  [rt id]
  (def entry (entry-of rt id))
  (def s (entry :session))
  # The answer is the catalog in memory; opening the picker refreshes it
  # in the background (runtime/models announces a change).
  (runtime/arm-catalog rt (s :scope) (s :auth-file))
  (def m (settings/open (rt :dir) :cwd ((s :scope) :cwd)))
  (def running (models/find-model (s :model-id)))
  (def default-provider (settings/get-setting m "defaultProvider"))
  (def default-model (settings/get-setting m "defaultModel"))
  (def stored (auth/load (s :auth-file)))
  (defn billing [e]
    (cond
      (= (get-in stored [(string (e :provider)) "type"]) "oauth") "plan"
      (= (e :provider) :faux) "free"
      (some |(pos? (get e $ 0)) [:input-price :output-price :cache-read-price :cache-write-price]) "pay_as_you_go"
      "unknown"))
  {:models (map |{:provider (string ($ :provider)) :id ($ :id) :ref (model-ref $) :name (or ($ :name) ($ :id))
                  :api ($ :api) :contextWindow ($ :context) :maxTokens ($ :max-output) :reasoning (truthy? ($ :reasoning))
                  :input (or ($ :input) ["text"])
                  :cost {:input ($ :input-price) :output ($ :output-price)
                         :cacheRead (get $ :cache-read-price 0) :cacheWrite (get $ :cache-write-price 0)}
                  :billing (billing $) :thinkingLevels (supported-levels $)}
                models/catalog)
   :accounts (tabseq [[p xs] :pairs (usage-report/named-credentials (rt :dir))] p (map |($ "label") xs))
   # Only a provider holding several credentials (its named ones and its
   # auth.json default) has a choice to make (pa-core `account_choices`).
   :accountChoices (tabseq [[p xs] :pairs (usage-report/named-credentials (rt :dir))
                            :when (> (+ (length xs) (if (get stored p) 1 0)) 1)]
                     p (map |{:id ($ "id") :label ($ "label")} xs))
   # The named credential this session serves its pinned provider with.
   :sessionAccounts (if-let [pin (s :credential-pin)] {(pin :provider) (pin :label)} {})
   # The faux provider needs no key.
   :configuredProviders ["faux" ;(distinct (map |(string ($ :provider)) (available-models (s :scope) (s :auth-file))))]
   :current {:provider (string (running :provider)) :id (running :id)}
   :thinkingLevel (level-of s)
   :recentModels (or (settings/get-setting m "recentModels") [])
   :favoriteModels (or (settings/get-setting m "favoriteModels") [])
   :scopedModels (map |(string (get-in $ [:model :provider]) "/" (get-in $ [:model :id])) (get entry :scoped-models []))
   :defaultModel (when (and default-provider default-model) (string default-provider "/" default-model))})

(def menu-settings
  "The settings session.set_setting writes (the /settings menu's rows that are no live switch)."
  ["compaction.thresholdPercent" "compaction.strategy" "treeFilterMode" "harnessRefinements"
   "webSearchProvider" "quietStartup" "theme"])

(defn session-settings
  "session.settings (see above)."
  [rt id]
  (def s ((entry-of rt id) :session))
  (def m (settings/open (rt :dir) :cwd ((s :scope) :cwd)))
  {:autoCompaction (settings/get-setting m "compaction.enabled")
   :autoRetry (settings/get-setting m "retry.enabled")
   :steeringMode (settings/get-setting m "steeringMode")
   :followUpMode (settings/get-setting m "followUpMode")
   :transport (settings/get-setting m "transport")
   :thinkingLevel (level-of s)
   # The model's levels, and the unlisted ones applied since the session was built.
   :availableThinkingLevels (let [listed (supported-levels (models/find-model (s :model-id)))]
                              (if-let [extra (s :unlisted-levels)]
                                (filter |(or (index-of $ listed) (extra $)) settings/thinking-levels)
                                listed))
   :compactionThreshold (settings/compaction-threshold-percent m)
   :compactionStrategy (settings/get-setting m "compaction.strategy")
   :treeFilterMode (settings/tree-filter-mode m)
   :harnessRefinements (settings/get-setting m "harnessRefinements")
   :webSearchProvider (settings/get-setting m "webSearchProvider")
   :webSearchProviders settings/web-search-providers
   :quietStartup (settings/get-setting m "quietStartup")
   :theme (or (settings/get-setting m "theme") "prime")})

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
    "session.set_service_tier" (fn [rt conn p] (set-service-tier rt (need p :id) (p :serviceTier)))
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
      (def listed (index-of level (supported-levels (models/find-model (s :model-id)))))
      (def l (if (and (p :unlisted) (not listed))
               (do (unless (s :unlisted-levels) (put s :unlisted-levels @{}))
                 (put (s :unlisted-levels) level true)
                 (put s :thinking-level (when (not= level "off") (keyword level)))
                 level)
               (set-level s (models/find-model (s :model-id)) level)))
      (announce rt (p :id) s)
      {:level l :unlisted (when (and (p :unlisted) (not listed)) true)})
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
      (def mode (switches/queue-mode "set_follow_up_mode" (need p :mode)))
      (write-setting rt (need p :id) "followUpMode" mode)
      (put ((entry-of rt (p :id)) :lane) :follow-up-mode mode)
      nil)
    "session.set_auto_compaction"
    (fn [rt conn p]
      (def on (truthy? (p :enabled)))
      (put (write-setting rt (need p :id) "compaction.enabled" on) :auto-compact on)
      nil)
    "session.model_catalog" (fn [rt conn p] (model-catalog rt (need p :id)))
    "settings.set_default_model"
    (fn [rt conn p]
      (settings/set-default-model-and-provider (settings/open (rt :dir)) (need p :provider) (need p :model))
      nil)
    "settings.set_favorite_models"
    (fn [rt conn p]
      (def favorites (need p :favorites))
      (unless (and (indexed? favorites) (all string? favorites))
        (error "set_favorite_models requires a favorites array of provider/id keys"))
      (settings/set-global (settings/open (rt :dir)) "favoriteModels" (tuple/slice favorites))
      nil)
    "session.settings" (fn [rt conn p] (session-settings rt (need p :id)))
    "session.set_setting"
    (fn [rt conn p]
      (def path (need p :path))
      (unless (index-of path menu-settings) (errorf "session.set_setting: %s is not a menu setting" path))
      (write-setting rt (need p :id) path (p :value))
      nil)
    "session.set_auto_retry"
    (fn [rt conn p]
      (def on (truthy? (p :enabled)))
      (put (write-setting rt (need p :id) "retry.enabled" on) :retry-enabled on)
      nil)})
