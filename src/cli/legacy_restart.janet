# The TypeScript daemon's update handoff (docs/legacy-upgrade-contract.md,
# "Daemon and TUI handoff"): a TypeScript release that installed this build
# runs
#
#   prime-agent update --internal-update-restart-coordinator
#     --daemon-socket SOCKET --internal-update-restart-status STATUS
#     [--internal-update-restart-origin SESSION_ID]
#
# and this coordinator moves its daemon's sessions onto this build's: it
# asks the old daemon on SOCKET to prepare (`prepare_update_restart`, whose
# reply is the manifest of its sessions), stops it with its own `shutdown`,
# waits for its supervisor to exit, starts this build's daemon (a kept
# launch) and restores each manifest row there
# (src/runtime/legacy_restore.janet). Its progress is the status file, v1,
# rewritten atomically at each phase and every second as a heartbeat:
# starting -> preparing -> stopping -> starting_daemon -> restoring ->
# complete, or skipped (no daemon answered) or failed (with its message).
# It sends no signal: an old daemon that does not stop is reported.

(import ../std/json :as json)
(import ../lease :as lease)
(import ../locked_file :as locked-file)
(import ../transcript :as transcript)
(import ../runtime/daemon :as daemon)
(import ../runtime/keeper :as keeper)
(import ./legacy_daemon :as legacy-daemon)
(import ./registry :as registry)

(def flag "The flag that selects the coordinator." "--internal-update-restart-coordinator")

(def prepare-timeout "Seconds the old daemon has to drain and answer the prepare." 120)

(defn- legacy-status?
  ```Whether an existing status file is a handoff the old release started:
  a string requestId, phase "starting" and no "state".```
  [kept]
  (and (string? (kept "requestId")) (= (kept "phase") "starting") (nil? (kept "state"))))

(defn- wait-until [secs ok?]
  (def until (+ (os/clock :monotonic) secs))
  (var done (ok?))
  (while (and (not done) (< (os/clock :monotonic) until))
    (ev/sleep 0.05)
    (set done (ok?)))
  done)

(defn- this-daemon
  "A client of this build's daemon for agent dir `dir`, started (kept) when none answers."
  [dir launch env]
  (def attempt (fn [] (try (daemon/connect dir) ([_] nil))))
  (or (attempt)
      (do
        # Detached from this process's streams: the caller reading them to
        # their end is not held open by the daemon.
        (os/spawn [;launch "--mode" "daemon" "--agent-dir" dir] :pde
                  (merge env {keeper/keeper-env "1" :out (os/open "/dev/null" :w) :err (os/open "/dev/null" :w)}))
        (var c nil)
        (wait-until 30 |(set c (attempt)))
        (or c (errorf "this build's daemon for %s did not start" dir)))))

