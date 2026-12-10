(use ./harness)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-ask-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn call [rt conn method params]
  (def r (rpc/dispatch rt conn {:id 1 :method method :params params}))
  (if (r :error) (error (r :error)) (r :result)))

(defn next-of-type
  "The next event on subscription `sub` whose data has type `t`."
  [sub t]
  (ev/with-deadline 10
    (var e (ev/take (sub :chan)))
    (while (not= t (get-in e [:data :type])) (set e (ev/take (sub :chan))))
    (e :data)))

(defn open-asking [rt id code]
  (runtime/open-session rt id {:create true :cwd tmp :model "faux" :script @[{:code code} {:text "ok"}]})
  (bus/subscribe (rt :bus) (string "agent/" id "/stream")))

(defn tool-text [rt id] (get (find |(= ($ :role) "tool") (runtime/messages rt id)) :text))

(deftest with-nobody-to-answer-a-question-settles-at-once
  (def rt (runtime/make-runtime (string tmp "/a")))
  (open-asking rt "s1" `(ask "Which db?" ["pg" "sqlite"] :default "pg")`)
  (runtime/wait-task rt ((runtime/prompt rt "s1" "go") :id) 10)
  (is (string/find `{:answer "pg" :status "no_user"}` (tool-text rt "s1")) (tool-text rt "s1"))
  (runtime/shutdown rt))

(deftest an-attached-client-answers-the-open-question
  (def rt (runtime/make-runtime (string tmp "/b")))
  (def sub (open-asking rt "s1" `(ask "Which db?" ["pg" "sqlite"])`))
  (def conn (rpc/make-conn (fn [_] nil)))
  (call rt conn "session.attach" {:id "s1" :userQuestions true})
  (def t (runtime/prompt rt "s1" "go"))
  (def q (next-of-type sub "question_open"))
  (is= ["Which db?" [{:text "Which db?" :kind "single" :choices [{:value "pg"} {:value "sqlite"}]
                       :default [] :cards [] :allowOther true}]]
       [(q :question) (q :items)])
  (throws (call rt conn "session.answer_question" {:id "s1" :questionId "q9" :answers [["x"]]}) "no open question")
  (call rt conn "session.answer_question" {:id "s1" :questionId (q :questionId) :answers [["sqlite"]]})
  (is= {:type "question_closed" :questionId (q :questionId) :status "answered"}
       (table/to-struct (put (merge (next-of-type sub "question_closed")) :sequence nil)))
  (runtime/wait-task rt (t :id) 10)
  (is (string/find `{:answer "sqlite" :status "answered"}` (tool-text rt "s1")) (tool-text rt "s1"))
  (runtime/shutdown rt))

(deftest the-last-client-leaving-settles-the-question-and-a-timeout-ends-it
  (def rt (runtime/make-runtime (string tmp "/c")))
  (def sub (open-asking rt "s1" `(ask "Proceed?" :default "no")`))
  (def conn (rpc/make-conn (fn [_] nil)))
  (call rt conn "session.attach" {:id "s1" :userQuestions true})
  (def t (runtime/prompt rt "s1" "go"))
  (next-of-type sub "question_open")
  # The connection's end detaches it.
  (rpc/close-conn rt conn)
  (is= "no_user" ((next-of-type sub "question_closed") :status))
  (runtime/wait-task rt (t :id) 10)
  (is (string/find `{:answer "no" :status "no_user"}` (tool-text rt "s1")) (tool-text rt "s1"))
  (def sub2 (open-asking rt "s2" `(ask "Proceed?" :default "yes" :timeout 0.2)`))
  (call rt (rpc/make-conn (fn [_] nil)) "session.attach" {:id "s2" :userQuestions true})
  (def t2 (runtime/prompt rt "s2" "go"))
  (is= "timed_out" ((next-of-type sub2 "question_closed") :status))
  (runtime/wait-task rt (t2 :id) 10)
  (is (string/find `{:answer "yes" :status "timed_out"}` (tool-text rt "s2")) (tool-text rt "s2"))
  (runtime/shutdown rt))

