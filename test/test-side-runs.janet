(use ./harness)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-side-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn call [rt conn method params]
  (def r (rpc/dispatch rt conn {:id 1 :method method :params params}))
  (if (r :error) (error (r :error)) (r :result)))

(defn events-until-terminal [sub]
  (ev/with-deadline 10
    (def out @[])
    (while (not (and (not (empty? out)) (not= "running" ((last out) :status))))
      (array/push out ((ev/take (sub :chan)) :data)))
    out))

(deftest a-side-question-answers-outside-the-history
  (def rt (runtime/make-runtime (string tmp "/a")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux"
                                 :script @[{:text "first answer"} {:text "it is blue"}]})
  (runtime/wait-task rt ((runtime/prompt rt "s1" "hello") :id) 10)
  (def before (length (runtime/messages rt "s1")))
  (def sub (bus/subscribe (rt :bus) "agent/s1/side_question"))
  (def conn (rpc/make-conn (fn [_] nil)))
  (throws (call rt conn "session.start_side_question" {:id "s1" :question "x"}) "Side question id is required")
  (throws (call rt conn "session.start_side_question" {:id "s1" :sideQuestionId "q1" :question "  "})
          "Question cannot be empty")
  (is= nil (call rt conn "session.start_side_question" {:id "s1" :sideQuestionId "q1" :question "what colour?"}))
  (throws (call rt conn "session.start_side_question" {:id "s1" :sideQuestionId "q1" :question "again"})
          "Side question already exists: q1")
  (throws (call rt conn "session.start_side_question" {:id "s1" :sideQuestionId "q2" :question "again"})
          "A side question is already running for this client and session")
  (def evs (events-until-terminal sub))
  (is= {:id "q1" :question "what colour?" :answer "" :status "running"} (first evs))
  (is= {:id "q1" :question "what colour?" :answer "it is blue" :status "complete"} (last evs))
  # Nothing entered the history.
  (is= before (length (runtime/messages rt "s1")))
  # The id is free again once its run ended.
  (is= false ((call rt conn "session.abort_side_question" {:id "s1" :sideQuestionId "q1"}) :aborted))
  (runtime/shutdown rt))

(deftest a-run-is-aborted-by-its-connection-and-its-end
  (def rt (runtime/make-runtime (string tmp "/b")))
  # A faux script with nothing left: a run that fails, to see the error event.
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/side_question"))
  (def conn (rpc/make-conn (fn [_] nil)))
  (call rt conn "session.start_side_question" {:id "s1" :sideQuestionId "q1" :question "why?"})
  (def last-ev (last (events-until-terminal sub)))
  (is= ["error" true] [(last-ev :status) (truthy? (string/find "side question run failed" (last-ev :errorMessage)))])
  # Another connection cannot abort a run; its own end does.
  (call rt conn "session.start_side_question" {:id "s1" :sideQuestionId "q2" :question "why?"})
  (is= false ((call rt (rpc/make-conn (fn [_] nil)) "session.abort_side_question" {:id "s1" :sideQuestionId "q2"}) :aborted))
  (rpc/close-conn rt conn)
  (is= "cancelled" ((last (events-until-terminal sub)) :status))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
