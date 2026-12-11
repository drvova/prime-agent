(use ./harness)
(import ../src/log :as log)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)
(import ../src/runtime/subagents :as subagents)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-subagents-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn call [rt method params]
  (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
  (if (r :error) (error (r :error)) (r :result)))

(def child-script
  [{:code `(agent-send "halfway" :progress true)`}
   {:code `(end-turn :message "child done")`}])

(deftest the-ledger-records-children-and-the-feeds-carry-them
  (def dir (string tmp "/a")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (def roster-sub (bus/subscribe (rt :bus) "runtime/roster"))
  (def traffic-sub (bus/subscribe (rt :bus) "runtime/traffic"))
  (runtime/open-session rt "p1" {:create true :cwd tmp :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child-script)}
                                 :script @[{:code `(rlm-spawn "help" :name "helper")`} {:text "ok"}]})
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10) :status))
  (def [row] (subagents/ledger-rows (rt :store) "p1"))
  (is= ["helper" "p1" "p1" "help" "done" "child done"]
       [(row :name) (row :parent) (row :root) (row :task) (row :status) (row :result)])
  # Its display file read "running" from the spawn and "completed" once it settled.
  (def shown (json/decode (slurp (subagents/display-path dir "p1" (row :id)))))
  (is= {:type "rlm_subagent" :childId (row :id) :sessionName "helper" :prompt "help" :status "completed"
        :sessionDir (string dir "/session-artifacts/p1/" (row :id)) :sessionFile ""}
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
  (runtime/open-session rt "p1" {:create true :cwd tmp :model "faux"})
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

(deftest a-goal-held-by-a-running-child-continues-once-it-settles
  # runtime session/host.rs's OwedRetry consult: the turn ends while the
  # child runs, and its settling runs the goal's continuation as a turn.
  (def dir (string tmp "/c")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "p1" {:create true :cwd tmp :model "faux"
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
