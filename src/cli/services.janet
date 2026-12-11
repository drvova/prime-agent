# The background-service commands (pa-cli `daemon_discovery`): `status`,
# `doctor [--fix]` and `shutdown [--force]`, for the one daemon an agent dir
# has (src/runtime/daemon.janet: its port and token files, and its lease on
# <dir>/daemon, whose owner.json names its pid and start time).
#
# A daemon is `current` when it answers, `unreachable` when its lease has a
# live owner that does not answer, and `orphan-file` when its port file
# outlived it. The port's daemon is the agent dir's default service, so
# `doctor --fix` keeps it and only removes orphan files. `status` and
# `doctor` show the newest death its keeper recorded (keeper/last-death).
# `shutdown --force` kills a daemon that does not answer or does not stop
# when asked: it records the stop intent first (so its keeper restarts
# nothing), then TERM, then KILL, each only while the process is still the
# lease's owner by its start identity (src/kernel/processes.janet
# `signal-process`, the one way a process is signalled), its files removed
# once it is gone.

(import ../lease :as lease)
(import ../kernel/processes :as processes)
(import ../transcript :as transcript)
(import ../runtime/daemon :as daemon)
(import ../runtime/keeper :as keeper)
(import ../kernel/processes :as processes)
(import ./agents :as agents)
(import ./report :as report)

(defn discover
  ```The daemon of agent dir `dir`, or nil when there is no trace of one:
  {:socketPath :pid :startId :version :uptimeSeconds :status :sessionCount
  :isDefault}. `endpoint` is where its port and token files are (--daemon-socket,
  daemon/endpoint-files), else the default.```
  [dir &opt endpoint]
  (def port-file (first (daemon/endpoint-files dir endpoint)))
  # The agent dir's daemon lease names the daemon at the default endpoint, or
  # at a named one only where that endpoint has its files: else a running
  # daemon of the dir would be reported (and force-killed) for a path it
  # never served.
  (def owner (when (or (nil? endpoint) (os/stat port-file)) (lease/live-owner dir (string dir "/daemon"))))
  # A daemon that does not answer its hello within 2 s (wedged, stopped) is unreachable.
  (def c (when (os/stat port-file) (try (ev/with-deadline 2 (daemon/connect dir endpoint)) ([_] nil))))
  (def version (when c (get-in c [:welcome :version])))
  (def sessions (when c (defer ((c :close))
                          (try (length (filter |($ :open) ((c :call) "sessions.list" {}))) ([_] nil)))))
  (def status (cond c "current" owner "unreachable" (os/stat port-file) "orphan-file"))
  (when status
    (def started (when owner (transcript/iso-ms (owner :createdAt))))
    {:socketPath port-file :pid (when owner (owner :pid)) :startId (when owner (owner :processStartId))
     :status status :sessionCount sessions :version version
     :uptimeSeconds (when started (div (max 0 (- (* 1000 (os/time)) started)) 1000))
     :lastDeath (keeper/last-death dir)
     :isDefault (nil? endpoint)}))

(defn death-line
  "The line `status` prints for a keeper's death record."
  [rec]
  (string "Last daemon death: pid " (rec :pid) ", "
          (if (rec :signal) (string "killed by signal " (rec :signal)) (string "exit status " (rec :exitCode)))
          " at " (transcript/iso-time (rec :at)) "; "
          (if (= (rec :outcome) "gave_up")
            (string "restarts stopped after " (rec :consecutive) " deaths in a row")
            "restarted")))

(defn format-uptime
  "Compact uptime: seconds, minutes, hours, days, weeks; \"\" without one."
  [seconds]
  (if (nil? seconds) ""
    (do
      (var n seconds)
      (var out nil)
      (each [unit size] [["s" 60] ["m" 60] ["h" 24] ["d" 7]]
        (when (and (nil? out) (< n size)) (set out (string n unit)))
        (unless out (set n (div n size))))
      (or out (string n "w")))))

(defn format-daemon-table
  "The discovered-daemon table, the default starred with a footnote."
  [daemons]
  (def table (agents/format-table ["socket" "pid" "version" "status" "sessions" "uptime"]
                                  (map |[(if ($ :isDefault) (string ($ :socketPath) " *") ($ :socketPath))
                                         (string (or ($ :pid) "")) (or ($ :version) "") ($ :status)
                                         (string (or ($ :sessionCount) "")) (format-uptime ($ :uptimeSeconds))]
                                       daemons)))
  (if (some |($ :isDefault) daemons) (string table "\n\n* default background service") table))

(defn- remove-files [dir endpoint]
  (each p (daemon/endpoint-files dir endpoint)
    (when (os/stat p) (os/rm p))))

(defn- force-kill
  ```Kill daemon `info`'s process: the stop intent first, TERM, then KILL after 2 s, each only while
  its pid still names the lease owner's process. Returns true once it is
  gone (its files then removed).```
  [dir info endpoint]
  (def pid (info :pid))
  (defn gone-within [seconds]
    (def deadline (+ (os/clock :monotonic) seconds))
    (while (and (processes/running? pid) (< (os/clock :monotonic) deadline)) (ev/sleep 0.05))
    (not (processes/running? pid)))
  (keeper/record-stop-intent dir)
  (def gone (or (not (processes/running? pid))
                (and (processes/signal-process pid (info :startId) "TERM") (gone-within 2))
                (do (processes/signal-process pid (info :startId) "KILL") (gone-within 2))))
  (when gone (remove-files dir endpoint))
  gone)