(defn run
  ```Run the coordinator with the update's `args`; `socket` is the old
  daemon's socket (--daemon-socket), `dir` the agent dir, `launch` the
  command that starts this build. Returns the exit code: 0 when every
  session was restored (or nothing was running), 1 otherwise.```
  [args &named socket dir launch env]
  (def opts @{})
  (def [parsed perr]
    (protect
      (var i 0)
      (while (< i (length args))
        (def value (fn [] (or (get args (inc i)) (errorf "Missing value for %s." (args i)))))
        (case (args i)
          "--internal-update-restart-coordinator" (++ i)
          "--internal-update-restart-status" (do (put opts :status (value)) (+= i 2))
          "--internal-update-restart-origin" (do (put opts :origin (value)) (+= i 2))
          (errorf "Unknown option for the update restart coordinator: %s" (args i))))))
  (def status-path (opts :status))
  (def origin (opts :origin))
  (def restarts (string dir "/update-restarts/"))
  (cond
    (not parsed) (do (eprint "Error: " perr) 1)
    (nil? socket) (do (eprint "Error: the update restart coordinator needs --daemon-socket") 1)
    (nil? status-path) (do (eprint "Error: the update restart coordinator needs --internal-update-restart-status") 1)
    (not (string/has-prefix? restarts status-path))
    (do (eprint "Error: the restart status must be under " restarts) 1)
    (let [kept (when (os/stat status-path) (try (json/decode (slurp status-path) :string) ([_] {})))]
      (if (and kept (not (legacy-status? kept)))
        (do (eprint "Error: " status-path " is not a handoff the earlier release started") 1)
        (let [now (transcript/iso-time (transcript/now-ms))
              pid (lease/own-pid)
              status @{:version 1 :requestId (or (get kept "requestId") (string "restart-" (transcript/now-ms) "-" pid))
                       :socketPath socket :phase "starting"
                       :coordinator {:pid pid :processStartId (lease/process-start-id pid)}
                       :counts @{:total 0 :restored 0 :resumed 0 :failed 0}
                       :startedAt now :updatedAt now :heartbeatAt now}
              failures @[]]
          (defn write []
            (def at (transcript/iso-time (transcript/now-ms)))
            (put status :updatedAt at)
            (put status :heartbeatAt at)
            (unless (empty? failures) (put status :failures failures))
            (locked-file/write-private status-path (json/encode status)))
          (defn phase [p &opt message]
            (put status :phase p)
            (when message (put status :message message))
            (write))
          (write)
          (def heartbeat (ev/go (fn [] (forever (ev/sleep 1) (write))) nil (ev/chan 1)))
          (def rid (status :requestId))
          (def [ok code]
            (protect
              (defer (ev/cancel heartbeat "done")
                (def hello (legacy-daemon/hello socket))
                # A daemon that answers without a hello is not an absent one.
                (when (= hello :no-hello)
                  (error "A daemon answers on the socket but did not identify itself; it was left running"))
                (if (= hello :stale)
                  (do (phase "skipped" "No earlier daemon answered on the socket.")
                    (print "No earlier daemon was running; nothing to restore.")
                    0)
                  (do
                    # Its exit is what the stop waits for: no pid, no handoff.
                    (def predecessor (hello "supervisorPid"))
                    (unless (and (int? predecessor) (pos? predecessor))
                      (error "The earlier daemon supplied no process identity"))
                    (put status :predecessor {:pid predecessor :buildId (get-in hello ["runtime" "buildId"])})
                    (phase "preparing")
                    (def prepared (legacy-daemon/request socket {"type" "prepare_update_restart"} (string "daemon_" rid "-prepare")
                                                         :client-id "prime-agent-update" :secs prepare-timeout))
                    (unless (get prepared "success")
                      (errorf "The earlier daemon did not prepare its restart: %s"
                              (or (get prepared "error") "no answer")))
                    # Rows keep keyword keys for the restore method's params.
                    (def manifest (json/decode (json/encode (prepared "data"))))
                    (def rows (get manifest :sessions []))
                    (put (status :counts) :total (length rows))
                    (phase "stopping")
                    (legacy-daemon/request socket {"type" "shutdown"} (string "daemon_" rid "-shutdown")
                                           :client-id "prime-agent-update")
                    (unless (wait-until 60 |(not (lease/process-alive? predecessor)))
                      (errorf "The earlier daemon (pid %d) did not stop" predecessor))
                    (phase "starting_daemon")
                    (def c (this-daemon dir launch env))
                    (put status :successor {:buildId registry/version})
                    (defer ((c :close))
                      (phase "restoring")
                      (each row rows
                        (def sid (or (row :activeSessionId) (row :sessionId)))
                        (def [done r] (protect ((c :call) "session.restore_legacy"
                                                {:row row :origin (= sid origin) :version registry/version})))
                        (if done
                          (do (put (status :counts) :restored (inc (get-in status [:counts :restored])))
                            (when (r :resumed) (put (status :counts) :resumed (inc (get-in status [:counts :resumed])))))
                          (do (put (status :counts) :failed (inc (get-in status [:counts :failed])))
                            (array/push failures {:sessionId sid :message (string r)})))
                        (write)))
                    (phase "complete")
                    (printf "Restored %d of %d sessions of the earlier daemon on this build."
                            (get-in status [:counts :restored]) (length rows))
                    (if (empty? failures) 0 1))))))
          (if ok
            code
            (do (phase "failed" (string code))
              (eprint "Error: " code)
              1)))))))
