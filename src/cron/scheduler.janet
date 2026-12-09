# The scheduler: a wake timer to the store's next run, a pass that claims
# what is due and runs it, and one dispatch lane per session.
#
# Hooks say how a claimed job runs:
#   {:run-job (fn [job] "skipped" | anything)   raises when the run failed
#    :now (fn [] ms)                             the clock (wall clock by default)
#    :on-error (fn [job message])                optional
#    :begin-dispatch (fn [dispatch] end-fn)}     optional; end-fn runs when it settles
# A pass runs at most once at a time. Each dispatch's outcome is recorded
# in the store (its claim released); a run that failed pushes the job's next
# run back, doubling from 2 minutes to at most an hour over consecutive
# failures, so a dead route is not re-fired at full cadence. A good run
# clears the streak (in memory: a restart starts fresh).

(import ./store :as store)
(import ./jobs :as jobs)

(def fire-settle-timeout-ms
  "How long a fire waits for its turn to settle before answering with a skip."
  (* 15 60 1000))

(def- backoff-base-ms 120000)
(def- backoff-cap-ms 3600000)
(def- max-timeout-s 2147483.647)

(defn failure-backoff-ms
  "The pause after `n` consecutive failed fires."
  [n]
  (min backoff-cap-ms (* backoff-base-ms (math/pow 2 (max 0 (dec n))))))

(defn make-scheduler
  "A scheduler over job store `st` with `hooks`."
  [st hooks]
  @{:store st :hooks (merge {:now jobs/now-ms :on-error (fn [_ _] nil) :begin-dispatch (fn [_] nil)} hooks)
    :running false :stopped true :started false :streaks @{} :wake (ev/chan 1)})

(defn- now [sch] (((sch :hooks) :now)))

(defn- run-dispatch [sch dispatch]
  (def st (sch :store))
  (def hooks (sch :hooks))
  (def end ((hooks :begin-dispatch) dispatch))
  (defer (when end (end))
    (def job (store/claimed-job st (get-in dispatch [:job :id])))
    (if (nil? job)
      (do (store/record-dispatch-result st (dispatch :id) :now (now sch) :outcome "skipped")
        "skipped")
      (do
        (def [ok r] (protect ((hooks :run-job) job)))
        (def err (unless ok (string r)))
        (when err ((hooks :on-error) job err))
        (def outcome (if (and ok (= r "skipped")) "skipped" "ran"))
        (store/record-dispatch-result st (dispatch :id) :now (now sch) :outcome outcome :error err)
        (def id (job :id))
        (cond
          err (let [n (inc (get (sch :streaks) id 0))]
                (put (sch :streaks) id n)
                (store/defer-next-run st id (+ (now sch) (failure-backoff-ms n))))
          (= outcome "ran") (put (sch :streaks) id nil))
        outcome))))

(defn run-due-at
  ```Run one pass for the jobs due at `at`: release dispatches a dead pass
  left, claim what is due, run each session's dispatches in order (sessions
  side by side) and wait for all. Returns how many ran (skips not counted);
  0 when the scheduler was stopped or a pass is already running.```
  [sch at]
  (if (or (and (sch :stopped) (sch :started)) (sch :running))
    0
    (do
      (put sch :running true)
      (defer (put sch :running false)
        (store/recover-interrupted (sch :store) at)
        (def claimed (store/claim-due (sch :store) at (now sch)))
        (def lanes @{})
        (each d claimed
          (def k (get-in d [:job :activeSessionId]))
          (unless (lanes k) (put lanes k @[]))
          (array/push (lanes k) d))
        (def results (ev/chan (length claimed)))
        (eachp [_ ds] lanes
          (ev/go (fn [] (each d ds (ev/give results (run-dispatch sch d)))) nil (ev/chan 1)))
        (var ran 0)
        (for _ 0 (length claimed)
          (unless (= (ev/take results) "skipped") (++ ran)))
        ran))))

(defn run-due "Run one pass now." [sch] (run-due-at sch (now sch)))

(defn- poke [sch] (unless (ev/full (sch :wake)) (ev/give (sch :wake) true)))

(defn- timer-loop [sch]
  (forever
    (when (sch :stopped) (break))
    (if-let [next (store/next-active-run-at (sch :store))]
      (let [delay (min max-timeout-s (max 0.001 (/ (- next (now sch)) 1000)))
            tick (ev/chan 1)
            ticker (ev/go (fn [] (ev/sleep delay) (ev/give tick true)) nil (ev/chan 1))
            # A stop cancels this fiber mid-select: its ticker goes too, so
            # no sleep outlives the scheduler and holds the event loop open.
            [_ ch] (defer (when (fiber/can-resume? ticker) (ev/cancel ticker "woken"))
                     (ev/select (sch :wake) tick))]
        # A wake re-reads the next run; only the timer's own expiry runs a pass.
        (when (and (= ch tick) (not (sch :stopped)))
          (try (run-due sch)
            ([err] (eprint "cron: a scheduler pass failed: " err)))))
      # Nothing to fire: park until a change wakes the timer.
      (ev/take (sch :wake)))))

(defn start
  "Start the timer; the first start releases dispatches a dead process left."
  [sch]
  (put sch :stopped false)
  (unless (sch :started)
    (put sch :started true)
    (store/recover-interrupted (sch :store) (now sch)))
  (unless (and (sch :timer) (fiber/can-resume? (sch :timer)))
    (put sch :timer (ev/go (fn [] (timer-loop sch)) nil (ev/chan 1))))
  sch)

(defn wake
  "Re-read the store's next run (after a change): a parked timer arms again."
  [sch]
  (unless (sch :stopped) (poke sch)))

(defn stop "Stop the timer." [sch]
  (put sch :stopped true)
  (when-let [t (sch :timer)] (when (fiber/can-resume? t) (ev/cancel t "scheduler stopped"))))