(defn- print-lines [pairs word-ok word-bad]
  (if (and (empty? (pairs :ok)) (empty? (pairs :bad)))
    (print "No background services found.")
    (do (each [p a] (pairs :ok) (print word-ok " " p ": " a))
      (each [p r] (pairs :bad) (print word-bad " " p ": " r)))))

(defn status
  "`status` (and `doctor` without --fix): the agent dir's daemon. Returns the exit code."
  [dir json &named endpoint]
  (def found (filter truthy? [(discover dir endpoint)]))
  (def death (keeper/last-death dir))
  (cond json (report/print-json found)
        (empty? found) (print "No background services found.")
        (print (format-daemon-table found)))
  (when (and death (not json)) (print (death-line death)))
  0)

(defn doctor-fix
  "`doctor --fix`: remove an orphan port file; the answering daemon is kept. Returns 0."
  [dir json &named endpoint]
  (def pairs @{:ok @[] :bad @[]})
  (when-let [info (discover dir endpoint)]
    (def p (info :socketPath))
    (case (info :status)
      "orphan-file" (do (remove-files dir endpoint) (array/push (pairs :ok) [p "removed stale socket file"]))
      "unreachable" (array/push (pairs :bad) [p "unreachable; use \"prime-agent shutdown --force\" to stop it"])
      "current" (array/push (pairs :bad) [p "default background service"])))
  (if json
    (report/print-json {:reaped (map |{:socketPath ($ 0) :action ($ 1)} (pairs :ok))
                        :skipped (map |{:socketPath ($ 0) :reason ($ 1)} (pairs :bad))})
    (print-lines pairs "reaped" "kept  "))
  0)

(defn shutdown
  ```shutdown: stop the agent dir's daemon. Without --force a confirmation is
  needed (and refused off a terminal). Returns the exit code: 1 when
  anything failed.```
  [dir json force &named interactive endpoint]
  (def info (discover dir endpoint))
  (def pairs @{:ok @[] :bad @[]})
  (defn emit []
    (if json
      (report/print-json {:stopped (map |{:socketPath ($ 0) :action ($ 1)} (pairs :ok))
                          :failed (map |{:socketPath ($ 0) :reason ($ 1)} (pairs :bad))})
      (print-lines pairs "stopped" "failed "))
    (if (empty? (pairs :bad)) 0 1))
  (when (and info (not force))
    (cond
      json (do (array/push (pairs :bad) [(info :socketPath) "confirmation required; use \"prime-agent shutdown --force --json\""])
             (break (emit)))
      (not interactive) (break (report/fail "Shutdown requires confirmation in an interactive terminal. Use \"prime-agent shutdown --force\"."))
      (do (prin "Stop every agent and background service? Active work will be interrupted. [y/N] ")
        (flush)
        (def answer (string/trim (or (file/read stdin :line) "")))
        (unless (index-of (string/ascii-lower answer) ["y" "yes"])
          (print "Shutdown cancelled.")
          (break 0)))))
  (when info
    (def p (info :socketPath))
    (case (info :status)
      "orphan-file" (do (remove-files dir endpoint) (array/push (pairs :ok) [p "removed stale socket file"]))
      "unreachable" (cond
                      (not force) (array/push (pairs :bad) [p "did not stop gracefully; retry with --force"])
                      (force-kill dir info endpoint) (array/push (pairs :ok) [p (string "killed unreachable background service (pid " (info :pid) ")")])
                      (array/push (pairs :bad) [p (string "could not safely stop daemon (pid " (info :pid) "); it survived SIGKILL")]))
      # Asked to stop, then waited on (at most 15 s) until its process is gone.
      "current" (let [pid (info :pid)
                      refused (try (let [c (daemon/connect dir endpoint)]
                                     (defer ((c :close)) ((c :call) "daemon.shutdown" {}))
                                     nil)
                                ([err] (string err)))
                      deadline (+ (os/clock :monotonic) 15)]
                  (while (and (nil? refused) pid (lease/process-alive? pid) (< (os/clock :monotonic) deadline))
                    (ev/sleep 0.05))
                  (cond
                    (not (and pid (lease/process-alive? pid)))
                    (array/push (pairs :ok) [p (string "stopped the runtime daemon" (if pid (string " (pid " pid ")") ""))])
                    (not force) (array/push (pairs :bad) [p (if refused (string "shutdown request failed: " refused)
                                                                "the runtime daemon did not stop; retry with --force")])
                    (force-kill dir info endpoint) (array/push (pairs :ok) [p (string "force-killed the unresponsive runtime daemon (pid " pid ")")])
                    (array/push (pairs :bad) [p (string "could not safely stop daemon (pid " pid "); it survived SIGKILL")])))))
  (emit))
