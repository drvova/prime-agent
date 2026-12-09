# The scheduled-jobs store (ported from pa-core cron/store's tests): jobs,
# claims and their recovery, heartbeats, the model's heartbeats, kernel
# scheduled jobs and the heartbeat commands.
(use ./harness)
(import ../src/log :as log)
(import ../src/schedule :as schedule)
(import ../src/cron/jobs :as jobs)
(import ../src/cron/store :as store)
(import ../src/cron/heartbeats :as heartbeats)
(import ../src/cron/repl_schedule :as repl)
(import ../src/cron/heartbeat_commands :as commands)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-cron-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh [] (store/make-store (log/open (string tmp "/s" (++ n) ".wal"))))

(def now 1700000000000)

(defn input [prompt sched at &opt more]
  (merge {:activeSessionId "live-1" :sessionId "session-1" :sessionFile "/w/session.jsonl" :cwd "/w"
          :prompt prompt :schedule sched :now at}
         (or more {})))

(defn find-job [st id] (find |(= ($ :id) id) (store/read-jobs st)))

(deftest session-files-are-compared-as-resolved-paths
  (def st (fresh))
  (def job (store/create st (input "check" "every 10m" now {:activeSessionId "old" :sessionFile "/w/./sessions/../session.jsonl"})))
  (is= "/a/c" (store/resolve-path "a/./b/../c"))
  # A live session at the same file, written another way, takes the job over.
  (def [rebound] (store/rebind-session-jobs st {:activeSessionId "live-9" :sessionId "session-1"
                                                :sessionFile "/w/session.jsonl" :cwd "/w"}))
  (is= [(job :id) "live-9" "/w/session.jsonl"] [(rebound :id) (rebound :activeSessionId) (rebound :sessionFile)])
  (is= @[] (store/rebind-session-jobs st {:activeSessionId "live-9" :sessionId "session-1"
                                          :sessionFile "/w//session.jsonl" :cwd "/w"}))
  (is= @["cancelled"] (map |($ :status) (store/cancel-jobs-for-session st {:sessionFile "/w/x/../session.jsonl"} now))))

(deftest create-list-and-cancel
  (def st (fresh))
  (def job (store/create st (input "check the build" "every 10m" now)))
  (is= ["active" "cron" "interval"] [(job :status) (job :source) (get-in job [:schedule :kind])])
  (is= 1 (length (store/list-jobs st)))
  (is (find |(= ($ :id) (job :id)) (store/due st (+ now 600000))))
  (def cancelled (store/cancel st (job :id) (inc now)))
  (is= "cancelled" (cancelled :status))
  (is= "cancelled" ((first (store/list-jobs st)) :status))
  (throws (store/create st (input "  " "every 10m" now)) "Cron job prompt cannot be empty"))

(deftest claim-dispatch-and-result-recording
  (def st (fresh))
  (def job (store/create st (input "tick" "every 10m" now)))
  (is (empty? (store/claim-due st now now)))
  (def dispatches (store/claim-due st (+ now 600000) (+ now 600000)))
  (is= 1 (length dispatches))
  (is= (job :id) (get-in dispatches [0 :job :id]))
  (is= (schedule/iso (+ now 1200000)) (get-in dispatches [0 :job :nextRunAt]))
  (is (store/claimed-job st (job :id)))
  (def updated (store/record-dispatch-result st (get-in dispatches [0 :id]) :now (+ now 600001) :outcome "ran"))
  (is= 1 (updated :runCount))
  (is (nil? (store/claimed-job st (job :id))))
  (is= 1 (length (store/claim-due st (+ now 1200000) (+ now 1200000))))
  (def recovered (store/recover-interrupted st (+ now 1300000)))
  (is= 1 (length recovered))
  (is= store/interrupted-error ((first recovered) :lastError)))

