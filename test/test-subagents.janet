(use ./harness)
(import ../src/log :as log)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)
(import ../src/runtime/subagents :as subagents)
(import ../src/std/json :as json)
(import ../src/session :as session)
(import ../src/runtime/schedules :as schedules)
(import ../src/cron/jobs :as jobs)
(import ../src/cron/store :as cron-store)
(import ../src/cron/scheduler :as scheduler)
(import ../src/kernel/persistent_shells :as persistent-shells)
(import ../src/session_files :as session-files)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-subagents-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
# The sessions' workspace, empty: each turn's checkpoint records the whole
# of it, so a workspace holding the tests' agent dirs (and their checkpoint
# stores) would grow with every test.
(def work (string tmp "/work"))
(os/mkdir work)

(defn call [rt method params]
  (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
  (if (r :error) (error (r :error)) (r :result)))

(defn until
  "Wait until (probe) is truthy, checking every 20 ms; fail after 30 s."
  [what probe]
  (def deadline (+ (os/clock :monotonic) 30))
  (var v (probe))
  (while (not v)
    (when (> (os/clock :monotonic) deadline) (errorf "timed out waiting for %s" what))
    (ev/sleep 0.02)
    (set v (probe)))
  v)

(defn user-texts [rt id]
  (map |($ :text) (filter |(= ($ :role) "user") (runtime/messages rt id))))

(def child-script
  [{:code `(agent-send "halfway" :progress true)`}
   {:code `(end-turn :message "child done")`}])

(deftest the-ledger-records-children-and-the-feeds-carry-them
  (def dir (string tmp "/a")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (def roster-sub (bus/subscribe (rt :bus) "runtime/roster"))
  (def traffic-sub (bus/subscribe (rt :bus) "runtime/traffic"))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child-script)}
                                 :script @[{:code `(rlm-spawn "help" :name "helper")`} {:text "ok"}]})
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10) :status))
  (def [row] (subagents/ledger-rows (rt :store) "p1"))
  (is= ["helper" "p1" "p1" "help" "done" "child done" `(rlm-spawn "help" :name "helper")`]
       [(row :name) (row :parent) (row :root) (row :task) (row :status) (row :result) (row :spawnCode)])
  # Its display file read "running" from the spawn and "completed" once it settled.
  (def shown (json/decode (slurp (subagents/display-path dir "p1" (row :id)))))
  (is= {:type "rlm_subagent" :childId (row :id) :sessionName "helper" :prompt "help" :status "completed"
        :sessionDir (string dir "/session-artifacts/p1/" (row :id))
        :sessionFile (string dir "/session-artifacts/p1/" (row :id) "/" (row :id) ".jsonl")}
       (table/to-struct (put (merge shown) :createdAt nil)))
  (is= 8r600 (os/stat (subagents/display-path dir "p1" (row :id)) :int-permissions))
  (def roster (call rt "runtime.roster" {:root "p1"}))
  (is= @[["p1" "active"] [(row :id) "done"]] (map |[($ :id) ($ :status)] roster))
  # The roster feed carried the spawn and the settle; the traffic feed the report.
  (def seen @[])
  (while (pos? (ev/count (roster-sub :chan)))
    (array/push seen (map |($ :status) (get-in (ev/take (roster-sub :chan)) [:data :rows]))))
  (is= @[@["active"] @["active" "running"] @["active" "done"]] seen)
  (is= {:root "p1" :from (row :id) :to "p1" :text "halfway" :progress true}
       (table/to-struct (put (merge ((ev/with-deadline 10 (ev/take (traffic-sub :chan))) :data)) :at nil)))
  (is= 1 (length (call rt "runtime.traffic" {:root "p1"})))
  # A stopped root passivates in place.
  (runtime/stop-session rt "p1")
  (is= "inactive" ((first (call rt "runtime.roster" {:root "p1"})) :status))
  (runtime/shutdown rt))

