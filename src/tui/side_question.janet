# `/btw` side questions (pa-tui `side_question.rs`, `session_ui/bash.rs`'s
# side bash): a conversation beside the session's, asked of its model over a
# copy of its conversation, in a pane above the editor; nothing of it enters
# the session's history.
#
# `/btw <question>` opens the pane and starts the first run
# (`session.start_side_question {sideQuestionId question previousTurns}`);
# a run's events come on the live-only `agent/<id>/side_question` ({:id
# :question :answer :status}, status "running" with each partial answer,
# then "complete", "cancelled" or "error" with :errorMessage), which the app
# follows once attached and hands to the open pane (`fold-event`).
#
# While the pane is open the editor stays live (the pane passes every key
# but Esc on): a line submitted is a follow-up side question, sent with the
# thread's earlier exchanges as its `previousTurns`; `!cmd` runs a transient
# command in the pane (`session.bash {transient runId}`: no row, no
# context), whose output seeds the follow-ups as an exchange (`!!cmd` does
# not); a slash command still runs as a command. A follow-up or a command
# waits for a running side question (the draft goes back to the editor).
# The pane's commands' `bash_*` events carry their run id and reach the pane
# (`fold-bash`), never the chat. Esc closes the pane, aborting a running
# run (`session.abort_side_question`) and a running command
# (`session.abort_bash`).

(import ./width :as width)
(import ./markdown :as markdown)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)
(import ./editor :as editor)
(import ./bash_card :as bash-card)

(var- next-id 0)

(commands/define "btw" {:usage "/btw <question>" :doc "ask a side question; the answer stays out of the conversation"
                        :to (fn [args rest] (if (empty? args) {:error "/btw needs a question"} {:screen "btw" :arg rest}))})

(defn fold-event
  "Fold one `agent/<id>/side_question` event `d` into the open pane's turn it belongs to."
  [app d]
  (when-let [pane (screens/named app "btw")
             turn (find |(= ($ :id) (d :id)) (pane :items))]
    (merge-into turn d)))

(defn fold-bash
  ```Fold one transient `bash_*` stream event `d` into the open pane's command
  of its run id (pa-tui's PaneBash).```
  [app d]
  (when-let [pane (screens/named app "btw")
             card (find |(= ($ :run-id) (d :runId)) (pane :items))]
    (case (d :type)
      "bash_output" (let [out (string (or (card :output) "") (d :chunk))]
                      (put card :output (if (> (length out) bash-card/live-tail)
                                          (string/slice out (- (length out) bash-card/live-tail))
                                          out)))
      "bash_end" (merge-into card {:running false :output (d :output) :exit-code (d :exitCode)
                                   :cancelled (d :cancelled) :truncated (d :truncated)})
      nil)))

(defn output-text
  ```A pane command's output as a follow-up reads it (pa-tui
  `bash_output_to_text`): fenced past its longest run of backticks, with a
  failing exit code.```
  [output exit-code truncated]
  (def ticks (max 0 ;(map length (peg/match ~(any (+ (<- (some "`")) 1)) output))))
  (def fence (string/repeat "`" (max 3 (inc ticks))))
  (string (if (empty? output) "(no output)" (string fence "\n" output "\n" fence))
          (if (and exit-code (not= 0 exit-code)) (string "\n\nCommand exited with code " exit-code) "")
          (if truncated "\n\n[Output truncated]" "")))

(defn previous-turns
  ```The thread's exchanges a follow-up is asked over: each answered side
  question, and each `!` command that ran to its end (as {:question "!cmd"
  :answer output}).```
  [items]
  (seq [it :in items
        :when (if (= (it :kind) :bash)
                (and (it :seed) (not (it :running)) (not (it :cancelled)) (not (nil? (it :exit-code))))
                (and (= (it :status) "complete") (not (empty? (or (it :answer) "")))))]
    (if (= (it :kind) :bash)
      {:question (it :input) :answer (output-text (string/trimr (or (it :output) "") "\n") (it :exit-code) (it :truncated))}
      {:question (it :question) :answer (it :answer)})))

(defn- ask [self app question]
  (def id (string "btw-" (os/time) "-" (++ next-id)))
  (screens/call app "session.start_side_question"
                {:sideQuestionId id :question question :previousTurns (previous-turns (self :items))} :silent)
  (array/push (self :items) @{:kind :turn :id id :question question :answer "" :status "running"}))

(screens/register "btw"
  (fn [app question]
    (def self
      @{:items @[] :message nil
        :render
        (fn btw-render [self app w h]
          (def out @[])
          (eachp [i it] (self :items)
            (if (= (it :kind) :bash)
              (array/concat out (bash-card/render it w))
              (let [status (it :status)
                    answer (or (it :answer) "")]
                (array/push out (width/truncate-line @[[(if (zero? i) "/btw " "› ") :accent-bold]
                                                       [(width/clean (it :question)) :text]] w))
                (cond
                  (not (empty? answer)) (each l (markdown/render answer (max 1 (- w 2))) (array/push out @[["  " nil] ;l]))
                  (= status "running") (array/push out @[["  thinking…" :dim]]))
                (case status
                  "error" (array/push out @[[(string "✖ " (or (it :errorMessage) "the side question failed")) :error]])
                  "cancelled" (array/push out @[["cancelled" :warning]])
                  nil))))
          (when-let [m (self :message)] (array/push out @[[m :warning]]))
          (array/push out @[[(if (find |(or (= ($ :status) "running") ($ :running)) (self :items))
                                "Esc stop and close · Enter asks a follow-up · !cmd runs in the pane"
                                "Esc close · Enter asks a follow-up · !cmd runs in the pane") :dim]])
          # The newest rows win when the thread outgrows the pane.
          (if (> (length out) h) (array/slice out (- (length out) h)) out))
        :editor true
        :key
        (fn btw-key [self app k]
          (if (kb/bound? (app :keymap) "tui.select.cancel" k)
            (do
              (each it (self :items)
                (cond
                  (= (it :status) "running")
                  (screens/call app "session.abort_side_question" {:sideQuestionId (it :id)} :silent)
                  (it :running) (screens/call app "session.abort_bash" {} :silent)))
              :close)
            :pass))
        :submit
        (fn btw-submit [self app text]
          (def line (string/trim text))
          (def bang (bash-card/parse-bang text))
          (put self :message nil)
          (cond
            # A slash command runs as one; a bare `!` gets the chat's hint.
            (or (= bang :bare) (and (nil? bang) (string/has-prefix? "/" line))) false
            (find |(= ($ :status) "running") (self :items))
            (do (editor/set-text (app :editor) text)
              (put self :message "⚠ Wait for the current side question to finish or cancel it first.")
              true)
            (and bang (app :bash-running))
            (do (editor/set-text (app :editor) text)
              (put self :message "⚠ A command is already running; wait for it or stop it first.")
              true)
            bang
            (let [id (string "side-bash-" (++ next-id))]
              (put app :bash-running true)
              (screens/count-use app :tui_bash_shortcut_count)
              (screens/call app "session.bash" {:command (bang :command) :transient true :runId id} :silent)
              (array/push (self :items) @{:kind :bash :run-id id :input line :command (bang :command)
                                          :excluded (bang :excluded) :seed (not (bang :excluded)) :running true})
              true)
            (do (ask self app line) true)))})
    (ask self app question)
    self))
