# The daemon's scheduled jobs end to end: a kernel's `event-define` fires as
# a turn, and a restart fires a due job exactly once (the W8 verifier).
(use ./harness)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/schedules :as schedules)
(import ../src/runtime/rpc :as rpc)
(import ../src/cron/jobs :as jobs)
(import ../src/cron/store :as store)
(import ../src/cron/heartbeats :as heartbeats)
(import ../src/cron/scheduler :as scheduler)
(import ../src/runtime/bus :as bus)
(import ../src/session :as session)
(import ../src/transcript :as transcript)
(import ../src/boot_import :as boot-import)

(def tmp (temp-dir "cron-rt"))
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(defn until
  "Wait until (probe) is truthy, checking every 20 ms; fail after `seconds`."
  [seconds what probe]
  (def deadline (+ (os/clock :monotonic) seconds))
  (var v (probe))
  (while (not v)
    (when (> (os/clock :monotonic) deadline) (errorf "timed out waiting for %s" what))
    (ev/sleep 0.02)
    (set v (probe)))
  v)

(defn said [rt id text]
  (length (filter |(and (= ($ :role) "user") (= ($ :text) text)) (runtime/messages rt id))))

(defn stop [rt]
  (schedules/stop (rt :schedules))
  (runtime/shutdown rt))

(deftest a-kernel-scheduled-job-runs-its-prompt-as-a-turn
  (def dir (fresh-dir "kernel"))
  (def clock @[(jobs/now-ms)])
  (def rt (runtime/make-runtime dir))
  (def sch (schedules/start rt :clock (fn [] (clock 0))))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux"
                                  :script @[{:code `(event-define "nightly" :kind "schedule" :prompt "scheduled ping" :timer {:at "in 10m"})`}
                                            {:text "armed"} {:text "pong"}]})
  (def t (runtime/prompt rt "s1" "arm it"))
  (is= "done" ((runtime/wait-task rt (t :id) 30) :status))
  (def [job] (store/read-jobs (sch :store)))
  (is= ["repl_schedule" "nightly" "once" "s1"] [(job :source) (job :label) (get-in job [:schedule :kind]) (job :activeSessionId)])
  (is (zero? (said rt "s1" "scheduled ping")))
  # Ten minutes pass: the woken timer fires the job as a turn.
  (put clock 0 (+ (clock 0) 600001))
  (scheduler/wake (sch :scheduler))
  (until 30 "the job to run" |(= "completed" ((first (store/read-jobs (sch :store))) :status)))
  (is= 1 (said rt "s1" "scheduled ping"))
  (is= 1 ((first (store/read-jobs (sch :store))) :runCount))
  (stop rt))

(deftest a-session-replaced-by-a-fork-keeps-its-scheduled-jobs
  # replace.rs: a fork_entry's session goes on under its id, and its armed
  # job fires there, never in the archive of its old transcript.
  (def dir (fresh-dir "fork"))
  (def clock @[(jobs/now-ms)])
  (def rt (runtime/make-runtime dir))
  (def sch (schedules/start rt :clock (fn [] (clock 0))))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux"
                                  :script @[{:code `(event-define "nightly" :kind "schedule" :prompt "scheduled ping" :timer {:at "in 10m"})`}
                                            {:text "armed"} {:text "pong"}]})
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "s1" "arm it") :id) 30) :status))
  (runtime/prompt rt "s1" "second")
  (def second (until 30 "the second turn"
                     |(find |(= (transcript/content-text (get-in $ [:message :content])) "second") (session/transcript-rows (rt :store) "s1"))))
  (until 30 "the second turn to settle" |(nil? (get-in rt [:sessions "s1" :lane :running])))
  (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil))
                       {:id 1 :method "session.fork_entry" :params {:id "s1" :entryId (second :id) :position "before"}}))
  (is= "second" (get-in r [:result :selectedText]))
  (put clock 0 (+ (clock 0) 600001))
  (scheduler/wake (sch :scheduler))
  (until 30 "the job to run" |(= "completed" ((first (store/read-jobs (sch :store))) :status)))
  (is= [1 "s1"] [(said rt "s1" "scheduled ping") ((first (store/read-jobs (sch :store))) :activeSessionId)])
  (stop rt))

