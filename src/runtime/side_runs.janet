# A session's side runs, `/btw` questions and `/better` rewrites (pa-runtime's
# `daemon/handlers/side_runs.rs` over pa-core's `session_engine::side_runs`,
# with its admission rules and refusal texts):
#
#   session.start_side_question {id sideQuestionId question kind}  admits the run
#     for the calling connection (one per connection and session, each id
#     once, none once the session stops) and answers nil before it answers.
#     The run asks the session's model the question over a copy of the
#     conversation and the thread's earlier exchanges (previousTurns
#     [{question answer}]): the answer never enters the history, and its
#     usage is billed to the session. Tools are off in the side thread; a
#     transient provider failure is retried. Its events go out on the live-only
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
(import ../engine/retry :as retry)
(import ./entries :as entries)

(defn- runs-of [rt id]
  (def entry (or (get-in rt [:sessions id]) (errorf "Active session %s is closing" id)))
  (or (entry :side-runs) (put entry :side-runs @{}))
  (entry :side-runs))

(defn- emit [rt id run answer status &opt error-message]
  (bus/publish (rt :bus) (string "agent/" id "/side_question")
               {:id (run :id) :question (run :question) :answer answer :status status
                :errorMessage error-message}))

(def side-question-instruction
  "What the first side question of a thread carries before it."
  "The user asked this via `/btw` — a temporary side thread cloned from the main conversation to answer a question without interrupting the main work. Tools (including `eval`) are deactivated in this side thread and return an error if called; answer using only the conversation context above. The user may send follow-up side questions. Nothing here is added to the main session, so don't start or plan main-session work from this thread.")

(def- tool-blocked "Tools are deactivated in this side thread. Answer from the conversation context.")
(def- max-side-turns 3)
(def- max-side-retries 2)

(defn side-question-prompt
  "The side question as the model reads it: tagged, with the instruction on a thread's first question."
  [question first]
  (string "<side_question>\n" (if first (string side-question-instruction "\n\n" question) question) "\n</side_question>"))

(defn- answer-question
  ```Ask the session's model `question` over a copy of its conversation, after
  the thread's `previous` {:question :answer} exchanges; `on-text` hears the
  answer streamed so far after each delta (and after a failed attempt's text
  is withdrawn). A call to a tool is answered that tools are off (at most
  `max-side-turns` model turns); a transient provider failure is retried
  `max-side-retries` times. The usage bills the session.```
  [s question previous on-text]
  (def target (turn/session-target s))
  (def messages (array ;(s :messages)))
  (eachp [i t] previous
    (array/push messages {:role :user :text (side-question-prompt (t :question) (zero? i))}
                {:role :assistant :text (t :answer) :calls []}))
  (array/push messages {:role :user :text (side-question-prompt question (empty? previous))})
  (var answer nil)
  # The thread's streamed text so far, every turn's together.
  (def text @"")
  (var turns 0)
  (var retries 0)
  (while (nil? answer)
    (def attempt-start (length text))
    (def [ok r] (protect (providers/stream-turn target {:system (s :system) :script (s :script) :thinking (s :thinking-level)
                                                        :messages messages}
                                                |(when (= ($ :type) :text)
                                                   (buffer/push text ($ :delta))
                                                   (on-text (string text))))))
    (def failure (unless ok (retry/failure-of (string r))))
    (cond
      (and (not ok) failure (< retries max-side-retries) (not (retry/permanent-kind? (failure :kind) retries (failure :status))))
      # Not `delay`: a local of that name is still Janet's `delay` macro in call position.
      (let [wait (retry/retry-delay (inc retries) (failure :retry-after) retry/default-policy)]
        (++ retries)
        (when (wait :exceeds-cap) (error r))
        # The failed attempt's partial answer is withdrawn before the retry streams.
        (buffer/popn text (- (length text) attempt-start))
        (on-text (string text))
        (ev/sleep (wait :wait)))
      (not ok) (error r)
      (do
        (def usage (get r :usage {}))
        (update (s :usage) :input + (get usage :input 0))
        (update (s :usage) :output + (get usage :output 0))
        (cost/record (s :meter) (models/cost (target :model) usage))
        (++ turns)
        (def m (r :message))
        (if (or (empty? (get m :calls [])) (>= turns max-side-turns))
          (set answer (get m :text ""))
          (do (array/push messages {:role :assistant :text (get m :text "") :calls (m :calls)})
            (each c (m :calls) (array/push messages {:role :tool :id (c :id) :text tool-blocked :error true})))))))
  answer)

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
                      (answer-question s question (get p :previousTurns [])
                                       (fn [so-far]
                                         (buffer/clear (run :answer))
                                         (buffer/push (run :answer) so-far)
                                         (emit rt id run so-far "running"))))))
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
      (def s (or (get (entries/live rt id) :session) (errorf "no open session %s" id)))
      (unless (get better/outcomes (p :outcome)) (error "outcome must be sent_as_is, edited, or discarded"))
      (better/note-fact s (p :outcome))
      (when-let [dir (s :agent-dir)]
        (def path (better/learning-path dir ((s :scope) :cwd)))
        (ev/spawn (better/note-outcome path (p :outcome))))
      nil)})
