# The agents view's kernel activity on the daemon (pa-runtime's
# `daemon/handlers/kernel_activity.rs`, the checks and shapes of pa-core's
# `session_engine::kernel_activity` and `kernel::persistent_shells`):
#
#   session.kernel_bash {id}                 {:activities}: the open
#     session's cells and jobs (the Janet kernel's background work)
#   session.kernel_bash_tail {id activityId lines?}  {:id :tail}: the newest
#     `lines` (1 to 200, default 50) of one's output
#   session.kill_kernel_bash {id activityId}  {:id :killed}: stops it
#   persistent_shells                        {:activities}: every persistent
#     shell of the agent dir with its assigned :sessionId
#   persistent_shells.tail {shellId lines}   {:shellId :tail}
#   persistent_shells.kill {shellId}         {:shellId} once its group ended;
#     a shell is signalled only while its recorded leader identity proves it
#     (src/kernel/persistent_shells.janet), and its files are kept
#
# A session that is not open is not opened for them ("Kernel is not
# running").

(import ../kernel/worker :as worker)
(import ../kernel/persistent_shells :as shells)

(defn- kernel-of [rt p]
  (def id (or (p :id) (error "missing parameter id")))
  (def k (get-in rt [:sessions id :session :kernel]))
  (unless (and k (k :open)) (error "Kernel is not running"))
  k)

(defn- activity-id [p] (or (p :activityId) (error "activityId is required")))

(defn- home [rt] (string (rt :dir) "/persistent-shells"))

(def methods
  "The kernel activity methods."
  @{"session.kernel_bash" (fn [rt conn p] {:activities (worker/kernel-jobs (kernel-of rt p))})
    "session.kernel_bash_tail"
    (fn [rt conn p]
      (def k (kernel-of rt p))
      (def id (activity-id p))
      (def lines (get p :lines 50))
      (unless (and (int? lines) (<= 1 lines 200)) (error "lines must be between 1 and 200"))
      {:id id :tail (worker/kernel-job-tail k id lines)})
    "session.kill_kernel_bash"
    (fn [rt conn p]
      (def k (kernel-of rt p))
      (def id (activity-id p))
      (def running (find |(= ($ :id) id) (worker/kernel-jobs k)))
      (unless running (errorf "no job %s" id))
      (when (= (running :status) :running) (worker/kernel-cancel k id "killed from the agents view"))
      {:id id :killed (= (running :status) :running)})
    "persistent_shells" (fn [rt conn p] {:activities (shells/rows (home rt))})
    "persistent_shells.tail"
    (fn [rt conn p]
      (def shell (or (p :shellId) (error "shellId is required")))
      (def lines (p :lines))
      (unless (and (int? lines) (pos? lines)) (error "the `lines` argument must be a count"))
      {:shellId shell :tail (shells/tail (home rt) shell lines)})
    "persistent_shells.kill"
    (fn [rt conn p]
      (def shell (or (p :shellId) (error "shellId is required")))
      (shells/kill (home rt) shell)
      {:shellId shell})})
