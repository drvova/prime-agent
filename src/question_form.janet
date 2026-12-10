# The vocabulary of a kernel `ask` form (pa-types `question.rs` and the
# checks of pa-core `interaction/question.rs`): what an open question holds,
# the answers a client may send for it, and their limits. The kernel's `ask`
# builds a form with it (src/user_questions.janet) and the daemon's
# interaction hub checks each reply against it (src/runtime/interaction.janet).
#
# A form is {:items [item ...] :context :timeout}; an item is {:key :text
# :kind :choices :default :allowOther :cards}: `kind` is "text", "single",
# "multi", "yes_no" or "deck"; a choice is {:value :label :description}
# (label and description optional); `default` (the recommendation) and every
# answer are arrays of strings: the typed text, the chosen values, "yes" or
# "no", or a deck's "yes", "no" or "skip" for each card. A choice question
# also takes one typed answer of the user's own (`allowOther`).

(def yes "A yes/no question's yes." "yes")
(def no "A yes/no question's no." "no")
(def skip "A deck card the user skipped." "skip")

(def kinds "The kinds a question takes." ["text" "single" "multi" "yes_no" "deck"])

(def max-choices "The most choices one question offers." 20)
(def max-items "The most questions one form holds." 20)
(def max-cards "The most cards one deck holds." 50)
(def max-text "The longest question, card, label or description, in characters." 2000)
(def max-context "The longest context, in characters." 20000)
(def max-note "The longest note, in characters." 2000)
(def max-timeout "The longest timeout, in seconds (one day)." 86400)

(defn- chars [s] (count |(not (<= 0x80 $ 0xbf)) s))

(defn checked-text
  "`s` trimmed, or an error naming `what` when it is not a non-empty string of at most `limit` characters."
  [s what limit]
  (def t (when (string? s) (string/trim s)))
  (when (or (nil? t) (empty? t)) (errorf "ask requires a non-empty %s" what))
  (when (> (chars t) limit) (errorf "a %s is at most %d characters" what limit))
  t)

(defn has-choice?
  "Whether `value` is one of `item`'s choices' values."
  [item value]
  (truthy? (find |(= ($ :value) value) (get item :choices []))))

(defn check-answer
  "Raise unless `answer` (an array of strings) answers `item`."
  [item answer]
  (def typed (filter |(not (has-choice? item $)) answer))
  (def typed-fits (and (item :allowOther) (<= (length typed) 1)
                       (all |(not (empty? (string/trim $))) typed)))
  (case (item :kind)
    "text" (unless (= 1 (length answer)) (error "a text answer is exactly one string"))
    "single" (unless (and (= 1 (length answer)) (or (empty? typed) typed-fits))
               (error "a single-choice answer is exactly one of the choices or one typed answer"))
    "multi" (unless (or (empty? typed) typed-fits)
              (errorf "%j is not one of the choices" (first typed)))
    "yes_no" (unless (and (= 1 (length answer)) (index-of (first answer) [yes no]))
               (errorf "a yes/no answer is %j or %j" yes no))
    "deck" (unless (and (= (length answer) (length (item :cards)))
                        (all |(index-of $ [yes no skip]) answer))
             (errorf "a deck answer is %j, %j or %j for each card" yes no skip))
    (errorf "question kind must be %s" (string/join kinds ", "))))

(defn check-item
  ```Raise unless `item` is a well-formed question of a form; returns it with
  `allowOther` set on a choice question.```
  [item]
  (def kind (item :kind))
  (unless (index-of kind kinds) (errorf "question kind must be %s" (string/join kinds ", ")))
  (checked-text (item :text) "question" max-text)
  (def choices (get item :choices []))
  (def cards (get item :cards []))
  (each c choices
    (checked-text (c :value) "choice value" max-text)
    (when (c :label) (checked-text (c :label) "choice label" max-text))
    (when (c :description) (checked-text (c :description) "choice description" max-text)))
  (cond
    (and (index-of kind ["single" "multi"]) (< (length choices) 2))
    (error "a choice question needs at least two choices")
    (and (not (index-of kind ["single" "multi"])) (not (empty? choices)))
    (error "only a choice question has choices")
    (and (= kind "deck") (or (empty? cards) (> (length cards) max-cards)))
    (errorf "a deck holds 1 to %d cards" max-cards)
    (and (not= kind "deck") (not (empty? cards)))
    (error "only a deck has cards"))
  (when (> (length choices) max-choices) (errorf "a question offers at most %d choices" max-choices))
  (each card cards
    (unless (and (string? card) (not (empty? (string/trim card))) (<= (chars card) max-text))
      (errorf "a deck card is 1 to %d characters" max-text)))
  (unless (= (length choices) (length (distinct (map |($ :value) choices))))
    (error "ask choices must be distinct"))
  (def checked (merge item {:allowOther (truthy? (index-of kind ["single" "multi"]))
                            :choices (tuple/slice choices) :cards (tuple/slice cards)
                            :default (tuple/slice (get item :default []))}))
  (def dflt (get item :default []))
  (unless (empty? dflt)
    (try (check-answer checked dflt)
      ([e] (errorf "ask default does not fit the question: %s" e))))
  (table/to-struct checked))

(defn check-form
  ```Raise unless `form` ({:items :context :timeout}) is a well-formed form:
  1 to `max-items` questions, each keyed (distinctly) in a form of several.
  Returns it with each item checked.```
  [form]
  (def items (get form :items []))
  (when (empty? items) (error "ask requires at least one question"))
  (when (> (length items) max-items) (errorf "an ask holds at most %d questions" max-items))
  (when (> (length items) 1)
    (def seen @{})
    (each item items
      (def key (or (item :key) (error "each question of a form has a key")))
      (when (seen key) (errorf "a form's question keys must be distinct; %j repeats" key))
      (put seen key true)))
  (when (form :context) (checked-text (form :context) "context" max-context))
  (when-let [t (form :timeout)]
    (unless (and (number? t) (< 0 t) (<= t max-timeout))
      (errorf "ask timeout must be more than 0 and at most %d seconds" max-timeout)))
  (table/to-struct (merge form {:items (tuple/slice (map check-item items))})))

(defn defaults
  "The form's recommendations, one answer per question."
  [form]
  (map |(get $ :default []) (form :items)))

(defn check-values
  ```Raise unless `answers` (one array of strings per question, at most as
  many as the form asks) and `notes` ({:item :choice :note} each) are a
  reply to `form`. A `partial` reply (a draft, or the answers given before
  the user left for a message) may leave questions blank.```
  [form answers notes partial]
  (def items (form :items))
  (when (> (length answers) (length items)) (error "the reply answers more questions than the form asks"))
  (eachp [i item] items
    (def answer (get answers i []))
    (unless (and partial (empty? answer))
      (check-answer item answer)))
  (each n notes
    (def item (or (get items (n :item)) (errorf "a note names question %v the form does not ask" (n :item))))
    (unless (has-choice? item (n :choice)) (errorf "a note names %j, which is not one of the choices" (n :choice)))
    (unless (and (string? (n :note)) (not (empty? (string/trim (n :note)))) (<= (chars (n :note)) max-note))
      (errorf "a note is 1 to %d characters" max-note))))
