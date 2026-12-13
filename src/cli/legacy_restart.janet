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
#
# A prepare whose reply is lost (pa-cli legacy_restart.rs): the old daemon
# writes its manifest to `<agent dir>/daemon-update-restarts/<key>.json`
# (`key` the socket path's SHA-256) before it answers, so the coordinator
# records the attempt (`legacy-update-recovery/<key>.attempt.json`: the
# predecessor's identity, the manifest's digest before it, when it started)
# ahead of the request, and a manifest written since then is the attempt's.
# The manifest it goes on with is kept as the checkpoint
# (`legacy-update-recovery/<key>.json`) until every row is restored, so a
# coordinator run again (the old daemon gone by then, or still the same
# process) restores the same rows; one recorded for another predecessor,
# socket or release is refused. The rows are restored parents first (their
# `runtimeMetadata`'s subagent parents, legacy_roster.rs).

(import ../std/json :as json)
(import ../std/sha256 :as sha256)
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

(defn roster
  ```The checkpoint of `manifest` (the old daemon's prepare answer) for
  `predecessor` on `socket` (legacy_roster.rs convert): every row named,
  no session or active id twice, a subagent's parent resolved from its
  `runtimeMetadata` (`parentSessionId`, else `parentActiveSessionId` or
  `parentSessionFile` of another row) without a cycle, and the rows ordered
  parents first.```
  [manifest predecessor socket rid origin]
  (unless (= 1 (get manifest :formatVersion)) (error "unsupported TypeScript update checkpoint version"))
  (def rows (get manifest :sessions []))
  (def by-active @{})
  (def by-file @{})
  (def ids @{})
  (each row rows
    (unless (all |(and (string? (row $)) (not (empty? (row $)))) [:sessionId :activeSessionId :sessionFile])
      (error "TypeScript checkpoint contains an empty session identity"))
    (when (ids (row :sessionId)) (error "TypeScript checkpoint contains duplicate session ids"))
    (when (by-active (row :activeSessionId)) (error "TypeScript checkpoint contains duplicate active session ids"))
    (put ids (row :sessionId) true)
    (put by-active (row :activeSessionId) (row :sessionId))
    (put by-file (row :sessionFile) (row :sessionId)))
  (def parents @{})
  (each row rows
    (def meta (get row :runtimeMetadata {}))
    (def kind (get meta :kind "top-level"))
    (unless (index-of kind ["subagent" "top-level"]) (errorf "unsupported TypeScript session kind: %v" kind))
    (put parents (row :sessionId) (or (meta :parentSessionId) (by-active (meta :parentActiveSessionId))
                                      (by-file (meta :parentSessionFile)))))
  (defn depth [id]
    (var n 0)
    (def seen @{id true})
    (var p (parents id))
    (while p
      (when (seen p) (error "TypeScript checkpoint contains cyclic session parents"))
      (put seen p true)
      (++ n)
      (set p (parents p)))
    n)
  (def depths (tabseq [row :in rows] (row :sessionId) (depth (row :sessionId))))
  {:formatVersion 1 :legacyTsRestart true :socket socket :version registry/version :requestId rid
   :origin origin :predecessor predecessor
   # sort-by is stable: rows of one depth keep the manifest's order.
   :sessions (sort-by |(depths ($ :sessionId)) (array ;rows))})

(defn- checked
  "`kept` (a checkpoint), refused unless it is for `socket` and this release."
  [kept socket]
  (unless (and (= socket (kept :socket)) (= registry/version (kept :version)) (= 1 (kept :formatVersion))
               (= true (kept :legacyTsRestart)))
    (error "legacy recovery checkpoint does not match this socket and installed release"))
  kept)

