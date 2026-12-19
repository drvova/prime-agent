# The question a cell's `ask` puts to the human (Rust's kernel `ask` with `question` and
# `choice`: pa-core interaction/question.rs, host_api/interaction.scm), declared once here
# and used by every party: the host checks the cell's question when it asks (the hosted
# "ask" operation, agent/isolation.janet), the daemon checks each client's reply against it
# (agent/daemon.janet), every client reads a typed line by its syntax (agent/client.janet,
# the TUI), and the cell's answer is settled from it.
#   question  {:items [item ...] :context text? :timeout seconds?}
#   item      {:key text? :text text :kind kind :choices [choice ...]? :cards [text ...]?
#              :default [value ...]?}; a form (several items) names each by a distinct key
#   kind      text (typed), single or multi (one or any of the choices; the user may type an
#             answer of their own beside them), yes_no, or deck (yes, no or skip per card)
#   choice    {:value text :label text? :description text?}, or its value alone
#   default   the recommended answer, on a timeout or when nobody can answer
# The cell reads {:status :answer :more :notes}: answer the first question's values, more
# the others' in order, notes [{:item :choice :note}] (a note names one of its question's
# choices); timed_out and no_user carry the recommended answers.

(def- limits
  {:items 20 :choices 20 :cards 50 :text 2000 :key 200 :context 20000 :note 2000
   :timeout 86400})
(def- kinds ["text" "single" "multi" "yes_no" "deck"])

# White space as Unicode has it (Odin's unicode.is_space, which these checks used before).
(def- space ~(+ (set " \t\n\v\f\r") "\xC2\x85" "\xC2\xA0" "\xE1\x9A\x80" "\xE2\x81\x9F" "\xE3\x80\x80"
                (* "\xE2\x80" (+ (range "\x80\x8A") (set "\xA8\xA9\xAF")))))
(def- trim-peg (peg/compile ~(* (any ,space) (<- (any (if-not (* (any ,space) -1) 1))))))
(def- fields-peg (peg/compile ~(any (+ (some ,space) (<- (some (if-not ,space 1)))))))
(def- number-peg (peg/compile ~(* (? (set "+-")) (<- (* (any "_") :d (any (+ :d "_")))) -1)))

(defn- trim [text] (first (peg/match trim-peg text)))
(defn- blank? [text] (empty? (trim text)))
(defn- characters [text] (count |(not= 0x80 (band $ 0xC0)) text))
(defn- limit [name] (limits name))

(defn- checked-text [value what at-most]
  (def text (when (string? value) (trim value)))
  (when (or (nil? text) (empty? text)) (error (string "ask requires a non-empty " what)))
  (when (> (characters text) at-most) (error (string/format "a %s is at most %d characters" what at-most)))
  text)

(defn- string-list [value field]
  (cond
    (nil? value) []
    (indexed? value) (if (all string? value) (tuple ;value) (error (string "ask " field " must be strings")))
    (error (string "ask " field " must be a list of strings"))))

(defn- parse-choice [value]
  (cond
    (and (string? value) (not (blank? value))) {:value value}
    (dictionary? value)
    (let [choice @{:value (checked-text (value :value) "choice value" (limit :text))}]
      (each field [:label :description]
        (unless (nil? (value field))
          (put choice field (checked-text (value field) (string "choice " field) (limit :text)))))
      (table/to-struct choice))
    (error "an ask choice is a non-empty string or a choice with a value")))

(defn- has-choice? [item value] (truthy? (find |(= value ($ :value)) (or (item :choices) []))))

(defn question-check-answer
  "Whether answer (a list of strings) fits item: nil, or why not. A choice question also
  takes one typed answer of the user's own."
  [item answer]
  (def kind (item :kind))
  (def typed (filter |(not (has-choice? item $)) answer))
  (def typed-fits (and (<= (length typed) 1) (all |(not (blank? $)) typed) (truthy? (index-of kind ["single" "multi"]))))
  (case kind
    "text" (unless (one? (length answer)) "a text answer is exactly one string")
    "single" (unless (and (one? (length answer)) (or (empty? typed) typed-fits))
               "a single-choice answer is exactly one of the choices or one typed answer")
    "multi" (cond
              (and (not (empty? typed)) (not typed-fits)) "a multi-choice answer is any of the choices and at most one typed answer"
              (not= (length answer) (length (distinct answer))) "a multi-choice answer names each value once")
    "yes_no" (unless (and (one? (length answer)) (index-of (answer 0) ["yes" "no"])) `a yes/no answer is "yes" or "no"`)
    "deck" (unless (and (= (length answer) (length (item :cards))) (all |(index-of $ ["yes" "no" "skip"]) answer))
             `a deck answer is "yes", "no" or "skip" for each card`)))

