# The schedule grammar and the scheduled jobs' schedules, heartbeat command
# and due rules (ported from pa-sources schedule/tests.rs and pa-core
# cron/mod.rs's tests and golden_tests.rs).
(use ./harness)
(import ../src/schedule :as schedule)
(import ../src/cron/jobs :as jobs)
(import ../src/std/json :as json)

(def minute 60000)
(def day (* 24 60 minute))
# 2026-11-25T09:30:00Z, a Wednesday.
(def now 1795599000000)
(def base 1700000000000)
(def here (let [f (dyn :current-file)] (string/slice f 0 (- (length f) (length "/test-schedule.janet")))))

(defn- cron [text] {:kind :cron :cron (schedule/parse-cron text)})

(deftest instants-read-iso-times-with-or-without-seconds-and-offsets
  (is= now (schedule/parse-instant "2026-11-25T09:30:00Z"))
  (is= now (schedule/parse-instant "2026-11-25t09:30:00z"))
  (is= (+ now 250) (schedule/parse-instant "2026-11-25T10:30:00.250+01:00"))
  (is= now (schedule/parse-instant "2026-11-25T04:30-05"))
  (is= now (schedule/parse-instant "2026-11-25T09:30"))
  (each refused ["2026-02-29T00:00:00Z" "2026-11-25 09:30:00" "1969-12-31T23:59:59Z"
                 "2026-11-25T09:30:00+0100" "2026-11-25T"]
    (is (nil? (schedule/parse-instant refused)) refused)))

(deftest durations-add-their-parts-in-the-units-allowed
  (is= (* 90 minute) (schedule/parse-duration "1h30m" :with-seconds))
  (is= (* 90 minute) (schedule/parse-duration "1 hour 30 minutes" :with-seconds))
  (is= 30000 (schedule/parse-duration "30 sec" :with-seconds))
  (is (nil? (schedule/parse-duration "30s" :from-minutes)))
  (each refused ["" "10" "5x" "m" "1H" "10m5" "99999999999999999999d"]
    (is (nil? (schedule/parse-duration refused :with-seconds)) refused)))

(deftest a-sentence-reads-in-every-at-and-cron-forms
  (defn parse [text] (schedule/parse text now 10000))
  (is= {:schedule {:kind :at :unix-ms (+ now (* 120 minute))} :expression "In 2 Hours"} (parse "'In 2 Hours'"))
  (is= {:schedule {:kind :every :interval-ms 30000} :expression "each 30s"} (parse "each 30s"))
  (def hourly (parse "@hourly"))
  (is= "0 * * * *" (hourly :expression))
  (is= :cron (get-in hourly [:schedule :kind]))
  (throws (parse "every 5s") "Recurring interval must be at least 10 seconds")
  (throws (parse "at 2026-11-25T09:30:00Z") "must be in the future")
  (throws (parse "in 30s"))
  (throws (parse "")))

(deftest cron-finds-the-next-and-latest-matching-minute
  (def weekday-mornings (cron "*/15 9-10 * * 1-5"))
  # Wednesday 09:30 -> 09:45; Friday 10:50 -> Monday 09:00.
  (is= (+ now (* 15 minute)) (schedule/next-after weekday-mornings now))
  (def friday-late (+ now (* 2 day) (* 80 minute)))
  (is= (- (+ now (* 5 day)) (* 30 minute)) (schedule/next-after weekday-mornings friday-late))
  # Missed from Wednesday 09:45 until Friday 10:50: the latest is Friday 10:45.
  (is= (- friday-late (* 5 minute)) (schedule/latest-due weekday-mornings (+ now (* 15 minute)) friday-late))
  # A weekday of 7 is Sunday: 2026-11-29.
  (is= (- (+ now (* 4 day)) (* 570 minute)) (schedule/next-after (cron "0 0 * * 7") now))
  # Friday the 13th more than a year away is still found.
  (def friday-13th (cron "0 0 13 * 5"))
  (def august (schedule/next-after friday-13th now))
  (is= (schedule/parse-instant "2027-08-13T00:00:00Z") august)
  (is= (schedule/parse-instant "2028-10-13T00:00:00Z") (schedule/next-after friday-13th august))
  (each refused ["0 0 30 2 *" "60 * * * *" "*/0 * * * *" "*/60 * * * *" "* * * *"]
    (throws (schedule/parse-cron refused)))
  (is= ((schedule/parse-cron "0 0 * * *") :day-minutes) ((schedule/parse-cron "@daily") :day-minutes)))

(defn- answer
  ```One expression's answer on one clock, as the Rust store's golden test
  words it: refused, or the schedule with its first run, the two runs after
  it, and the run after a claim one hour and a bit past the clock.```
  [expression clock]
  (def [ok r] (protect (jobs/parse-job-schedule expression clock)))
  (if (not ok)
    "refused"
    (let [[sched first] r
          runs @[(schedule/iso first)]]
      (var after first)
      (for _ 0 2
        (def [ok n] (protect (jobs/next-run-at sched after)))
        (cond (not ok) (array/push runs "error")
              (nil? n) (array/push runs "-")
              (do (array/push runs (schedule/iso n)) (set after n))))
      (def [cok c] (protect (jobs/next-run-at sched (+ clock 3601234))))
      (string/format "%s %j %s runs=%s claimed=%s"
                     ({"once" "Once" "interval" "Interval" "cron" "Cron"} (sched :kind))
                     (sched :expression)
                     (if (sched :intervalMs) (string/format "Some(%d)" (sched :intervalMs)) "None")
                     (string/join runs ",")
                     (cond (not cok) "error" (nil? c) "-" (schedule/iso c))))))