(deftest a-job-in-flight-is-not-dispatched-twice
  (def st (fresh))
  (def job (store/create st (input "tick" "every 10m" now)))
  (is= 1 (length (store/claim-due st (+ now 600000) (+ now 600000))))
  # Its next slot comes due while the first dispatch is still in flight.
  (is (empty? (store/claim-due st (+ now 1200000) (+ now 1200000))))
  (def j (find-job st (job :id)))
  (is= (schedule/iso (+ now 1200000)) (j :lastSkippedAt))
  (is= (schedule/iso (+ now 1800000)) (j :nextRunAt)))

(deftest missed-runs-collapse-into-one-claim
  (def st (fresh))
  (def job (store/create st (input "tick" "every 10m" now)))
  # Five slots passed unclaimed (no daemon ran): one dispatch, the next run
  # counted from the claim.
  (def late (+ now 3000000 123))
  (is= 1 (length (store/claim-due st late late)))
  (is= (schedule/iso (+ late 600000)) ((find-job st (job :id)) :nextRunAt))
  (is (empty? (store/claim-due st late late))))

(deftest run-and-skip-results-roll-schedules
  (def st (fresh))
  (def job (store/create st (input "tick" "every 10m" now)))
  (def updated (store/record-run st (job :id) :now now))
  (is= [1 (schedule/iso now)] [(updated :runCount) (updated :lastRunAt)])
  (def once (store/create st (input "one and done" "in 10m" now {:sessionId "session-once"})))
  (is= "completed" ((store/record-run st (once :id) :now now) :status))
  (store/record-skip st (job :id) (+ now 60000))
  (is (find |($ :lastSkippedAt) (store/list-jobs st))))

(deftest defer-next-run-pushes-only-later
  (def st (fresh))
  (def job (store/create st (input "tick" "every 10m" now)))
  (is (nil? (store/defer-next-run st (job :id) (+ now 60000))))
  (is= (+ now 600000) (jobs/instant ((find-job st (job :id)) :nextRunAt)))
  (def deferred (+ now 900000))
  (is= deferred (jobs/instant ((store/defer-next-run st (job :id) deferred) :nextRunAt)))
  (is (nil? (store/defer-next-run st (job :id) (+ now 120000))))
  (is= deferred (jobs/instant ((find-job st (job :id)) :nextRunAt)))
  # A cancelled job is never deferred.
  (store/cancel st (job :id) (jobs/now-ms))
  (is (nil? (store/defer-next-run st (job :id) (+ now 2000000)))))

(deftest claims-survive-a-reopen-and-are-recovered-once
  (def path (string tmp "/reopen.wal"))
  (def st (store/make-store (log/open path)))
  (def job (store/create st (input "tick" "every 10m" now)))
  (store/claim-due st (+ now 600000) (+ now 600000))
  (log/close (st :log))
  # A new process: the dispatch the dead one left is released, not run again.
  (def again (store/make-store (log/open path)))
  (is= 1 (length ((store/state again) :dispatches)))
  (def recovered (store/recover-interrupted again (+ now 600500)))
  (is= @[(job :id)] (map |($ :id) recovered))
  (is (empty? ((store/state again) :dispatches)))
  (is (empty? (store/claim-due again (+ now 600500) (+ now 600500))))
  (is (empty? (store/recover-interrupted again (+ now 600600)))))

(deftest heartbeat-lifecycle
  (def st (fresh))
  (def hb (heartbeats/create-heartbeat st (input "continue the mission" "every 5m" now)))
  (is= "steer" (hb :deliveryMode))
  (is= (hb :id) ((heartbeats/get-heartbeat st "live-1") :id))
  (def paused (heartbeats/pause-heartbeat st "live-1" (+ now 1)))
  (is= "paused" (paused :status))
  (is (nil? (paused :nextRunAt)))
  (def resumed (heartbeats/resume-heartbeat st "live-1" (+ now 2)))
  (is= "active" (resumed :status))
  (is (resumed :nextRunAt))
  (def second (heartbeats/create-heartbeat st (input "new instruction" "every 2m" (+ now 3))))
  (is= (second :id) ((heartbeats/get-heartbeat st "live-1") :id))
  (is= 2 (length (store/list-jobs st)))
  (is= "cancelled" ((find |(not= ($ :id) (second :id)) (store/list-jobs st)) :status))
  (is= "cancelled" ((heartbeats/clear-heartbeat st "live-1" (+ now 4)) :status))
  (throws (heartbeats/create-heartbeat st (input "nope" "in 10m" now)) "Heartbeat schedule must be recurring"))