(defn- parse-item [data]
  (unless (dictionary? data) (error "each question is an object"))
  (def item @{})
  (unless (nil? (data :key)) (put item :key (checked-text (data :key) "question key" (limit :key))))
  (put item :text (checked-text (data :text) "question" (limit :text)))
  (def kind (data :kind))
  (unless (and (string? kind) (index-of kind kinds))
    (error "question kind must be text, single, multi, yes_no, or deck"))
  (put item :kind kind)
  (def choices
    (let [given (data :choices)]
      (cond
        (nil? given) []
        (not (indexed? given)) (error "ask choices must be a list")
        (> (length given) (limit :choices)) (error (string/format "a question offers at most %d choices" (limit :choices)))
        (map parse-choice given))))
  (def cards (string-list (data :cards) "cards"))
  (case kind
    "single" (when (< (length choices) 2) (error "a choice question needs at least two choices"))
    "multi" (when (< (length choices) 2) (error "a choice question needs at least two choices"))
    (unless (empty? choices) (error "only a choice question has choices")))
  (if (= kind "deck")
    (when (or (empty? cards) (> (length cards) (limit :cards)))
      (error (string/format "a deck holds 1 to %d cards" (limit :cards))))
    (unless (empty? cards) (error "only a deck has cards")))
  (each card cards
    (when (or (blank? card) (> (characters card) (limit :text)))
      (error (string/format "a deck card is 1 to %d characters" (limit :text)))))
  (unless (= (length choices) (length (distinct (map |($ :value) choices))))
    (error "ask choices must be distinct"))
  (unless (empty? choices) (put item :choices (tuple ;choices)))
  (unless (empty? cards) (put item :cards cards))
  (def default (string-list (data :default) "default"))
  (unless (empty? default)
    (when-let [why (question-check-answer item default)]
      (error (string "ask default does not fit the question: " why)))
    (put item :default default))
  (table/to-struct item))

(defn question-parse
  "The question a cell asks (decoded JSON), checked and normalized; raises why it does
  not fit."
  [data]
  (unless (dictionary? data) (error "malformed question"))
  (def listed (data :items))
  (unless (and (indexed? listed) (not (empty? listed))) (error "ask requires at least one question"))
  (when (> (length listed) (limit :items)) (error (string/format "an ask holds at most %d questions" (limit :items))))
  (def items (tuple ;(map parse-item listed)))
  (when (> (length items) 1)
    (eachp [i item] items
      (unless (item :key) (error "each question of a form has a key"))
      (when (find |(= (item :key) ($ :key)) (slice items 0 i))
        (error (string/format "a form's question keys must be distinct; %j repeats" (item :key))))))
  (def q @{:items items})
  (unless (nil? (data :context)) (put q :context (checked-text (data :context) "context" (limit :context))))
  (def timeout (data :timeout))
  (cond
    (nil? timeout) nil
    (not (number? timeout)) (error "ask timeout is a number of seconds")
    (not (and (> timeout 0) (<= timeout (limit :timeout))))
    (error (string/format "ask timeout must be 1 to %d seconds" (limit :timeout)))
    (put q :timeout timeout))
  (table/to-struct q))

# A reply's answer or one of more: a string, a list of strings or null; nil when neither.
(defn- answer-values [value]
  (cond
    (nil? value) []
    (string? value) [value]
    (and (indexed? value) (all string? value)) (tuple ;value)))

# A client's reply {:answer :more? :notes?} as [answers notes] for q; raises why not.
(defn- decode-values [q reply]
  (def n (length (q :items)))
  (def answers (array/new-filled n []))
  (put answers 0 (or (answer-values (reply :answer)) (error "an answer is a string or a list of strings")))
  (def more (reply :more))
  (cond
    (nil? more) nil
    (not (indexed? more)) (error "more is a list of answers")
    (> (length more) (- n 1)) (error "the reply answers more questions than the form asks")
    (eachp [i value] more
      (put answers (+ i 1) (or (answer-values value) (error "an answer is a string or a list of strings")))))
  (def notes (reply :notes))
  (cond
    (nil? notes) [answers []]
    (not (indexed? notes)) (error "notes is a list")
    (> (length notes) (* (limit :items) (limit :choices))) (error "too many notes")
    [answers (map (fn [note]
                    (def at (when (dictionary? note) (note :item)))
                    (unless (and (string? (get note :choice)) (string? (get note :note))
                                 (number? at) (= at (math/floor at)) (>= at 0))
                      (error "a note is {item, choice, note}"))
                    {:item at :choice (note :choice) :note (note :note)})
                  notes)]))

