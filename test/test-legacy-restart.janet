# The TypeScript daemon's update handoff (restore.rs's legacy rows, the
# contract's "Daemon and TUI handoff"): `update
# --internal-update-restart-coordinator` against a fake TypeScript daemon,
# with this build's daemon started (kept) in a temporary HOME and stopped
# with `shutdown --force`.

(use ./harness)
(import ../src/std/json :as json)
(import ../src/runtime/daemon :as daemon)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/legacy_restore :as legacy-restore)
(import ../src/cli/registry :as registry)
(import ../src/cli/legacy_restart :as legacy-restart)
(import ../src/std/sha256 :as sha256)
(import ../src/session :as session)
(import ./fake_ts_daemon :as fake-daemon)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-legacy-restart-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def bin (string (os/cwd) "/bin/prime-agent"))
(def ts-schema "protocol-7-schema-29-0aa1b2c3d4e5")

(defn- fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(defn- run-cli
  "Run bin/prime-agent with `args` and agent dir `dir` (yielding, so the fake daemon serves): {:code :out :err}."
  [args dir]
  (def p (os/spawn [(or (dyn *executable*) "janet") bin ;args] :pe
                   (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp "TMPDIR" tmp}
                          {:out :pipe :err :pipe :in :pipe})))
  (:close (p :in))
  (def out (ev/read (p :out) :all))
  (def err (ev/read (p :err) :all))
  {:code (os/proc-wait p) :out (string out) :err (string err)})

(defn- wait-for [pred what]
  (def deadline (+ (os/clock :monotonic) 60))
  (var v (pred))
  (while (and (not v) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.05)
    (set v (pred)))
  (or v (errorf "timed out waiting for %s" what)))

(defn- transcript-file
  "A TypeScript session file of `id` on the faux model: a question and its answer."
  [dir id cwd]
  (def path (string dir "/" id ".jsonl"))
  (def t "2026-11-02T00:00:00.000Z")
  (spit path (string/join
               (map |(string (json/encode $) "\n")
                    [{:type "session" :version 3 :id id :timestamp t :cwd cwd}
                     {:type "model_change" :id "m0" :parentId :null :timestamp t :provider "faux" :modelId "faux"}
                     {:type "message" :id "u1" :parentId "m0" :timestamp t
                      :message {:role "user" :content "first question" :timestamp 1}}])))
  path)

(defn- coordinate [dir socket status & more]
  (run-cli ["update" "--internal-update-restart-coordinator" "--daemon-socket" socket
            "--internal-update-restart-status" status ;more] dir))

