# The answer panel for a kernel `ask` (pa-tui `question_prompt.rs`): opened
# by the stream's `question_open {questionId question items context timeout
# expiresAt}` (or the answer to the attach, for one opened before it) and
# closed by its `question_closed`; a `question_open` for the open question
# again (a draft restarted its countdown) only moves the deadline. The TUI
# takes questions: its attach is `session.attach {userQuestions: true}`, so
# an `ask` waits for it. The form (src/question_form.janet) is walked one
# question at a time: the context (markdown, at most 12 rows) on top, the
# questions answered so far folded to `✓ question → answer`, the current one
# as the title with its rows, `N more questions`, a timed form's countdown
# and the key footer.
#
# Rows by kind: numbered choices (`( )`/`(•)` for one, `[ ]`/`[x]` for
# several) with their descriptions and an `Other…` row for a typed answer;
# `Yes`/`No`; one card at a time for a deck, with its tally; a text field
# for a free-text question. Every question starts at its recommendation.
#
# Keys (through the keybinding table, except the digit row, `n`, `y` and
# the deck's arrows): Up/Down move; a digit picks its row (one choice:
# answers; several: toggles it); `app.question.toggle` (Space) toggles a
# multi-choice row; `n` writes a note on the selected choice (Enter keeps
# it, Esc drops the edit); Enter answers the question and moves to the next
# (on `Other…` it opens the text field, where Esc goes back to the rows),
# the last one sends the form; Esc goes back a question, and on the first
# declines. On a deck, Right is yes, Left no, Up skips, Down undoes the last
# card, Enter sends (an uncalled card is skipped). Any other printable key
# starts a message of the user's own: the answers given so far go as
# `interrupted` and the editor takes the key. Ctrl+C is the app's: it
# interrupts the turn, which withdraws the question.
#
# A reply is `session.answer_question {questionId answers notes}` (one
# array of strings per question, notes {item choice note}), a decline
# `{questionId decline: true}`, an interruption `{... interrupted: true}`.
# A timed form sends `draft: true` with its current values at each key, so
# a timeout sends what the user chose and the countdown starts over.
# The run's counts ride `tui todos and questions` (src/tui.janet).

(import ./width :as width)
(import ./keybindings :as kb)
(import ./editor :as editor)
(import ./screens :as screens)
(import ./markdown :as markdown)

(def other-label "The typed-answer row's label." "Other…")
(def context-max-rows "The most context rows the panel shows; the rest is counted." 12)

(kb/define "app.question.toggle" ["space"] "Toggle the selected choice of an agent question")

(defn count-answer
  "Bump the run's question counter `key` (the `tui todos and questions` event)."
  [app key]
  (update-in app [:question-counts key] |(inc (or $ 0))))

(defn- tally [calls]
  (def f (frequencies calls))
  (string (get f "yes" 0) " yes · " (get f "no" 0) " no · " (- (length calls) (get f "yes" 0) (get f "no" 0)) " skipped"))

(defn- answer-label
  "An answer as the user reads it: the choices' labels, Yes or No, a deck's tally."
  [item answer]
  (case (item :kind)
    "deck" (tally answer)
    "yes_no" (if (= "yes" (first answer)) "Yes" "No")
    (string/join (map (fn [value]
                        (if-let [c (find |(= ($ :value) value) (get item :choices []))] (get c :label value) value))
                      answer)
                 ", ")))

(defn- entry-for [item] (if (= (item :kind) "text") :typing :choosing))

(defn open-state
  "The panel's state for question event `q`, each question at its recommendation."
  [q]
  (def items (get q :items []))
  @{:question q :items items
    :states (map (fn [item]
                   (def dflt (get item :default []))
                   (def choices (get item :choices []))
                   (def field (editor/make))
                   (when (and (= (item :kind) "text") (first dflt)) (editor/insert field (first dflt)))
                   @{:selected (case (item :kind)
                                 "yes_no" (if (= "no" (first dflt)) 1 0)
                                 (or (find-index |(index-of ($ :value) dflt) choices) 0))
                     :checked (tabseq [[i c] :pairs choices :when (index-of (c :value) dflt)] i true)
                     :field field :deck @[] :answer nil})
                 items)
    :current 0
    :entry (entry-for (get items 0 {:kind "text"})) :note (editor/make) :notes @[]})

(defn- item [self] ((self :items) (self :current)))
(defn- state [self] ((self :states) (self :current)))

