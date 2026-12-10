# One interaction hub per open session (pa_core::interaction::InteractionHub
# with the runtime daemon's surface, `session/interaction.rs`): the single
# open kernel question. The session's todo list and notices already reach
# its stream as `todo_update` and `notify` events (src/engine/wire.janet).
#
# A question waits only while a client that takes questions is attached:
# `session.attach {id userQuestions: true}` on a connection, until its
# `session.detach` or the connection's end. Otherwise `ask` settles at once
# as "no_user" (the kernel takes the recommendations). An open question is a
# form (src/question_form.janet): `question_open {questionId question items
# context timeout expiresAt}` on the session's stream (`question` the first
# item's text; expiresAt the deadline in epoch ms, with a timeout), also in
# the answer to a later `session.attach`. A client answers with
# `session.answer_question {id questionId answers notes}` (one array of
# strings per question; notes {item choice note}), checked against the
# form; `decline: true` declines; `interrupted: true` sends the answers so
# far as the user leaves for a message of their own; `draft: true` records
# the user's current values (sent on a timeout) and starts the countdown
# over, republishing `question_open` with the new deadline. It closes as
# `question_closed {questionId status}` when answered, declined,
# interrupted, timed out, cancelled, or when the last such client leaves
# ("no_user"). The hub never awaits a client: it publishes and answers from
# the state it holds.

(import ./bus :as bus)
(import ../question_form :as form)

(defn- hub-of [rt id]
  (def entry (or (get-in rt [:sessions id]) (errorf "no open session %s" id)))
  (or (entry :hub) (put entry :hub @{:attached @{} :clients @{} :question nil :seq 0}))
  (entry :hub))

(defn- count-fact
  "Add `n` to the session's capability count `name` (the `agent todos and questions` event)."
  [rt id name n]
  (when-let [counts (get-in rt [:sessions id :capability-counts])]
    (put counts name (+ (get counts name 0) n))))

(defn- settle [rt id hub status values]
  (when-let [q (hub :question)]
    (put hub :question nil)
    (bus/publish (rt :bus) (string "agent/" id "/stream")
                 {:type "question_closed" :questionId (q :id) :status status})
    (ev/give (q :reply) (merge {:answers [] :notes []} values {:status status}))))

(defn- deadline [t] (math/floor (+ (* 1000 (os/clock :realtime)) (* 1000 t))))

(defn ask
  ```The host call "user.ask" of session `id`, `p` a checked form
  (src/question_form.janet): {:status :answers :notes}. Nobody to answer:
  "no_user" at once (the kernel takes the recommendations). A timeout sends
  the user's last draft, else the recommendations.```
  [rt id p]
  (def hub (hub-of rt id))
  (count-fact rt id "question_asked_count" 1)
  (count-fact rt id "question_item_count" (length (p :items)))
  (def reply
    (cond
      (hub :question) (error "ask: another question is still waiting for the user; let it settle before asking again")
      (empty? (hub :attached)) {:status "no_user"}
      (do
        (def qid (string "q" ((update hub :seq inc) :seq)))
        # The first question's text rides as `question` (what a notice shows);
        # a question with a timeout names its deadline (epoch ms), which a
        # client counts down to.
        (def event @{:type "question_open" :questionId qid :question (get-in p [:items 0 :text])
                     :items (p :items) :context (p :context) :timeout (p :timeout)
                     :expiresAt (when-let [t (p :timeout)] (deadline t))})
        (def q @{:id qid :reply (ev/chan 1) :form p :event event :draft nil :wake (ev/chan 1)})
        (put hub :question q)
        (bus/publish (rt :bus) (string "agent/" id "/stream") (table/to-struct event))
        (if-let [t (p :timeout)]
          # Each draft starts the countdown over: wait again until a whole
          # timeout passes without one.
          (do
            (var out nil)
            (while (nil? out)
              (def got (try (ev/with-deadline (max 0.001 (/ (- (event :expiresAt) (* 1000 (os/clock :realtime))) 1000))
                              (ev/select (q :reply) (q :wake)))
                         # Settled meanwhile (answered, declined, cancelled): its reply waits.
                         ([_] (if (= (hub :question) q) :timed-out :settled))))
              (cond
                (= got :timed-out)
                (do (settle rt id hub "timed_out" (or (q :draft) {:answers (form/defaults p)}))
                  (set out (ev/take (q :reply))))
                (= got :settled) (set out (ev/take (q :reply)))
                (= (got 1) (q :reply)) (set out (got 2))))
            out)
          (ev/take (q :reply))))))
  (count-fact rt id (string "question_" (reply :status) "_count") 1)
  (count-fact rt id "question_note_count" (length (get reply :notes [])))
  reply)

(defn cancel
  ```Settle session `id`'s open question as "cancelled": its turn was aborted
  or the session is stopping, and nothing is left to read the answer.```
  [rt id]
  (when-let [hub (get-in rt [:sessions id :hub])]
    (settle rt id hub "cancelled" {})))

(defn attach
  "Attach connection `conn` to session `id`, taking its questions when `questions` is set."
  [rt conn id questions]
  (def hub (hub-of rt id))
  (when questions (put (hub :attached) conn true))
  (put (hub :clients) conn true)
  (put (conn :attached) id true)
  # The open question rides the answer, so a client attaching (or
  # reattaching) after it opened shows it.
  (when-let [q (hub :question)] {:openQuestion (q :id) :question (table/to-struct (q :event))}))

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
      (settle rt id hub "no_user" {:answers (form/defaults (get-in hub [:question :form] {:items []}))})))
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
      (def values {:answers (get p :answers []) :notes (get p :notes [])})
      (cond
        (p :decline) (settle rt id hub "declined" {})
        (p :draft)
        (do (form/check-values (q :form) (values :answers) (values :notes) true)
          (put q :draft values)
          # The user is at the form: the countdown starts over, and every
          # client follows the new deadline.
          (when-let [t (get-in q [:form :timeout])]
            (put (q :event) :expiresAt (deadline t))
            (bus/publish (rt :bus) (string "agent/" id "/stream") (table/to-struct (q :event)))
            (when (zero? (ev/count (q :wake))) (ev/give (q :wake) true))))
        (p :interrupted)
        (do (form/check-values (q :form) (values :answers) (values :notes) true)
          (settle rt id hub "interrupted" values))
        (do (form/check-values (q :form) (values :answers) (values :notes) false)
          (settle rt id hub "answered" values)))
      true)})
