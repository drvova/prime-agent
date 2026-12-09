# The heartbeat commands as the daemon answers them (`session.heartbeat`,
# `session.set_heartbeat`, `session.update_heartbeat` and
# `session.manage_heartbeat`) over the job store:
# - a set replaces the session's heartbeat, keeping the previous one's
#   delivery mode unless the command names one;
# - an update pauses, resumes, or (any other action) clears it;
# - a manage pauses, stops, or (any other action) resumes a heartbeat by id;
# - every change but a resume withdraws the heartbeat's queued fire;
# - each command answers {:heartbeat job-or-nil}.

(import ./jobs :as jobs)
(import ./heartbeats :as heartbeats)

(def needs-a-session-file "The refusal of a heartbeat on a session that keeps no transcript."
  "Heartbeats require a persisted session file")

(defn no-active-heartbeat
  "A manage's refusal of a job the session has no live heartbeat for."
  [job-id]
  (string "No active heartbeat found: " job-id))

(defn parse-set
  ```Read a set's {:schedule :prompt :deliveryMode}: {:schedule-text :prompt
  :delivery-mode}, the schedule normalized (a bare duration reads `every
  <duration>`). Raises on a delivery mode other than steer or follow_up.```
  [args]
  {:delivery-mode (jobs/normalize-delivery-mode (args :deliveryMode))
   :schedule-text (jobs/normalize-heartbeat-schedule (args :schedule))
   :prompt (get args :prompt "")})

(defn set-input
  ```The replacement heartbeat's store input for the session `binding`
  ({:activeSessionId :sessionId :sessionFile :cwd}) names, `previous` its
  live heartbeat: the previous delivery mode is kept unless the set names one.```
  [cmd binding runtime-kind previous]
  (merge binding {:runtimeKind runtime-kind :schedule (cmd :schedule-text) :prompt (cmd :prompt)
                  :deliveryMode (or (cmd :delivery-mode) (get previous :deliveryMode))}))

(defn update-action
  "An update's action: :pause, :resume, or :clear for any other."
  [action]
  (case action "pause" :pause "resume" :resume :clear))

(defn apply-update
  "Apply an update action to session's heartbeat; the job changed, or nil when it has none."
  [st sid action now]
  (case action
    :pause (heartbeats/pause-heartbeat st sid now)
    :resume (heartbeats/resume-heartbeat st sid now)
    :clear (heartbeats/clear-heartbeat st sid now)))

(defn management-of-update "An update action as a manage names it." [action]
  (case action :pause :pause :resume :resume :clear :stop))

(defn manage-action
  "A manage's action: :pause, :stop, or :resume for any other."
  [action]
  (case action "pause" :pause "stop" :stop :resume))

(defn withdraws-queued-fire?
  "Whether a change by `action` (as a manage names it) withdraws the heartbeat's queued fire."
  [action]
  (not= action :resume))

(defn reply "A heartbeat command's reply: {:heartbeat job}, :null (JSON null) for none." [job]
  {:heartbeat (or job :null)})
