# The daemon's scheduled jobs and heartbeats: the job store
# (src/cron/store.janet) over the runtime's agent store, its scheduler, and
# how a due job reaches its session.
#
# - Routing: a plain job is a follow-up task over its prompt; a heartbeat is
#   a task reading "[heartbeat: <schedule> run#<n>]" and its instruction,
#   steered to the front of the lane unless its delivery mode is follow_up.
#   A heartbeat waits while its session is busy by the deferral rule
#   (jobs/should-defer?). One fire waits for its task to settle (at most 15
#   minutes, else it counts as skipped), so a job never has two fires queued;
#   a failed task is a failed run, which the scheduler backs off.
# - Waking: a job due in a session the daemon does not hold open opens it
#   (under its lease) first. A job of a session that no longer exists
#   cancels that session's jobs. A session stopped on purpose has its jobs
#   cancelled (`stop-on-purpose`), so nothing wakes it.
# - Catch-up: the store's claim rule. A job whose time passed while no
#   daemon ran fires once at the next start, its next run counted from that
#   fire; a fire a dying daemon had claimed is released, not run again.
# - A session's armed jobs changing publishes agent/<id>/schedules.
# - The kernel's `event-define`/`event-list` host calls and the heartbeat
#   and schedule commands of the wire (`methods`, merged into the RPC's).

(import ../log :as log)
(import ../session :as session)
(import ../cron/jobs :as jobs)
(import ../cron/store :as store)
(import ../cron/heartbeats :as heartbeats)
(import ../cron/heartbeat_commands :as commands)
(import ../cron/scheduler :as scheduler)
(import ../cron/host :as host)
(import ./runtime :as runtime)
(import ./lanes :as lanes)
(import ./bus :as bus)
(import ../boot_import :as boot-import)

(defn heartbeat-text
  "The prompt a heartbeat's fire runs: its header, then its instruction."
  [job]
  (string "[heartbeat: " (string/replace-all "\n" " " (get-in job [:schedule :expression]))
          " run#" (job :runCount) "]\n\n" (job :prompt)))

(defn binding
  ```The job-store binding of saved session `id`, or nil when there is none;
  a sub-agent's jobs record their runtime kind "subagent" (schedules.rs
  `runtime_kind`).```
  [rt id]
  (when-let [rec (session/record (rt :store) id)]
    {:activeSessionId id :sessionId id :sessionFile (rec :locator) :cwd (rec :cwd)
     :runtimeKind (if (rec :subagentOf) "subagent" "top-level")}))

(defn- run-job [rt sch job]
  # The daemon's boot import, and the revival after it, run first
  # (src/boot_import.janet's gate).
  (boot-import/await (rt :boot-import) :done)
  (def id (job :activeSessionId))
  (def rec (session/record (rt :store) id))
  (cond
    (nil? rec)
    (do (store/cancel-jobs-for-session (sch :store) {:activeSessionId id} (jobs/now-ms))
      "skipped")
    # A sub-agent's job runs in it while its parent's family holds it (a
    # passive one is built for it); one whose parent is not open is never
    # woken as a session of its own (schedules.rs, `open_passive`).
    (and (rec :subagentOf) (nil? (get-in rt [:sessions id])) (nil? (get-in rt [:sessions (rec :subagentOf)])))
    "skipped"
    (do
      (def entry (or (get-in rt [:sessions id])
                     (runtime/open-session rt id (sch :open-opts))))
      (def lane (entry :lane))
      (if (jobs/should-defer? job {:streaming (truthy? (lane :running))
                                   :pending-work (not (empty? (lane :queue)))
                                   :unfinished-actions (length (lane :queue))})
        "skipped"
        (do
          (def task (if (jobs/heartbeat? job)
                      (runtime/prompt rt id (heartbeat-text job)
                                      (if (= (jobs/streaming-behavior (job :deliveryMode)) "steer") "steer" "follow-up"))
                      (runtime/prompt rt id (job :prompt) "follow-up")))
          (put (sch :fires) (job :id) [id (task :id)])
          (def done (defer (put (sch :fires) (job :id) nil)
                      (runtime/wait-task rt (task :id) (/ scheduler/fire-settle-timeout-ms 1000))))
          (case (done :status)
            "failed" (error (or (done :error) "the job's turn failed"))
            "done" nil
            "aborted" nil
            # The settle window expired: the fire did not run.
            "skipped"))))))

(defn withdraw-fire
  "Withdraw the queued task of heartbeat `job-id`'s fire, if one waits."
  [rt sch job-id]
  (when-let [[id task-id] (get-in sch [:fires job-id])]
    (when-let [e (get-in rt [:sessions id])] (lanes/withdraw (e :lane) task-id))))

