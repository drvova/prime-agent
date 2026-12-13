# runtime_daemon_e2e's family.rs against the Janet daemon: a background
# child that settles, or messages its parent, while the parent is idle wakes
# the parent for a turn over it with no prompt sent; `session.wait_idle`
# answers only once the session's children have settled and the turn their
# settle woke it for has run, and waits on a child's own session too.
(use ./harness)
(use ./daemon_bed)
(import ../src/std/json :as json)

(defn publish [call sid text]
  (call "publish" {:topic (string "agent/" sid "/input") :data {:text text}}))

(defn settled [call reply] ((call "task.wait" {:id (reply :task) :timeout 20}) :status))

(defn parent-with
  ```A session in a fresh work dir `name` whose children answer from
  `child-script` and which answers from `script`; its first turn run (a
  background spawn) and settled. Returns [sid work].```
  [call name child-script script]
  (def work (fresh-dir name))
  (def sid ((call "session.create" {:cwd work :model "faux" :script script
                                    :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child-script)}}) :id))
  (is= "done" (settled call (publish call sid "spawn the kid")))
  [sid work])

(defn user-texts [call sid]
  (map last (filter |(= "user" (first $)) (conversation call sid))))

(deftest a-child-settling-while-its-parent-is-idle-wakes-the-parent
  (with-daemon [c call dir "settle-wake"]
    (def [sid work]
      (parent-with call "settle-wake-work" [{:code hold} {:text "kid done"}]
                   [{:code `(rlm-spawn "wait to be released" :name "kid" :background true)`}
                    {:text "spawn turn done"} {:text "notice seen"}]))
    # The parent is idle now: its task ended with the child still held.
    (is= {:steering [] :followUp [] :running false :parked false} (call "session.queue" {:id sid}))
    (spit (string work "/go") "")
    (wait-for |(index-of "notice seen" (map last (conversation call sid))) "the parent's notice turn")
    (def notice (last (user-texts call sid)))
    (is= ["[sub-agent kid (" "kid done"]
         [(string/slice notice 0 16) (last (string/split "\n" notice))])))

(deftest a-message-to-an-idle-parent-wakes-it
  (with-daemon [c call dir "message-wake"]
    (def [sid work]
      (parent-with call "message-wake-work"
                   [{:code `(bash "until [ -f go ]; do sleep 0.02; done") (agent-send "kid reply")`}
                    {:text "kid done"}]
                   [{:code `(rlm-spawn "reply when released" :name "kid" :background true)`}
                    {:text "spawn turn done"} {:text "message seen"} {:text "notice seen"}]))
    (def kid ((first (call "session.children" {:id sid})) :id))
    (spit (string work "/go") "")
    (wait-for |(index-of "message seen" (map last (conversation call sid))) "the parent's message turn")
    # The turn ran over the message, taken from the inbox: the row before
    # its reply is the message, and no other row holds it.
    (def rows (conversation call sid))
    (def message (string "[message from sub-agent " kid "]\nkid reply"))
    (is= [["user" message] 1]
         [(rows (dec (index-of ["assistant" "message seen"] rows))) (count |(= message $) (user-texts call sid))])))

(deftest waiting-for-idle-waits-for-the-subagents-to-settle
  (with-daemon [c call dir "wait-idle"]
    (def [sid work]
      (parent-with call "wait-idle-work" [{:delayMs 300 :text "kid done"}]
                   [{:code `(rlm-spawn "run the lane task" :name "kid" :background true)`}
                    {:text "spawn turn done"} {:text "notice seen"}]))
    # The parent's task is done; its child's held turn runs on.
    (def child (first (call "session.children" {:id sid})))
    (is= "running" (string (child :status)))
    (is= {:session sid} (call "session.wait_idle" {:id sid :timeout 20}))
    (is= ["done" true]
         [(string ((first (call "session.children" {:id sid})) :status))
          (truthy? (index-of "notice seen" (map last (conversation call sid))))])))

(deftest waiting-for-idle-waits-on-a-subagents-session
  (with-daemon [c call dir "wait-kid"]
    (def [sid work]
      (parent-with call "wait-kid-work" [{:text "kid done"}]
                   [{:code `(rlm-spawn "say done" :name "kid")`} {:text "spawned"}]))
    (def kid ((first (call "session.children" {:id sid})) :id))
    (is= {:session kid} (call "session.wait_idle" {:id kid :timeout 20}))))

(deftest a-root-session-creates-a-sibling-root-that-runs-its-task-and-outlives-its-crash
  # root_sessions.rs: `(rlm-spawn task :root true)` creates a session of its
  # own (its transcript names its creator's, no child of the creator's, no
  # ledger row) that runs its task, and keeps running when its creator
  # crashes.
  (with-daemon [c call dir "root" :launch-env {"PRIME_AGENT_TEST_SEAMS" "1"}]
    (def work (fresh-dir "root-work"))
    (def creator ((call "session.create"
                        {:cwd work :model "faux"
                         :script [{:code `(rlm-spawn "root session task" :name "rootkid" :root true)`} {:text "created"}
                                  {:code `(test-crash) (agent-receive :timeout 30)`} {:text "after the rebuild"}]
                         :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:text "root done"}])}}) :id))
    (is= "done" (settled call (publish call creator "create a root")))
    (defn rows [] ((call "sessions.summaries" {}) :sessions))
    (def root (wait-for |(find |(= "rootkid" ($ :sessionName)) (rows)) "the created root"))
    (call "session.wait_idle" {:id (root :id) :timeout 20})
    (def creator-row (find |(= creator ($ :id)) (rows)))
    (is= [(creator-row :path) @[["user" "root session task"] ["assistant" "root done"]] [] @[creator]]
         [(get (find |(= (root :id) ($ :id)) (rows)) :parentSessionPath) (conversation call (root :id))
          (call "session.children" {:id creator}) (map |($ :id) (call "runtime.roster" {:root creator}))])
    (call "subscribe" {:topic (string "agent/" creator "/recovered")})
    (is= "failed" (settled call (publish call creator "crash now")))
    (frames-until c |(string/has-suffix? "/recovered" ($ :event)))
    (is= [true []] [(get (call "session.snapshot" {:id (root :id) :shape "state"}) :open)
                     (call "session.children" {:id creator})])))

(remove-root)
(report)
