# Ported from pa-core session_engine/cost_limits/tests.rs.
(use ./harness)
(import ../src/engine/cost :as cost)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/std/http :as http)
(import ../src/settings :as settings)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-cost-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest a-session-past-its-cap-is-refused-and-warned-once
  (def warnings @[])
  (def m (cost/make-meter :limits {:per-session 1}))
  (is= nil (cost/admit m |(array/push warnings $)))
  (cost/record m 0.85)
  (is= nil (cost/admit m |(array/push warnings $)))
  (is= nil (cost/admit m |(array/push warnings $)))
  (is= @["Spending passed 80% of its limit: $0.85 of $1.00 per session (costLimits.perSession). Model requests stop at the limit."]
       warnings)
  (cost/record m 0.2)
  (is= "Spending limit reached: $1.05 of $1.00 per session (costLimits.perSession). Raise it in settings to continue."
       (cost/admit m |(array/push warnings $)))
  (is (cost/spent-out? m)))

(deftest a-raised-cap-lets-requests-run-again
  (def limits @{:per-session 1})
  (def m (cost/make-meter :limits {:per-session 1} :read-limits (fn [] (table/to-struct limits))))
  (cost/record m 1.5)
  (is (cost/admit m (fn [_])))
  (put limits :per-session 2)
  (is= nil (cost/admit m (fn [_]))))

(deftest no-cap-leaves-every-request-running
  (def m (cost/make-meter))
  (cost/record m 1000)
  (is= [nil false] [(cost/admit m (fn [_] (error "no warning without a cap"))) (cost/spent-out? m)]))

(deftest a-subagent-is-held-to-its-roots-cap
  (def root (cost/make-meter :limits {:per-session 1}))
  (def child (cost/make-meter :parent root))
  (def grandchild (cost/make-meter :parent child))
  (cost/record grandchild 1.25)
  (is= [1.25 1.25 1.25] [(root :spent) (child :spent) (grandchild :spent)])
  (def refusal "Spending limit reached: $1.25 of $1.00 per session (costLimits.perSession). Raise it in settings to continue.")
  (is= [refusal refusal] [(cost/admit child (fn [_])) (cost/admit grandchild (fn [_]))]))

(deftest the-day-is-shared-through-the-day-ledger
  # The agent dir's day (usage_report/day-ledger): what every session
  # billed today, the other meter's spend among it.
  (def day @{:spent 0})
  (def ledger {:spent-today |(day :spent) :record |(update day :spent + $)})
  (def a (cost/make-meter :day-ledger ledger :limits {:per-day 1}))
  (def b (cost/make-meter :day-ledger ledger :limits {:per-day 1}))
  (cost/record a 0.6)
  (cost/record b 0.5)
  (is= 1.1 (day :spent))
  (is (string/find "per day (costLimits.perDay)" (cost/admit a (fn [_])))))

(deftest caps-come-from-the-global-settings-only
  (def dir (string tmp "/settings"))
  (os/mkdir dir)
  (spit (string dir "/settings.json") `{"costLimits": {"perSession": 5, "perDay": -1}}`)
  (is= {:per-session 5} (settings/cost-limits dir))
  (is= {} (settings/cost-limits tmp)))

(defn billed-server
  "An Anthropic stand-in whose every answer costs 1M input tokens."
  [seen]
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (array/push seen req)
                  {:status 200 :headers {"Content-Type" "text/event-stream"}
                   :body (string/join (map |(string "data: " $ "\n\n")
                                           [`{"type":"message_start","message":{"usage":{"input_tokens":1000000}}}`
                                            `{"type":"content_block_start","index":0,"content_block":{"type":"text"}}`
                                            `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}`
                                            `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":0}}`
                                            `{"type":"message_stop"}`]))})))
  [server (string "http://127.0.0.1:" (in (net/localname server) 1))])

(deftest a-session-past-its-cap-stops-before-the-next-request
  (def seen @[])
  (def [server base] (billed-server seen))
  (def events @[])
  # Haiku: $1 per million input tokens, so each answer costs $1.
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEY" "k" "ANTHROPIC_BASE_URL" base})
                              :model "claude-haiku-5-5" :cost-limits {:per-session 2.5}
                              :on-event |(array/push events $)}))
  (defer (do (agent/close-session s) (:close server))
    (is= "ok" ((agent/run-turn s "one") :text))
    (is= "ok" ((agent/run-turn s "two") :text))
    (is= "ok" ((agent/run-turn s "three") :text))
    (throws (agent/run-turn s "four") "Spending limit reached: $3.00 of $2.50 per session")
    (is= 3 (length seen))
    (is= 1 (length (filter |(and (= ($ :type) :notify) (string/find "Spending passed 80%" ($ :text))) events)))))

(report)