# Whether answers answer every question of q and the notes fit; raises why not.
(defn- check-values [q answers notes]
  (def items (q :items))
  (eachp [i item] items
    (when-let [why (question-check-answer item (answers i))]
      (error (if (one? (length items)) why (string/format "question %d: %s" (+ i 1) why)))))
  (each note notes
    (when (>= (note :item) (length items))
      (error (string "a note names question " (note :item) " the form does not ask")))
    (unless (has-choice? (items (note :item)) (note :choice))
      (error (string/format "a note names %j, which is not one of the choices" (note :choice))))
    (when (or (blank? (note :note)) (> (characters (note :note)) (limit :note)))
      (error (string/format "a note is 1 to %d characters" (limit :note))))))

(defn question-check-reply
  "Whether a client's reply {:answer :more? :notes?} fits q: nil, or why not."
  [q reply]
  (try (do (check-values q ;(decode-values q reply)) nil) ([why] (string why))))

(defn- reply [status &opt answers notes]
  (def answers (or answers []))
  {:status status :answer (get answers 0 []) :more (tuple/slice answers (min 1 (length answers)))
   :notes (or notes [])})

(defn question-settle
  "What the cell reads, from how its question q settled ({:status :answer? :more? :notes?
  :error?}). Only an answered settlement that fits q carries the client's values; timed_out
  and no_user carry the recommended answers; anything else is declined."
  [q settlement]
  (def s (if (dictionary? settlement) settlement {}))
  (def defaults (map |(or ($ :default) []) (q :items)))
  (case (s :status)
    "answered" (if (nil? (s :answer))
                 (reply "declined")
                 (try (let [[answers notes] (decode-values q s)]
                        (check-values q answers notes)
                        (reply "answered" answers notes))
                   ([_] (reply "declined"))))
    "timed_out" (reply "timed_out" defaults)
    "no_user" (reply "no_user" defaults)
    "cancelled" (reply "cancelled")
    "interrupted" (reply "interrupted")
    "refused" {:status "refused" :error (if (and (string? (s :error)) (not (empty? (s :error)))) (s :error) "refused")}
    (reply "declined")))

(defn- pick [item token]
  (def choices (or (item :choices) []))
  (def n (when-let [[digits] (peg/match number-peg token)]
           (when (not= "-" (string/slice token 0 1)) (scan-number (string/replace-all "_" "" digits)))))
  (cond
    (and n (<= 1 n (length choices))) ((choices (- n 1)) :value)
    (find |(= token ($ :value)) choices) token
    (if-let [c (find |(or (= (string/ascii-lower token) (string/ascii-lower ($ :value)))
                          (and ($ :label) (= (string/ascii-lower token) (string/ascii-lower ($ :label)))))
                     choices)]
      (c :value)
      token)))

(def- yes-no-words {"y" "yes" "yes" "yes" "n" "no" "no" "no"})
(def- deck-words (merge yes-no-words {"s" "skip" "skip" "skip"}))

(defn question-line
  "One typed line as the answer to question i of q (every client's syntax): {:answer [..]
  :note text?} or {:error why}. A choice by its number, value or label, or the user's own
  words; several choices separated by commas; y/n for yes/no; y, n or s per card for a
  deck. Text after '#' on a choice question is a note on the (first) choice answered."
  [q i line]
  (try
    (do
      (def q (question-parse q))
      (def item (get (q :items) i))
      (unless (string? line) (error "an answer is a string"))
      (unless item (error "no such question"))
      (def kind (item :kind))
      (var text (trim line))
      (var note "")
      (when (and (index-of kind ["single" "multi"]) (string/find "#" text))
        (def at (string/find "#" text))
        (set note (trim (string/slice text (+ at 1))))
        (set text (trim (string/slice text 0 at))))
      (defn word [t] (get (if (= kind "deck") deck-words yes-no-words) (string/ascii-lower t)))
      (def answer
        (case kind
          "text" [text]
          "single" [(pick item text)]
          "multi" (distinct (seq [part :in (string/split "," text) :unless (blank? part)] (pick item (trim part))))
          "yes_no" [(or (word text) (error "answer yes or no"))]
          "deck" (let [tokens (mapcat |(filter |(not (empty? $)) (string/split "," $)) (peg/match fields-peg text))
                       values (map |(or (word $) (error "answer y, n or s for each card")) tokens)]
                   (unless (= (length values) (length (item :cards)))
                     (error (string/format "answer y, n or s for each of the %d cards" (length (item :cards)))))
                   values)))
      (when (and (not (empty? note)) (or (empty? answer) (not (has-choice? item (answer 0)))))
        (error "a note (after #) goes with one of the choices"))
      (when-let [why (question-check-answer item answer)] (error why))
      (if (empty? note) @{:answer (array ;answer)} @{:answer (array ;answer) :note note}))
    ([why] @{:error (string why)})))