(deftest the-store-answers-every-form-as-recorded
  (def rows (filter |(not (empty? $)) (string/split "\n" (slurp (string here "/fixtures/cron/schedule-golden.jsonl")))))
  (is= 192 (length rows))
  (each line rows
    (def [expression clock expected] (json/decode line))
    (is= expected (answer expression clock))))

(deftest parse-one-shot-and-interval-schedules
  (def [s n] (jobs/parse-job-schedule "in 10m" base))
  (is= ["once" (+ base 600000)] [(s :kind) n])
  (is= (+ base 7200000) ((jobs/parse-job-schedule "IN 2H" base) 1))
  (def [s n] (jobs/parse-job-schedule "each 30s" base))
  (is= ["interval" 30000 (+ base 30000)] [(s :kind) (s :intervalMs) n])
  (throws (jobs/parse-job-schedule "every 5s" base) "at least 10 seconds")
  (throws (jobs/parse-job-schedule "" base))
  (is= 4102444800000 ((jobs/parse-job-schedule "at 2100-01-01T00:00:00Z" base) 1))
  (throws (jobs/parse-job-schedule "at 1999-01-01T00:00:00Z" base))
  (is= "in 10m" (((jobs/parse-job-schedule "'in 10m'" base) 0) :expression)))

(deftest next-run-rollover
  (def [_ next] (jobs/parse-job-schedule "@daily" base))
  (is= (+ next day) (jobs/next-run-at {:kind "cron" :expression "0 0 * * *"} next))
  (is= (+ base 600000) (jobs/next-run-at {:kind "interval" :expression "every 10m" :intervalMs 600000} base))
  (is (nil? (jobs/next-run-at {:kind "once" :expression "in 10m"} base))))

(deftest heartbeat-command-parsing
  (each [input action] [["status" :status] ["/heartbeat" :status] ["/heartbeat status" :status]
                        ["/heartbeat pause" :pause] ["/heartbeat resume" :resume] ["/heartbeat stop" :clear]]
    (is= {:action action} (jobs/parse-heartbeat-command input)))
  (is= {:action :set :schedule "every 5m" :instruction "check the build"}
       (jobs/parse-heartbeat-command "/heartbeat check the build"))
  (is= {:action :set :schedule "every 10m" :instruction "keep going"}
       (jobs/parse-heartbeat-command "/heartbeat --every 10m keep going"))
  (is= {:action :set :schedule "every 15 m" :instruction "watch things"}
       (jobs/parse-heartbeat-command "/heartbeat --every=\"15 m\" watch things"))
  (is= {:action :set :schedule "every 2h" :instruction "sweep logs"}
       (jobs/parse-heartbeat-command "/heartbeat every 2h sweep logs"))
  (is= "steer" ((jobs/parse-heartbeat-command "/heartbeat --steer --every 5m ping") :delivery-mode))
  (is= "follow_up" ((jobs/parse-heartbeat-command "/heartbeat --every 5m ping --follow-up") :delivery-mode))
  (is= "steer" ((jobs/parse-heartbeat-command "/heartbeat --deliver=steer --every 5m ping") :delivery-mode))
  (is= "follow_up" ((jobs/parse-heartbeat-command "/heartbeat --deliver follow_up --every 5m ping") :delivery-mode))
  (throws (jobs/parse-heartbeat-command "/heartbeat --every 10m") "Usage: /heartbeat"))

(defn- job [source mode]
  {:id "j1" :status "active" :source source :runtimeKind "top-level" :deliveryMode mode
   :activeSessionId "active" :sessionId "session" :sessionFile "/s/file.jsonl" :cwd "/w"
   :schedule {:kind "interval" :expression "every 5m" :intervalMs 300000}
   :createdAt "" :updatedAt "" :nextRunAt "2000-01-01T00:00:00Z" :runCount 0 :prompt "ping"})

(deftest heartbeat-deferral-rules
  (is (not (jobs/should-defer? (job "cron" nil) {:streaming true})))
  (is (not (jobs/should-defer? (job "heartbeat" "steer") {:streaming true})))
  (is (jobs/should-defer? (job "heartbeat" "follow_up") {:streaming true}))
  (is (jobs/should-defer? (job "heartbeat" "steer") {:compacting true :streaming true}))
  (is (jobs/should-defer? (job "rlm_heartbeat" nil) {:unfinished-actions 2}))
  (is (not (jobs/should-defer? (job "heartbeat" nil) {}))))

(deftest due-jobs-and-formatting
  (def j (merge (job "cron" nil) {:label "sweep" :runCount 3 :prompt "keep   working" :lastError "boom"}))
  (is (jobs/due? j 946684800001))
  (is (not (jobs/due? j 946684799999)))
  (is (not (jobs/due? (merge j {:status "paused"}) 946684800001)))
  (def formatted (jobs/format-job j))
  (is (string/has-prefix? "j1 active label=\"sweep\" next=2000-01-01T00:00:00Z" formatted))
  (is (string/find "runs=3 schedule=\"every 5m\" prompt=\"keep working\" error=boom" formatted)))

(report)