(deftest the-coordinator-moves-the-typescript-daemons-sessions-onto-this-build
  (def dir (fresh-dir "agent"))
  (def work (fresh-dir "work"))
  (def files (fresh-dir "ts-sessions"))
  (def origin "0199a000-0000-7000-8000-0000000000a1")
  (def idle "0199a000-0000-7000-8000-0000000000a2")
  (def manifest
    {:formatVersion 1 :createdAt "2026-11-02T00:00:00.000Z"
     :sessions [{:activeSessionId origin :sessionId origin :sessionFile (transcript-file files origin work) :cwd work
                 :config {} :shouldResume true :wasStreaming true :wasCompacting false :wasBashRunning false
                 :hadRunningRlmChildren false :wasRetrying false :hadAcceptedPromptInFlight false
                 :queue {:nextTurn [{:role "custom" :customType "note" :content "carried over" :display true}]}}
                {:activeSessionId idle :sessionId idle :sessionFile (transcript-file files idle work) :cwd work
                 :config {} :shouldResume false :wasStreaming false :wasCompacting false :wasBashRunning false
                 :hadRunningRlmChildren false :wasRetrying false :hadAcceptedPromptInFlight false
                 :queue {:actions {:formatVersion 1
                                   :actions [{:id "a1" :payload {:kind "turn" :text "queued follow-up"}}]}}}]})
  (def socket (string tmp "/ts/daemon.sock"))
  (def ts (fake-daemon/serve socket ts-schema :manifest manifest))
  (def status (string dir "/update-restarts/r1.json"))
  (os/mkdir (string dir "/update-restarts"))
  # The earlier release starts the handoff's status.
  (spit status (json/encode {:requestId "r1" :phase "starting"}))
  (defer (do ((ts :close)) (run-cli ["shutdown" "--force"] dir))
    (def r (coordinate dir socket status "--internal-update-restart-origin" origin))
    (is= [0 "Restored 2 of 2 sessions of the earlier daemon on this build.\n"] [(r :code) (r :out)])
    (unless (zero? (r :code)) (eprint (r :err)))
    (is= @["prepare_update_restart" "shutdown"] (map |($ "type") (ts :requests)))
    (is= @[(string "daemon_r1-prepare") (string "daemon_r1-shutdown")] (map |($ "id") (ts :requests)))
    (def kept (json/decode (slurp status)))
    (is= {:version 1 :requestId "r1" :phase "complete" :counts {:total 2 :restored 2 :resumed 1 :failed 0}
          :predecessor {:pid (ts :pid)}}
         {:version (kept :version) :requestId (kept :requestId) :phase (kept :phase) :counts (kept :counts)
          :predecessor {:pid (get-in kept [:predecessor :pid])}})
    (def c (daemon/connect dir))
    (defer ((c :close))
      # The origin row: the update notice and the carried message saved, its
      # cut-off turn continued; the other row's queued follow-up run.
      (def texts (fn [id] (map |($ :text) ((c :call) "session.messages" {:id id}))))
      (wait-for |(index-of runtime/continuation-prompt (texts origin)) "the continuation")
      # The earlier daemon's kernel is gone: the restored session is told so.
      (def reset "[harness] This session was restored from its transcript with a fresh kernel: definitions from earlier cells are gone; define again what you still need.")
      (is= @["first question" reset
             (string "[update-complete]\n\nPrime Agent updated to v" registry/version
                     ". This daemon session was restored after the update.")
             "carried over" runtime/continuation-prompt]
           (array/slice (texts origin) 0 5))
      (wait-for |(index-of "queued follow-up" (texts idle)) "the restored follow-up")
      (is= @["first question" reset "queued follow-up"] (array/slice (texts idle) 0 3)))))

(deftest nothing-on-the-socket-skips-the-handoff
  (def dir (fresh-dir "skipped"))
  (def status (string dir "/update-restarts/r2.json"))
  (def r (coordinate dir (string tmp "/none/daemon.sock") status))
  (is= [0 "skipped"] [(r :code) ((json/decode (slurp status)) :phase)])
  # A status outside the agent dir's update-restarts is refused.
  (is= 1 ((coordinate dir (string tmp "/none/daemon.sock") (string tmp "/elsewhere.json")) :code)))

(deftest a-daemon-that-cannot-be-identified-fails-the-handoff-and-is-not-commanded
  # pa-cli legacy_restart: a daemon that answers on the socket without a
  # hello is not an absent one, and one whose hello names no supervisor
  # process cannot be waited for; neither is prepared or stopped.
  (def dir (fresh-dir "unidentified"))
  (os/mkdir (string dir "/update-restarts"))
  (each [name opts] [["silent" {:silent true}] ["anonymous" {:anonymous true}]]
    (def socket (string tmp "/" name "/daemon.sock"))
    (def ts (fake-daemon/serve socket ts-schema :manifest {:formatVersion 1 :sessions []} ;(kvs opts)))
    (def status (string dir "/update-restarts/" name ".json"))
    (defer ((ts :close))
      (def r (coordinate dir socket status))
      (is= [1 "failed" @[]] [(r :code) ((json/decode (slurp status)) :phase) (ts :requests)]))))

