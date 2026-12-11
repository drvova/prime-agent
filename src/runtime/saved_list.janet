# `sessions.list {shape: "saved"}`: the saved-session catalog on the wire
# (pa-runtime `daemon/handlers/saved.rs`, over src/catalog.janet).
#
# Arguments: `cwd` with `scope: "current"` keeps the rows of that working
# directory only; `limit` walks at most that many sessions; `cursor` (a
# previous reply's `nextCursor`) resumes the walk. `stream` names the
# request on its live-only topic `runtime/session_list/<stream>`, which
# carries, as the walk goes, one `{id command session}` per row (the old
# `session_list_item`) followed by `{id command loaded total}` (the old
# `session_list_progress`, `loaded` counting the sessions walked of the
# page's `total`), the last with `loaded == total`. Nothing waits for a
# reader: the bus drops what a slow subscriber cannot take. The reply is the
# authoritative catalog: `{sessions remaining nextCursor}`.
#
# The walk lists root sessions only: the sub-agents below its rows and below
# the roots this runtime runs, and not open themselves, are merged in after
# it (subagents/passive-rows), each streamed as an item without a progress
# frame, then the last progress again. Every row carries its deleted descendants' spend
# (`deletedDescendantUsage`) and its session's live persistent shells
# (`persistentShells`, rows of src/kernel/persistent_shells.janet that run),
# when it has any.

(import ../catalog :as catalog)
(import ../kernel/persistent_shells :as persistent-shells)
(import ./bus :as bus)
(import ./subagents :as subagents)

(def command "The old command the rows stand for." "list_saved_sessions")

(defn saved-list
  "sessions.list with shape \"saved\" (see above)."
  [rt p]
  (when (and (= (p :scope) "current") (not (string? (p :cwd))))
    (error "sessions.list: scope \"current\" needs the cwd"))
  (unless (or (nil? (p :limit)) (nat? (p :limit))) (error "sessions.list: the `limit` argument must be a count"))
  (def pg (catalog/page (rt :store) :cursor (p :cursor) :limit (p :limit)))
  (def kept? |(or (not= (p :scope) "current") (= ($ :cwd) (p :cwd))))
  (def shells (group-by |($ :sessionId)
                        (filter |(= "running" ($ :status))
                                (persistent-shells/rows (string (rt :dir) "/persistent-shells")))))
  (defn row-of [info]
    (merge info {:deletedDescendantUsage (subagents/deleted-descendant-usage (rt :store) (info :id))
                 :persistentShells (when-let [own (shells (info :id))]
                                     (map |{:id ($ :id) :pid ($ :pid) :command ($ :command) :startedAt ($ :startedAt)
                                            :status ($ :status)}
                                          own))}))
  (def walked (map row-of (pg :rows)))
  (def merged (map row-of (filter kept? (subagents/passive-rows rt (pg :rows)))))
  (when-let [name (p :stream)]
    (def topic (string "runtime/session_list/" name))
    (def total (length walked))
    (eachp [i row] walked
      (when (kept? row) (bus/publish (rt :bus) topic {:id name :command command :session row}))
      (bus/publish (rt :bus) topic {:id name :command command :loaded (inc i) :total total}))
    (each row merged (bus/publish (rt :bus) topic {:id name :command command :session row}))
    # A reader waiting for `loaded == total` sees the merged rows first.
    (unless (or (empty? merged) (empty? walked))
      (bus/publish (rt :bus) topic {:id name :command command :loaded total :total total}))
    (when (empty? walked) (bus/publish (rt :bus) topic {:id name :command command :loaded 0 :total 0})))
  {:sessions [;(filter kept? walked) ;merged] :remaining (pg :remaining) :nextCursor (pg :next-cursor)})