(deftest a-restart-fires-a-due-job-exactly-once
  (def dir (fresh-dir "restart"))
  (def rt1 (runtime/make-runtime dir))
  (runtime/open-session rt1 "s1" {:create true :cwd tmp :model "faux" :script @[]})
  (runtime/stop-session rt1 "s1")
  # Its every-10m job came due 25 minutes ago while no daemon ran: three
  # slots were missed.
  (def st1 (store/make-store (rt1 :store)))
  (def job (store/create st1 (merge (schedules/binding rt1 "s1")
                                    {:prompt "scheduled ping" :schedule "every 10m"
                                     :now (- (jobs/now-ms) (* 35 60000))})))
  (runtime/shutdown rt1)
  # The next daemon wakes the session and fires the job once.
  (def rt2 (runtime/make-runtime dir))
  (def sch2 (schedules/start rt2 :open-opts {:script @[{:text "pong"} {:text "again?"}]}))
  (def started (jobs/now-ms))
  (until 30 "the job to run" |(= 1 (get (find |(= ($ :id) (job :id)) (store/read-jobs (sch2 :store))) :runCount)))
  (is= 1 (said rt2 "s1" "scheduled ping"))
  (def after (find |(= ($ :id) (job :id)) (store/read-jobs (sch2 :store))))
  # Its next run counts from the fire, not from the missed slots.
  (is (>= (jobs/instant (after :nextRunAt)) (+ started 600000)))
  (is (empty? ((store/state (sch2 :store)) :dispatches)))
  (is= 0 (scheduler/run-due (sch2 :scheduler)))
  (stop rt2)
  # A third daemon has nothing owed: nothing fires again.
  (def rt3 (runtime/make-runtime dir))
  (def sch3 (schedules/start rt3 :open-opts {:script @[]}))
  (is= 0 (scheduler/run-due (sch3 :scheduler)))
  (is (nil? (get-in rt3 [:sessions "s1"])))
  (is= 1 ((find |(= ($ :id) (job :id)) (store/read-jobs (sch3 :store))) :runCount))
  (stop rt3))

(deftest a-due-job-waits-for-the-boot-import-before-it-wakes-its-session
  # The daemon's boot import (src/runtime/daemon.janet) may revive the
  # session a Rust daemon died holding: a job's wake must not open it first.
  (def dir (fresh-dir "gated"))
  (def rt1 (runtime/make-runtime dir))
  (runtime/open-session rt1 "s1" {:create true :cwd tmp :model "faux" :script @[]})
  (runtime/stop-session rt1 "s1")
  (def job (store/create (store/make-store (rt1 :store))
                         (merge (schedules/binding rt1 "s1") {:prompt "scheduled ping" :schedule "every 10m"
                                                              :now (- (jobs/now-ms) (* 15 60000))})))
  (runtime/shutdown rt1)
  (def rt2 (runtime/make-runtime dir))
  (def gate (boot-import/gate (rt2 :store)))
  (put rt2 :boot-import gate)
  (def sch (schedules/start rt2 :open-opts {:script @[{:text "pong"}]}))
  # The job's run waits at the gate (it takes what is given there; the
  # imports close the gate instead), the session still closed.
  (ev/with-deadline 30 (ev/give (gate :done) :imported))
  (is= nil (get-in rt2 [:sessions "s1"]))
  (put rt2 :boot-import nil)
  (until 30 "the job to run" |(= 1 (get (find |(= ($ :id) (job :id)) (store/read-jobs (sch :store))) :runCount)))
  (is= 1 (said rt2 "s1" "scheduled ping"))
  (stop rt2))