(deftest a-restore-refuses-actions-it-cannot-keep-before-queuing-any
  (def rt (runtime/make-runtime (fresh-dir "rt")))
  (def work (fresh-dir "work-rt"))
  (def id "0199a000-0000-7000-8000-0000000000a3")
  (defer (runtime/shutdown rt)
    (def row {:sessionId id :sessionFile (transcript-file (fresh-dir "files-rt") id work)
              :queue {:actions {:formatVersion 1
                                :actions [{:id "a1" :payload {:kind "turn" :text "fine"}}
                                          {:id "a2" :payload {:kind "turn" :text "x" :customMessage {:customType "y"}}}]}}})
    (is= "Session action a2 carries a custom message, which the runtime daemon does not restore"
         (try (legacy-restore/restore rt row false "1") ([err] err)))
    (is= nil (get-in rt [:sessions id]))))

(defn- row
  "A manifest row of session `id`'s TypeScript file under `files`, idle."
  [files id work &opt meta]
  {:activeSessionId (string "active-" id) :sessionId id :sessionFile (transcript-file files id work) :cwd work
   :config {} :shouldResume false :runtimeMetadata meta :queue {:nextTurn []}})

(deftest a-lost-prepare-reply-goes-on-with-the-manifest-the-old-daemon-wrote
  # pa-cli legacy_restart.rs lost_prepare_reply_adopts_durable_manifest_before_shutdown:
  # the old daemon commits its manifest to disk, then the answer is lost.
  (def dir (fresh-dir "lost"))
  (def work (fresh-dir "work-lost"))
  (def id "0199a000-0000-7000-8000-0000000000b1")
  (def socket (string tmp "/lost/daemon.sock"))
  (def key (sha256/digest socket))
  (def manifest {:formatVersion 1 :createdAt "2026-11-02T00:00:00.000Z"
                 :sessions [(row (fresh-dir "files-lost") id work)]})
  (def ts (fake-daemon/serve socket ts-schema :manifest manifest
                             :lose-reply (string dir "/daemon-update-restarts/" key ".json")))
  (def status (string dir "/update-restarts/r3.json"))
  (os/mkdir (string dir "/update-restarts"))
  (spit status (json/encode {:requestId "r3" :phase "starting"}))
  (defer (do ((ts :close)) (run-cli ["shutdown" "--force"] dir))
    (def r (coordinate dir socket status))
    (is= [0 "Restored 1 of 1 sessions of the earlier daemon on this build.\n"] [(r :code) (r :out)])
    # The stop is its own envelope, so the old daemon does not replay the prepare.
    (is= @["daemon_r3-prepare" "daemon_r3-shutdown"] (map |($ "id") (ts :requests)))
    (is= @[] (os/dir (string dir "/legacy-update-recovery")))))

(deftest a-checkpoint-for-another-release-fails-the-handoff-and-is-kept
  # absent_daemon_does_not_skip_an_incompatible_recovery_checkpoint
  (def dir (fresh-dir "other-release"))
  (def socket (string tmp "/absent/daemon.sock"))
  (def checkpoint (string dir "/legacy-update-recovery/" (sha256/digest socket) ".json"))
  (os/execute ["mkdir" "-p" (string dir "/legacy-update-recovery")] :p)
  (spit checkpoint (json/encode (merge (legacy-restart/roster {:formatVersion 1 :sessions []} {:pid 42} socket "r4" nil)
                                       {:version "a-different-release"})))
  (def status (string dir "/update-restarts/r4.json"))
  (is= [1 "failed" "legacy recovery checkpoint does not match this socket and installed release" true]
       (let [r (coordinate dir socket status) kept (json/decode (slurp status))]
         [(r :code) (kept :phase) (kept :message) (truthy? (os/stat checkpoint))])))

