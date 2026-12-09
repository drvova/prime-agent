# Heartbeats in the job store: a session's one `/heartbeat` (source
# "heartbeat": create replaces it, pause, resume, clear, and the management
# actions on a job by id), and the model's own heartbeats (source
# "rlm_heartbeat", several per session: create, update, delete, and their
# cancellation when the session ends). Both are recurring by rule.

(import ../schedule :as schedule)
(import ./jobs :as jobs)
(import ./store :as store)

(defn- latest [js]
  (last (sort-by |(or (jobs/instant ($ :updatedAt)) 0) (array/slice js))))

(defn get-heartbeat
  "Session `sid`'s live /heartbeat (the latest updated), or nil."
  [st sid]
  (latest (filter |(and (= ($ :activeSessionId) sid) (= ($ :source) "heartbeat") (jobs/live? $))
                  (store/read-jobs st))))

(defn latest-heartbeat
  "Session `sid`'s latest /heartbeat whatever its status, or nil."
  [st sid]
  (latest (filter |(and (= ($ :activeSessionId) sid) (= ($ :source) "heartbeat")) (store/read-jobs st))))

(defn- recurring-schedule [text now refusal]
  (def parsed (jobs/parse-job-schedule text now))
  (when (= (get-in parsed [0 :kind]) "once") (error refusal))
  parsed)

(defn create-heartbeat
  ```Create session's /heartbeat from `input` (as store/new-job's), cancelling
  its live one first; the delivery mode defaults to steer. Raises when the
  schedule is not recurring or the instruction is blank.```
  [st input]
  (def now (or (input :now) (jobs/now-ms)))
  (def parsed (recurring-schedule (or (input :schedule) "") now "Heartbeat schedule must be recurring"))
  (def job (store/new-job (store/amend input :source "heartbeat"
                                              :deliveryMode (or (input :deliveryMode) jobs/default-heartbeat-delivery-mode))
                          parsed now "Heartbeat instruction cannot be empty"))
  (store/mutate st (fn [s]
                     (eachp [i j] (s :jobs)
                       (when (and (= (j :activeSessionId) (input :activeSessionId)) (= (j :source) "heartbeat")
                                  (jobs/live? j))
                         (put (s :jobs) i (store/amend j :status "cancelled" :nextRunAt nil
                                                          :updatedAt (schedule/iso now)))))
                     (array/push (s :jobs) job)
                     job)))

(defn- change-heartbeat [st sid & changes]
  (when-let [current (get-heartbeat st sid)]
    (first (store/update-jobs st |(when (= ($ :id) (current :id)) (store/amend $ ;changes))))))

(defn pause-heartbeat "Pause session's /heartbeat; returns it, or nil when it has none." [st sid now]
  (change-heartbeat st sid :status "paused" :nextRunAt nil :updatedAt (schedule/iso now)))

(defn resume-heartbeat
  "Resume session's /heartbeat, its next run counted from `now`; returns it, or nil."
  [st sid now]
  (when-let [current (get-heartbeat st sid)]
    (def next (or (jobs/next-run-at (current :schedule) now) (error "Heartbeat schedule must be recurring")))
    (change-heartbeat st sid :status "active" :nextRunAt (schedule/iso next) :updatedAt (schedule/iso now))))

(defn clear-heartbeat "Cancel session's /heartbeat; returns it, or nil." [st sid now]
  (change-heartbeat st sid :status "cancelled" :nextRunAt nil :updatedAt (schedule/iso now)))

(defn manage-heartbeat
  ```Apply `action` (:pause, :stop or :resume) to the heartbeat `id` of
  session `sid` (the user's or the model's); a finished one is left alone.
  Returns the job changed, or nil when there is none.```
  [st sid id action now]
  (def now-iso (schedule/iso now))
  (def job (find |(and (= ($ :id) id) (= ($ :activeSessionId) sid) (jobs/heartbeat? $) (jobs/live? $))
                 (store/read-jobs st)))
  (when job
    (def changes (case action
                   :pause [:status "paused" :nextRunAt nil]
                   :stop [:status "cancelled" :nextRunAt nil]
                   :resume [:status "active"
                            :nextRunAt (schedule/iso (or (jobs/next-run-at (job :schedule) now)
                                                         (error "Heartbeat schedule must be recurring")))]))
    (first (store/update-jobs st |(when (= ($ :id) id) (store/amend $ ;changes :updatedAt now-iso))))))