(defn- row-count [self]
  (def it (item self))
  (case (it :kind)
    "single" (inc (length (it :choices)))
    "multi" (inc (length (it :choices)))
    "yes_no" 2
    0))

(defn- checked-choices [self]
  (def it (item self))
  (seq [[i c] :pairs (it :choices) :when (get-in (state self) [:checked i])] (c :value)))

(defn- selected-choice [self]
  (when (index-of ((item self) :kind) ["single" "multi"])
    (get-in (item self) [:choices ((state self) :selected) :value])))

(defn- note-on [self i choice] (find |(and (= ($ :item) i) (= ($ :choice) choice)) (self :notes)))

(defn- given [self] (map |(or ($ :answer) []) (self :states)))
(defn- notes [self] (map |(table/to-struct $) (self :notes)))

(defn draft
  ```The form's current values, for the hub to send on a timeout: the answers
  given, the current question as it stands, the recommendations of those
  not reached yet.```
  [self]
  {:answers (seq [[i st] :pairs (self :states)]
              (cond (st :answer) (st :answer)
                    # The current question's answer as its rows stand.
                    (= i (self :current))
                    (let [it (item self)]
                      (case (it :kind)
                        "text" (let [t (string/trim (editor/text (st :field)))] (if (empty? t) [] [t]))
                        "single" (if-let [c (get-in it [:choices (st :selected)])] [(c :value)] [])
                        "multi" (checked-choices self)
                        "yes_no" [(if (zero? (st :selected)) "yes" "no")]
                        "deck" [;(st :deck) ;(array/new-filled (- (length (it :cards)) (length (st :deck))) "skip")]))
                    (get-in self [:items i :default] [])))
   :notes (notes self)})

(defn- reply [app self params]
  (screens/call app "session.answer_question" (struct :questionId (get-in self [:question :questionId]) ;(kvs params)) :silent)
  :close)

(defn- advance
  "Record the current answer and move on; past the last question, send the form."
  [self app answer]
  (put (state self) :answer answer)
  (if (< (inc (self :current)) (length (self :items)))
    (do (update self :current inc) (put self :entry (entry-for (item self))) nil)
    (do (count-answer app :question_answer_count)
      (reply app self {:answers (given self) :notes (notes self)}))))

(defn- back [self app]
  (if (zero? (self :current))
    (do (count-answer app :question_decline_count) (reply app self {:decline true}))
    (do (update self :current dec) (put self :entry (entry-for (item self))) nil)))

(defn- confirm [self app]
  (def it (item self))
  (def sel ((state self) :selected))
  (cond
    (and (index-of (it :kind) ["single" "multi"]) (= sel (length (it :choices))))
    (put self :entry :typing)
    (= (it :kind) "multi") (advance self app (checked-choices self))
    (= (it :kind) "yes_no") (advance self app [(if (zero? sel) "yes" "no")])
    (advance self app [(get-in it [:choices sel :value])])))

(defn- interrupt
  "A printable key no row claims starts the user's own message: the answers so far go, the editor takes the key."
  [self app k]
  (reply app self {:interrupted true :answers (given self) :notes (notes self)})
  (editor/insert (app :editor) k)
  :close)

(defn- printable? [k] (and (string? k) (= 1 (length (width/graphemes k))) (not (peg/match ~(range "09") k))))

(defn- text-key
  "A key typed into the open text field `field` (an answer or a note)."
  [app field k]
  (def km (app :keymap))
  (cond
    (and (dictionary? k) (k :paste)) (editor/paste field (k :paste))
    (and (string? k) (= 1 (length (width/graphemes k)))) (editor/insert field k)
    (string? k) (each id (get-in km [:by-key k] [])
                  (when (and (string/has-prefix? "tui.editor." id) (editor/act field id)) (break)))))

