# The runtime: the sessions one process holds, their lanes, and the bus.
#
# The daemon, the stdio RPC mode and the ACP mode all drive a runtime; it
# owns the agent store (one writer), runs each session's turns on its lane,
# and publishes what happens:
#   agent/<id>/stream   live: {:type "text" :delta} {:type "call" :id :code} {:type "result" ...}
#   agent/<id>/tasks    durable: each task status change
#   runtime/sessions    durable: session created / stopped
# A client's launch environment becomes the session scope's environment; it
# is held in memory only, never stored.

(import ../log :as log)
(import ../session :as session)
(import ../telemetry :as tm)
(import ./bus :as bus)
(import ./lanes :as lanes)
(import ../kernel/worker :as worker)
(import ../settings :as settings)
(import ../ai/models :as models)

(tm/defevent session-created {:model :string :revived :boolean})
(tm/defevent turn-finished {:steps :number :stop :string})

(defn make-runtime
  ```A runtime over the agent dir `dir`. Options: :telemetry-sink (fn [batch]);
  telemetry is off when the launch environment sets DO_NOT_TRACK.```
  [dir &named telemetry-sink launch-env]
  (unless (os/stat dir) (os/mkdir dir))
  (def store (log/open (string dir "/agent.wal")))
  (def env (or launch-env {}))
  # The live catalog refreshes in the background; nothing waits on it.
  (when-let [url (get (settings/load dir) :catalogUrl)]
    (ev/go (fn [] (try (models/refresh url env) ([_] nil))) nil (ev/chan 1)))
  @{:dir dir :store store :bus (bus/make-bus store) :sessions @{}
    :telemetry (tm/emitter (or telemetry-sink (fn [_] nil))
                           :disabled (truthy? (get env "DO_NOT_TRACK")))})

(defn- stream-topic [id] (string "agent/" id "/stream"))

(defn- event->wire [e]
  (case (e :type)
    :text {:type "text" :delta (e :delta)}
    :call {:type "call" :id (e :id) :code (e :code)}
    :result {:type "result" :id (e :id) :status (string (get-in e [:result :status]))
             :value (get-in e [:result :value]) :error (get-in e [:result :error])
             :output (get-in e [:result :output])}
    :notify {:type "notify" :text (e :text)}
    :compaction {:type "compaction" :phase (string (e :phase)) :replaced (e :replaced)}
    {:type (string (e :type))}))

(defn open-session
  ```Open (or create) session `id` in the runtime. Options: :cwd :model
  :env (the client's launch environment) :script (faux turns) :create.```
  [rt id opts]
  (when (get-in rt [:sessions id]) (break (get-in rt [:sessions id])))
  (def store (rt :store))
  (def revived (not (nil? (session/record store id))))
  (def s (session/open store id
                       (merge opts {:dir (rt :dir)
                                    :on-event |(bus/publish (rt :bus) (stream-topic id) (event->wire $))})))
  (def runner
    (fn [task]
      (def r (session/turn store s (task :text)))
      (tm/emit (rt :telemetry) turn-finished {:steps (r :steps) :stop (string (r :stop))})
      (bus/publish (rt :bus) (stream-topic id) {:type "turn_end" :text (r :text) :stop (string (r :stop))})
      {:text (r :text) :stop (string (r :stop)) :steps (r :steps)}))
  (def lane (lanes/make-lane store id runner
                             |(bus/publish (rt :bus) (string "agent/" id "/tasks") $ :durable true)))
  (lanes/start lane)
  (def entry @{:id id :session s :lane lane})
  (put (rt :sessions) id entry)
  (tm/emit (rt :telemetry) session-created {:model (s :model-id) :revived revived})
  (bus/publish (rt :bus) "runtime/sessions" {:event "opened" :id id} :durable true)
  entry)

(defn- entry-of [rt id]
  (or (get-in rt [:sessions id]) (errorf "no open session %s" id)))

(defn prompt
  "Queue a prompt (kind \"prompt\", \"follow-up\" or \"steer\"); returns the task."
  [rt id text &opt kind]
  (lanes/submit ((entry-of rt id) :lane) (or kind "prompt") text))

(defn abort
  "Abort the running turn (its cells too) and park the session's lane."
  [rt id]
  (def e (entry-of rt id))
  (def t (lanes/abort (e :lane)))
  (worker/kernel-cancel-all (get-in e [:session :kernel]))
  t)

(defn resume "Unpark a session's lane." [rt id] (lanes/resume ((entry-of rt id) :lane)) true)

(defn messages
  "A session's conversation as wire data."
  [rt id]
  (map |(merge $ {:role (string ($ :role))}) (get-in (entry-of rt id) [:session :messages])))

(defn task "A task's stored record." [rt task-id] (log/get-key (rt :store) (string "task/" task-id)))

(defn wait-task
  "Wait (polling the store) until a task settles or `timeout` seconds pass."
  [rt task-id &opt timeout]
  (def deadline (+ (os/clock :monotonic) (or timeout 600)))
  (var t (task rt task-id))
  (while (and t (index-of (t :status) ["queued" "running"]) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.02)
    (set t (task rt task-id)))
  t)

(defn list-sessions
  "Saved sessions, with whether this runtime holds each open."
  [rt]
  (map |(merge $ {:open (truthy? (get-in rt [:sessions ($ :id)]))}) (session/list-sessions (rt :store))))

(defn stop-session
  "Close a session: abort its turn, end its kernel, release its lease."
  [rt id]
  (when-let [e (get-in rt [:sessions id])]
    (lanes/stop (e :lane))
    (session/close (e :session))
    (put (rt :sessions) id nil)
    (bus/publish (rt :bus) "runtime/sessions" {:event "stopped" :id id} :durable true))
  true)

(defn revive
  ```Reopen every session with work a previous process left unfinished and
  queue that work again (as the same tasks). Returns the revived ids.```
  [rt &opt opts]
  (def ids @[])
  (each rec (session/list-sessions (rt :store))
    (def work (lanes/pending (rt :store) (rec :id)))
    (unless (empty? work)
      (def e (open-session rt (rec :id) (or opts {})))
      (each t work
        (lanes/submit (e :lane) (t :kind) (t :text) :id (t :id) :attempts (t :attempts)))
      (array/push ids (rec :id))))
  ids)

(defn shutdown
  "Stop every session and close the store."
  [rt]
  (each id (keys (rt :sessions)) (stop-session rt id))
  (bus/close-all (rt :bus))
  (tm/stop (rt :telemetry))
  (log/close (rt :store)))