# ------------------------------------------------------------------
# The model's heartbeats

(defn- rlm-of? [job sid] (and (= (job :activeSessionId) sid) (= (job :source) "rlm_heartbeat")))

(defn list-rlm-heartbeats
  "Session's own heartbeats (live ones unless `include-inactive`), soonest first."
  [st sid &opt include-inactive]
  (sort (filter |(and (rlm-of? $ sid) (or include-inactive (jobs/live? $))) (store/read-jobs st))
        |(store/compare-iso ($0 :nextRunAt) ($1 :nextRunAt))))

(defn create-rlm-heartbeat
  "Create one of the model's heartbeats from `input`; raises when not recurring or blank."
  [st input]
  (def now (or (input :now) (jobs/now-ms)))
  (def parsed (recurring-schedule (or (input :schedule) "") now "RLM heartbeat schedule must be recurring"))
  (store/add-job st (store/new-job (store/amend input :source "rlm_heartbeat"
                                                      :deliveryMode (or (input :deliveryMode)
                                                                        jobs/default-heartbeat-delivery-mode))
                                   parsed now "RLM heartbeat instruction cannot be empty")))

(defn update-rlm-heartbeat
  ```Update one of session's heartbeats by `changes` ({:label :prompt
  :schedule :status :pause|:resume :deliveryMode :now}). Returns the job, or
  nil when the session has no such heartbeat; raises when one exists but the
  update is refused (a blank instruction, a schedule that is not recurring,
  or a finished heartbeat).```
  [st sid id changes]
  (def now (or (changes :now) (jobs/now-ms)))
  (def job (find |(and (= ($ :id) id) (rlm-of? $ sid)) (store/read-jobs st)))
  (when job
    (def refused "RLM heartbeat update rejected (empty instruction or non-recurring schedule)")
    (unless (jobs/live? job) (error refused))
    (def next @[:updatedAt (schedule/iso now)])
    (when (changes :label) (array/push next :label (let [t (string/trim (changes :label))] (unless (empty? t) t))))
    (when (changes :deliveryMode) (array/push next :deliveryMode (changes :deliveryMode)))
    (when (changes :prompt)
      (def p (string/trim (changes :prompt)))
      (when (empty? p) (error refused))
      (array/push next :prompt p))
    (var sched (job :schedule))
    (var status (job :status))
    (when (changes :schedule)
      (def [ok parsed] (protect (jobs/parse-job-schedule (changes :schedule) now)))
      (unless (and ok (not= (get-in parsed [0 :kind]) "once")) (error refused))
      (set sched (parsed 0))
      (array/push next :schedule sched)
      (array/push next :nextRunAt (unless (= status "paused") (schedule/iso (parsed 1)))))
    (case (changes :status)
      :pause (do (array/push next :status "paused") (array/push next :nextRunAt nil))
      :resume (do (array/push next :status "active") (array/push next :nextRunAt (jobs/next-run-iso sched now))))
    (first (store/update-jobs st |(when (= ($ :id) id) (store/amend $ ;next))))))

(defn delete-rlm-heartbeat "Cancel one of session's heartbeats; returns it, or nil." [st sid id now]
  (first (store/update-jobs st |(when (and (= ($ :id) id) (rlm-of? $ sid))
                                  (store/amend $ :status "cancelled" :nextRunAt nil :updatedAt (schedule/iso now))))))

(defn cancel-rlm-heartbeats-for-session "Cancel every live heartbeat of the model's in session; returns them." [st sid now]
  (store/update-jobs st |(when (and (rlm-of? $ sid) (jobs/live? $))
                           (store/amend $ :status "cancelled" :nextRunAt nil :updatedAt (schedule/iso now)))))
