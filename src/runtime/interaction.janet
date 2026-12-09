# One interaction hub per open session (pa_core::interaction::InteractionHub
# with the runtime daemon's surface, `session/interaction.rs`): the single
# open kernel question. The session's todo list and notices already reach
# its stream as `todo_update` and `notify` events (src/engine/wire.janet).
#
# A question waits only while a client that takes questions is attached:
# `session.attach {id userQuestions: true}` on a connection, until its
# `session.detach` or the connection's end. Otherwise `ask` settles at once
# as "no_user" with its default. An open question is `question_open
# {questionId question choices multi default timeout expiresAt}` on the
# session's stream (expiresAt: the deadline in epoch ms, with a timeout),
# also in the answer to a later `session.attach`; a client
# answers with `session.answer_question {id questionId answer}` (or
# `decline: true`), and it closes as `question_closed {questionId status}`
# when answered, declined, timed out, or when the last such client leaves
# ("no_user"). The hub never awaits a client: it publishes and answers from
# the state it holds.

(import ./bus :as bus)

(defn- hub-of [rt id]
  (def entry (or (get-in rt [:sessions id]) (errorf "no open session %s" id)))
  (or (entry :hub) (put entry :hub @{:attached @{} :clients @{} :question nil :seq 0}))
  (entry :hub))

(defn- settle [rt id hub status answer]
  (when-let [q (hub :question)]
    (put hub :question nil)
    (bus/publish (rt :bus) (string "agent/" id "/stream")
                 {:type "question_closed" :questionId (q :id) :status status})
    (ev/give (q :reply) {:status status :answer answer})))

(defn ask
  "The host call \"user.ask\" of session `id`: {:status :answer}."
  [rt id p]
  (def hub (hub-of rt id))
  (cond
    (hub :question) (error "ask: a question is already open")
    (empty? (hub :attached)) {:status "no_user" :answer (p :default)}
    (do
      (def qid (string "q" ((update hub :seq inc) :seq)))
      # A question with a timeout names its deadline (epoch ms), which a
      # client counts down to.
      (def event {:type "question_open" :questionId qid :question (p :question)
                  :choices (p :choices) :multi (p :multi) :default (p :default) :timeout (p :timeout)
                  :expiresAt (when-let [t (p :timeout)] (math/floor (+ (* 1000 (os/clock :realtime)) (* 1000 t))))})
      (def q {:id qid :reply (ev/chan 1) :default (p :default) :event event})
      (put hub :question q)
      (bus/publish (rt :bus) (string "agent/" id "/stream") event)
      (if-let [t (p :timeout)]
        (try (ev/with-deadline t (ev/take (q :reply)))
          ([err]
            (if (= (hub :question) q)
              (do (settle rt id hub "timed_out" (p :default)) (ev/take (q :reply)))
              (error err))))
        (ev/take (q :reply))))))

(defn cancel
  ```Settle session `id`'s open question as "cancelled": its turn was aborted
  or the session is stopping, and nothing is left to read the answer.```
  [rt id]
  (when-let [hub (get-in rt [:sessions id :hub])]
    (settle rt id hub "cancelled" nil)))

(defn attach
  "Attach connection `conn` to session `id`, taking its questions when `questions` is set."
  [rt conn id questions]
  (def hub (hub-of rt id))
  (when questions (put (hub :attached) conn true))
  (put (hub :clients) conn true)
  (put (conn :attached) id true)
  # The open question rides the answer, so a client attaching (or
  # reattaching) after it opened shows it.
  (when-let [q (hub :question)] {:openQuestion (q :id) :question (q :event)}))

(defn detach
  ```Detach connection `conn` from session `id`; the open question settles as
  "no_user" when no client that takes questions remains.```
  [rt conn id]
  (put (conn :attached) id nil)
  (when-let [entry (get-in rt [:sessions id])]
    (def hub (hub-of rt id))
    (put (hub :attached) conn nil)
    (put (hub :clients) conn nil)
    (when (empty? (hub :attached))
      (settle rt id hub "no_user" (get-in hub [:question :default]))))
  true)

(defn close
  "A connection's end: it detaches from every session it attached to."
  [rt conn]
  (each id (keys (conn :attached)) (detach rt conn id)))

(def methods
  "The interaction methods."
  @{"session.attach" (fn [rt conn p] (attach rt conn (or (p :id) (error "missing parameter id")) (p :userQuestions)))
    "session.detach" (fn [rt conn p] (detach rt conn (or (p :id) (error "missing parameter id"))))
    "session.answer_question"
    (fn [rt conn p]
      (def id (or (p :id) (error "missing parameter id")))
      (def hub (hub-of rt id))
      (def q (hub :question))
      (unless (and q (= (q :id) (p :questionId))) (errorf "no open question %v" (p :questionId)))
      (if (p :decline)
        (settle rt id hub "declined" (q :default))
        (settle rt id hub "answered" (p :answer)))
      true)})
