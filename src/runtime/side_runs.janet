# A session's side runs, `/btw` questions (pa-runtime's
# `daemon/handlers/side_runs.rs` over pa-core's `session_engine::side_runs`,
# with its admission rules and refusal texts):
#
#   session.start_side_question {id sideQuestionId question kind}  admits the run
#     for the calling connection (one per connection and session, each id
#     once, none once the session stops) and answers nil before it answers.
#     The run asks the session's model the question over a copy of the
#     conversation: the answer never enters the history, and its usage is
#     billed to the session. Its events go out on the live-only
#     `agent/<id>/side_question`: {:id :question :answer :status} with status
#     "running" as it starts and with each partial answer, then "complete",
#     "cancelled" or "error" (with :errorMessage), the terminal one sent as
#     the run leaves the registry, so a same-id restart finds the id free.
#     With kind "better" the run is a `/better` rewrite of the question
#     (engine/better, deepen mode): its running events carry each read's
#     label as the answer, and "complete" the rewrite.
#   session.abort_side_question {id sideQuestionId}  {:aborted}: whether the
#     calling connection's run of that id was aborted.
#   session.record_better_outcome {id outcome}  counts what the user did with
#     a `/better` rewrite ("sent_as_is", "edited", "discarded") into the
#     project's learning, saved off the reply's path; nil.
#
# A connection's runs are aborted when it ends, and a session's when it
# stops.

(import ./bus :as bus)
(import ../engine/turn :as turn)
(import ../engine/cost :as cost)
(import ../ai/providers :as providers)
(import ../ai/models :as models)
(import ../engine/better :as better)

(defn- runs-of [rt id]
  (def entry (or (get-in rt [:sessions id]) (errorf "Active session %s is closing" id)))
  (or (entry :side-runs) (put entry :side-runs @{}))
  (entry :side-runs))

(defn- emit [rt id run answer status &opt error-message]
  (bus/publish (rt :bus) (string "agent/" id "/side_question")
               {:id (run :id) :question (run :question) :answer answer :status status
                :errorMessage error-message}))

(defn- answer-question
  "Ask the session's model `question` over a copy of its conversation; `on-text` hears each delta."
  [s question on-text]
  (def target (turn/session-target s))
  (def r (providers/stream-turn target {:system (s :system) :script (s :script) :thinking (s :thinking-level)
                                        :messages [;(s :messages) {:role :user :text question}]}
                                |(when (= ($ :type) :text) (on-text ($ :delta)))))
  (def usage (get r :usage {}))
  (update (s :usage) :input + (get usage :input 0))
  (update (s :usage) :output + (get usage :output 0))
  (cost/record (s :meter) (models/cost (target :model) usage))
  (get-in r [:message :text] ""))

(defn start
  "Admit and start a side question of connection `conn` on session `id`."
  [rt conn id p]
  (def qid (p :sideQuestionId))
  (unless (and (string? qid) (not (empty? qid))) (error "Side question id is required"))
  (def question (string/trim (or (p :question) "")))
  (when (empty? question) (error "Question cannot be empty"))
  (def entry (get-in rt [:sessions id]))
  (when (or (nil? entry) (entry :stopping)) (errorf "Active session %s is closing" id))
  (def runs (runs-of rt id))
  (when (runs qid) (errorf "Side question already exists: %s" qid))
  (when (some |(= ($ :conn) conn) (values runs))
    (error "A side question is already running for this client and session"))
  (def run @{:id qid :question question :conn conn :answer @""})
  (put runs qid run)
  (put (conn :side-runs) [id qid] true)
  (emit rt id run "" "running")
  (put run :fiber
       (ev/go (fn []
                (def s (entry :session))
                (def [ok r]
                  (protect
                    (if (= (p :kind) "better")
                      ((better/run s (turn/session-target s) {:task question :mode "deepen"}
                                   :progress |(emit rt id run $ "running") :cancelled |(run :aborted))
                        :rewrite)
                      (answer-question s question
                                       (fn [delta]
                                         (buffer/push (run :answer) delta)
                                         (emit rt id run (string (run :answer)) "running"))))))
                # An aborted run was settled by its abort.
                (unless (run :aborted)
                  (put runs qid nil)
                  (put (conn :side-runs) [id qid] nil)
                  (if ok
                    (emit rt id run r "complete")
                    (emit rt id run (string (run :answer)) "error" (string "side question run failed: " r)))))
              nil (ev/chan 1)))
  nil)

(defn abort
  "Abort connection `conn`'s run `qid` on session `id`; returns whether it was aborted."
  [rt conn id qid]
  (def run (get-in rt [:sessions id :side-runs qid]))
  (if (and run (= (run :conn) conn) (not (run :aborted)))
    (do
      (put run :aborted true)
      (def runs (runs-of rt id))
      (put runs qid nil)
      (put (conn :side-runs) [id qid] nil)
      (ev/cancel (run :fiber) "aborted")
      (emit rt id run (string (run :answer)) "cancelled")
      true)
    false))

(defn close
  "A connection's end: its runs are aborted."
  [rt conn]
  (each [id qid] (keys (conn :side-runs)) (abort rt conn id qid)))

(defn stop-session
  "A session's stop: every run on it is aborted."
  [rt id]
  (each run (values (get-in rt [:sessions id :side-runs] {})) (abort rt (run :conn) id (run :id))))

(def methods
  "The side-run methods."
  @{"session.start_side_question"
    (fn [rt conn p] (start rt conn (or (p :id) (error "missing parameter id")) p))
    "session.abort_side_question"
    (fn [rt conn p] {:aborted (abort rt conn (or (p :id) (error "missing parameter id")) (p :sideQuestionId))})
    "session.record_better_outcome"
    (fn [rt conn p]
      (def id (or (p :id) (error "missing parameter id")))
      (def s (or (get-in rt [:sessions id :session]) (errorf "no open session %s" id)))
      (unless (get better/outcomes (p :outcome)) (error "outcome must be sent_as_is, edited, or discarded"))
      (when-let [dir (s :agent-dir)]
        (def path (better/learning-path dir ((s :scope) :cwd)))
        (ev/spawn (better/note-outcome path (p :outcome))))
      nil)})
