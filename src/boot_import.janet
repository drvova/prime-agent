# The boot imports (`pa_core::session::boot_import`): a Rust install's
# transcripts (src/session_files.janet), then its other state
# (src/agent_state.janet), brought into the store once, and the report in
# the daemon log (src/runtime/daemon_log.janet). The daemon runs them on a
# fiber of their own once it serves; a print, rpc or acp run, which keeps
# the store itself, runs them before its first session opens, unless a
# daemon (which imports at its boot) holds the store.
#
# Every launch would otherwise ask sqlite3 for agent.db's names and
# partitions again, though everything in it came in before. So once a run
# read the whole database without a failure, the store keeps its stamp
# (`stamp-key`: agent.db's and its WAL's size and modification time), and
# a later run that finds the same stamp leaves the database unread: only
# the files no partition replaced are looked at, by their markers.

(import ./log :as log)
(import ./agent_db :as agent-db)
(import ./session_files :as session-files)
(import ./agent_state :as agent-state)
(import ./runtime/daemon_log :as daemon-log)

(def stamp-key "The store key holding the stamp of the agent.db last read whole." "import/agent-db-stamp")

(defn db-stamp
  ```The stamp of `agent-dir`'s agent.db: its and its WAL's size and
  modification time, as text (nil without a database). A Rust daemon writes
  through the WAL, so the database file alone can stay as it was; an empty
  WAL is no WAL, since sqlite3's own read-only open leaves one behind.```
  [agent-dir]
  (def db (string agent-dir "/agent.db"))
  (when (os/stat db)
    (string/join (seq [f :in [db (string db "-wal")]
                       :let [st (os/stat f)]]
                   (if (and st (pos? (st :size))) (string/format "%d:%d" (st :size) (st :modified)) "-"))
                 " ")))

(defn run
  ```Run the boot imports of agent dir `agent-dir` into `store`: the
  transcripts, then the state (`cron-store` and `registry` as
  agent_state/import-all's), each failure and a summary of what came in
  written to the daemon log. Returns session_files/import-all's report with
  the state's under :state, and :unchanged when the database was left
  unread (its stamp was the stamp kept).```
  [store agent-dir &named env cron-store registry]
  (def env (or env {}))
  (def stamp (db-stamp agent-dir))
  (def unchanged (truthy? (and stamp (= stamp (log/get-key store stamp-key)))))
  (def report (merge (session-files/import-all store agent-dir :env env :skip-db unchanged)
                     {:unchanged unchanged
                      :state (agent-state/import-all store agent-dir :env env :cron-store cron-store
                                                     :registry registry :skip-db unchanged)}))
  (def state (report :state))
  # Stamped only once sqlite3 read it all: a failure is retried next time.
  (when (and stamp (not unchanged) (agent-db/sqlite3-program env)
             (empty? (report :failed)) (empty? (state :failed)))
    (log/put-key store stamp-key stamp))
  (unless (and (empty? (report :imported)) (empty? (report :failed)))
    (daemon-log/append agent-dir (string/format "transcript import: %d session file(s) imported (%d bytes), %d already stored, %d failed"
                                                (length (report :imported)) (report :bytes)
                                                (length (report :skipped)) (length (report :failed)))))
  (each [locator reason] (report :failed)
    (daemon-log/append agent-dir (string "transcript import skipped " locator " (retried on the next boot): " reason)))
  (unless (and (empty? (state :imported)) (empty? (state :failed)))
    (daemon-log/append agent-dir (string/format "agent state import: %d file(s) imported, %d already held, %d failed"
                                                (length (state :imported)) (length (state :skipped))
                                                (length (state :failed)))))
  (each [name reason] (state :failed)
    (daemon-log/append agent-dir (string "agent state import skipped " name ": " reason)))
  report)
