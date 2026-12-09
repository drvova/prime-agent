# The kernel's scheduled jobs and heartbeats: `event-define` with :kind
# "schedule" or "heartbeat", and `event-list` of them. The daemon keeps them
# (src/cron/host.janet answers the host calls); a run without a daemon has
# no scheduler, and the calls raise.

(use ../dsl)

(def-tool event-define
  ```Define, or with :remove true remove, a timed prompt of this session's,
  labelled `name`.
  :kind "schedule": run :prompt as a new turn per :timer, exactly one of
  {:at "in 30m" | ISO time | seconds}, {:every "30m" | seconds} or
  {:cron "0 9 * * 1-5" | "@daily"} (UTC); a job already named `name` is
  cancelled first. At most 10 live jobs per session; a recurring one fires
  at most every 5 minutes.
  :kind "heartbeat": a recurring prompt of yours ({:every "5m"} by default)
  that creates or updates the heartbeat `name`; :delivery-mode "steer" (the
  default: into a busy turn) or "follow_up"; :status "pause" or "resume".
  Returns the job {:id :prompt :kind :schedule :status :next_run_at
  :last_run_at :run_count :label :last_error :created_at}.```
  {:effect :state}
  [name :string &named kind [:enum "schedule" "heartbeat"] prompt [:maybe :string] timer [:maybe :any]
   delivery-mode [:maybe [:enum "steer" "follow_up"]] status [:maybe [:enum "pause" "resume"]]
   remove [:boolean false]]
  (unless kind (error "event-define: give :kind \"schedule\" or \"heartbeat\""))
  (when (and remove (or prompt timer delivery-mode status))
    (error "event-define: :remove takes only :kind"))
  ((ctx :host-call) (string "cron." kind)
    {:name name :prompt prompt :timer timer :delivery-mode delivery-mode :status status :remove remove}))

(def-tool event-list
  ```This session's scheduled jobs (:kind "schedule", soonest first) or
  heartbeats (:kind "heartbeat": {:heartbeats [...]}), live ones unless
  :include-inactive.```
  {:effect :read}
  [&named kind [:enum "schedule" "heartbeat"] include-inactive [:boolean false]]
  (unless kind (error "event-list: give :kind \"schedule\" or \"heartbeat\""))
  ((ctx :host-call) "cron.list" {:kind kind :include-inactive include-inactive}))