(deftest a-fire-a-dying-daemon-claimed-is-released-not-run-again
  (def dir (fresh-dir "claimed"))
  (def rt1 (runtime/make-runtime dir))
  (runtime/open-session rt1 "s1" {:create true :cwd tmp :model "faux" :script @[]})
  (runtime/stop-session rt1 "s1")
  (def st1 (store/make-store (rt1 :store)))
  (def job (store/create st1 (merge (schedules/binding rt1 "s1")
                                    {:prompt "scheduled ping" :schedule "every 10m"
                                     :now (- (jobs/now-ms) 601000)})))
  # The daemon claims the fire, then dies before it settles.
  (is= 1 (length (store/claim-due st1 (jobs/now-ms) (jobs/now-ms))))
  (runtime/shutdown rt1)
  (def rt2 (runtime/make-runtime dir))
  (def sch2 (schedules/start rt2 :open-opts {:script @[]}))
  (def j (find |(= ($ :id) (job :id)) (store/read-jobs (sch2 :store))))
  (is= [store/interrupted-error "active"] [(j :lastError) (j :status)])
  (is (empty? ((store/state (sch2 :store)) :dispatches)))
  (is= 0 (scheduler/run-due (sch2 :scheduler)))
  (is (nil? (get-in rt2 [:sessions "s1"])))
  (stop rt2))

(deftest a-job-of-a-deleted-session-cancels-its-jobs
  (def dir (fresh-dir "gone"))
  (def rt (runtime/make-runtime dir))
  (def sch (schedules/start rt))
  (def job (store/create (sch :store) {:activeSessionId "nobody" :sessionId "nobody" :sessionFile "/x/nobody.jsonl"
                                       :cwd tmp :prompt "ping" :schedule "every 10m"
                                       :now (- (jobs/now-ms) 601000)}))
  (scheduler/wake (sch :scheduler))
  (until 30 "the job to be cancelled" |(= "cancelled" ((first (store/read-jobs (sch :store))) :status)))
  (stop rt))