(defn start
  ```Start the daemon's scheduled jobs over runtime `rt`: import a Rust
  release's <dir>/scheduled-jobs.json once, release fires a dead daemon left
  claimed, and arm the timer. :open-opts are the options a woken session is
  opened with (as runtime/revive's); :clock (fn [] ms) replaces the wall
  clock. Returns the state, also kept as (rt :schedules).```
  [rt &named open-opts clock]
  (def sch @{:fires @{} :open-opts (or open-opts {})})
  (def st (store/make-store (rt :store)
                            :on-change (fn [] (bus/publish (rt :bus) "runtime/schedules" {:changed true}))))
  (put sch :store st)
  (let [path (string (rt :dir) "/scheduled-jobs.json")
        mark "cron/imported-file"]
    (when (and (os/stat path) (not (log/get-key (rt :store) mark)))
      (store/import-file st path)
      (log/put-key (rt :store) mark true)))
  (put sch :scheduler (scheduler/make-scheduler st (merge {:run-job (fn [job] (run-job rt sch job))}
                                                          (if clock {:now clock} {}))))
  # A session whose armed jobs change (one added, cancelled, paused or run
  # to a new time) is told on agent/<id>/schedules {:active n}; what was
  # armed at the start is the baseline.
  (def armed @{})
  (defn armed-now []
    (def by @{})
    (each job (store/list-jobs st)
      (when (and (= (job :status) "active") (job :nextRunAt))
        (def id (job :activeSessionId))
        (unless (by id) (put by id @[]))
        (array/push (by id) [(job :id) (job :nextRunAt)])))
    (eachp [id jobs] by (sort jobs))
    by)
  (merge-into armed (armed-now))
  (store/on-jobs-change st (fn []
                             (def now (armed-now))
                             (each id (distinct (array/concat (keys now) (keys armed)))
                               (unless (deep= (now id) (armed id))
                                 (put armed id (now id))
                                 (bus/publish (rt :bus) (string "agent/" id "/schedules")
                                              {:active (length (get now id []))}
                                              :durable true :source "schedules")))))
  (store/on-change st (fn [] (scheduler/wake (sch :scheduler))))
  (put rt :schedules sch)
  (put rt :host-calls (fn [id call payload]
                        (def b (binding rt id))
                        (def r (if b (host/handle st b call payload ((or clock jobs/now-ms))) :unhandled))
                        (unless (= r :unhandled) (scheduler/wake (sch :scheduler)))
                        r))
  (scheduler/start (sch :scheduler))
  sch)

(defn stop "Stop the scheduler." [sch] (scheduler/stop (sch :scheduler)))

(defn stop-on-purpose
  ```Stop session `id` on purpose (session.stop: `prime-agent stop`, the
  agents view): it closes, and what it keeps of its scheduled jobs follows
  why (pa-core session/close.rs, its `rlmCloseReason` marker, `reason`):
  a stop (nil) cancels every job and heartbeat, so no due job wakes it
  again, in this daemon or the next; "replaced" (a child closed as its
  parent's session is replaced) cancels a sub-agent's model heartbeats and
  keeps its plain jobs (a root's are all kept); "shutdown" (a child closed
  as its parent's daemon goes down) keeps them all. A daemon's own stop
  keeps them.```
  [rt id &opt reason]
  (unless (index-of reason [nil "replaced" "shutdown"])
    (errorf "%j is no close reason of a stop (shutdown, replaced)" reason))
  (def subagent (get (session/record (rt :store) id) :subagentOf))
  (runtime/stop-session rt id)
  (def st (if-let [sch (rt :schedules)] (sch :store) (store/make-store (rt :store))))
  (case reason
    nil (store/cancel-jobs-for-session st {:activeSessionId id} (jobs/now-ms))
    "replaced" (when subagent (heartbeats/cancel-rlm-heartbeats-for-session st id (jobs/now-ms)))
    "shutdown" nil)
  true)

# ------------------------------------------------------------------
# The wire's commands

(defn- schedules-of [rt]
  (or (rt :schedules) (error "scheduled jobs need the prime-agent daemon")))

(defn- need [p k] (or (get p k) (errorf "missing parameter %s" k)))

(defn- session-binding [rt id]
  (or (binding rt id) (error commands/needs-a-session-file)))

(def methods
  "The wire's schedule and heartbeat methods: name -> (fn [rt conn params] result)."
  @{"schedules.list"
    (fn [rt conn p]
      (def all (store/list-jobs ((schedules-of rt) :store)))
      (if (p :id) (filter |(= ($ :activeSessionId) (p :id)) all) all))
    "schedule.add"
    (fn [rt conn p]
      (def sch (schedules-of rt))
      (def job (store/create (sch :store) (merge (session-binding rt (need p :id))
                                                 {:schedule (need p :schedule) :prompt (need p :prompt)
                                                  :label (p :label) :runtimeKind "top-level"})))
      (scheduler/wake (sch :scheduler))
      job)
    "schedule.cancel"
    (fn [rt conn p]
      (def sch (schedules-of rt))
      (def job (store/cancel (sch :store) (need p :job) (jobs/now-ms)))
      (or job (errorf "No scheduled job found: %s" (p :job))))
    "session.heartbeat"
    (fn [rt conn p] (commands/reply (heartbeats/get-heartbeat ((schedules-of rt) :store) (need p :id))))
    "session.set_heartbeat"
    (fn [rt conn p]
      (def st ((schedules-of rt) :store))
      (def id (need p :id))
      (def previous (heartbeats/get-heartbeat st id))
      (when previous (withdraw-fire rt (rt :schedules) (previous :id)))
      (commands/reply (heartbeats/create-heartbeat
                        st (commands/set-input (commands/parse-set p) (session-binding rt id) "top-level" previous))))
    "session.update_heartbeat"
    (fn [rt conn p]
      (def sch (schedules-of rt))
      (def id (need p :id))
      (def action (commands/update-action (p :action)))
      (def job (commands/apply-update (sch :store) id action (jobs/now-ms)))
      (when (and job (commands/withdraws-queued-fire? (commands/management-of-update action)))
        (withdraw-fire rt sch (job :id)))
      (commands/reply job))
    "session.manage_heartbeat"
    (fn [rt conn p]
      (def sch (schedules-of rt))
      (def action (commands/manage-action (p :action)))
      (def job (or (heartbeats/manage-heartbeat (sch :store) (need p :id) (need p :jobId) action (jobs/now-ms))
                   (error (commands/no-active-heartbeat (p :jobId)))))
      (when (commands/withdraws-queued-fire? action) (withdraw-fire rt sch (job :id)))
      (commands/reply job))})
