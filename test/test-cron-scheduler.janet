# The scheduler (ported from pa-core cron/scheduler.rs's tests).
(use ./harness)
(import ../src/log :as log)
(import ../src/cron/jobs :as jobs)
(import ../src/cron/store :as store)
(import ../src/cron/scheduler :as scheduler)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-sched-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh [] (store/make-store (log/open (string tmp "/s" (++ n) ".wal"))))

(def now 1700000000000)
(def janet-bin (dyn *executable*))
(def src (string (first (string/split "/test/" (os/realpath (dyn :current-file)))) "/src"))

(defn input [prompt sched at]
  {:activeSessionId "live-1" :sessionId "session-1" :sessionFile "/w/session.jsonl" :cwd "/w"
   :prompt prompt :schedule sched :now at})

(defn until
  "Wait until (probe) is truthy, checking every 10 ms; fail after `seconds`."
  [seconds what probe]
  (def deadline (+ (os/clock :monotonic) seconds))
  (var v (probe))
  (while (not v)
    (when (> (os/clock :monotonic) deadline) (errorf "timed out waiting for %s" what))
    (ev/sleep 0.01)
    (set v (probe)))
  v)

(defn counting [runs &opt outcome]
  {:run-job (fn [_] (++ (runs 0)) (or outcome "ran")) :now (fn [] now)})

(deftest wake-rearms-a-timer-for-a-job-created-after-start
  (def st (fresh))
  (def runs @[0])
  (def sch (scheduler/start (scheduler/make-scheduler st (counting runs))))
  # Created already due on the fixed clock, so the re-armed timer fires at once.
  (store/create st (input "tick" "in 1m" (- now 61000)))
  (scheduler/wake sch)
  (until 5 "the woken timer to fire" |(pos? (runs 0)))
  (scheduler/stop sch))

(deftest a-failing-dispatch-does-not-wedge-the-run-pass
  (def st (fresh))
  (store/create st (input "tick" "every 10m" (- now 600000)))
  (var fail-first true)
  (def runs @[0])
  (def sch (scheduler/make-scheduler st {:run-job (fn [_] (++ (runs 0))
                                                    (when fail-first (set fail-first false) (error "the first dispatch fails"))
                                                    "ran")
                                         :now (fn [] now)}))
  (is= 1 (scheduler/run-due sch))
  (is= "the first dispatch fails" ((first (store/read-jobs st)) :lastError))
  (store/create st (input "tock" "every 10m" (- now 600000)))
  (is (pos? (scheduler/run-due sch)) "the second pass ran"))

(deftest a-mutation-wake-during-an-in-flight-pass-does-not-wedge-the-flag
  (def st (fresh))
  (def gate (ev/chan))
  (def runs @[0])
  (var block true)
  (def sch (scheduler/make-scheduler st {:run-job (fn [_] (++ (runs 0))
                                                    (when block (set block false) (ev/take gate))
                                                    "ran")
                                         :now (fn [] now)}))
  (store/create st (input "tick" "in 1m" (- now 61000)))
  (scheduler/start sch)
  (until 5 "the first fire to start" |(= 1 (runs 0)))
  (store/create st (input "tock" "in 1m" (- now 61000)))
  (scheduler/wake sch)
  (scheduler/wake sch)
  (ev/give gate true)
  (until 5 "the later job to fire" |(>= (runs 0) 2))
  (scheduler/stop sch))

(deftest the-timer-parks-on-an-empty-store-and-re-arms-on-wake
  (def st (fresh))
  (def runs @[0])
  (def sch (scheduler/start (scheduler/make-scheduler st (counting runs))))
  (def job (store/create st (input "tick" "every 10m" now)))
  (store/cancel st (job :id) now)
  (scheduler/wake sch)
  (until 5 "the timer to park" |(nil? (store/next-active-run-at st)))
  (store/create st (input "tock" "in 1m" (- now 61000)))
  (scheduler/wake sch)
  (until 5 "the parked timer to fire the later job" |(pos? (runs 0)))
  (scheduler/stop sch))

