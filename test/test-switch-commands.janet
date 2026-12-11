(use ./harness)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/switch_commands :as sc)
(import ../src/ai/models :as models)
(import ../src/std/json :as json)
(import ../src/runtime/bus :as bus)
(import ../src/session :as session)
(import ../src/ai/providers/openai-responses :as responses)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-switch-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn call [rt method params]
  (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
  (if (r :error) (error (r :error)) (r :result)))

(deftest the-levels-a-model-takes
  (is= [] (sc/supported-levels (models/find-model "faux")))
  (is= @["off" "minimal" "low" "medium" "high"] (sc/supported-levels (models/find-model "claude-sonnet-5-5")))
  (def m (find |(deep= (get $ :thinking-levels) {:off :null :xhigh "xhigh" :max "max"}) models/catalog))
  (is= @["minimal" "low" "medium" "high" "xhigh" "max"] (sc/supported-levels m)))

(deftest switches-step-the-session-and-write-the-settings
  (def dir (string tmp "/a")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "claude-sonnet-5-5"
                                 :env {"ANTHROPIC_API_KEY" "k"}})
  (def s (get-in rt [:sessions "s1" :session]))
  (call rt "session.set_scoped_models"
        {:id "s1" :scopedModels [{:model {:provider "anthropic" :id "claude-sonnet-5-5"}}
                                 {:model {:provider "anthropic" :id "claude-opus-5-5"} :thinkingLevel "high"}
                                 {:model {:provider "nowhere" :id "x"}}]})
  (is= {:model {:provider "anthropic" :id "claude-opus-5-5"} :thinkingLevel "high" :serviceTier "auto" :isScoped true}
       (call rt "session.cycle_model" {:id "s1"}))
  (is= ["claude-opus-5-5" :high] [(s :model-id) (s :thinking-level)])
  (def written (json/decode (slurp (string dir "/settings.json"))))
  (is= ["anthropic" "claude-opus-5-5"] [(written :defaultProvider) (written :defaultModel)])
  # Backward from the second lands on the first; the level is clamped to it.
  (is= "claude-sonnet-5-5" (get-in (call rt "session.cycle_model" {:id "s1" :direction "backward"}) [:model :id]))
  (is= {:level "off"} (call rt "session.cycle_effort" {:id "s1"}))
  (is= nil (s :thinking-level))
  (is= {:level "high"} (call rt "session.set_effort" {:id "s1" :level "max"}))
  (throws (call rt "session.set_effort" {:id "s1" :level "huge"}) "Invalid thinking level")
  # An unlisted standard level is applied as asked, and listed from then on.
  (is= {:level "max" :unlisted true} (call rt "session.set_effort" {:id "s1" :level "max" :unlisted true}))
  (is= [:max ["off" "minimal" "low" "medium" "high" "max"]]
       [(s :thinking-level) (tuple ;(get (call rt "session.settings" {:id "s1"}) :availableThinkingLevels))])
  (is= {:level "high"} (call rt "session.set_effort" {:id "s1" :level "high" :unlisted true}))
  # The queue modes, auto-compaction and auto-retry: written, and the running session follows.
  (throws (call rt "session.set_steering_mode" {:id "s1" :mode "some"})
          `set_steering_mode requires mode "all" or "one-at-a-time"`)
  (call rt "session.set_steering_mode" {:id "s1" :mode "one-at-a-time"})
  (call rt "session.set_auto_compaction" {:id "s1" :enabled false})
  (call rt "session.set_auto_retry" {:id "s1" :enabled false})
  (call rt "session.set_transport" {:id "s1" :transport "websocket-cached"})
  (def written (json/decode (slurp (string dir "/settings.json"))))
  (is= ["one-at-a-time" false false "web-socket"]
       [(written :steeringMode) (get-in written [:compaction :enabled]) (get-in written [:retry :enabled]) (written :transport)])
  (is= ["one-at-a-time" false false]
       [(get-in rt [:sessions "s1" :lane :steering-mode]) (s :auto-compact) (s :retry-enabled)])
  (runtime/shutdown rt))

(deftest a-service-tier-is-the-sessions-preference-clamped-to-its-model
  (models/register {:provider :openai :id "gpt-5.5" :api "openai-responses" :reasoning true
                    :input-price 1 :output-price 1 :context 400000 :max-output 128000})
  (def dir (string tmp "/tier")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "t1" {:create true :cwd tmp :model "gpt-5.5" :env {"OPENAI_API_KEY" "k"}})
  (def s (get-in rt [:sessions "t1" :session]))
  (def events ((bus/subscribe (rt :bus) "agent/t1/stream") :chan))
  (defn tier-events []
    (def out @[])
    (while (pos? (ev/count events))
      (def d ((ev/take events) :data))
      (when (= (d :type) "service_tier_changed") (array/push out (d :serviceTier))))
    out)
  (is= nil (call rt "session.set_service_tier" {:id "t1" :serviceTier "priority"}))
  (is= ["priority" "priority"] [(s :service-tier) ((json/decode (slurp (string dir "/settings.json"))) :defaultServiceTier)])
  (is= @["priority"] (tier-events))
  # The next request carries the tier its model takes.
  (def model (models/find-model "gpt-5.5"))
  (is= "priority" ((responses/build-params model {:system "s" :messages []
                                                  :service-tier (models/clamp-service-tier model (s :service-tier))})
                   :service_tier))
  # A model that takes no tier gets the default.
  (is= ["default" "default"] [(models/clamp-service-tier (models/find-model "claude-sonnet-5-5") "flex")
                              (models/clamp-service-tier nil "priority")])
  (throws (call rt "session.set_service_tier" {:id "t1" :serviceTier "fastest"}) "set_service_tier requires a serviceTier")
  # The preference is a transcript row: reopened, the session keeps it over
  # a settings default changed since.
  (is= ["service_tier_change" "priority"]
       (let [r (find |(= ($ :type) "service_tier_change") (session/transcript-rows (rt :store) "t1"))] [(r :type) (r :serviceTier)]))
  (runtime/stop-session rt "t1")
  (spit (string dir "/settings.json") (json/encode {:defaultServiceTier "flex"}))
  (runtime/open-session rt "t1" {:env {"OPENAI_API_KEY" "k"}})
  (is= "priority" (get-in rt [:sessions "t1" :session :service-tier]))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