(deftest an-attempt-whose-manifest-was-not-written-since-is-not-adopted
  # persisted_manifest_must_be_new_for_the_recorded_attempt: the manifest on
  # disk is the one from before the attempt, so the attempt stays pending.
  (def dir (fresh-dir "pending"))
  (def socket (string tmp "/pending/daemon.sock"))
  (def key (sha256/digest socket))
  (def source (string dir "/daemon-update-restarts/" key ".json"))
  (os/execute ["mkdir" "-p" (string dir "/daemon-update-restarts") (string dir "/legacy-update-recovery")] :p)
  (spit source (json/encode {:formatVersion 1 :createdAt "old" :sessions []}))
  (spit (string dir "/legacy-update-recovery/" key ".attempt.json")
        (json/encode {:socket socket :version registry/version :startedAt 0 :requestId "old-attempt"
                      :predecessor {:pid 42 :start "start" :generation "generation"}
                      :previousDigest (sha256/digest (slurp source))}))
  (def status (string dir "/update-restarts/r5.json"))
  (is= [1 "preparation attempt is pending; retain it until its manifest is available" false]
       (let [r (coordinate dir socket status)]
         [(r :code) ((json/decode (slurp status)) :message)
          (truthy? (os/stat (string dir "/legacy-update-recovery/" key ".json")))])))

(deftest a-refused-prepare-stops-nothing-and-leaves-no-attempt
  # preparation_refusal_reports_failure_without_stopping_the_old_daemon
  (def dir (fresh-dir "refused"))
  (def socket (string tmp "/refused/daemon.sock"))
  (def ts (fake-daemon/serve socket ts-schema))
  (def status (string dir "/update-restarts/r6.json"))
  (defer ((ts :close))
    (def r (coordinate dir socket status))
    (is= [1 "failed" "The earlier daemon did not prepare its restart: preparation refused"
          @["prepare_update_restart"] @[]]
         [(r :code) ((json/decode (slurp status)) :phase) ((json/decode (slurp status)) :message)
          (map |($ "type") (ts :requests)) (os/dir (string dir "/legacy-update-recovery"))])))

(deftest the-checkpoint-restores-parents-before-their-subagents
  # legacy_roster.rs convert: a subagent's parent by session id, active id or
  # file; rows of one depth keep their order; a cycle is refused.
  (def rows [{:sessionId "c" :activeSessionId "ac" :sessionFile "/c" :runtimeMetadata {:kind "subagent" :parentActiveSessionId "ab"}}
             {:sessionId "b" :activeSessionId "ab" :sessionFile "/b" :runtimeMetadata {:kind "subagent" :parentSessionFile "/a"}}
             {:sessionId "a" :activeSessionId "aa" :sessionFile "/a"}
             {:sessionId "d" :activeSessionId "ad" :sessionFile "/d" :runtimeMetadata {:kind "top-level"}}])
  (is= @["a" "d" "b" "c"]
       (map |($ :sessionId) ((legacy-restart/roster {:formatVersion 1 :sessions rows} {:pid 1} "/s" "r" nil) :sessions)))
  (is= "TypeScript checkpoint contains cyclic session parents"
       (try (legacy-restart/roster {:formatVersion 1
                                    :sessions [{:sessionId "x" :activeSessionId "ax" :sessionFile "/x" :runtimeMetadata {:kind "subagent" :parentSessionId "y"}}
                                               {:sessionId "y" :activeSessionId "ay" :sessionFile "/y" :runtimeMetadata {:kind "subagent" :parentSessionId "x"}}]}
                                   {:pid 1} "/s" "r" nil)
         ([err] err))))

(deftest a-restored-session-runs-in-the-rows-working-directory
  # The runtime daemon's restore opens a row as `session.create {path, cwd}`:
  # the row's cwd over its transcript header's.
  (def rt (runtime/make-runtime (fresh-dir "rt-cwd")))
  (def moved (fresh-dir "moved"))
  (def id "0199a000-0000-7000-8000-0000000000b2")
  (defer (runtime/shutdown rt)
    (legacy-restore/restore rt (merge (row (fresh-dir "files-cwd") id (fresh-dir "header-cwd")) {:cwd moved}) false "1")
    (is= [moved moved] [(get-in rt [:sessions id :session :scope :cwd]) ((session/record (rt :store) id) :cwd)])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
