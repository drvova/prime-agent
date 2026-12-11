# The adaptive controller's decision sequences, replayed with explicit
# clocks and compared whole (crates/pa-types/src/control/tests.rs).
(use ./harness)
(import ../src/ai/control :as control)

(def config
  {:initial-concurrency 2 :min-concurrency 1 :max-concurrency 8
   :initial-rate-per-min 60 :min-rate-per-min 1 :max-rate-per-min 1000 :rate-step-per-min 10
   :decrease-keep-pct 50 :latency-keep-pct 75 :latency-rise-pct 200 :latency-rise-samples 3
   :headroom-pct 20 :decrease-spacing-ms 1000 :ceiling-ttl-ms 60000})

(defn observation [outcome &opt latency-ms] {:outcome outcome :latency-ms latency-ms :limits {}})

(defn target [concurrency rate reason &opt blocked]
  {:concurrency concurrency :rate-per-min rate :reason reason :blocked-until-ms blocked})

(defn restored [concurrency rate]
  (control/restore config {:concurrency concurrency :rate-per-min rate :reason :initial :updated-at-ms 0} 0))

(deftest headroom-scales-up-one-step-per-window-of-successes
  (def c (control/controller config 0))
  (is= [(target 2 60 :initial) (target 3 70 :headroom) (target 3 70 :headroom)
        (target 3 70 :headroom) (target 4 80 :headroom)]
       (tuple ;(seq [now :range-to [1 5]] (control/observe c (observation :success 100) now)))))

(deftest a-throttle-cuts-multiplicatively-then-recovers-additively-to-the-ceiling
  (def c (restored 4 100))
  (def throttled {:outcome :throttled :limits {:retry-after-ms 2000}})
  (def sequence @[(control/observe c throttled 1000)
                  # The same burst: no second cut, only a longer wait.
                  (control/observe c throttled 1500)])
  (for now 4000 4007 (array/push sequence (control/observe c (observation :success 100) now)))
  (is= [(target 2 50 :throttled 3000) (target 2 50 :throttled 3500) (target 2 50 :throttled 3500)
        (target 3 60 :headroom 3500) (target 3 60 :headroom 3500) (target 3 60 :headroom 3500)
        (target 4 70 :headroom 3500) (target 4 70 :headroom 3500) (target 4 70 :headroom 3500)]
       (tuple ;sequence))
  # Capped at the learned ceiling: the rate climbs to its ceiling (100), the
  # concurrency never above 4.
  (for now 4007 4100 (control/observe c (observation :success 100) now))
  (is= (target 4 100 :headroom 3500) (control/target c)))

(deftest a-sustained-latency-rise-lowers-concurrency
  # A single slow sample does not; three in a row do.
  (def c (restored 8 100))
  (def sequence (seq [[now sample] :pairs [100 100 500 100 500 500 500]]
                  (control/observe c (observation :success sample) now)))
  (is= [;(array/new-filled 6 (target 8 100 :restored)) (target 6 100 :latency-rise)] (tuple ;sequence)))

(deftest reported-limits-are-followed-and-ceilings-decay
  (def c (control/controller config 0))
  (defn reporting [limit]
    {:outcome :failed :limits {:requests {:limit limit :remaining limit :reset-ms 1000}}})
  (is= [(target 2 500 :limit-reported) (target 2 900 :limit-reported)
        (target 1 450 :overloaded) (target 1 450 :decay)]
       [(control/observe c (reporting 500) 1) (control/observe c (reporting 900) 2)
        (control/observe c (observation :overloaded) 3) (control/observe c (observation :failed) 70000)])
  (is= {:concurrency 1 :rate-per-min 450 :reason :decay :updated-at-ms 70000} (control/learned c)))

(deftest service-order-prefers-foreground-and-ages-background
  (def waiters [["background-old" (control/service-deadline :background 0)]
                ["helper" (control/service-deadline :helper 14000)]
                ["foreground" (control/service-deadline :foreground 16000)]
                ["background-new" (control/service-deadline :background 16000)]])
  (is= ["background-old" "foreground" "helper" "background-new"]
       (tuple ;(map first (sort-by last (array ;waiters))))))

(deftest the-bucket-paces-and-pauses-until-a-reported-reset
  # 10 per minute: one token every 6 s, a burst of one. 0 is a token taken.
  (def b (control/bucket 10 0))
  (def takes @[(control/try-take b 0) (control/try-take b 0)])
  (control/sync-window b 0 5000 10)
  (array/concat takes [(control/try-take b 10) (control/try-take b 5010) (control/try-take b 11010)])
  (is= @[0 6000 11000 6000 0] takes))

(report)