(defn- recovered
  ```The checkpoint to go on with for `socket`, or nil (recover_prepared): the
  one kept, else the manifest the old daemon wrote since the recorded
  attempt (kept as the checkpoint). `live`, the identity of the daemon
  answering now (nil when none does), must be the one they were made for.```
  [paths socket live]
  (if-let [text (when (os/stat (paths :roster)) (slurp (paths :roster)))]
    (let [kept (checked (json/decode text) socket)]
      (when (and live (not= live (kept :predecessor)))
        (error "recovery checkpoint belongs to another predecessor"))
      kept)
    (when-let [text (when (os/stat (paths :attempt)) (slurp (paths :attempt)))]
      (def attempt (json/decode text))
      (unless (and (= socket (attempt :socket)) (= registry/version (attempt :version)))
        (error "prepared attempt belongs to another socket or release"))
      (def recorded (attempt :predecessor))
      (unless (and (pos? (get recorded :pid 0)) (recorded :start) (recorded :generation))
        (error "prepared attempt has no fixed predecessor identity"))
      (when (and live (not= live recorded)) (error "prepared attempt belongs to another predecessor"))
      (when-let [source (when (os/stat (paths :source)) (slurp (paths :source)))]
        (unless (= (attempt :previousDigest) (sha256/digest source))
          (unless (>= (+ 1000 (* 1000 (os/stat (paths :source) :modified))) (attempt :startedAt))
            (error "TypeScript recovery manifest is stale"))
          (def kept (roster (json/decode source) recorded socket (attempt :requestId) (attempt :origin)))
          (locked-file/write-private (paths :roster) (json/encode kept))
          (checked kept socket))))))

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
              failures @[]
              key (sha256/digest socket)
              paths {:roster (string dir "/legacy-update-recovery/" key ".json")
                     :attempt (string dir "/legacy-update-recovery/" key ".attempt.json")
                     :source (string dir "/daemon-update-restarts/" key ".json")}]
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
          (defn exited [predecessor]
            (unless (wait-until 60 |(not (lease/process-alive? (predecessor :pid))))
              (errorf "The earlier daemon (pid %d) did not stop" (predecessor :pid))))
          (defn restore [checkpoint]
            (def rows (checkpoint :sessions))
            (put (status :counts) :total (length rows))
            (phase "starting_daemon")
            (def c (this-daemon dir launch env))
            (put status :successor {:buildId registry/version})
            (defer ((c :close))
              (phase "restoring")
              (each row rows
                (def sid (or (row :activeSessionId) (row :sessionId)))
                (def [done r] (protect ((c :call) "session.restore_legacy"
                                        {:row row :origin (= sid (checkpoint :origin)) :version registry/version})))
                (if done
                  (do (put (status :counts) :restored (inc (get-in status [:counts :restored])))
                    (when (r :resumed) (put (status :counts) :resumed (inc (get-in status [:counts :resumed])))))
                  (do (put (status :counts) :failed (inc (get-in status [:counts :failed])))
                    (array/push failures {:sessionId sid :message (string r)})))
                (write)))
            (phase "complete")
            # Kept for a deliberate retry while a row failed.
            (when (empty? failures)
              (os/rm (paths :roster))
              (when (os/stat (paths :attempt)) (os/rm (paths :attempt))))
            (printf "Restored %d of %d sessions of the earlier daemon on this build."
                    (get-in status [:counts :restored]) (length rows))
            (if (empty? failures) 0 1))
          (write)
          (def heartbeat (ev/go (fn [] (forever (ev/sleep 1) (write))) nil (ev/chan 1)))
          (def rid (status :requestId))
          (def [ok code]
            (protect
              (defer (ev/cancel heartbeat "done")
                (def hello (legacy-daemon/hello socket))
                (cond
                  # A daemon that answers without a hello is not an absent one.
                  (= hello :no-hello)
                  (error "A daemon answers on the socket but did not identify itself; it was left running")
                  # None answers: a checkpoint an earlier run kept is restored
                  # once its predecessor is gone.
                  (= hello :stale)
                  (if-let [checkpoint (recovered paths socket nil)]
                    (do (put status :predecessor {:pid (get-in checkpoint [:predecessor :pid])})
                      (exited (checkpoint :predecessor))
                      (restore checkpoint))
                    (do
                      (when (os/stat (paths :attempt))
                        (error "preparation attempt is pending; retain it until its manifest is available"))
                      (phase "skipped" "No earlier daemon was running; nothing to restore.")
                      (print "No earlier daemon was running; nothing to restore.")
                      0))
                  (do
                    # Its exit is what the stop waits for: no pid, no handoff.
                    (def predecessor (legacy-daemon/identity hello))
                    (unless (and (int? (predecessor :pid)) (pos? (predecessor :pid)))
                      (error "The earlier daemon supplied no process identity"))
                    (put status :predecessor {:pid (predecessor :pid) :buildId (get-in hello ["runtime" "buildId"])})
                    (phase "preparing")
                    (def checkpoint
                      (or (recovered paths socket predecessor)
                          (do
                            (when (os/stat (paths :attempt))
                              (error "preparation attempt is pending; retry after its manifest is durable"))
                            # Recorded before the request: the old daemon commits and
                            # stops its workers before it answers, so a lost answer
                            # is recovered from the manifest it wrote.
                            (locked-file/write-private
                              (paths :attempt)
                              (json/encode {:socket socket :version registry/version :predecessor predecessor
                                            :startedAt (transcript/now-ms) :requestId rid :origin origin
                                            :previousDigest (when (os/stat (paths :source)) (sha256/digest (slurp (paths :source))))}))
                            (def prepared (legacy-daemon/request socket {"type" "prepare_update_restart"} (string "daemon_" rid "-prepare")
                                                                 :client-id "prime-agent-update" :predecessor predecessor
                                                                 :secs prepare-timeout))
                            (if (and (dictionary? prepared) (prepared "success"))
                              (let [kept (roster (json/decode (json/encode (prepared "data"))) predecessor socket rid origin)]
                                (locked-file/write-private (paths :roster) (json/encode kept))
                                kept)
                              (or (recovered paths socket predecessor)
                                  (do
                                    # A refusal (or another daemon) is definitive: the
                                    # attempt would block a fresh one.
                                    (when (or (= prepared :replaced) (dictionary? prepared)) (os/rm (paths :attempt)))
                                    (errorf "The earlier daemon did not prepare its restart: %s"
                                            (cond (= prepared :replaced) "another daemon answers on the socket"
                                                  (dictionary? prepared) (or (prepared "error") "refused")
                                                  "no answer"))))))))
                    (put (status :counts) :total (length (checkpoint :sessions)))
                    (phase "stopping")
                    # A lost answer can close the connection too: the stop
                    # goes only to the daemon that was prepared.
                    (when (= :replaced (legacy-daemon/request socket {"type" "shutdown"} (string "daemon_" rid "-shutdown")
                                                              :client-id "prime-agent-update" :predecessor predecessor))
                      (error "The earlier daemon changed before its shutdown"))
                    (exited predecessor)
                    (restore checkpoint))))))
          (if ok
            code
            (do (phase "failed" (string code))
              (eprint "Error: " code)
              1)))))))