(deftest a-reopened-parent-gets-its-children-back-settled-and-a-cut-off-one-failed
  (def dir (string tmp "/b")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"})
  # What a dying daemon left: one settled child, one still running.
  (log/put-key (rt :store) "rlm-ledger/agent_a" {:id "agent_a" :parent "p1" :root "p1" :name "a" :status "done"
                                                 :result "A" :created 1})
  (log/put-key (rt :store) "rlm-ledger/agent_b" {:id "agent_b" :parent "p1" :root "p1" :name "b" :status "running"
                                                 :created 2})
  (runtime/stop-session rt "p1")
  (runtime/open-session rt "p1" {:script @[{:code `(map |[($ :id) ($ :status) ($ :result)] (agent-list))`}
                                           {:code `((agent-wait "agent_b") :error)`}
                                           {:text "ok"}]})
  (runtime/wait-task rt ((runtime/prompt rt "p1" "who") :id) 10)
  (def tools (map |($ :text) (filter |(= ($ :role) "tool") (runtime/messages rt "p1"))))
  (is (string/find `("agent_a" :done "A")` (tools 0)) (tools 0))
  (is (string/find `("agent_b" :failed nil)` (tools 0)) (tools 0))
  (is (string/find "interrupted: the daemon restarted while it ran" (tools 1)) (tools 1))
  (is= "failed" ((log/get-key (rt :store) "rlm-ledger/agent_b") :status))
  (runtime/shutdown rt))

(deftest a-childs-harness-entries-go-to-its-own-store
  # A sub-agent's transcript is kept, so it has a store of its own (harness.rs).
  (def dir (string tmp "/own-harness")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (defer (runtime/shutdown rt)
    (runtime/open-session rt "ph" {:create true :cwd work :model "faux"
                                   :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT"
                                         (json/encode-string [{:code `(harness-put "memory" "n" "the child's own") (end-turn :message (harness-get "memory" "n"))`}])}
                                   :script @[{:code `(rlm-spawn "keep a note" :name "noter")`} {:text "ok"}]})
    (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "ph" "go") :id) 10) :status))
    (def [row] (subagents/ledger-rows (rt :store) "ph"))
    (is= ["done" "the child's own" "the child's own" nil]
         [(row :status) (row :result)
          (get (log/get-key (rt :store) (string "harness-local/" (row :id) "/harness/memory/n")) :text)
          (log/get-key (rt :store) "harness/memory/n")])))

(deftest a-reopened-parents-children-are-passive-until-first-used
  # family.rs: a parent opened again reopens the children its ledger
  # records as settled children, passive (`open_passive`): a child's
  # session opens, on its own transcript under the family, at its first use.
  (def dir (string tmp "/reopen")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:text "child done"} {:text "child again"}])}
                                 :script @[{:code `(rlm-spawn "help" :name "helper")`} {:text "ok"}]})
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10) :status))
  (def cid ((first (subagents/ledger-rows (rt :store) "p1")) :id))
  (runtime/stop-session rt "p1")
  (is= nil (get-in rt [:sessions cid]))
  (runtime/open-session rt "p1" {})
  # Back in the family, settled, with no session (no kernel) built for it.
  (is= [:done nil "p1"]
       [(get-in rt [:sessions "p1" :session :family :children cid :status]) (get-in rt [:sessions cid]) (get-in rt [:passive cid])])
  # A prompt is its first use: it opens under its parent and answers.
  (is= "child again" (get-in (runtime/wait-task rt ((runtime/prompt rt cid "once more") :id) 10) [:result :text]))
  (is= ["p1" nil] [(get-in rt [:sessions cid :parent]) (get-in rt [:passive cid])])
  # It ends with its parent again; a passive one is let go unopened.
  (runtime/stop-session rt "p1")
  (is= nil (get-in rt [:sessions cid]))
  (runtime/open-session rt "p1" {})
  (runtime/stop-session rt "p1")
  (is= [nil nil] [(get-in rt [:sessions cid]) (get-in rt [:passive cid])])
  (runtime/shutdown rt))

(deftest a-client-command-on-a-passive-child-opens-it-first
  # Any command that needs the child's live session is a first use
  # (`open_passive`: a read of its live state, a switch, a tree move), not
  # a refusal that it is not open.
  (def dir (string tmp "/passive-command")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:text "child done"}])}
                                 :script @[{:code `(rlm-spawn "help" :name "helper")`} {:text "ok"}]})
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10) :status))
  (def cid ((first (subagents/ledger-rows (rt :store) "p1")) :id))
  (runtime/stop-session rt "p1")
  (runtime/open-session rt "p1" {})
  (is= "p1" (get-in rt [:passive cid]))
  (def r (rpc/dispatch rt (rpc/make-conn (fn [_])) {:id 1 :method "session.commands" :params {:id cid}}))
  (is= [nil true] [(r :error) (indexed? (get-in r [:result :commands]))])
  (is= ["p1" nil] [(get-in rt [:sessions cid :parent]) (get-in rt [:passive cid])])
  (runtime/shutdown rt))

