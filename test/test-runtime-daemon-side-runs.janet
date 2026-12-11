# runtime_daemon_e2e's side_questions.rs against the Janet daemon: a `/btw`
# question, a `/better` rewrite and its `record_better_outcome`, then a
# question aborted mid-run with the in-flight refusals around it (a taken
# id, a second run for the client, an abort of an unknown id) and its
# same-id restart, sent over a daemon connection, answer as the Rust golden
# (`daemon_goldens/side_runs`) records, stream the same runs on
# `agent/<id>/side_question`, and leave the `/better` learning on disk.
(use ./harness)
(use ./daemon_bed)
(import ../src/std/json :as json)

(def responses
  ```The replies: the turn before the side runs, the question's answer, the
  rewrite, and two held ones, one for each aborted run (a run reaches its
  request before its abort lands or not: a held reply keeps it in flight).```
  [{:text "Hello back."}
   {:text "The side answer is 42."}
   {:text "<depth>\n(1) a greeting\n</depth>\n<unresolved>\nnone\n</unresolved>\n<rewrite>\nSay hello to the user warmly.\n</rewrite>"}
   {:text "never streamed" :delayMs 600000}
   {:text "never streamed" :delayMs 600000}])

(defn- start [id question &opt kind]
  ["session.start_side_question" {:sideQuestionId id :question question :previousTurns [] :kind kind}])

(defn- abort [id] ["session.abort_side_question" {:sideQuestionId id}])

(def steps
  [(start "q1" "what is the answer?")
   [:ended "q1" 1]
   (start "b1" "say hi" "better")
   [:ended "b1" 1]
   ["session.record_better_outcome" {:outcome "edited"}]
   # In flight: its id is taken, its client has a run, an unknown id aborts
   # nothing, then its abort ends it.
   (start "q2" "still there?")
   (start "q2" "same id?")
   (start "q3" "second?")
   (abort "never-started")
   (abort "q2")
   [:ended "q2" 1]
   # The ended id starts again at once.
   (start "q2" "again?")
   (abort "q2")
   [:ended "q2" 2]])

(defn- ended [events id] (count |(and (= ($ :id) id) (not= ($ :status) "running")) events))

(defn- runs
  ```The events cut into their runs, in the order the runs ended: each run's
  first and last event, and whether every event between is a running one
  whose answer the last one's begins with.```
  [events]
  (def open @[])
  (def out @[])
  (each e events
    (def run (or (find |(= (first $) (e :id)) open)
                 (let [r [(e :id) @[]]] (array/push open r) r)))
    (array/push (run 1) e)
    (unless (= (e :status) "running")
      (array/remove open (index-of run open))
      (def evs (run 1))
      (def answer ((last evs) :answer))
      (array/push out {:first (first evs) :last (last evs)
                       :partialsArePrefixes (all |(and (= ($ :status) "running") (string/has-prefix? ($ :answer) answer))
                                                 (slice evs 1 -2))})))
  out)

(defn- event [id question answer status] {:id id :question question :answer answer :status status})
(defn- run [id question answer status]
  {:first (event id question "" "running") :last (event id question answer status) :partialsArePrefixes true})

(deftest side-runs-answer-and-stream-as-their-golden
  (with-daemon [c call dir "side-runs"]
    (def sid ((call "session.create" {:cwd root :model "faux" :script responses}) :id))
    (def t (call "publish" {:topic (string "agent/" sid "/input") :data {:text "hello" :kind "prompt"}}))
    (is= "done" ((call "task.wait" {:id (t :task) :timeout 20}) :status))
    (call "subscribe" {:topic (string "agent/" sid "/side_question")})
    (def events @[])
    (def answers @[])
    (each step steps
      (match step
        [:ended id n]
        (while (< (ended events id) n)
          (def f (ev/with-deadline 20 (ev/take (c :events))))
          (unless f (error "the daemon connection closed"))
          (when (= (f :event) (string "agent/" sid "/side_question")) (array/push events (f :data))))
        [method params]
        (array/push answers (try {:ok (call method (merge {:id sid} params))} ([err] {:error err})))))
    (is= @[{:ok nil} {:ok nil} {:ok nil} {:ok nil}
           {:error "Side question already exists: q2"}
           {:error "A side question is already running for this client and session"}
           {:ok {:aborted false}} {:ok {:aborted true}} {:ok nil} {:ok {:aborted true}}]
         answers)
    (is= @[(run "q1" "what is the answer?" "The side answer is 42." "complete")
           (run "b1" "say hi" "Say hello to the user warmly." "complete")
           (run "q2" "still there?" "" "cancelled")
           (run "q2" "again?" "" "cancelled")]
         (runs events))
    # The outcome reached the project's learning off the reply's path.
    (def learning (wait-for |(when-let [f (find |(string/has-suffix? ".json" $)
                                                (try (os/dir (string dir "/better-learning")) ([_] [])))]
                               (json/decode (slurp (string dir "/better-learning/" f))))
                            "the /better learning on disk"))
    (is= {:schema 1 :estimate {:samples 1 :acceptance 500}} learning)
    # Nothing of the side runs entered the history.
    (is= @[["user" "hello"] ["assistant" "Hello back."]] (conversation call sid))))

(remove-root)
(report)
