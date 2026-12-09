# `prime-agent export-jsonl` and `import-sessions` (pa-cli
# `export_jsonl_command.rs`, `import_sessions_command.rs`) over
# src/session_files.janet. The store has one writer: while the agent dir's
# daemon answers, the work is its (`sessions.export_jsonl`,
# `sessions.import`); otherwise this process opens the store itself.

(import ../log :as log)
(import ../lease :as lease)
(import ../session_files :as session-files)
(import ../runtime/daemon :as daemon)

(defn- with-store
  ```(f store) on the agent dir's store, through the daemon's method `method`
  with `params` when one answers. Otherwise this process holds the daemon's
  lease while it opens the store, so a daemon that holds it without
  answering (one starting, or wedged) is refused rather than joined as a
  second writer, and none starts meanwhile. Returns f's (or the method's)
  result.```
  [dir method params f]
  (if-let [c (when (os/stat (string dir "/daemon.port")) (try (daemon/connect dir) ([_] nil)))]
    (defer ((c :close)) ((c :call) method params))
    (do
      (def held (try (lease/acquire dir (string dir "/daemon") "prime-agent store command")
                  ([err] (errorf "the agent dir's daemon holds the store but does not answer (%s)" err))))
      (defer (lease/release held)
        (def store (log/open (string dir "/agent.wal")))
        (defer (log/close store) (f store))))))

(defn export-jsonl
  "Run `export-jsonl <args>` for agent dir `dir` from `cwd`. Returns the exit code."
  [args dir cwd]
  (def req @{})
  (var ok true)
  (var i 0)
  (while (and ok (< i (length args)))
    (def a (args i))
    (case a
      "--session" (if-let [v (get args (inc i))] (do (put req :session v) (++ i)) (set ok false))
      "--all" (put req :all true)
      "--out" (if-let [v (get args (inc i))] (do (put req :out v) (++ i)) (set ok false))
      (set ok false))
    (++ i))
  (unless (and ok (req :out) (not= (truthy? (req :session)) (truthy? (req :all))))
    (eprint "Usage: prime-agent export-jsonl (--session <id> | --all) --out <dir>")
    (break 2))
  (def out (if (string/has-prefix? "/" (req :out)) (req :out) (string cwd "/" (req :out))))
  (def [done report]
    (protect (with-store dir "sessions.export_jsonl" {:out out :session (req :session)}
                         |(session-files/export-jsonl $ out :session (req :session) :base dir))))
  (unless done
    (eprint "Error: " report)
    (break 1))
  (each [locator reason] (report :failed) (eprint "Error: " locator ": " reason))
  (print "Exported " (length (report :written)) " session file(s) to " (req :out) " ("
         (length (report :unchanged)) " already there, " (length (report :failed)) " failed).")
  (if (empty? (report :failed)) 0 1))

(defn import-sessions
  "Run `import-sessions` for agent dir `dir` (launch environment `env`). Returns the exit code."
  [args dir env]
  (unless (empty? args)
    (eprint "Usage: prime-agent import-sessions")
    (break 2))
  (def [done report]
    (protect (with-store dir "sessions.import" {:env env} |(session-files/import-all $ dir :env env))))
  (unless done
    (eprint "Error: " report)
    (break 1))
  (each [locator reason] (report :failed) (eprint "Error: " locator ": " reason))
  (print "Imported " (length (report :imported)) " session(s) (" (length (report :skipped)) " already there, "
         (length (report :failed)) " failed).")
  (if (empty? (report :failed)) 0 1))
