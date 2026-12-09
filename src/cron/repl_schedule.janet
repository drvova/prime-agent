# Jobs a session's kernel schedules (`event-define ... :kind "schedule"`):
# ordinary jobs, fired as a prompt on the follow-up lane and listed by
# `prime-agent schedule list`, tagged with their own source so a session
# lists and cancels only the jobs it created, never the user's.

(import ./jobs :as jobs)
(import ./store :as store)

(def source "The source every kernel-scheduled job carries." "repl_schedule")
(def max-per-session "Live kernel-scheduled jobs one session may hold." 10)
(def min-interval-ms "The shortest gap a recurring kernel-scheduled job may fire at." (* 5 60 1000))
(def- gap-samples 64)

(defn- owned-by? [job sid] (and (= (job :activeSessionId) sid) (= (job :source) source)))

(defn list-schedules
  "Session's kernel-scheduled jobs (live ones unless `all`), soonest first."
  [st sid &opt all]
  (sort (filter |(and (owned-by? $ sid) (or all (jobs/live? $))) (store/read-jobs st))
        |(store/compare-iso ($0 :nextRunAt) ($1 :nextRunAt))))

(defn create-schedule
  ```Create a kernel-scheduled job for `input`'s session. `when` is [:at text]
  (an ISO time or `in 30m`), [:every text] (`30m`, `every 2h`) or [:cron
  text]. Raises when the schedule is not of that kind, fires more often than
  every 5 minutes, or the session holds the maximum of live jobs.```
  [st input when]
  (def now (or (input :now) (jobs/now-ms)))
  (def [form raw] when)
  (def text (string/trim raw))
  (def lower (string/ascii-lower text))
  (def [schedule-text kind]
    (case form
      :at [(if (string/has-prefix? "in " lower) text (string "at " text)) "once"]
      :every [(if (or (string/has-prefix? "every " lower) (string/has-prefix? "each " lower)) text (string "every " text))
              "interval"]
      :cron [text "cron"]))
  (def [sched first-run] (jobs/parse-job-schedule schedule-text now))
  (unless (= (sched :kind) kind)
    (errorf "schedule %j is not %s" schedule-text
            ({"once" "a one-shot time (an ISO-8601 time or `in 30m`)"
              "interval" "an interval (`30m`, `2h`, `1d`)"
              "cron" "a five-field cron expression"} kind)))
  (def live (length (filter |(and (owned-by? $ (input :activeSessionId)) (jobs/live? $)) (store/read-jobs st))))
  (when (>= live max-per-session)
    (errorf "this session already has %d scheduled jobs (the maximum is %d); cancel one with (event-define name :kind \"schedule\" :remove true) first" live max-per-session))
  (var previous first-run)
  (var shortest math/inf)
  (prompt :sampled
    (for _ 0 gap-samples
      (def next (or (jobs/next-run-at sched previous) (return :sampled nil)))
      (set shortest (min shortest (- next previous)))
      (set previous next)))
  (when (< shortest min-interval-ms)
    (errorf "a recurring schedule must fire at most every %d minutes" (div min-interval-ms 60000)))
  (def job (store/add-job st (store/new-job (store/amend input :source source :deliveryMode nil)
                                            [sched first-run] now "Cron job prompt cannot be empty")))
  # Plain jobs are outside the heartbeat signature a write compares, so the
  # catalog's listeners hear this change here.
  (store/notify st)
  job)

(defn cancel-schedule
  ```Cancel one of session's kernel-scheduled jobs; nil when it owns no such job
  (another session's and the user's answer the same), and a finished one
  comes back unchanged.```
  [st sid id now]
  (def job (find |(and (= ($ :id) id) (owned-by? $ sid)) (store/read-jobs st)))
  (cond
    (nil? job) nil
    (not (jobs/live? job)) job
    (let [c (store/cancel st id now)]
      (store/notify st)
      c)))