(deftest a-childs-spend-is-attributed-in-its-parents-transcript
  # pa-core's rlm_usage: each child turn's spend is a child_usage_attributed
  # row on the parent's assistant row that spawned it.
  (def dir (string tmp "/spend")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT"
                                       (json/encode-string [{:text "child done" :usage {:input 100 :output 10}}
                                                            {:text "child again" :usage {:input 5 :output 1}}])}
                                 :script @[{:code `(rlm-spawn "help" :name "helper")` :usage {:input 7 :output 2}}
                                           {:text "ok"}]})
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10) :status))
  (def cid ((first (subagents/ledger-rows (rt :store) "p1")) :id))
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt cid "once more") :id) 10) :status))
  (def rows (session/transcript-rows (rt :store) "p1"))
  (def spawner (find |(get-in $ [:message :usage :input]) (filter |(= "assistant" (get-in $ [:message :role])) rows)))
  (is= @[[(spawner :id) "spawn_task" [100 10] [107 12]] [(spawner :id) "direct_user" [5 1] [112 13]]]
       (map |[($ :targetId) ($ :origin) [(get-in $ [:childUsage :input]) (get-in $ [:childUsage :output])]
              [(get-in $ [:aggregateUsage :input]) (get-in $ [:aggregateUsage :output])]]
            (filter |(= "child_usage_attributed" ($ :type)) rows)))
  (runtime/shutdown rt))

(deftest a-child-is-a-runtime-session-of-its-own-with-its-own-heartbeat-ended-with-its-parent
  (def dir (string tmp "/c")) (os/mkdir dir)
  (def clock @[(jobs/now-ms)])
  (def rt (runtime/make-runtime dir))
  (def sch (schedules/start rt :clock (fn [] (clock 0))))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT"
                                       (json/encode-string [{:code `(event-define "pulse" :kind "heartbeat" :prompt "child pulse")`}
                                                            {:text "armed"} {:text "pulsed"} {:text "again"}])}
                                 :script @[{:code `(rlm-spawn "arm a heartbeat" :name "pulser")`} {:text "ok"}]})
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10) :status))
  (def cid ((first (subagents/ledger-rows (rt :store) "p1")) :id))
  # Its own open session, lane and transcript, recorded as p1's sub-agent
  # under session-artifacts and left out of the root listing.
  # Its header carries its depth in the family, as the Rust build writes it.
  (is= ["p1" (string dir "/session-artifacts/p1/" cid "/" cid ".jsonl") @["arm a heartbeat"] @["p1"] @[0 1]]
       [(get-in rt [:sessions cid :parent]) ((session/record (rt :store) cid) :locator) (user-texts rt cid)
        (map |($ :id) (session/list-sessions (rt :store)))
        (map |(get (json/decode (first (session/lines (rt :store) $))) :rlmDepth) ["p1" cid])])
  # Its heartbeat is its own: the fire runs as the child's turn.
  (def [job] (cron-store/read-jobs (sch :store)))
  (is= ["rlm_heartbeat" cid "subagent"] [(job :source) (job :activeSessionId) (job :runtimeKind)])
  (put clock 0 (+ (clock 0) 600001))
  (scheduler/wake (sch :scheduler))
  (def pulse "[heartbeat: every 5m run#0]\n\nchild pulse")
  (until "the child's heartbeat turn" |(= "pulsed" (get (last (runtime/messages rt cid)) :text)))
  (is= [true nil] [(truthy? (index-of pulse (user-texts rt cid))) (index-of pulse (user-texts rt "p1"))])
  # It ends with its parent; opened on its own, it opens under its parent
  # again and answers from what is left of its faux script.
  (runtime/stop-session rt "p1")
  (is= [nil nil] [(get-in rt [:sessions "p1"]) (get-in rt [:sessions cid])])
  # Its next fire finds no parent holding it: skipped, waking neither
  # (schedules.rs: a child is never woken as a session of its own).
  (put clock 0 (+ (clock 0) 600001))
  (scheduler/wake (sch :scheduler))
  (until "the child's heartbeat to be skipped" |((first (cron-store/read-jobs (sch :store))) :lastSkippedAt))
  (is= [nil nil] [(get-in rt [:sessions "p1"]) (get-in rt [:sessions cid])])
  (runtime/open-session rt cid {})
  (is (get-in rt [:sessions "p1"]))
  (is= {:text "again" :stop "answered" :steps 1}
       (get (runtime/wait-task rt ((runtime/prompt rt cid "once more") :id) 10) :result))
  (schedules/stop sch)
  (runtime/shutdown rt))