(deftest an-aborted-turn-cancels-its-open-question
  # The question an aborted turn left open would block every later ask.
  (def rt (runtime/make-runtime (string tmp "/d")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux"
                                 # The aborted turn takes only its first step.
                                 :script @[{:code `(ask "First?")`}
                                           {:code `(ask "Second?")`} {:text "ok"}]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/stream"))
  (def conn (rpc/make-conn (fn [_] nil)))
  (call rt conn "session.attach" {:id "s1" :userQuestions true})
  (runtime/prompt rt "s1" "go")
  (def q1 (next-of-type sub "question_open"))
  (runtime/abort rt "s1")
  (is= {:type "question_closed" :questionId (q1 :questionId) :status "cancelled"}
       (table/to-struct (put (merge (next-of-type sub "question_closed")) :sequence nil)))
  (runtime/resume rt "s1")
  (def t (runtime/prompt rt "s1" "again"))
  (def q2 (next-of-type sub "question_open"))
  (is= "Second?" (q2 :question))
  (call rt conn "session.answer_question" {:id "s1" :questionId (q2 :questionId) :answers [["yes"]]})
  (is= "done" ((runtime/wait-task rt (t :id) 10) :status))
  (runtime/shutdown rt))

(def form-code
  ```(ask [(question :db "Which database?" :choices [(choice "pg" "Postgres" :description "in compose") "sqlite"]
                   :recommended "pg")
         (question :slow "Run the slow suite?" :kind :yes-no :recommended false)
         (question :keep "Keep these?" :kind :deck :cards ["a.txt" "b.txt"])]
        :context "The cache needs a store.")```)

(deftest a-form-asks-its-questions-together-and-reads-each-answer-by-key
  (def rt (runtime/make-runtime (string tmp "/e")))
  (def sub (open-asking rt "s1" form-code))
  (def conn (rpc/make-conn (fn [_] nil)))
  (call rt conn "session.attach" {:id "s1" :userQuestions true})
  (def t (runtime/prompt rt "s1" "go"))
  (def q (next-of-type sub "question_open"))
  (is= [{:key "db" :text "Which database?" :kind "single" :allowOther true :default ["pg"] :cards []
         :choices [{:value "pg" :label "Postgres" :description "in compose"} {:value "sqlite"}]}
        {:key "slow" :text "Run the slow suite?" :kind "yes_no" :allowOther false :default ["no"] :cards [] :choices []}
        {:key "keep" :text "Keep these?" :kind "deck" :allowOther false :default [] :cards ["a.txt" "b.txt"] :choices []}]
       (q :items))
  (is= "The cache needs a store." (q :context))
  # A reply that does not fit the form is refused, and the question stays open.
  (throws (call rt conn "session.answer_question" {:id "s1" :questionId (q :questionId)
                                                   :answers [["pg"] ["maybe"] ["yes" "no"]]})
          "a yes/no answer")
  (throws (call rt conn "session.answer_question" {:id "s1" :questionId (q :questionId)
                                                   :answers [["pg"] ["yes"] ["yes" "no"]]
                                                   :notes [{:item 0 :choice "mysql" :note "x"}]})
          "not one of the choices")
  (call rt conn "session.answer_question" {:id "s1" :questionId (q :questionId)
                                           :answers [["my own store"] ["yes"] ["yes" "skip"]]
                                           :notes [{:item 0 :choice "pg" :note "pin 16"}]})
  (runtime/wait-task rt (t :id) 10)
  (is (string/find `{:answers {:db "my own store" :keep @[true :skip] :slow true} :notes @[{:choice "pg" :note "pin 16" :question :db}] :status "answered"}`
                   (tool-text rt "s1"))
      (tool-text rt "s1"))
  (runtime/shutdown rt))

(deftest nobody-to-answer-a-form-gives-its-recommendations
  (def rt (runtime/make-runtime (string tmp "/f")))
  (open-asking rt "s1" form-code)
  (runtime/wait-task rt ((runtime/prompt rt "s1" "go") :id) 10)
  (is (string/find `{:answers {:db "pg" :slow false} :notes @[] :status "no_user"}` (tool-text rt "s1"))
      (tool-text rt "s1"))
  (runtime/shutdown rt))

(deftest a-draft-restarts-the-countdown-and-a-timeout-sends-it
  (def rt (runtime/make-runtime (string tmp "/g")))
  (def sub (open-asking rt "s1" `(ask [(question :a "A?" :kind :yes-no :recommended true) (question :b "B?")] :timeout 0.6)`))
  (def conn (rpc/make-conn (fn [_] nil)))
  (call rt conn "session.attach" {:id "s1" :userQuestions true})
  (def t (runtime/prompt rt "s1" "go"))
  (def q (next-of-type sub "question_open"))
  (call rt conn "session.answer_question" {:id "s1" :questionId (q :questionId) :draft true :answers [["no"] []]})
  # The draft republishes the question with a later deadline.
  (def again (next-of-type sub "question_open"))
  (is (>= (again :expiresAt) (q :expiresAt)))
  (is= "timed_out" ((next-of-type sub "question_closed") :status))
  (runtime/wait-task rt (t :id) 10)
  (is (string/find `{:answers {:a false} :notes @[] :status "timed_out"}` (tool-text rt "s1")) (tool-text rt "s1"))
  (runtime/shutdown rt))

(deftest the-user-leaving-for-a-message-sends-the-answers-so-far
  (def rt (runtime/make-runtime (string tmp "/h")))
  (def sub (open-asking rt "s1" `(ask [(question :a "A?" :kind :yes-no) (question :b "B?")])`))
  (def conn (rpc/make-conn (fn [_] nil)))
  (call rt conn "session.attach" {:id "s1" :userQuestions true})
  (def t (runtime/prompt rt "s1" "go"))
  (def q (next-of-type sub "question_open"))
  (call rt conn "session.answer_question" {:id "s1" :questionId (q :questionId) :interrupted true :answers [["yes"]]})
  (runtime/wait-task rt (t :id) 10)
  (is (string/find `{:answers {:a true} :notes @[] :status "interrupted"}` (tool-text rt "s1")) (tool-text rt "s1"))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