(deftest a-session-stopped-on-purpose-is-never-woken-by-its-due-job
  # runtime_daemon_e2e schedules.rs: the stop cancels its jobs; a sibling's
  # job, due at the same time, wakes the sibling in the next daemon.
  (def dir (fresh-dir "stopped"))
  (def now (jobs/now-ms))
  (def rt1 (runtime/make-runtime dir))
  (schedules/start rt1 :clock (fn [] now))
  (defn call [method params] (def r (rpc/dispatch rt1 (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result))
  (each id ["stopped" "sibling"]
    (runtime/open-session rt1 id {:create true :cwd tmp :model "faux" :script @[]})
    (call "schedule.add" {:id id :schedule "every 10m" :prompt "scheduled ping"}))
  (is= true (call "session.stop" {:id "stopped"}))
  (stop rt1)
  (def rt2 (runtime/make-runtime dir))
  (def sch2 (schedules/start rt2 :clock (fn [] (+ now 900000)) :open-opts {:script @[{:text "pong"}]}))
  (until 30 "the sibling's job to run"
         |(= 1 (get (find |(= ($ :activeSessionId) "sibling") (store/read-jobs (sch2 :store))) :runCount)))
  (is= 1 (said rt2 "sibling" "scheduled ping"))
  (is= @[["cancelled" 0] ["active" 1]]
       (map |(let [j (find (fn [j] (= (j :activeSessionId) $)) (store/read-jobs (sch2 :store)))] [(j :status) (j :runCount)])
            ["stopped" "sibling"]))
  (is (nil? (get-in rt2 [:sessions "stopped"])))
  (stop rt2))

(deftest a-replacement-cancels-a-sub-agents-heartbeats-and-keeps-its-plain-jobs
  # pa-core session/close.rs: a stop marked `rlmCloseReason` "replaced" (a
  # child closed as its parent's session is replaced) cancels a sub-agent's
  # model heartbeats only; a root's jobs stay, and "shutdown" keeps them all.
  (def dir (fresh-dir "replaced"))
  (def rt (runtime/make-runtime dir))
  (def sch (schedules/start rt))
  (session/create (rt :store) :cwd tmp :model "faux" :id "root")
  (session/create (rt :store) :cwd tmp :model "faux" :id "child" :subagent-of "root")
  (defn call [method params] (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result))
  (each id ["root" "child"]
    (heartbeats/create-rlm-heartbeat (sch :store) (merge (schedules/binding rt id) {:schedule "every 10m" :prompt "keep going"}))
    (store/create (sch :store) (merge (schedules/binding rt id) {:schedule "every 1h" :prompt "sweep"})))
  (throws (call "session.stop" {:id "child" :rlmCloseReason "gone"}) `"gone" is no close reason of a stop (shutdown, replaced)`)
  (each id ["root" "child"] (call "session.stop" {:id id :rlmCloseReason "replaced"}))
  (is= @[["root" "rlm_heartbeat" "active"] ["root" "cron" "active"] ["child" "rlm_heartbeat" "cancelled"] ["child" "cron" "active"]]
       (map |[($ :activeSessionId) ($ :source) ($ :status)] (store/read-jobs (sch :store))))
  (call "session.stop" {:id "child" :rlmCloseReason "shutdown"})
  (is= "active" ((last (store/read-jobs (sch :store))) :status))
  (stop rt))

(deftest the-wire-sets-and-manages-a-heartbeat
  (def dir (fresh-dir "wire"))
  (def rt (runtime/make-runtime dir))
  (schedules/start rt)
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[]})
  (defn call [method params] (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result))
  (def hb ((call "session.set_heartbeat" {:id "s1" :schedule "5m" :prompt "keep going" :deliveryMode "follow_up"}) :heartbeat))
  (is= ["heartbeat" "every 5m" "follow_up"] [(hb :source) (get-in hb [:schedule :expression]) (hb :deliveryMode)])
  (is= (hb :id) (get-in (call "session.heartbeat" {:id "s1"}) [:heartbeat :id]))
  (is= "paused" (get-in (call "session.update_heartbeat" {:id "s1" :action "pause"}) [:heartbeat :status]))
  (is= "active" (get-in (call "session.manage_heartbeat" {:id "s1" :jobId (hb :id) :action "resume"}) [:heartbeat :status]))
  (throws (call "session.manage_heartbeat" {:id "s1" :jobId "nope" :action "stop"}) "No active heartbeat found: nope")
  (def told (bus/subscribe (rt :bus) "agent/s1/schedules"))
  (def added (call "schedule.add" {:id "s1" :schedule "every 1h" :prompt "sweep"}))
  (is= 2 (length (call "schedules.list" {:id "s1"})))
  (is= "cancelled" ((call "schedule.cancel" {:job (added :id)}) :status))
  # The clients following the session hear its armed jobs change.
  (until 5 "two schedule events" |(= 2 (ev/count (told :chan))))
  (is= [{:active 2} {:active 1}] [((ev/take (told :chan)) :data) ((ev/take (told :chan)) :data)])
  (is= 0 (ev/count (told :chan)))
  (is= "cancelled" (get-in (call "session.update_heartbeat" {:id "s1" :action "drop"}) [:heartbeat :status]))
  (is= :null ((call "session.heartbeat" {:id "s1"}) :heartbeat))
  (stop rt))

(deftest a-job-fire-and-a-clients-open-of-the-same-session-share-one-open
  # The daemon starts its scheduler before it revives sessions and serves
  # clients: a due job's wake and another open of the same session overlap.
  (def dir (fresh-dir "race"))
  (def rt1 (runtime/make-runtime dir))
  (runtime/open-session rt1 "s1" {:create true :cwd tmp :model "faux" :script @[]})
  (runtime/stop-session rt1 "s1")
  (def st1 (store/make-store (rt1 :store)))
  (def job (store/create st1 (merge (schedules/binding rt1 "s1")
                                    {:prompt "scheduled ping" :schedule "every 10m"
                                     :now (- (jobs/now-ms) 601000)})))
  (runtime/shutdown rt1)
  (def rt2 (runtime/make-runtime dir))
  (def sch2 (schedules/start rt2 :open-opts {:script @[{:text "pong"}]}))
  (def entry (runtime/open-session rt2 "s1" {:script @[{:text "pong"}]}))
  (until 30 "the job to settle" |(= 1 (get (find |(= ($ :id) (job :id)) (store/read-jobs (sch2 :store))) :runCount)))
  (def after (find |(= ($ :id) (job :id)) (store/read-jobs (sch2 :store))))
  (is= [nil 1] [(after :lastError) (said rt2 "s1" "scheduled ping")])
  (is (= entry (get-in rt2 [:sessions "s1"])) "one entry holds the session")
  (stop rt2))

(report)
