# Ported from pa-sources timer/tests.rs: a timer's options name exactly one
# UTC schedule on src/schedule.janet's grammar, it fires as the clock moves,
# catches up on missed fires once, and a past one-shot fires once only.
(use ./harness)
(import ../src/sources :as sources)

(def minute 60000)
# 2026-11-25T09:30:00Z, a Wednesday.
(def now 1795599000000)

(defn manual-clock
  "A clock the test moves by hand: `sleep-until` waits for a `set` that reaches its time."
  [at]
  (def c @{:t at :waiters @[]})
  (put c :now-ms (fn [] (c :t)))
  (put c :sleep-until (fn [ms]
                        (while (< (c :t) ms)
                          (def ch (ev/chan 1))
                          (array/push (c :waiters) ch)
                          (ev/take ch))))
  (put c :set (fn [t]
                (put c :t t)
                (def ws (c :waiters))
                (put c :waiters @[])
                (each ch ws (ev/give ch t))))
  c)

(defn fire [scheduled fired] {:source "tick" :kind :timer :scheduled-for scheduled :fired-at fired})

(deftest options-name-exactly-one-utc-schedule
  (throws (sources/timer-schedule {}) "exactly one of :every, :cron and :at")
  (throws (sources/timer-schedule {:every "1m" :cron "@hourly"}) "exactly one")
  (throws (sources/timer-schedule {:every "1m" :tz "Europe/Paris"}) "only \"UTC\"")
  (throws (sources/timer-schedule {:every "1m" :jitter "5s"}) "not :jitter")
  (is= {:kind :every :interval-ms (* 90 minute)} (sources/timer-schedule {:every "1h30m" :tz "UTC"}))
  (is= {:kind :every :interval-ms (* 5 minute)} (sources/timer-schedule "every 5m"))
  (is= {:kind :at :unix-ms now} (sources/timer-schedule "at 2026-11-25T09:30:00Z"))
  (throws (sources/timer-schedule "daily 09:30") "a timer is"))

(deftest every-refuses-sub-second-and-malformed-intervals
  (each every ["0s" "10" "5x" "m" ""]
    (throws (sources/timer-schedule {:every every}))))

(deftest an-interval-fires-on-schedule-as-the-clock-moves
  (def clock (manual-clock now))
  (def got (ev/chan 4))
  (def stop (sources/start-timer "tick" {:every "1m"} |(ev/give got $) :clock clock))
  ((clock :set) (+ now minute))
  (is= (fire (+ now minute) (+ now minute)) (ev/take got))
  ((clock :set) (+ now (* 2 minute) 5))
  (is= (fire (+ now (* 2 minute)) (+ now (* 2 minute) 5)) (ev/take got))
  (stop))

(deftest missed-fires-are-caught-up-once-then-the-schedule-continues
  (def clock (manual-clock now))
  (def got (ev/chan 4))
  # Last fired ten minutes and a half ago: ten fires were missed.
  (def stop (sources/start-timer "tick" {:every "1m"} |(ev/give got $) :clock clock
                                 :last-fired-ms (- now (* 10 minute) (/ minute 2))))
  (is= (fire (- now (/ minute 2)) now) (ev/take got))
  # The next fire counts from the catch-up fire: half a minute on, nothing is due.
  ((clock :set) (+ now (/ minute 2)))
  ((clock :set) (+ now minute))
  (is= (fire (+ now minute) (+ now minute)) (ev/take got))
  (stop)
  (is= 0 (ev/count got)))

(deftest a-past-one-shot-fires-once-and-not-after-it-fired
  (def clock (manual-clock now))
  (def got (ev/chan 4))
  (def stop (sources/start-timer "tick" {:at "2026-11-25T09:00:00Z"} |(ev/give got $) :clock clock))
  (is= (fire (- now (* 30 minute)) now) (ev/take got))
  (stop)
  (def again (sources/start-timer "tick" {:at "2026-11-25T09:00:00Z"} |(ev/give got $) :clock clock
                                  :last-fired-ms (- now (* 30 minute))))
  ((clock :set) (+ now minute))
  (again)
  (is= 0 (ev/count got)))

(deftest stop-ends-a-waiting-timer
  (def got (ev/chan 1))
  (def stop (sources/start-timer "tick" {:cron "@yearly"} |(ev/give got $)))
  (stop)
  (is= 0 (ev/count got)))

(report)