(deftest heartbeat-management-actions
  (def st (fresh))
  (def hb (heartbeats/create-heartbeat st (input "ping" "every 5m" now)))
  (is (nil? (heartbeats/manage-heartbeat st "live-2" (hb :id) :pause now)))
  (is= "paused" ((heartbeats/manage-heartbeat st "live-1" (hb :id) :pause now) :status))
  (def resumed (heartbeats/manage-heartbeat st "live-1" (hb :id) :resume (+ now 1000)))
  (is= ["active" (schedule/iso (+ now 1000 300000))] [(resumed :status) (resumed :nextRunAt)])
  (is= "cancelled" ((heartbeats/manage-heartbeat st "live-1" (hb :id) :stop now) :status))
  (is (nil? (heartbeats/manage-heartbeat st "live-1" (hb :id) :resume now))))

(deftest rlm-heartbeat-management
  (def st (fresh))
  (def rlm (heartbeats/create-rlm-heartbeat st (input "watch pods" "every 10m" now)))
  (is= 1 (length (heartbeats/list-rlm-heartbeats st "live-1")))
  (is= "paused" ((heartbeats/update-rlm-heartbeat st "live-1" (rlm :id) {:status :pause :now (+ now 1)}) :status))
  (is= "active" ((heartbeats/update-rlm-heartbeat st "live-1" (rlm :id) {:status :resume :now (+ now 2)}) :status))
  (throws (heartbeats/update-rlm-heartbeat st "live-1" (rlm :id) {:schedule "in 5m"}) "update rejected")
  (throws (heartbeats/update-rlm-heartbeat st "live-1" (rlm :id) {:prompt "  "}) "update rejected")
  (is (nil? (heartbeats/update-rlm-heartbeat st "live-2" (rlm :id) {:prompt "x"})))
  (is= "cancelled" ((heartbeats/delete-rlm-heartbeat st "live-1" (rlm :id) (+ now 3)) :status))
  (def second (heartbeats/create-rlm-heartbeat st (input "watch pods" "every 10m" now)))
  (def cancelled (heartbeats/cancel-rlm-heartbeats-for-session st "live-1" (+ now 4)))
  (is= @[(second :id)] (map |($ :id) cancelled))
  (is= "cancelled" ((first cancelled) :status)))

(defn- add [st sid when]
  (repl/create-schedule st (input "check CI" "unused" now {:activeSessionId sid}) when))

(deftest a-session-lists-and-cancels-only-its-own-jobs
  (def st (fresh))
  (def users (store/create st (input "user job" "every 1h" now)))
  (def mine (add st "live-1" [:at "in 30m"]))
  (def theirs (add st "live-2" [:every "1h"]))
  (is= [{:kind "once" :expression "in 30m"} "repl_schedule" (schedule/iso (+ now (* 30 60000)))]
       [(mine :schedule) (mine :source) (mine :nextRunAt)])
  (is= @[mine] (repl/list-schedules st "live-1"))
  (is (nil? (repl/cancel-schedule st "live-1" (users :id) now)))
  (is (nil? (repl/cancel-schedule st "live-1" (theirs :id) now)))
  (def cancelled (repl/cancel-schedule st "live-1" (mine :id) (inc now)))
  (is= "cancelled" (cancelled :status))
  (is (empty? (repl/list-schedules st "live-1")))
  (is= @[cancelled] (repl/list-schedules st "live-1" true))
  (is= cancelled (repl/cancel-schedule st "live-1" (mine :id) (+ now 2)))
  (is= {(users :id) "active" (theirs :id) "active" (mine :id) "cancelled"}
       (table/to-struct (tabseq [j :in (store/list-jobs st)] (j :id) (j :status)))))

