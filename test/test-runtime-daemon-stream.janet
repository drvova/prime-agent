# runtime_daemon_e2e's stream.rs and agents_view.rs against the Janet
# daemon: a session's `agent/<id>/stream` events are numbered by the
# session's own sequence, which `session.snapshot` reports as
# `lastEventSequence`; the queue view goes through its phases; the roster
# feed follows a session from its open to its stop.
(use ./harness)
(use ./daemon_bed)

(defn create [call script &opt cwd]
  ((call "session.create" {:cwd (or cwd root) :model "faux" :script script}) :id))

(defn publish [call sid text &opt kind]
  (call "publish" {:topic (string "agent/" sid "/input") :data {:text text :kind (or kind "prompt")}}))

(defn session-frames
  "The frames of session `sid`'s subscription (one, on agent/<sid>/*, so in publish order) until `done?`."
  [c done?]
  (filter |(not= ($ :event) "backfilled") (frames-until c done?)))

(defn stream-of [frames] (filter |(string/has-suffix? "/stream" ($ :event)) frames))

(deftest a-turn-streams-its-events-numbered-in-order
  (with-daemon [c call dir "numbered"]
    (def sid (create call [{:text "computing" :code "(+ 40 2)"} {:text "The cell printed 42."}]))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def t (publish call sid "compute it"))
    (def frames (stream-of (session-frames c |(= "agent_end" (stream-type $)))))
    (is= "done" ((call "task.wait" {:id (t :task) :timeout 10}) :status))
    # Every event is numbered, the numbers rise one at a time from the first.
    (def numbers (map |(get-in $ [:data :sequence]) frames))
    (is= (range 1 (inc (length numbers))) numbers)
    # The turn's events in order: the queue, the reply, the cell and its
    # result, the answer, the end.
    (is= @["queue_update" "queue_update" "agent_start" "turn_start" "message_start" "message_end" "message_start"
           "text_start" "text_delta" "text_end" "toolcall_start" "toolcall_delta" "toolcall_end" "message_end"
           "tool_execution_start" "tool_execution_end" "message_start" "message_end" "turn_end" "turn_start"
           "message_start" "text_start" "text_delta" "text_end" "message_end" "turn_end" "agent_end"]
         (map stream-type frames))
    (def result (find |(= "tool_execution_end" (stream-type $)) frames))
    (is= ["ok" "42"] [(get-in result [:data :result :details :status]) (get-in result [:data :result :details :result])])
    # The snapshot's sequence is the newest the stream sent, and its context
    # reading is the one the last row's end settled (pa-runtime attach's
    # `state.contextUsage`), what a window attaching now shows.
    (def snap (call "session.snapshot" {:id sid :shape "state"}))
    (is (>= (snap :lastEventSequence) (last numbers)))
    (is= (get-in (last (filter |(= "message_end" (stream-type $)) frames)) [:data :contextUsage])
         (snap :contextUsage))))

(deftest a-prompt-queued-behind-a-turn-streams-the-queue-view-through-its-phases
  (with-daemon [c call dir "phases"]
    (def work (fresh-dir "phases-work"))
    (def sid (create call [{:code hold} {:text "first done"} {:text "second done"}] work))
    (call "subscribe" {:topic (string "agent/" sid "/*")})
    (def t1 (publish call sid "first"))
    (session-frames c |(= "toolcall_end" (stream-type $)))
    (def t2 (publish call sid "second"))
    (spit (string work "/go") "")
    (def frames (session-frames c |(and (string/has-suffix? "/tasks" ($ :event)) (= (t2 :task) (get-in $ [:data :id]))
                                        (= "done" (get-in $ [:data :status])))))
    (def views (map |(get-in $ [:data :queue]) (filter |(= "queue_update" (stream-type $)) frames)))
    # Listed behind the running turn, then the running turn as it leaves
    # the lane, and the view is idle before the task's done.
    (is= {:steering [] :followUp ["second"] :running true :parked false} (first views))
    (is= {:steering [] :followUp [] :running true :parked false}
         (find |(and ($ :running) (empty? ($ :followUp))) views))
    (is= {:steering [] :followUp [] :running false :parked false} (last views))
    (is= @["done" "done"] (map |((call "task.wait" {:id ($ :task) :timeout 10}) :status) [t1 t2]))))

