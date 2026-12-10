# runtime_daemon_e2e's questions.rs against the Janet daemon: a turn's `ask`
# while no client that answers is attached settles as "no_user" at once;
# with one attached (`session.attach {:userQuestions true}`), the turn's
# notice and question reach the stream (its todo once the cell ends), the question waits, a client
# attaching meanwhile is told it is open, and `session.answer_question`
# settles it; answering it again is refused.
(use ./harness)
(use ./daemon_bed)

(defn publish [call sid text]
  (call "publish" {:topic (string "agent/" sid "/input") :data {:text text}}))

(deftest questions-wait-for-an-answering-client
  (with-daemon [c call dir "questions"]
    (def ask `(ask "Proceed?" ["yes" "no"] :default "no")`)
    (def sid ((call "session.create" {:cwd root :model "faux"
                                      :script [{:code ask} {:text "asked nobody"}
                                               {:code (string `(todo :set [{:text "ship" :status "done"}]) (agent-send "ready" :to "user") ` ask)}
                                               {:text "asked"}]})
               :id))
    # Nobody attached: settled at once with the default.
    (def t1 (publish call sid "first"))
    (is= "done" ((call "task.wait" {:id (t1 :task) :timeout 10}) :status))
    (is (string/find `"no_user"` (get (find |(= ($ :role) "tool") (call "session.messages" {:id sid})) :text "")))
    # Attached as a client that answers: the question waits for it.
    (call "session.attach" {:id sid :userQuestions true})
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def t2 (publish call sid "second"))
    (def frames (frames-until c |(= "question_open" (stream-type $))))
    (def kinds (filter |(index-of $ ["todo_update" "notify" "question_open"]) (map stream-type frames)))
    # The notice goes out as it is sent; the todo list rides the cell's
    # reply (src/kernel/worker.janet), so its update follows the answer.
    (is= @["notify" "question_open"] kinds)
    (def q (get (last frames) :data))
    (is= ["Proceed?" @["yes" "no"]] [(q :question) (map |($ :value) (get-in q [:items 0 :choices]))])
    # A client attaching meanwhile is told the question is open.
    (def late (daemon-connect dir))
    (def told ((late :call) "session.attach" {:id sid}))
    (is= [(q :questionId) (q :questionId) "Proceed?"]
         [(told :openQuestion) (get-in told [:question :questionId]) (get-in told [:question :question])])
    ((late :close))
    (is= true (call "session.answer_question" {:id sid :questionId (q :questionId) :answers [["yes"]]}))
    (def closed (get (last (frames-until c |(= "question_closed" (stream-type $)))) :data))
    (is= @["ship"] (map |($ :text) (get-in (last (frames-until c |(= "todo_update" (stream-type $)))) [:data :items])))
    (is= [(q :questionId) "answered"] [(closed :questionId) (closed :status)])
    (is= "done" ((call "task.wait" {:id (t2 :task) :timeout 10}) :status))
    (is (string/find `"yes"` (get (last (filter |(= ($ :role) "tool") (call "session.messages" {:id sid}))) :text "")))
    (throws (call "session.answer_question" {:id sid :questionId (q :questionId) :answers [["no"]]}) "no open question")))

(remove-root)
(report)