(defn- key [self app k]
  (def km (app :keymap))
  (def it (item self))
  (case (self :entry)
    :typing
    (cond
      (kb/bound? km "tui.select.cancel" k)
      (if (= (it :kind) "text") (back self app) (put self :entry :choosing))
      (kb/bound? km "tui.select.confirm" k)
      (let [t (string/trim (editor/text ((state self) :field)))]
        (unless (empty? t)
          (count-answer app :question_other_answer_count)
          (advance self app [;(if (= (it :kind) "multi") (checked-choices self) []) t])))
      (text-key app ((state self) :field) k))
    :noting
    (cond
      (kb/bound? km "tui.select.cancel" k) (put self :entry :choosing)
      (kb/bound? km "tui.select.confirm" k)
      (let [choice (selected-choice self)
            i (self :current)
            t (string/trim (editor/text (self :note)))]
        (put self :notes (filter |(not (and (= ($ :item) i) (= ($ :choice) choice))) (self :notes)))
        (unless (empty? t) (array/push (self :notes) @{:item i :choice choice :note t}))
        (put self :entry :choosing))
      (text-key app (self :note) k))
    # Choosing: the rows of the current question.
    (do
      (def st (state self))
      (def n (max 1 (row-count self)))
      (def digit (when (and (string? k) (peg/match ~(* (range "19") -1) k)) (dec (scan-number k))))
      (cond
        (kb/bound? km "tui.select.cancel" k) (back self app)
        (= (it :kind) "deck")
        (cond
          (kb/bound? km "tui.select.confirm" k)
          (advance self app [;(st :deck) ;(array/new-filled (- (length (it :cards)) (length (st :deck))) "skip")])
          (= k "down") (array/pop (st :deck))
          (index-of k ["right" "left" "up"])
          (when (< (length (st :deck)) (length (it :cards)))
            (array/push (st :deck) (case k "right" "yes" "left" "no" "skip")))
          (printable? k) (interrupt self app k))
        (kb/bound? km "tui.select.confirm" k) (confirm self app)
        (kb/bound? km "tui.select.up" k) (put st :selected (% (+ (st :selected) n -1) n))
        (kb/bound? km "tui.select.down" k) (put st :selected (% (inc (st :selected)) n))
        (and (= (it :kind) "multi") (kb/bound? km "app.question.toggle" k) (< (st :selected) (length (it :choices))))
        (update (st :checked) (st :selected) not)
        (and digit (< digit (row-count self)))
        (do (put st :selected digit)
          (count-answer app :question_digit_answer_count)
          (cond
            (and (index-of (it :kind) ["single" "multi"]) (= digit (length (it :choices)))) (put self :entry :typing)
            (= (it :kind) "multi") (update (st :checked) digit not)
            (confirm self app)))
        (and (= (it :kind) "yes_no") (index-of k ["y" "n"]))
        (do (put st :selected (if (= k "y") 0 1)) (confirm self app))
        (and (= k "n") (selected-choice self))
        (do (editor/clear (self :note))
          (when-let [existing (note-on self (self :current) (selected-choice self))]
            (editor/insert (self :note) (existing :note)))
          (put self :entry :noting))
        (and (string? k) (or (string/has-prefix? "ctrl+" k) (string/has-prefix? "alt+" k))) :pass
        (printable? k) (interrupt self app k)))))

(defn- field-line [ed placeholder w]
  (width/truncate-line @[["  ┃ " :accent]
                         [(if (editor/empty-text? ed) placeholder (editor/text ed))
                          (if (editor/empty-text? ed) :dim :text)]] w))

(defn- render-rows [self out w]
  (def it (item self))
  (def st (state self))
  (def choosing (= (self :entry) :choosing))
  (def labels (if (= (it :kind) "yes_no")
                [{:label "Yes"} {:label "No"}]
                (map |{:label (get $ :label ($ :value)) :description ($ :description) :value ($ :value)}
                     (it :choices))))
  (eachp [i row] labels
    (def at (and choosing (= i (st :selected))))
    (def on (if (= (it :kind) "multi") (get-in st [:checked i]) (= i (st :selected))))
    (def mark (if (= (it :kind) "multi") (if on "[x]" "[ ]") (if on "(•)" "( )")))
    (def noted (when (row :value) (note-on self (self :current) (row :value))))
    (array/push out (width/truncate-line
                      @[[(if at "› " "  ") :accent] [mark (if on :success :dim)] [(string " " (inc i) ". ") :dim]
                        [(width/clean (row :label)) (if at :accent-bold :text)]
                        ;(if noted [["  ✎ note" :accent]] [])
                        ;(if (row :description) [[(string "  " (width/clean (row :description))) :muted]] [])]
                      w)))
  (when (index-of (it :kind) ["single" "multi"])
    (def i (length (it :choices)))
    (def at (and choosing (= i (st :selected))))
    (array/push out @[[(if at "› " "  ") :accent] [(string "    " (inc i) ". ") :dim]
                      [other-label (if at :accent-bold :muted)]])))

