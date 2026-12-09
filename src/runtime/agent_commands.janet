# The daemon's side of the agent commands (`prime-agent list`, `sessions`,
# `rename`, `send`, `export-jsonl`, `import-sessions`, and the TUI's sessions
# picker): the session summaries in the shape the Rust release's
# `sessions.list` rows have, a rename, a delete, a message delivered to a
# session (a saved one woken for it), and the store's
# JSONL export and import and reuse listing and prune, which only the store's one writer may run.
# `methods` is merged into the RPC's table.

(import ../session :as session)
(import ../catalog :as catalog)
(import ../session_files :as session-files)
(import ../reuse :as reuse)
(import ../ai/models :as models)
(import ../cron/store :as cron-store)
(import ../cron/jobs :as cron-jobs)
(import ./runtime :as runtime)
(import ./agent_controls :as agent-controls)

(defn- need [p k] (or (get p k) (errorf "missing parameter %s" k)))

(defn- model-of
  "The {:provider :id} a session row names: the transcript's, else its record's model."
  [info rec]
  (if-let [m (info :model)]
    {:provider (m :provider) :id (m :modelId)}
    (when-let [entry (try (models/find-model (rec :model)) ([_] nil))]
      {:provider (string (entry :provider)) :id (entry :id)})))

(defn summary
  ```The list row of saved session `rec` in runtime `rt`: the Rust release's
  session summary fields, :open, and :usage when it has billed work.```
  [rt rec]
  (def id (rec :id))
  (def info (catalog/info (rt :store) id))
  (def entry (get-in rt [:sessions id]))
  (def lane (when entry (entry :lane)))
  (def queue (if lane (lane :queue) []))
  (def running (truthy? (and lane (lane :running))))
  (def archived (= "archived" (get-in info [:state :status])))
  {:id id :sessionId id :activeSessionId (when entry id) :sessionName (info :name)
   :cwd (info :cwd) :path (rec :locator) :open (truthy? entry)
   :lifecycle (cond archived "archived" entry "resident" "saved")
   :activity (if running "working" "idle")
   :statusLabel (when (and entry (entry :failed)) "failed")
   :isSessionActive (truthy? entry) :isStreaming running :isCompacting false
   :attachedClients (length (get-in entry [:hub :clients] {})) :messageCount (info :messageCount) :firstMessage (info :firstMessage)
   :unfinishedActionCount (length queue)
   :modified (info :modified) :model (model-of info rec) :usage (info :usage)
   :sessionActions {:queuedCount (length queue)
                    :steering (map |($ :text) (filter |(= ($ :kind) "steer") queue))
                    :followUps (map |($ :text) (filter |(not= ($ :kind) "steer") queue))}})

(def- deliveries {"steer" "steer" "follow_up" "follow-up"})

(def methods
  "The agent commands' methods: name -> (fn [rt conn params] result)."
  @{"sessions.summaries"
    (fn [rt conn p]
      (def rows (map |(summary rt $) (session/list-sessions (rt :store))))
      {:sessions (if (p :open) (filter |($ :open) rows) rows)})
    "session.rename"
    (fn [rt conn p]
      (def id (need p :id))
      (def name (string/trim (need p :name)))
      (when (empty? name) (error "a session name cannot be empty"))
      (session/rename (rt :store) id name (get-in rt [:sessions id :session]))
      {:session id :name name})
    # A saved session deleted: closed first when this daemon holds it open,
    # its scheduled jobs cancelled, its record and transcript removed.
    "session.delete"
    (fn [rt conn p]
      (def id (need p :id))
      (unless (session/record (rt :store) id) (errorf "no saved session %s" id))
      (runtime/stop-session rt id)
      (when-let [sch (rt :schedules)]
        (cron-store/cancel-jobs-for-session (sch :store) {:activeSessionId id} (cron-jobs/now-ms)))
      (session/delete (rt :store) (rt :dir) id)
      {:session id :deleted true})
    "session.send"
    (fn [rt conn p]
      (def id (need p :id))
      (def message (string/trim (need p :message)))
      (when (empty? message) (error "a message cannot be empty"))
      (def kind (or (deliveries (get p :delivery "steer"))
                    (errorf "unknown delivery %j: give `steer` or `follow_up`" (p :delivery))))
      (when-let [from (p :from)]
        (unless (get-in rt [:sessions from]) (errorf "Unknown active session: %s" from)))
      (unless (session/record (rt :store) id) (errorf "Unknown active session: %s" id))
      (when (agent-controls/paused? rt id) (error agent-controls/paused-refusal))
      (def woken (nil? (get-in rt [:sessions id])))
      (def lane ((runtime/open-session rt id {:env (get p :env {})}) :lane))
      (def busy (or (lane :running) (not (empty? (lane :queue)))))
      (def text (if-let [from (p :from)] (string "[message from agent " from "]\n" message) message))
      (def task (runtime/prompt rt id text kind))
      {:target {:activeSessionId id :sessionName (get (catalog/info (rt :store) id) :name)}
       :deliveryStatus (if busy "queued" "sent") :task (task :id) :woken woken})
    "sessions.export_jsonl"
    (fn [rt conn p]
      (session-files/export-jsonl (rt :store) (need p :out) :session (p :session) :base (rt :dir)))
    "sessions.stored_lines"
    (fn [rt conn p] (session-files/stored-lines (rt :store) (need p :locator)))
    "sessions.import"
    (fn [rt conn p]
      (session-files/import-all (rt :store) (rt :dir) :env (get p :env {})))
    # `prime-agent reuse`: the client lists the skills a session in its
    # directory sees; the store's entries and ledger are the daemon's.
    "reuse.list" (fn [rt conn p] (reuse/listing (rt :store) (get p :skills [])))
    "reuse.prune" (fn [rt conn p] (reuse/prune (rt :store) (get p :skills []) (need p :keys)))})
