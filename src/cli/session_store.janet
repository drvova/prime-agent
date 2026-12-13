# `prime-agent export-jsonl` and `import-sessions` (pa-cli
# `export_jsonl_command.rs`, `import_sessions_command.rs`) over
# src/session_files.janet. The store has one writer: while the agent dir's
# daemon answers, the work is its (`sessions.export_jsonl`,
# `sessions.import`); otherwise this process opens the store itself.

(import ../log :as log)
(import ../lease :as lease)
(import ../session_files :as session-files)
(import ../runtime/daemon :as daemon)
(import ../transcript :as transcript)
(import ../export_html :as export-html)
(import ./report :as report)

(defn with-store
  ```(f store) on the agent dir's store, through the daemon's method `method`
  with `params` when one answers. Otherwise this process holds the daemon's
  lease while it opens the store, so a daemon that holds it without
  answering (one starting, or wedged) is refused rather than joined as a
  second writer, and none starts meanwhile. `endpoint` names where the
  daemon's port and token files are (--daemon-socket or
  PRIME_AGENT_DAEMON_SOCKET, daemon/endpoint-files; install-rust.sh's
  launcher sets the variable). Returns f's (or the method's) result.```
  [dir method params f &named endpoint]
  (if-let [c (when (os/stat (first (daemon/endpoint-files dir endpoint)))
               (try (daemon/connect dir endpoint) ([_] nil)))]
    (defer ((c :close)) ((c :call) method params))
    (do
      (def held (try (lease/acquire dir (string dir "/daemon") "prime-agent store command")
                  ([err] (errorf "the agent dir's daemon holds the store but does not answer (%s)" err))))
      (defer (lease/release held)
        (def store (log/open (string dir "/agent.wal")))
        (defer (log/close store) (f store))))))

(defn export-jsonl
  "Run `export-jsonl <args>` for agent dir `dir` from `cwd`. Returns the exit code."
  [args dir cwd &named endpoint]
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
                         |(session-files/export-jsonl $ out :session (req :session) :base dir)
                         :endpoint endpoint)))
  (unless done
    (eprint "Error: " report)
    (break 1))
  (each [locator reason] (report :failed) (eprint "Error: " locator ": " reason))
  (print "Exported " (length (report :written)) " session file(s) to " (req :out) " ("
         (length (report :unchanged)) " already there, " (length (report :failed)) " failed).")
  (if (empty? (report :failed)) 0 1))

(defn import-sessions
  "Run `import-sessions` for agent dir `dir` (launch environment `env`). Returns the exit code."
  [args dir env &named endpoint]
  (unless (empty? args)
    (eprint "Usage: prime-agent import-sessions")
    (break 2))
  (def [done report]
    (protect (with-store dir "sessions.import" {:env env} |(session-files/import-all $ dir :env env)
                         :endpoint endpoint)))
  (unless done
    (eprint "Error: " report)
    (break 1))
  (each [locator reason] (report :failed) (eprint "Error: " locator ": " reason))
  (print "Imported " (length (report :imported)) " session(s) (" (length (report :skipped)) " already there, "
         (length (report :failed)) " failed).")
  (if (empty? (report :failed)) 0 1))

(defn export-html
  ```Run `session export <file> [output]` (pa-cli `session_export.rs`): the
  HTML export of a session file, read from disk or, for a transcript the
  store holds under that locator, from the store. Returns the exit code.```
  [args dir cwd env &named endpoint]
  (def operands (take-while |(not (string/has-prefix? "-" $)) args))
  (unless (and (<= 1 (length operands) 2) (= (length operands) (length args)))
    (break (report/fail "Usage: prime-agent session export <file> [output]")))
  (def [input output] operands)
  (def path (if (string/has-prefix? "/" input) input (string cwd "/" input)))
  (def [ok r]
    (protect
      (def lines (if (= :file (os/stat path :mode))
                   (transcript/split-lines (string (slurp path)))
                   (or (with-store dir "sessions.stored_lines" {:locator path} |(session-files/stored-lines $ path)
                                   :endpoint endpoint)
                       (errorf "File not found: %s" input))))
      (export-html/export lines path output dir cwd env)))
  (if ok (do (print "Exported to: " r) 0) (report/fail r)))
