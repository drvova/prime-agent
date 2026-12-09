# `/btw` side questions (pa-tui `side_question.rs`): a question asked of the
# session's model over a copy of its conversation, answered in a pane above
# the editor; the answer never enters the session's history.
#
# `/btw <question>` opens the pane and starts the run
# (`session.start_side_question {sideQuestionId question}`); the run's
# events come on the live-only `agent/<id>/side_question` ({:id :question
# :answer :status}, status "running" with each partial answer, then
# "complete", "cancelled" or "error" with :errorMessage), which the app
# follows once attached and hands to the open pane (`apply`). Esc closes
# the pane, aborting a running run (`session.abort_side_question`).

(import ./width :as width)
(import ./markdown :as markdown)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(var- next-id 0)

(commands/define "btw" {:usage "/btw <question>" :doc "ask a side question; the answer stays out of the conversation"
                        :to (fn [args rest] (if (empty? args) {:error "/btw needs a question"} {:screen "btw" :arg rest}))})

(defn fold-event
  "Fold one `agent/<id>/side_question` event `d` into the open pane it belongs to."
  [app d]
  (when-let [pane (screens/named app "btw")]
    (when (= (pane :run-id) (d :id)) (put pane :turn d))))

(screens/register "btw"
  (fn [app question]
    (def id (string "btw-" (os/time) "-" (++ next-id)))
    (screens/call app "session.start_side_question" {:sideQuestionId id :question question} :silent)
    @{:run-id id :turn {:id id :question question :answer "" :status "running"}
      :render
      (fn btw-render [self app w h]
        (def t (self :turn))
        (def status (t :status))
        (def answer (or (t :answer) ""))
        (def body (cond
                    (not (empty? answer)) (markdown/render answer (max 1 (- w 2)))
                    (= status "running") [[["thinking…" :dim]]]
                    []))
        (def out @[(width/truncate-line @[["/btw " :accent-bold] [(width/clean (t :question)) :text]] w)
                   ;(map |@[["  " nil] ;$] body)])
        (case status
          "error" (array/push out @[[(string "✖ " (or (t :errorMessage) "the side question failed")) :error]])
          "cancelled" (array/push out @[["cancelled" :warning]])
          nil)
        (array/push out @[[(if (= status "running") "Esc stop and close" "Esc close") :dim]])
        # The newest rows win when the answer outgrows the pane.
        (if (> (length out) h) (array/slice out (- (length out) h)) out))
      :key
      (fn btw-key [self app k]
        (cond
          (kb/bound? (app :keymap) "tui.select.cancel" k)
          (do (when (= ((self :turn) :status) "running")
                (screens/call app "session.abort_side_question" {:sideQuestionId (self :run-id)} :silent))
            :close)
          nil))}))
