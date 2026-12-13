# The engine's state a revived session takes up from its transcript (pa-core
# session_engine/context_edits and goal_driver: each edit, and the goal's
# state when it changed, are custom entries the session folds as it is built).
(use ./harness)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/engine/context-edits :as context-edits)
(import ../src/engine/goals :as goals)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-revival-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def dir (string tmp "/agent"))
(os/mkdir dir)
(def st (log/open (string dir "/agent.wal")))

(deftest context-edits-and-the-goal-survive-a-revival
  (def s (session/open st "r1" {:dir dir :create true :cwd tmp :model "faux"
                                :script @[{:code `(goal :start "ship it" :token-budget 100000)`}
                                          {:code `(+ 40 2)`}
                                          {:code `(end-turn :message "paused")`}]}))
  (session/turn st s "go")
  (def id (get (find |(and (= ($ :role) :tool) (= ($ :text) "42")) (s :messages)) :id))
  (context-edits/serve s {:drop id :note "a dead end"})
  (session/save-new-messages st s)
  (def goal-before (goals/persisted (s :goal)))
  (session/close s)
  (def s2 (session/open st "r1" {:dir dir}))
  (defer (session/close s2)
    (def h (context-edits/handle id))
    (is= {:enabled true :dropped @[h] :notes {h "a dead end"}}
         (context-edits/status (s2 :context-edits) (s2 :messages)))
    (is= ["active" "ship it" 100000] [(get-in s2 [:goal :status]) (get-in s2 [:goal :objective])
                                    (get-in s2 [:goal :token-budget])])
    (is= goal-before (goals/persisted (s2 :goal)))
    # Nothing changed, so saving again writes no new goal row.
    (defn goal-rows [] (length (filter |(string/find goals/custom-type $) (session/lines st "r1"))))
    (def n (goal-rows))
    (session/save-new-messages st s2)
    (is= n (goal-rows))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