(deftest the-saved-list-merges-sub-agents-with-their-spend-and-persistent-shells
  (def dir (string tmp "/d")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT"
                                       (json/encode-string [{:text "done" :usage {:input 100 :output 10}}])}
                                 :script @[{:code `(rlm-spawn "keep me" :name "kept")`}
                                           {:code `(rlm-spawn "drop me" :name "gone")`}
                                           {:text "ok"}]})
  (runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10)
  (def [kept gone] (map |($ :id) (subagents/ledger-rows (rt :store) "p1")))
  (is= {:deleted true} (call rt "session.delete_child" {:id "p1" :childId gone}))
  (runtime/stop-session rt "p1")
  # A shell p1 left running.
  (def home (string dir "/persistent-shells"))
  (def shell (persistent-shells/start home "p1" tmp {} "sleep 30"))
  (def rows ((call rt "sessions.list" {:shape "saved"}) :sessions))
  (is= @[["p1" nil 0 {:inputTokens 100 :outputTokens 10 :cost 0} @[(shell :id)]]
        [kept ((session/record (rt :store) "p1") :locator) 1 nil nil]]
       (map |[($ :id) ($ :parentSessionPath) ($ :rlmDepth) ($ :deletedDescendantUsage)
              (when-let [ps ($ :persistentShells)] (map (fn [p] (p :id)) ps))]
            rows))
  (persistent-shells/kill home (shell :id))
  (runtime/shutdown rt))

(deftest a-child-whose-session-stops-mid-turn-settles-as-failed
  # A child's session stopped on its own while its turn runs (session.stop,
  # the agents view): its stopped lane leaves the task running for a
  # revival, so the parent's wait must end on the stop, not poll forever.
  (def dir (string tmp "/e")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT"
                                       (json/encode-string [{:code `(bash "/bin/sleep 30")`} {:text "late"}])}
                                 :script @[{:code `(rlm-spawn "wait" :name "sleeper" :background true)`} {:text "ok"}]})
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10) :status))
  (def cid ((first (subagents/ledger-rows (rt :store) "p1")) :id))
  (until "the child's turn" |(get-in rt [:sessions cid :lane :running]))
  (runtime/stop-session rt cid)
  (def child (get-in rt [:sessions "p1" :session :family :children cid]))
  (until "the child to settle" |(not= :running (child :status)))
  (is= [:failed "the child's session stopped"] [(child :status) (child :error)])
  (runtime/shutdown rt))

(deftest a-childs-transcript-is-exported-and-read-by-its-locator
  # A child's session is left out of the root listing, never out of the
  # rollback export or a read of its transcript by path (its display file's
  # sessionFile).
  (def dir (string tmp "/f")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:text "done"}])}
                                 :script @[{:code `(rlm-spawn "help" :name "helper")`} {:text "ok"}]})
  (runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10)
  (def cid ((first (subagents/ledger-rows (rt :store) "p1")) :id))
  (def locator ((session/record (rt :store) cid) :locator))
  (def out (string dir "/export"))
  (def report (session-files/export-jsonl (rt :store) out :base dir))
  (is= [true (string/join (session/lines (rt :store) cid))]
       [(truthy? (index-of (string out "/session-artifacts/p1/" cid "/" cid ".jsonl") (report :written)))
        (string/join (session-files/stored-lines (rt :store) locator))])
  (runtime/shutdown rt))

(deftest a-goal-held-by-a-running-child-continues-once-it-settles
  # runtime session/host.rs's OwedRetry consult: the turn ends while the
  # child runs, and its settling runs the goal's continuation as a turn.
  (def dir (string tmp "/g")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd work :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT"
                                       (json/encode-string [{:delayMs 300 :text "child done"}])}
                                 :script @[{:code `(goal :start "ship it") (rlm-spawn "work" :background true)`}
                                           {:text "Waiting on the child."}
                                           {:code `(goal :complete true)`} {:text "Shipped."}]})
  (def tasks (bus/subscribe (rt :bus) "agent/p1/tasks"))
  (def first-turn (runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10))
  (def s (get-in rt [:sessions "p1" :session]))
  (def follow-up (ev/with-deadline 10
                   (var done nil)
                   (while (not done)
                     (def t ((ev/take (tasks :chan)) :data))
                     (when (and (= (t :kind) "follow-up") (= (t :status) "done")) (set done t)))
                   done))
  (is= ["done" "Waiting on the child." "Shipped." "complete"]
       [(first-turn :status) (get-in first-turn [:result :text]) (get-in follow-up [:result :text])
        (get-in s [:goal :status])])
  (is (string/has-prefix? "[goal: continuation]" (follow-up :text)) (follow-up :text))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
