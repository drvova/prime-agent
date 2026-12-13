# An open session read whole for a client (pa-runtime `rpc/session_commands.rs`
# `get_session_stats`, `daemon/handlers/tree.rs` `export_html` and
# `export_jsonl`, pa-core `session::branch_export`): the TUI's /session,
# /export and /share. Each saves the session's new messages first, so a
# running turn's rows are in what it reads.
#
#   session.stats {id}  {:sessionId :sessionFile :userMessages
#     :assistantMessages :toolCalls :toolResults :totalMessages}: the
#     messages on the session's current branch; :totalMessages counts the
#     user and assistant ones; :sessionFile is nil for a session kept
#     nowhere (a --no-session run's).
#   session.export_html {id outputPath?}  {:path}: the standalone HTML
#     viewer of the whole transcript (src/export_html.janet), at outputPath
#     (relative to the session's directory) or at its default name there.
#   session.export_jsonl {id outputPath?}  {:path}: the current branch
#     re-chained into one transcript file (a fresh header, each row's
#     parentId the row before), at outputPath (relative to the session's
#     directory, its directory created) or at session-<now>.jsonl there.

(import ../std/json :as json)
(import ../session :as session)
(import ../transcript :as transcript)
(import ../export_html :as export-html)
(import ../locked_file :as locked)
(import ./entries :as entries)

(defn- open-rows
  # The open session `id`'s record and transcript rows, its new messages saved first.
  [rt id]
  (def e (or (entries/live rt (or id (error "missing parameter id"))) (errorf "session %s is not open" id)))
  (session/save-new-messages (rt :store) (e :session))
  [(session/record (rt :store) id) (session/lines (rt :store) id)])

(defn- under [cwd path] (if (string/has-prefix? "/" path) path (string cwd "/" path)))

(defn stats
  "The session.stats answer for record `rec` over transcript `lines`; `kept` whether it has a file."
  [rec lines kept]
  (def msgs (seq [r :in (transcript/branch (transcript/rows lines))
                  :when (= (r :type) "message")]
              (r :message)))
  (defn count-role [role] (count |(= ($ :role) role) msgs))
  (def users (count-role "user"))
  (def assistants (count-role "assistant"))
  {:sessionId (rec :id) :sessionFile (when kept (rec :locator))
   :userMessages users :assistantMessages assistants
   :toolCalls (sum (seq [m :in msgs :when (= (m :role) "assistant") :when (indexed? (m :content))]
                     (count |(= ($ :type) "toolCall") (m :content))))
   :toolResults (count-role "toolResult")
   :totalMessages (+ users assistants)})

(defn branch-body
  ```The JSONL export of transcript `lines` for session `id` in `cwd`: a fresh
  header, then the current branch's rows root to leaf, each one's
  parentId the row before (`now-ms` the header's time).```
  [id cwd lines now-ms]
  (def out @[(json/encode {:type "session" :version transcript/format-version :id id
                               :timestamp (transcript/iso-time now-ms) :cwd cwd})])
  (var previous :null)
  (each r (transcript/branch (transcript/rows lines))
    (array/push out (json/encode (merge r {:parentId previous})))
    (set previous (r :id)))
  (string (string/join out "\n") "\n"))

(def methods
  "The session export methods."
  @{"session.stats"
    (fn [rt conn p]
      (def [rec lines] (open-rows rt (p :id)))
      (stats rec lines (not (rt :kept-nowhere))))
    "session.export_html"
    (fn [rt conn p]
      (def [rec lines] (open-rows rt (p :id)))
      (def out (under (rec :cwd) (or (p :outputPath) (export-html/default-output (rec :locator)))))
      (export-html/export lines (rec :locator) out (rt :dir) (rec :cwd) (get rt :launch-env {}))
      {:path out})
    "session.export_jsonl"
    (fn [rt conn p]
      (def [rec lines] (open-rows rt (p :id)))
      (def now (transcript/now-ms))
      (def out (under (rec :cwd) (or (p :outputPath)
                                     (string "session-" (string/replace-all "." "-" (string/replace-all ":" "-" (transcript/iso-time now)))
                                             ".jsonl"))))
      (locked/make-dirs (locked/parent-dir out))
      (spit out (branch-body (rec :id) (rec :cwd) lines now))
      {:path out})})
