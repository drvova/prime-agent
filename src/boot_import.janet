# The boot imports (`pa_core::session::boot_import`): a Rust install's
# transcripts (src/session_files.janet), then its other state
# (src/agent_state.janet), brought into the store once, and the report in
# the daemon log (src/runtime/daemon_log.janet). The daemon, and an rpc or
# acp run, which keeps the store itself, run them on a fiber of their own
# (`start`) while they serve; a print run before its first session opens.
# None runs them while a daemon (which imports at its boot) holds the store.
#
# A command that needs what the imports bring waits at their gate for that
# alone (`await`): a listing for the transcripts; an open for the end of the
# imports (and the revival the daemon runs after them) only when the session
# is one they bring in or the Rust daemon left unfinished work for, which is
# known at the imports' start (agent.db's names through sqlite3, unless the
# database is unchanged, and each new JSONL file's header): an id named
# nowhere, a client's fresh one, waits for nothing. Nothing on a window's
# first frame waits: it paints before it connects.
#
# Every launch would otherwise ask sqlite3 for agent.db's names and
# partitions again, though everything in it came in before. So once a run
# read the whole database without a failure, the store keeps its stamp
# (`stamp-key`: agent.db's and its WAL's size and modification time, to
# the nanosecond where the file system keeps it: csrc/fs.c's `modified`), and
# a later run that finds the same stamp leaves the database unread: only
# the files no partition replaced are looked at, by their markers.

(import ./log :as log)
(import ./agent_db :as agent-db)
(import ./session_files :as session-files)
(import ./agent_state :as agent-state)
(import ./runtime/daemon_log :as daemon-log)
(import ./std/natives :as natives)

(def stamp-key "The store key holding the stamp of the agent.db last read whole." "import/agent-db-stamp")

(defn db-stamp
  ```The stamp of `agent-dir`'s agent.db: its and its WAL's size and
  modification time, as text (nil without a database). A Rust daemon writes
  through the WAL, so the database file alone can stay as it was; an empty
  WAL is no WAL, since sqlite3's own read-only open leaves one behind. The
  time is to the nanosecond where the file system keeps it, so a write
  that keeps the sizes within the second of the last read still changes
  the stamp. A file gone between its size and its time (the WAL a Rust
  daemon's close removes) is absent.```
  [agent-dir]
  (def db (string agent-dir "/agent.db"))
  (when (os/stat db)
    (def modified (natives/function "fs" "modified"))
    (string/join (seq [f :in [db (string db "-wal")]
                       :let [st (os/stat f)
                             at (when (and st (pos? (st :size))) (modified f))]]
                   (if-let [[sec ns] at] (string/format "%d:%d.%09d" (st :size) sec ns) "-"))
                 " ")))

(defn run
  ```Run the boot imports of agent dir `agent-dir` into `store`: the
  transcripts, then the state (`cron-store` and `registry` as
  agent_state/import-all's), each failure and a summary of what came in
  written to the daemon log. Returns session_files/import-all's report with
  the state's under :state, and :unchanged when the database was left
  unread (its stamp was the stamp kept). With `gate` (see `start`) it
  opens the gate's :held once the sessions an open waits for (those the
  imports bring in and those the Rust daemon left work for) are known
  (:held-ids, :all when they cannot be), and :transcripts once the
  transcripts came in.```
  [store agent-dir &named env cron-store registry gate hold]
  (def env (or env {}))
  (def stamp (db-stamp agent-dir))
  (def unchanged (truthy? (and stamp (= stamp (log/get-key store stamp-key)))))
  (when gate
    (def program (agent-db/sqlite3-program env))
    # The sessions an open waits for: those the imports bring in (each
    # agent.db transcript and JSONL file not in the store yet, by the id its
    # header names) and those the Rust daemon left unfinished work for. An
    # id named nowhere (a fresh client-chosen one) waits for nothing.
    (def held @{})
    (defn wait-on [id] (unless (log/get-key store (string "session/" id)) (put held id true)))
    (each id (session-files/pending-ids store agent-dir) (wait-on id))
    (put gate :held-ids
         (if (and stamp program (not unchanged))
           (let [[ok ids] (protect (agent-db/session-ids program (string agent-dir "/agent.db")))]
             # Unknown (the state import reports why): every open waits for the end.
             (if ok
               (do (each id (ids :stored) (wait-on id))
                 (each id (ids :unfinished) (put held id true))
                 held)
               :all))
           held))
    (ev/chan-close (gate :held)))
  # Each file yields first, so a daemon's stop (which cancels the import's
  # fiber) ends it at the next file; a test build's :hold holds it there
  # while that file exists, its `.held` marker written.
  (def transcripts (session-files/import-all store agent-dir :env env :skip-db unchanged
                                             :before-file (fn []
                                                            (ev/sleep 0)
                                                            (when (and hold (os/stat hold))
                                                              (spit (string hold ".held") "")
                                                              (while (os/stat hold) (ev/sleep 0.02))))))
  (when gate (ev/chan-close (gate :transcripts)))
  (def report (merge transcripts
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

(defn gate
  ```The gate of boot imports into `store` not started yet (see `start`):
  every command `await` holds waits there until they run and open it.```
  [store]
  @{:store store :held (ev/chan) :transcripts (ev/chan) :done (ev/chan) :held-ids :all})

(defn start
  ```Run the boot imports (`run`) behind `gate` (from `gate`) on a fiber of
  their own, which the gate's :fiber holds; `await` reads the gate. `after`
  (fn [report] report), when given, runs on that fiber once they end (the
  daemon revives what they brought in there), before :done opens; the
  report it returns is the gate's :report then, {:error} when the imports
  stopped (written to the daemon log). A cancelled fiber opens every gate.
  :hold is a test build's seam (see `run`).
  Returns the gate.```
  [gate agent-dir &named env cron-store registry after hold]
  (put gate :fiber
       (ev/go (fn []
                (defer (each k [:held :transcripts :done] (ev/chan-close (gate k)))
                  (def report (try (run (gate :store) agent-dir :env env :cron-store cron-store :registry registry :gate gate :hold hold)
                                ([err] {:error (string err)})))
                  (when (report :error) (daemon-log/append agent-dir (string "boot import stopped: " (report :error))))
                  (put gate :report (if after (after report) report))))
              nil (ev/chan 1)))
  gate)

(defn await
  ```Wait at the boot imports' gate `gate` (nil when none run) for what
  `need` needs of them: :transcripts (a listing), :done (all of it and what
  runs after it: a due job's wake), or a session id (an open: the end when
  the imports bring that session in or revive it, else only until that is
  known).```
  [gate need]
  (when gate
    (case need
      :transcripts (ev/take (gate :transcripts))
      :done (ev/take (gate :done))
      (do
        (ev/take (gate :held))
        (def held (gate :held-ids))
        (when (or (= held :all) (get held need))
          (ev/take (gate :done)))))))
