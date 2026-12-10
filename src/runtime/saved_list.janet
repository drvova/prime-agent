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
# Not ported: the spawn ledger's children merged after the walk, each row's
# deleted descendants' spend and live persistent shells.

(import ../catalog :as catalog)
(import ./bus :as bus)

(def command "The old command the rows stand for." "list_saved_sessions")

(defn saved-list
  "sessions.list with shape \"saved\" (see above)."
  [rt p]
  (when (and (= (p :scope) "current") (not (string? (p :cwd))))
    (error "sessions.list: scope \"current\" needs the cwd"))
  (unless (or (nil? (p :limit)) (nat? (p :limit))) (error "sessions.list: the `limit` argument must be a count"))
  (def pg (catalog/page (rt :store) :cursor (p :cursor) :limit (p :limit)))
  (def kept? |(or (not= (p :scope) "current") (= ($ :cwd) (p :cwd))))
  (when-let [name (p :stream)]
    (def topic (string "runtime/session_list/" name))
    (def total (length (pg :rows)))
    (eachp [i row] (pg :rows)
      (when (kept? row) (bus/publish (rt :bus) topic {:id name :command command :session row}))
      (bus/publish (rt :bus) topic {:id name :command command :loaded (inc i) :total total}))
    (when (empty? (pg :rows)) (bus/publish (rt :bus) topic {:id name :command command :loaded 0 :total 0})))
  {:sessions (filter kept? (pg :rows)) :remaining (pg :remaining) :nextCursor (pg :next-cursor)})