(deftest a-stopped-scheduler-leaves-nothing-holding-the-process
  # A process whose scheduler armed a 10-minute timer and was stopped exits
  # on its own once its work is done (`timeout` reports 124 if it does not).
  (def code (string/format
              ```(array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])
              (def log (require "%s/log")) (def store (require "%s/cron/store"))
              (def scheduler (require "%s/cron/scheduler"))
              (def st ((get-in store ['make-store :value]) ((get-in log ['open :value]) "%s/exit.wal")))
              ((get-in store ['create :value]) st {:activeSessionId "a" :sessionId "a" :sessionFile "/w/a.jsonl" :cwd "/w"
                                                  :prompt "x" :schedule "every 10m" :now (math/floor (* 1000 (os/clock :realtime)))})
              (def sch ((get-in scheduler ['make-scheduler :value]) st {:run-job (fn [_] "ran")}))
              ((get-in scheduler ['start :value]) sch)
              (ev/sleep 0.05)
              ((get-in scheduler ['stop :value]) sch)```
              src src src tmp))
  (is= 0 (os/execute ["timeout" "20" janet-bin "-e" code] :p)))

(deftest claims-and-runs-due-jobs
  (def st (fresh))
  (store/create st (input "tick" "every 10m" now))
  (def runs @[0])
  (def sch (scheduler/make-scheduler st (counting runs)))
  (is= 0 (scheduler/run-due sch))
  (is= 0 (runs 0))
  (store/create st (input "tick2" "in 1m" (- now 61000)))
  (is= 1 (scheduler/run-due sch))
  (is= 1 (runs 0)))

(deftest skip-outcomes-are-recorded
  (def st (fresh))
  (store/create st (input "tick" "in 1m" (- now 60000)))
  (def runs @[0])
  (def sch (scheduler/make-scheduler st (counting runs "skipped")))
  # The skip still claimed the job, so no run is counted.
  (is= 0 (scheduler/run-due sch))
  (is= 1 (runs 0))
  (def job (first (store/read-jobs st)))
  (is= "completed" (job :status))
  (is (job :lastSkippedAt)))

(deftest a-lane-serializes-one-sessions-dispatches
  (def st (fresh))
  (store/create st (input "a" "in 1m" (- now 60000)))
  (store/create st (input "b" "in 1m" (- now 60000)))
  (var inside 0)
  (var most 0)
  (def sch (scheduler/make-scheduler st {:run-job (fn [_] (++ inside) (set most (max most inside))
                                                    (ev/sleep 0) (-- inside) "ran")
                                         :now (fn [] now)}))
  (is= 2 (scheduler/run-due sch))
  (is= 1 most))

(deftest failure-backoff-doubles-then-caps
  (is= @[120000 240000 480000 1920000 3600000 3600000]
       (map scheduler/failure-backoff-ms [1 2 3 5 6 60])))

(deftest consecutive-failures-back-off-the-next-run
  (def st (fresh))
  (def start now)
  (def job (store/create st (input "tick" "every 1m" start)))
  (def clock @[(+ start 61000)])
  (def failing @["model route gone"])
  (def sch (scheduler/make-scheduler st {:run-job (fn [_] (when (failing 0) (error (failing 0))) nil)
                                         :now (fn [] (clock 0))}))
  (defn next-run [] (jobs/instant ((find |(= ($ :id) (job :id)) (store/read-jobs st)) :nextRunAt)))
  # Failure 1: the schedule rolls to t1 + 60 s, the backoff raises it to t1 + 120 s.
  (def t1 (clock 0))
  (is= 1 (scheduler/run-due sch))
  (def j (first (store/read-jobs st)))
  (is= ["model route gone" 1] [(j :lastError) (j :runCount)])
  (is= (+ t1 (scheduler/failure-backoff-ms 1)) (next-run))
  # Failure 2: the pause doubles.
  (def t2 (+ t1 (scheduler/failure-backoff-ms 1) 1))
  (put clock 0 t2)
  (is= 1 (scheduler/run-due sch))
  (is= (+ t2 (scheduler/failure-backoff-ms 2)) (next-run))
  # A good run clears the streak: the next run goes back to the bare schedule.
  (def t3 (+ t2 (scheduler/failure-backoff-ms 2) 1))
  (put clock 0 t3)
  (put failing 0 nil)
  (is= 1 (scheduler/run-due sch))
  (is (nil? ((first (store/read-jobs st)) :lastError)))
  (is= (+ t3 60000) (next-run))
  # The failure after it restarts at the base pause.
  (def t4 (+ t3 60000 1))
  (put clock 0 t4)
  (put failing 0 "model route gone")
  (is= 1 (scheduler/run-due sch))
  (is= (+ t4 (scheduler/failure-backoff-ms 1)) (next-run)))

(report)
