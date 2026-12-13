# Restoring one session of the TypeScript daemon's update manifest on this
# daemon (pa_core::update::restart::restore, its legacy handoff): the
# update coordinator (src/cli/legacy_restart.janet) sends each manifest row.
#
#   session.restore_legacy {row origin version}   {:id :resumed :queued}
#
# The row's transcript file is brought into the store (imported once, or
# the lines the old daemon appended since its import added); the session
# is opened in the row's working directory (the runtime daemon's restore
# opens it as `session.create {path, cwd}`; the row's `config` and
# `runtimeMetadata` are not applied there either, so a subagent row opens
# as a session of its own); the origin row gets the update-complete notice; the row's
# next-turn messages are saved as custom rows the next turn reads; its
# queued actions are validated as a whole, before anything is queued, and
# queued in their order (a "next_turn_boundary" delivery as a steer, else a
# follow-up); and a turn the update cut off is continued
# (runtime/continuation-prompt) ahead of them, unless an accepted turn of
# the row's own already carries it on. Every task is submitted before the
# lane runs, so nothing queued here overtakes another.

(import ../session :as session)
(import ../session_files :as session-files)
(import ../transcript :as transcript)
(import ../log :as log)
(import ./runtime :as runtime)
(import ./lanes :as lanes)

(def notice-type "The update-complete notice row's custom type." "prime-agent.update_complete")

(defn- text-of [content]
  (if (string? content)
    content
    (string/join (keep |(when (= ($ :type) "text") ($ :text)) (or content [])) "\n")))

(defn- validated-actions
  ```The row's queued actions, checked as a whole (restore.rs
  validate_actions): format 1, unique ids, each record owned by its action,
  no custom message, each a turn with text.```
  [queue]
  (def actions (get queue :actions))
  (if (nil? actions)
    []
    (do
      (unless (= 1 (actions :formatVersion))
        (errorf "Session actions have format %v; this daemon restores format 1" (actions :formatVersion)))
      (def seen @{})
      (each a (get actions :actions [])
        (def id (a :id))
        (unless (string? id) (error "A session action has no id"))
        (when (seen id) (errorf "Session action %s is listed twice" id))
        (put seen id true)
        (def payload (or (a :payload) (errorf "Session action %s has no payload" id)))
        (unless (= (payload :kind) "turn") (errorf "Session action %s is a %v, not a turn" id (payload :kind)))
        (unless (string? (payload :text)) (errorf "Session action %s has no text" id))
        (when (payload :customMessage)
          (errorf "Session action %s carries a custom message, which the runtime daemon does not restore" id))
        (each r (get payload :records [])
          (unless (= (r :ownerActionId) id)
            (errorf "Session action %s holds a record owned by %v" id (r :ownerActionId)))))
      (get actions :actions []))))

(defn- bring-in
  ```Bring transcript file `path` into the store; returns its session id.
  A transcript imported before gets the lines appended since; one whose
  stored lines are not a prefix of the file diverged and is refused, as is
  one changed under an open session.```
  [rt path]
  (def bytes (try (slurp path) ([err] (errorf "Cannot read the session file %s: %s" path err))))
  (def store (rt :store))
  (def lines (transcript/split-lines (string bytes)))
  (def id (or (get (transcript/header (transcript/rows lines)) :id)
              (errorf "%s does not start with a session header" path)))
  (when (= :skipped (session-files/import-transcript store path bytes))
    (def kept (session/lines store id))
    (def n (length kept))
    (unless (and (<= n (length lines)) (deep= (map string kept) (map string (slice lines 0 n))))
      (errorf "The stored transcript of %s diverged from %s" id path))
    (when (> (length lines) n)
      (when (get-in rt [:sessions id]) (errorf "Session %s is open and its file has newer lines" id))
      (each l (slice lines n) (log/append store (string "jsonl/" id) l))))
  id)

(defn restore
  "Restore manifest row `row`; `origin` says whether it is the update's own session."
  [rt row origin version]
  (def queue (get row :queue {}))
  (def actions (validated-actions queue))
  (def id (bring-in rt (or (row :sessionFile) (error "The manifest row has no sessionFile"))))
  (when (and (row :sessionId) (not= id (row :sessionId)))
    (errorf "%s holds session %s, not %s" (row :sessionFile) id (row :sessionId)))
  (when-let [cwd (row :cwd)]
    (unless (get-in rt [:sessions id])
      (def store (rt :store))
      (log/put-key store (string "session/" id) (merge (session/record store id) {:cwd cwd}))
      (when-let [c (store :catalog)] (put (c :folds) id nil))))
  (def e (runtime/open-session rt id {}))
  (def s (e :session))
  (when origin
    (array/push (s :messages)
                {:role :user :custom notice-type :display true :details {:version version}
                 :text (string "[update-complete]\n\nPrime Agent updated to v" version
                               ". This daemon session was restored after the update.")}))
  (each m (get queue :nextTurn [])
    (array/push (s :messages) {:role :user :custom (or (m :customType) "custom") :display (truthy? (m :display))
                               :details (m :details) :text (text-of (m :content))}))
  (session/save-new-messages (rt :store) s)
  (def interrupted (some |(row $) [:wasStreaming :wasCompacting :wasBashRunning :hadRunningRlmChildren :wasRetrying]))
  (def accepted (some |(get-in $ [:payload :acceptedBeforeCompletion]) actions))
  (def resumed (truthy? (and (row :shouldResume) interrupted (not accepted))))
  (def queued @[])
  (when resumed
    (array/push queued ((lanes/submit (e :lane) "prompt" runtime/continuation-prompt
                                      :source "daemon" :continuation true) :id)))
  (each a actions
    (def kind (if (= (a :delivery) "next_turn_boundary") "steer" "follow-up"))
    (array/push queued ((runtime/prompt rt id (get-in a [:payload :text]) kind :source "update") :id)))
  {:id id :resumed resumed :queued queued})

(def methods
  {"session.restore_legacy"
   (fn [rt conn p]
     (restore rt (or (p :row) (error "missing parameter row")) (truthy? (p :origin))
              (or (p :version) (error "missing parameter version"))))})