(deftest a-steer-the-running-turn-takes-is-listed-until-the-turn-reads-it
  (with-daemon [c call dir "steer"]
    (def work (fresh-dir "steer-work"))
    (def sid (create call [{:code hold} {:text "steered answer"}] work))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def t (publish call sid "start"))
    (session-frames c |(= "toolcall_end" (stream-type $)))
    (is= "steered" ((publish call sid "also this" "steer") :admission))
    (is= {:steering ["also this"] :followUp [] :running true :parked false} (call "session.queue" {:id sid}))
    (spit (string work "/go") "")
    (def frames (session-frames c |(= "agent_end" (stream-type $))))
    # The turn took it at its next step: the view lists it no longer, before
    # the turn's answer.
    (def taken (find-index |(and (= "queue_update" (stream-type $)) (empty? (get-in $ [:data :queue :steering]))) frames))
    (def answer (find-index |(= "steered answer" (get-in $ [:data :assistantMessageEvent :delta])) frames))
    (is (< taken answer))
    (is= "done" ((call "task.wait" {:id (t :task) :timeout 10}) :status))
    (is= @[["user" "start"] ["user" "also this"] ["assistant" "steered answer"]] (conversation call sid))))

(deftest a-model-call-that-fails-to-start-ends-its-turn-with-the-error
  (with-daemon [c call dir "fails" :launch-env {"HOME" root}]
    (def sid ((call "session.create" {:cwd root :model "claude-sonnet-5-5"}) :id))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def t (publish call sid "compute it"))
    (def end (last (session-frames c |(= "agent_end" (stream-type $)))))
    (is= ["error" true] [(get-in end [:data :stop])
                         (truthy? (string/find "needs ANTHROPIC_OAUTH_TOKEN or ANTHROPIC_API_KEY" (get-in end [:data :error])))])
    (is= "failed" ((call "task.wait" {:id (t :task) :timeout 10}) :status))))

(deftest the-todo-list-reaches-the-stream-as-a-cell-sets-it
  (with-daemon [c call dir "todo"]
    (def work (fresh-dir "todo-work"))
    # (Settled, so no reminder follows the answer.)
    (def sid (create call [{:code (string `(todo :set [{:text "read the logs" :status "done"}]) ` hold)} {:text "listed"}] work))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def t (publish call sid "plan it"))
    # The list arrives while the cell still holds its turn.
    (def frames (stream-of (session-frames c |(= "todo_update" (stream-type $)))))
    (is= @[{:text "read the logs" :status "done"}]
         (map |{:text ($ :text) :status ($ :status)} (get-in (last frames) [:data :items])))
    (is= nil (find |(= "tool_execution_end" (stream-type $)) frames))
    (spit (string work "/go") "")
    (def rest (stream-of (session-frames c |(= "agent_end" (stream-type $)))))
    # Set once, announced once.
    (is= nil (find |(= "todo_update" (stream-type $)) rest))
    (is= "done" ((call "task.wait" {:id (t :task) :timeout 10}) :status))))

(deftest the-roster-lists-a-session-from-its-open-to-its-stop
  (with-daemon [c call dir "roster"]
    (call "subscribe" {:topic "runtime/roster"})
    (def sid (create call []))
    (defn rows-of [f] (map |[($ :id) ($ :status)] (get-in f [:data :rows])))
    (def opened (last (session-frames c |(= sid (get-in $ [:data :root])))))
    (is= @[[sid "active"]] (rows-of opened))
    (is= @[[sid "active"]] (map |[($ :id) ($ :status)] (call "runtime.roster" {:root sid})))
    (call "session.stop" {:id sid})
    (def stopped (last (session-frames c |(and (= sid (get-in $ [:data :root])) (= "inactive" (get-in $ [:data :rows 0 :status]))))))
    (is= @[[sid "inactive"]] (rows-of stopped))))

(remove-root)
(report)