(deftest caps-and-kinds-are-enforced
  (def st (fresh))
  (throws (add st "live-1" [:every "1m"]) "a recurring schedule must fire at most every 5 minutes")
  (throws (add st "live-1" [:cron "* * * * *"]) "a recurring schedule must fire at most every 5 minutes")
  (throws (add st "live-1" [:cron "every 10m"]) "schedule \"every 10m\" is not a five-field cron expression")
  (is (empty? (store/list-jobs st)))
  (add st "live-1" [:cron "*/5 * * * *"])
  (for _ 1 repl/max-per-session (add st "live-1" [:every "2h"]))
  (throws (add st "live-1" [:at "in 1h"]) "this session already has 10 scheduled jobs (the maximum is 10)")
  # The cap is per session.
  (add st "live-2" [:at "in 1h"]))

(deftest create-and-cancel-broadcast-the-catalog-change
  (def st (fresh))
  (var changes 0)
  (store/on-change st (fn [] (++ changes)))
  (def job (add st "live-1" [:at "in 30m"]))
  (is= 1 changes)
  (repl/cancel-schedule st "live-1" (job :id) now)
  (is= 2 changes)
  # A heartbeat made, paused and cleared is a catalog change each time.
  (heartbeats/create-heartbeat st (input "p" "every 5m" now))
  (heartbeats/pause-heartbeat st "live-1" (inc now))
  (is= 4 changes))

(deftest a-set-keeps-the-previous-delivery-mode-unless-it-names-one
  (def st (fresh))
  (def binding {:activeSessionId "s" :sessionId "s" :sessionFile "/d/s.jsonl" :cwd "/"})
  (defn set-hb [args previous]
    (heartbeats/create-heartbeat st (commands/set-input (commands/parse-set args) binding "top-level" previous)))
  (def first-hb (set-hb {:schedule "5m" :prompt "p" :deliveryMode "follow_up"} nil))
  (def kept (set-hb {:schedule "5m" :prompt "q"} first-hb))
  (def named (set-hb {:prompt "r" :deliveryMode "steer"} kept))
  (is= ["every 5m" "follow_up" "steer"]
       [(get-in first-hb [:schedule :expression]) (kept :deliveryMode) (named :deliveryMode)])
  (throws (commands/parse-set {:deliveryMode "later"}) "Heartbeat delivery mode must be \"steer\" or \"follow_up\""))

(deftest unknown-actions-clear-an-update-and-resume-a-manage
  (is= @[:pause :resume :clear :clear] (map commands/update-action ["pause" "resume" "drop" nil]))
  (is= @[:pause :stop :resume] (map commands/manage-action ["pause" "stop" "drop"]))
  (is= @[true true false] (map commands/withdraws-queued-fire? [:pause :stop :resume]))
  (is= "{\"heartbeat\":null}" (json/encode-string (commands/reply nil))))

(deftest a-rust-scheduled-jobs-file-is-imported-once
  (def st (fresh))
  (def path (string tmp "/scheduled-jobs.json"))
  (spit path (json/encode-string
               {:jobs [{:id "j1" :status "active" :source "heartbeat" :deliveryMode "steer"
                        :activeSessionId "a" :sessionId "a" :sessionFile "/s/a.jsonl" :cwd "/w"
                        :prompt "ping" :schedule {:kind "interval" :expression "every 5m" :intervalMs 300000}
                        :createdAt "2026-01-01T00:00:00.000Z" :updatedAt "2026-01-01T00:00:00.000Z"
                        :nextRunAt "2026-01-01T00:05:00.000Z" :runCount 2}
                       {:id "broken"}]
                :dispatches [{:id "d1" :jobId "j1" :claimedAt "2026-01-01T00:05:00.000Z"
                              :scheduledFor "2026-01-01T00:05:00.000Z"}]}))
  (is= 1 (store/import-file st path))
  (is= 0 (store/import-file st path))
  (is= @["j1"] (map |($ :id) (store/read-jobs st)))
  (is= @["d1"] (map |($ :id) ((store/state st) :dispatches)))
  (is= 0 (store/import-file st (string tmp "/absent.json"))))

(report)
