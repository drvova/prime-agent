# Prompt-cache warming: the policy (pa-core session_engine/cache_warming
# tests) and the session's warmer on a virtual clock the test advances.
(use ./harness)
(import ../src/engine/cache-warming :as cw)

(def model {:input-price 5 :output-price 25 :cache-read-price 0.5 :cache-write-price 6.25})
(def prices (cw/prices model 300))

(deftest the-policy-decides-retention-lifetime-delay-and-verdict
  (is= {:retention [nil :short :long :short]
        :shape [300 3600 nil nil]
        :delay [270 170 0 3240]
        :verdict [[:refresh 0.524975] [:stop :disabled] [:stop :idle-not-warmed]
                  [:stop :capped] [:stop :capped] [:stop :unprofitable]]}
       (let [due {:mode "active" :phase :tool-running :age 0 :refreshes 0 :tokens 100000 :prices prices}]
         {:retention [(cw/request-retention "long" "short") (cw/request-retention nil nil)
                      (cw/request-retention "" "long") (cw/request-retention nil "short")]
          :shape [(cw/warm-shape {:system [{:text "s" :cache_control {:type "ephemeral"}}]
                                  :messages [{:content [{"cache_control" {"ttl" "1h"}}]}]})
                  (cw/warm-shape {"tools" [{"cache_control" {"ttl" "1h"}}]})
                  (cw/warm-shape {:system [{:cache_control {}}] :thinking {:type "enabled"}})
                  (cw/warm-shape {:messages [{:content "plain"}]})]
          :delay [(cw/refresh-delay 300 0) (cw/refresh-delay 300 100) (cw/refresh-delay 300 400)
                  (cw/refresh-delay 3600 0)]
          :verdict (tuple ;(map |(let [[k v] $] (if (number? v) [k (/ (math/round (* v 1e6)) 1e6)] [k v]))
                                (map cw/verdict
                                     [due (merge due {:mode "off"}) (merge due {:phase :idle})
                                      (merge due {:age 3601}) (merge due {:refreshes 12})
                                      (merge due {:tokens 1000})])))})))

(defn bed
  ```A warmer on a virtual clock: its sleeps are handed to the test, which
  advances the clock and lets it go on; its refreshes are recorded at the
  clock's time and answered by `answer`.```
  [&named mode role pending answer]
  (def b @{:now 0 :asked (ev/chan) :go (ev/chan) :sent @[] :events @[]})
  (put b :w (cw/make-warmer :mode (or mode "active") :role role :pending-work (or pending (fn [] false))
                            :clock (fn [] (b :now))
                            :sleep (fn [d] (ev/give (b :asked) d) (ev/take (b :go)))
                            :on-event |(array/push (b :events) $)
                            :send (fn [target request]
                                    (array/push (b :sent) [(b :now) (request :max-tokens)])
                                    ((or answer (fn [] {:stop :stop :cost {:total 0.01}}))))))
  b)

(defn advance [b]
  (def d (ev/take (b :asked)))
  (+= (b :now) d)
  (ev/give (b :go) true)
  d)

(defn settled [b stop]
  (def g (cw/begin-request (b :w)))
  (cw/settle (b :w) g {:model model} @{:messages [] :on-payload (fn [_])} 300
             {:stop stop :usage {:input 10 :cache-read 100000}} (b :now)))

(defn wait-for [pred]
  (def deadline (+ (os/clock :monotonic) 10))
  (while (not (pred))
    (assert (< (os/clock :monotonic) deadline) "timed out")
    (ev/sleep 0.001)))

(deftest a-running-tool-is-refreshed-near-each-expiry-until-the-next-real-request
  (def b (bed))
  (settled b :tool-use)
  (def delays @[(advance b)])
  (wait-for |(= 1 (length (b :sent))))
  (array/push delays (advance b))
  (wait-for |(= 2 (length (b :sent))))
  (ev/take (b :asked))
  (cw/begin-request (b :w))
  (is= {:delays @[270 270] :sent @[[270 1] [540 1]]
        :events @[{:type :cache-savings :usd 0.45}
                  {:type :cache-warm :sent true :cost 0.01} {:type :cache-warm :sent true :cost 0.01}]}
       {:delays delays :sent (b :sent) :events (b :events)}))

(deftest a-settled-root-turn-warms-only-while-work-is-pending
  (def idle (bed))
  (settled idle :stop)
  (advance idle)
  (wait-for |(= 2 (length (idle :events))))
  (var pending true)
  (def busy (bed :pending (fn [] pending)))
  (settled busy :stop)
  (advance busy)
  (wait-for |(= 1 (length (busy :sent))))
  (set pending false)
  (advance busy)
  (wait-for |(= 3 (length (busy :events))))
  (is= {:idle @[{:type :cache-savings :usd 0.45} {:type :cache-warm :sent false}]
        :busy @[{:type :cache-savings :usd 0.45} {:type :cache-warm :sent true :cost 0.01}
                {:type :cache-warm :sent false}]}
       {:idle (idle :events) :busy (busy :events)}))

(deftest a-hanging-refresh-never-holds-the-next-real-request
  (def hold (ev/chan))
  (def b (bed :answer (fn [] (ev/take hold))))
  (settled b :tool-use)
  (advance b)
  (wait-for |(= 1 (length (b :sent))))
  (def armed ((b :w) :armed))
  (def generation (cw/begin-request (b :w)))
  (ev/sleep 0)
  (is= {:generation 2 :armed nil :warmer :dead :events @[{:type :cache-savings :usd 0.45}]}
       {:generation generation :armed ((b :w) :armed) :warmer (fiber/status armed) :events (b :events)}))

(deftest the-folded-totals-count-warms-skips-and-savings
  (def t @{})
  (each e [{:type :cache-savings :usd 0.5} {:type :cache-warm :sent true :cost 0.02}
           {:type :cache-warm :sent false} {:type :other}]
    (cw/fold t e))
  (is= @{:cache_warm_sent_count 1 :cache_warm_skipped_count 1 :cache_warm_cost_usd 0.02
         :cache_savings_usd 0.5}
       t))

(report)