(defn- render [self app w h]
  (def q (self :question))
  (def it (item self))
  (def st (state self))
  (def total (length (self :items)))
  (def out @[])
  (when-let [ctx (q :context)]
    (def rows (map |@[["  " nil] ;$] (markdown/render ctx (max 4 (- w 2)))))
    (if (> (length rows) context-max-rows)
      (array/concat out (take (dec context-max-rows) rows)
                    [@[["  " nil] [(string "… " (- (length rows) (dec context-max-rows)) " more lines") :dim]]])
      (array/concat out rows))
    (array/push out @[]))
  (for i 0 (self :current)
    (def done ((self :items) i))
    (array/push out (width/truncate-line @[["✓ " :success] [(width/clean (done :text)) :muted] [" → " :dim]
                                           [(width/clean (answer-label done (or (get-in self [:states i :answer]) [])))
                                            :text]] w)))
  (def title (if (> total 1) (string (it :text) " (" (inc (self :current)) "/" total ")") (it :text)))
  (eachp [i l] (width/wrap-text (width/clean title) (max 1 (- w 2)) :accent-bold)
    (array/push out @[[(if (zero? i) "? " "  ") :accent] ;l]))
  (case (self :entry)
    :choosing
    (if (= (it :kind) "deck")
      (let [deck (st :deck) cards (it :cards)]
        (if-let [card (get cards (length deck))]
          (do (array/push out @[[(string "Card " (inc (length deck)) "/" (length cards)) :dim]])
            (each l (width/wrap-text (width/clean card) (max 1 (- w 2)) :accent-bold) (array/push out @[["  " nil] ;l])))
          (array/push out @[["Every card is called" :success]]))
        (array/push out @[[(tally deck) :dim]]))
      (render-rows self out w))
    :typing (do (unless (= (it :kind) "text") (render-rows self out w))
              (array/push out (field-line ((state self) :field) "Type your answer" w)))
    :noting (do (render-rows self out w)
              (array/push out (field-line (self :note) "Write a note on this option" w))))
  (def later (- total (self :current) 1))
  (when (pos? later)
    (array/push out @[[(string later " more question" (if (= later 1) "" "s")) :dim]]))
  # The countdown runs from the daemon's deadline (the whole timeout when it
  # names none); the run loop repaints each second.
  (when-let [t (q :timeout)]
    (def left (if-let [at (q :expiresAt)] (max 0 (math/ceil (/ (- at (get app :now-ms 0)) 1000))) t))
    (def text (if (> total 1)
                (string "Sends the current answers in " left "s")
                (let [first-item ((self :items) 0) d (get first-item :default [])]
                  (string "Continues with " (if (empty? d) "no answer" (answer-label first-item d)) " in " left "s"))))
    (array/push out (width/truncate-line @[[(width/clean text) :dim]] w)))
  (def enter (if (= (inc (self :current)) total) "answer" "next"))
  (def esc (if (zero? (self :current)) "decline" "back"))
  (array/push out @[[(case (self :entry)
                       :noting "Enter keep note · Esc cancel"
                       :typing (string "Enter " enter " · Esc " (if (= (it :kind) "text") esc "back"))
                       (case (it :kind)
                         "deck" (string "→ yes · ← no · ↑ skip · ↓ undo · Enter " enter " · Esc " esc)
                         "multi" (string "↑↓ move · Space toggle · n note · Enter " enter " · Esc " esc)
                         "single" (string "↑↓ move · 1-9 pick · n note · Enter " enter " · Esc " esc)
                         (string "↑↓ move · 1-9 pick · Enter " enter " · Esc " esc)))
                     :dim]])
  (if (> (length out) h) (array/slice out (- (length out) h)) out))

(screens/register "question"
  (fn [app q]
    (merge-into (open-state q)
      @{:render render
        :key (fn question-key [self app k]
               (if (kb/bound? (app :keymap) "app.clear" k)
                 :pass
                 (let [r (key self app k)]
                   # A timed form tells the hub what the user has chosen at each key.
                   (when (and (get-in self [:question :timeout]) (not= r :close))
                     (screens/call app "session.answer_question"
                                   (struct :questionId (get-in self [:question :questionId]) :draft true ;(kvs (draft self)))
                                   :silent))
                   (if (= r :pass) :pass (if (= r :close) :close nil)))))})))
