# The kernel's scheduled jobs and heartbeats, as host calls the daemon
# answers against the job store for the session `binding` names
# ({:activeSessionId :sessionId :sessionFile :cwd :runtimeKind}, the last
# "subagent" for a sub-agent's session, "top-level" when absent):
#   cron.schedule  {:name :prompt :timer :remove}   a job of this session's, by label
#   cron.heartbeat {:name :prompt :timer :delivery-mode :status :remove}
#   cron.list      {:kind "schedule"|"heartbeat" :include-inactive}
# A job is shown as {:id :prompt :kind :schedule :status :next_run_at
# :last_run_at :run_count :label :last_error :created_at}, a heartbeat also
# with :delivery_mode.

(import ../schedule :as schedule)
(import ./jobs :as jobs)
(import ./heartbeats :as heartbeats)
(import ./repl_schedule :as repl)

(defn view
  "A job as the kernel shows it."
  [job]
  {:id (job :id) :prompt (job :prompt) :kind (get-in job [:schedule :kind])
   :schedule (get-in job [:schedule :expression]) :status (job :status)
   :next_run_at (job :nextRunAt) :last_run_at (job :lastRunAt) :run_count (job :runCount)
   :label (job :label) :last_error (job :lastError) :created_at (job :createdAt)
   :delivery_mode (when (jobs/heartbeat? job) (job :deliveryMode))})

(defn- timer-form
  "The one timer form a call names: [:at text] [:every text] or [:cron text]."
  [timer now]
  (def given (filter |(get timer $) [:at :every :cron]))
  (unless (and (= 1 (length given)) (= (length (keys timer)) 1))
    (error "timer: give exactly one of :at, :every or :cron"))
  (def form (first given))
  (def v (timer form))
  (cond
    (string? v) [form v]
    (and (number? v) (pos? v) (= form :at)) [:at (schedule/iso (+ now (math/floor (* 1000 v))))]
    (and (number? v) (pos? v) (= form :every)) [:every (string (math/floor v) "s")]
    (errorf "timer: %v is a text%s" form (if (= form :cron) "" " or a positive number of seconds"))))

(defn- named [js name]
  (find |(and (jobs/live? $) (or (= ($ :id) name) (= ($ :label) name))) js))

(defn- schedule-call [st binding p now]
  (def sid (binding :activeSessionId))
  (def mine (repl/list-schedules st sid))
  (if (p :remove)
    (let [job (or (named mine (p :name)) (errorf "no scheduled job %s in this session" (p :name)))]
      (view (repl/cancel-schedule st sid (job :id) now)))
    (do
      (def [form text] (timer-form (or (p :timer) (error "a scheduled job needs :timer")) now))
      (when-let [old (named mine (p :name))] (repl/cancel-schedule st sid (old :id) now))
      (view (repl/create-schedule st (merge binding {:label (p :name) :prompt (p :prompt) :now now
                                                     :runtimeKind (get binding :runtimeKind "top-level")})
                                  [form text])))))

(defn- heartbeat-call [st binding p now]
  (def sid (binding :activeSessionId))
  (def existing (named (heartbeats/list-rlm-heartbeats st sid) (p :name)))
  (def schedule-text (when-let [t (p :timer)]
                       (def [form text] (timer-form t now))
                       (unless (= form :every) (error "a heartbeat's timer is :every"))
                       (jobs/normalize-heartbeat-schedule text)))
  (def delivery (jobs/normalize-delivery-mode (p :delivery-mode)))
  (def status (case (p :status) nil nil "pause" :pause "resume" :resume
                (error "a heartbeat's :status is \"pause\" or \"resume\"")))
  (cond
    (p :remove)
    (view (heartbeats/delete-rlm-heartbeat st sid (get (or existing (errorf "no heartbeat %s in this session" (p :name))) :id)
                                           now))
    existing
    (view (heartbeats/update-rlm-heartbeat st sid (existing :id)
                                           {:prompt (p :prompt) :schedule schedule-text :deliveryMode delivery
                                            :status status :now now}))
    (let [job (heartbeats/create-rlm-heartbeat
                st (merge binding {:label (p :name) :prompt (p :prompt) :now now
                                   :runtimeKind (get binding :runtimeKind "top-level")
                                   :schedule (or schedule-text jobs/default-heartbeat-schedule)
                                   :deliveryMode delivery}))]
      (view (if (= status :pause)
              (heartbeats/update-rlm-heartbeat st sid (job :id) {:status :pause :now now})
              job)))))

(defn handle
  "Answer a kernel host call for the session `binding` names, or :unhandled."
  [st binding call payload &opt now]
  (def now (or now (jobs/now-ms)))
  (case call
    "cron.schedule" (schedule-call st binding payload now)
    "cron.heartbeat" (heartbeat-call st binding payload now)
    "cron.list" (let [sid (binding :activeSessionId)
                      all (payload :include-inactive)]
                  (case (payload :kind)
                    "heartbeat" {:heartbeats (map view (heartbeats/list-rlm-heartbeats st sid all))}
                    (map view (repl/list-schedules st sid all))))
    :unhandled))
