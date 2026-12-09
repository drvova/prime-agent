# The answer panel for a kernel `ask` question (pa-tui `question_prompt.rs`):
# opened by the stream's `question_open {questionId question choices
# multi default timeout expiresAt}` (or the answer to the attach, for one
# opened before it) and closed by its `question_closed`. The TUI takes
# questions: its attach is `session.attach {userQuestions: true}`, so an
# `ask` waits for it. A question with a timeout counts down to its deadline:
# `Continues with <default> in Ns`.
#
# Rows: numbered choices (`( )`/`(•)` for one, `[ ]`/`[x]` for several) and
# an `Other…` row for a typed answer; a question without choices is a text
# field. Keys (through the keybinding table, except the digit row): Up/Down
# move; a digit picks its row (one choice: answers at once; several:
# toggles it); `app.question.toggle` (Space) toggles a multi-choice row;
# Enter answers (on `Other…` it opens the text field, where Enter answers
# the typed text and Esc goes back to the choices); Esc declines. Ctrl+C is
# the app's: it interrupts the turn, which withdraws the question.
#
# An answer is `session.answer_question {questionId answer}` (a string, or
# the checked choices for several), a decline `{questionId decline: true}`.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./editor :as editor)
(import ./screens :as screens)

(def other-label "The typed-answer row's label." "Other…")

(kb/define "app.question.toggle" ["space"] "Toggle the selected choice of an agent question")

(defn- send [app q params]
  (screens/call app "session.answer_question" (struct :questionId (q :questionId) ;(kvs params)) :silent)
  :close)

(screens/register "question"
  (fn [app q]
    (def choices (or (q :choices) []))
    @{:question q :selected 0 :checked @{} :typing (empty? choices) :field (editor/make)
      :render
      (fn question-render [self app w h]
        (def q (self :question))
        (def multi (q :multi))
        (def out @[])
        (each l (width/wrap-text (width/clean (string (q :question))) (max 1 (- w 2)) :accent-bold)
          (array/push out @[["? " :accent] ;l]))
        (eachp [i c] choices
          (def on (and (not (self :typing)) (= i (self :selected))))
          (def mark (if multi (if (get-in self [:checked i]) "[x]" "[ ]") (if on "(•)" "( )")))
          (array/push out (width/truncate-line @[[(if on "› " "  ") :accent] [(string (inc i) ". " mark " ") :dim]
                                                 [(width/clean c) (if on :accent-bold :text)]] w)))
        (unless (empty? choices)
          (def on (and (not (self :typing)) (= (self :selected) (length choices))))
          (array/push out @[[(if on "› " "  ") :accent] [other-label (if on :accent-bold :dim)]]))
        (when (self :typing)
          (array/push out (width/truncate-line @[["  ┃ " :accent]
                                                 [(let [t (editor/text (self :field))] (if (empty? t) "Type your answer" t))
                                                  (if (editor/empty-text? (self :field)) :dim :text)]] w)))
        # The countdown runs from the daemon's deadline (the whole timeout
        # when it names none); the run loop repaints each second.
        (when-let [t (q :timeout)]
          (def left (if-let [at (q :expiresAt)]
                      (max 0 (math/ceil (/ (- at (get app :now-ms 0)) 1000)))
                      t))
          (def fallback (let [d (q :default)]
                          (cond (nil? d) "no answer"
                                (indexed? d) (string/join (map string d) ", ")
                                (string d))))
          (array/push out (width/truncate-line @[[(string "Continues with " (width/clean fallback) " in " left "s") :dim]] w)))
        (array/push out @[[(cond
                             (self :typing) (if (empty? choices) "Enter answer · Esc decline" "Enter answer · Esc back")
                             multi "↑↓ move · Space toggle · Enter answer · Esc decline"
                             "↑↓ move · 1-9 pick · Enter answer · Esc decline")
                           :dim]])
        (if (> (length out) h) (array/slice out (- (length out) h)) out))
      :key
      (fn question-key [self app k]
        (def km (app :keymap))
        (def q (self :question))
        (def n (length choices))
        (def checked-answer |(seq [i :range [0 n] :when (get-in self [:checked i])] (choices i)))
        (cond
          (kb/bound? km "app.clear" k) :pass
          (self :typing)
          (cond
            (kb/bound? km "tui.select.confirm" k)
            (let [t (string/trim (editor/text (self :field)))]
              (if (empty? t) nil (send app q {:answer t})))
            (kb/bound? km "tui.select.cancel" k)
            (if (empty? choices) (send app q {:decline true}) (put self :typing false))
            (and (dictionary? k) (k :paste)) (editor/paste (self :field) (k :paste))
            (and (string? k) (= 1 (length (width/graphemes k)))) (editor/insert (self :field) k)
            (string? k) (each id (get-in km [:by-key k] [])
                          (when (and (string/has-prefix? "tui.editor." id) (editor/act (self :field) id)) (break)))
            nil)
          (kb/bound? km "tui.select.cancel" k) (send app q {:decline true})
          (kb/bound? km "tui.select.up" k) (put self :selected (max 0 (dec (self :selected))))
          (kb/bound? km "tui.select.down" k) (put self :selected (min n (inc (self :selected))))
          (and (q :multi) (kb/bound? km "app.question.toggle" k) (< (self :selected) n))
          (update (self :checked) (self :selected) not)
          (kb/bound? km "tui.select.confirm" k)
          (cond
            (= (self :selected) n) (put self :typing true)
            (q :multi) (send app q {:answer (checked-answer)})
            (send app q {:answer (choices (self :selected))}))
          (and (string? k) (peg/match ~(* (range "19") -1) k) (<= (scan-number k) n))
          (let [i (dec (scan-number k))]
            (put self :selected i)
            (if (q :multi) (update (self :checked) i not) (send app q {:answer (choices i)})))
          nil))}))
