# OMP's `ask` tool (oh-my-pi, MIT: packages/coding-agent/src/tools/ask.ts, tools/html-form,
# prompts/tools/ask.md, ask-result.md, ask-booldeck-invalid.md, ask-split-radio-groups.md,
# ask-headless-fork.md) on the native question machinery (question.odin, the cell's `ask`):
# the model writes one restricted HTML <form>; it is parsed here and asked as a form of
# native questions, and the answers come back as OMP's result text: `User answers:` and the
# submitted form data as JSON ({name: value}, in form order), then `Option notes:`.
#
# Mapping: a radio group or <select> -> a single-choice question (the user may type their
# own answer, OMP's automatic "Other"); a checkbox group or <select multiple> -> multi; a
# lone checkbox or a one-option group -> yes/no (yes submits its value); <input> (text,
# number, date, email, url, ...) and <textarea> -> text (number inputs submit numbers);
# hidden inputs are submitted as they are; a <booldeck> of <card name>s -> a deck (true or
# false per card, skipped cards left out). checked/selected/value preselect the
# recommended answer, submitted on a timeout. Text outside the controls is the form's
# context. The parse is pure, so it runs in the cell (cell-api.janet tool/ask).
#
# Not mapped (gaps): pictures (an <img> shows its alt), images in answers, notes on deck
# cards or typed answers, per-field validation hints (pattern, min/max, length), <select>
# option groups, the field-by-field fallback's ordering of follow-up prompts.

(def omp-ask-description
````Ask the user to fill in one HTML form; blocks until they submit or cancel.

Ask only for materially different tradeoffs the user must decide.
Default: act using code/config/docs/history and conventions.
Several viable choices: pick conservative/standard, proceed, state choice.

<instruction>
- `html`: one <form> of plain semantic HTML, rendered natively in the user's terminal.
  - NEVER <script>, <style>, style=, or buttons (<button>, type="submit"): the UI supplies Submit and Cancel.
- Every control needs a name; the submitted form data arrives as JSON `{"name": value}`.
- One-of: `<input type="radio">`; many-of: type="checkbox"; long lists: <select>.
  - One question = one `name`: every option repeats it with its own `value` (`name="store" value="sqlite"`, `name="store" value="redis"`). A different `name` per option makes each option a group of its own and submits two answers; ask refuses a <fieldset> that does that.
- Wrap each control in a <label>; group a question in a <fieldset> with a <legend>, or put it in a <p> right before the group.
- Radio and checkbox groups automatically get an "Other" free-text answer. NEVER add your own "Other" option or a text field for it.
- Preselect your recommendation with checked/selected/value: those values are submitted if the user does not answer in time.
- Context the user needs to decide (findings, tradeoffs, diffs, drafts) goes inside the form: <p>, <ul>, <table>, <pre>.
- Keep forms short: a few questions, 2–5 options each; ask follow-ups in a later call.
- Answer values:
  - radio group or <select> → the chosen value
  - checkbox group (shared name) or <select multiple> → an array
  - lone checkbox or radio group left unchecked → omitted
  - type="number" → a number; text fields → their text
  - automatic "Other" text → the radio's value, or an extra checkbox array entry
- Free input: `<input type="text|number|date|email|url">`, <textarea>; placeholder, min/max, pattern, required are hints: broken answers get flagged, never blocked, so answers MAY break them.
- Rapid-fire yes/no (triage findings, pick designs): `<booldeck>` of `<card name="…">`s; the user answers each card yes or no, or skips it.
  - Card = its question as text (first <p> or heading).
  - Answers: `true`/`false` per card name; skipped cards omitted.
  - `<booldeck yes="Fix" no="Ignore">` relabels both sides.
  - A form with <booldeck> holds only cards: no other controls.
- Example, a choice with context and a number:
```html
<form>
  <p>Sessions live in memory and are lost on restart.</p>
  <fieldset>
    <legend>Session store</legend>
    <label><input type="radio" name="store" value="sqlite" checked> SQLite: one file, no new service</label>
    <label><input type="radio" name="store" value="redis"> Redis: shared across instances, needs ops</label>
  </fieldset>
  <label>Session lifetime (days) <input type="number" name="ttl_days" value="30" min="1"></label>
</form>
```
- Example, a deck:
```html
<form>
  <p>Which findings should I fix?</p>
  <booldeck yes="Fix" no="Ignore">
    <card name="n_plus_one"><p>N+1 queries in /orders</p></card>
    <card name="stale_badge"><p>Badge count lags after logout</p></card>
  </booldeck>
</form>
```
</instruction>````)

(def omp-ask-params [[:html :string true "one HTML <form>"]])

(def omp-ask-headless
  "No user can answer here: this is a background session and nothing reaches the user until your final answer. Do not call ask again. Decide reversible choices yourself; for the rest, finish with your final answer and put each open question there with its options and your recommendation.")
(def- no-named-controls
  "Error: the form has no named controls. Put at least one <input>, <select> or <textarea> with a `name` attribute inside the <form>.")
(def- timed-out-unanswered
  "The ask timed out before the user answered its required fields; no answer was given.")
(def- invalid-ask "Error: ask takes one `html` string holding a <form>.")

# ---------------------------------------------------------------------------
# Tokens: comments, raw blocks, tags with attributes, text

(def- raw-tags ["script" "style" "template"])

(def- token-peg
  (peg/compile
    ~{:name (/ (<- (* (range "az" "AZ") (any (+ :w "-" ":")))) ,string/ascii-lower)
      :value (+ (* "\"" (<- (to "\"")) "\"") (* "'" (<- (to "'")) "'") (<- (some (if-not (set " \t\r\n>") 1))))
      :attr (* (some :s) (/ (* :name (? (* (any :s) "=" (any :s) :value))) ,(fn [n &opt v] [n (or v true)])))
      :open (/ (* "<" :name (group (any :attr)) (any :s) (? "/") ">") ,(fn [n attrs] [:open n attrs]))
      :close (/ (* "</" :name (any :s) ">") ,(fn [n] [:close n]))
      :raw (/ (* "<" (<- (+ ,;raw-tags)) (thru ">") (thru (* "</" (backmatch) (any :s) ">"))) ,(fn [_] [:skip]))
      :comment (/ (* "<!" (+ (* "--" (thru "-->")) (thru ">"))) ,(fn [] [:skip]))
      :text (/ (<- (some (if-not "<" 1))) ,|[:text $])
      :stray (/ (<- 1) ,|[:text $])
      :main (any (+ :comment :raw :close :open :text :stray))}))

(defn- attrs-of [pairs]
  (def out @{})
  (each [k v] pairs (unless (has-key? out k) (put out k (if (string? v) (decode-entities v) v))))
  out)

(defn- squeeze [text] (string/trim (peg/replace-all ~(some (set " \t\r\n")) " " text)))

(def- text-blocks ["p" "h1" "h2" "h3" "h4" "h5" "h6" "li" "pre" "td" "th" "div" "dt" "dd" "caption" "blockquote"])

# ---------------------------------------------------------------------------
# The form

# {:fields [field] :cards [card] :hidden [[name value]] :context [text] :deck {:yes :no}
#  :split-radios [{:legend :names}]}
# field: @{:name :kind :choice|:text :multi b :select b :options [@{:value :label :checked :disabled}]
#          :label s :caption s :legend s :type s :value s :required b}
# card: @{:name :texts [..] :alts [..]}
(defn omp-parse-form
  "OMP's restricted <form> HTML as fields, cards, hidden values and context text."
  [html]
  (def fields @[])
  (def by-name @{})
  (def cards @[])
  (def hidden @[])
  (def context @[])
  (def split-radios @[])
  (var deck nil)
  (var card nil)
  (var fieldset nil)    # @{:legend s :radios @[names]}
  (var legend nil)      # buffer while inside <legend>
  (var lbl nil)         # @{:text buffer :controls @[[field option]]}
  (var block nil)       # @{:tag :text buffer}
  (var select nil)      # the <select> field
  (var option nil)      # @{:value :label buffer ...}
  (var textarea nil)    # [field buffer]
  (var caption nil)     # the last text block's text (a question for the next field)
  (var pre 0)

  (defn field-of [name kind &named multi select-field type]
    (def key (or name ""))
    (or (when name (by-name key))
        (let [f @{:name name :kind kind :multi multi :select select-field :type type :options @[]
                  :caption caption :legend (when fieldset (fieldset :legend)) :order (length fields)}]
          # A caption that asks a field's question is not context besides.
          (when (and caption (= caption (last context))) (array/pop context))
          (set caption nil)
          (array/push fields f)
          (when name (put by-name key f))
          f)))
  (defn in-label [f option]
    (when lbl (array/push (lbl :controls) [f option])))
  (defn add-text [text]
    (def decoded (decode-entities text))
    (cond
      textarea (buffer/push (textarea 1) decoded)
      option (buffer/push (option :label) decoded)
      legend (buffer/push legend decoded)
      lbl (buffer/push (lbl :text) decoded)
      block (buffer/push (block :text) decoded)))
  (defn end-block []
    (when block
      (def text (if (= "pre" (block :tag)) (string/trim (string (block :text))) (squeeze (block :text))))
      (unless (empty? text)
        (cond
          card (array/push (card :texts) text)
          (do (set caption text) (array/push context text))))
      (set block nil)))

  (each token (or (peg/match token-peg html) [])
    (match token
      [:skip] nil
      [:text text] (add-text text)
      [:open tag pairs]
      (let [a (attrs-of pairs)]
        (case tag
          "fieldset" (do (end-block) (set caption nil) (set fieldset @{:legend nil :radios @[]}))
          "legend" (set legend @"")
          "label" (set lbl @{:text @"" :controls @[]})
          "booldeck" (do (end-block) (set deck {:yes (or (a "yes") "Yes") :no (or (a "no") "No")}))
          "card" (do (end-block) (set card @{:name (a "name") :texts @[] :alts @[]}) (array/push cards card))
          "img" (when-let [alt (a "alt")]
                  (cond card (array/push (card :alts) alt) (add-text (string "[image: " alt "]"))))
          "br" (add-text "\n")
          "input"
          (let [type (string/ascii-lower (or (a "type") "text"))
                name (a "name")]
            (case type
              "hidden" (when name (array/push hidden [name (or (a "value") "")]))
              "radio" (let [f (field-of name :choice :type type)
                            o @{:value (or (a "value") "on") :label @"" :checked (truthy? (a "checked"))
                                :disabled (truthy? (a "disabled"))}]
                        (array/push (f :options) o)
                        (when (and fieldset name) (array/push (fieldset :radios) name))
                        (in-label f o))
              "checkbox" (let [f (field-of name :choice :multi true :type type)
                               o @{:value (or (a "value") "on") :label @"" :checked (truthy? (a "checked"))
                                   :disabled (truthy? (a "disabled"))}]
                           (array/push (f :options) o)
                           (in-label f o))
              "submit" nil "button" nil "reset" nil "image" nil
              (let [f (field-of name :text :type type)]
                (put f :value (or (a "value") ""))
                (put f :placeholder (a "placeholder"))
                (put f :required (truthy? (a "required")))
                (in-label f nil))))
          "textarea" (let [f (field-of (a "name") :text :type "textarea")]
                       (put f :placeholder (a "placeholder"))
                       (put f :required (truthy? (a "required")))
                       (in-label f nil)
                       (set textarea [f @""]))
          "select" (let [f (field-of (a "name") :choice :multi (truthy? (a "multiple")) :select-field true :type "select")]
                     (put f :required (truthy? (a "required")))
                     (in-label f nil)
                     (set select f))
          "option" (when select
                     (set option @{:value (a "value") :label @"" :checked (truthy? (a "selected"))
                                   :disabled (truthy? (a "disabled"))})
                     (array/push (select :options) option))
          (when (index-of tag text-blocks)
            (end-block)
            (when (= tag "pre") (++ pre))
            (set block @{:tag tag :text @""}))))
      [:close tag]
      (case tag
        "fieldset" (do (end-block)
                     (when fieldset
                       (def names (distinct (fieldset :radios)))
                       (def singles (filter |(= 1 (length ((by-name $) :options))) names))
                       (when (> (length singles) 1) (array/push split-radios {:legend (fieldset :legend) :names singles})))
                     (set fieldset nil) (set caption nil))
        "legend" (do (when fieldset (put fieldset :legend (squeeze legend))) (set legend nil))
        "label" (when lbl
                  (def text (squeeze (lbl :text)))
                  (each [f o] (lbl :controls)
                    (if o (put o :label text) (put f :label text)))
                  (set lbl nil))
        "option" (set option nil)
        "select" (set select nil)
        "textarea" (when textarea (put (textarea 0) :value (string (textarea 1))) (set textarea nil))
        "card" (do (end-block) (set card nil))
        "booldeck" (end-block)
        (when (and block (= tag (block :tag)))
          (end-block)
          (when (= tag "pre") (set pre (max 0 (dec pre))))))))
  (end-block)
  (each f fields
    (each o (f :options)
      (put o :label (squeeze (o :label)))
      (when (nil? (o :value)) (put o :value (o :label)))))
  {:fields fields :cards cards :hidden hidden :context context :deck deck :split-radios split-radios})

# The question a field asks (html-form/data.ts fieldQuestions): its own label, else the
# text block right before it, else its fieldset's legend, else a lone option's label,
# else its name.
(defn- field-question [f]
  (def lone (when (= 1 (length (f :options))) ((first (f :options)) :label)))
  (find |(and $ (not (empty? $))) [(f :label) (f :caption) (f :legend) lone (f :name) "?"]))

(defn- card-question [c]
  (or (first (c :texts)) (first (c :alts)) (c :name)))

# ---------------------------------------------------------------------------
# The pre-HTML `questions` list (ask.ts legacyQuestionsHtml)

(defn- escape-html [s]
  (reduce (fn [t [a b]] (string/replace-all a b t)) (string s)
          [["&" "&amp;"] ["<" "&lt;"] [">" "&gt;"] ["\"" "&quot;"] ["'" "&#039;"]]))

(defn omp-legacy-questions-html
  "The pre-HTML ask arguments ({questions: [{id, question, options: [{label, description?}],
  multi?, recommended?}]}) as the form OMP rebuilds from them, or nil."
  [questions]
  (when (and (indexed? questions) (not (empty? questions)))
    (def sets @[])
    (var ok true)
    (eachp [i item] questions
      (if-not (and (dictionary? item) (string? (item :question)))
        (set ok false)
        (let [name (escape-html (if (and (string? (item :id)) (not (empty? (item :id)))) (item :id) (string "q" (+ i 1))))
              kind (if (= true (item :multi)) "checkbox" "radio")
              inputs @[]]
          (eachp [k option] (if (indexed? (item :options)) (item :options) [])
            (def label (if (dictionary? option) (option :label) option))
            (if-not (string? label)
              (set ok false)
              (let [description (if (and (dictionary? option) (string? (option :description)))
                                  (string " — " (escape-html (option :description))) "")]
                (array/push inputs (string "<label><input type=\"" kind "\" name=\"" name "\" value=\"" (escape-html label) "\""
                                           (if (= k (item :recommended)) " checked" "") "> " (escape-html label) description "</label>")))))
          (array/push sets (string "<fieldset><legend>" (escape-html (item :question)) "</legend>"
                                   (if (empty? inputs) (string "<textarea name=\"" name "\"></textarea>") (string/join inputs ""))
                                   "</fieldset>")))))
    (when ok (string "<form>" (string/join sets "") "</form>"))))

# ---------------------------------------------------------------------------
# Result text

(defn- json-lines [value indent]
  (def pad (string/repeat " " indent))
  (def inner (string/repeat " " (+ indent 2)))
  (cond
    (and (indexed? value) (empty? value)) "[]"
    (indexed? value)
    (string "[\n" (string/join (map |(string inner (json-lines $ (+ indent 2))) value) ",\n") "\n" pad "]")
    (json-encode value)))

(defn omp-form-json
  "JSON.stringify(data, null, 2) of ordered [name value] pairs."
  [pairs]
  (if (empty? pairs)
    "{}"
    (string "{\n" (string/join (map (fn [[k v]] (string "  " (json-encode k) ": " (json-lines v 2))) pairs) ",\n") "\n}")))

(defn- one-line [text]
  (string/trim (peg/replace-all ~(* (any (set " \t")) "\n" (any (set " \t\r\n"))) "\n  "
                                (peg/replace-all ~(some (set " \t\v\f")) " " (string/replace-all "\r" "" text)))))

(defn omp-ask-result-text
  "OMP's ask-result.md: kind :answered | :timed-out | :interrupted, the data pairs and notes
  [{:question :option :name :value? :unchosen? :text}]."
  [kind pairs notes]
  (string (case kind
            :interrupted "Ask interrupted by message. Answers the user gave before it:"
            :timed-out "No answer before the timeout; submitted the form's current values:"
            "User answers:")
          "\n" (omp-form-json pairs)
          (if (empty? notes)
            ""
            (string "\nOption notes:\n"
                    (string/join (map (fn [n] (string "- " (n :question) ": " (n :option) " [" (n :name)
                                                      (if (nil? (n :value)) "" (string "=" (json-encode (n :value))))
                                                      "]" (if (n :unchosen) " (not chosen)" "") " — " (one-line (n :text))))
                                      notes) "\n")))))

# ---------------------------------------------------------------------------
# Asking

(defn- deck-problems [form]
  (unless (empty? (form :cards))
    (def fields (distinct (keep |($ :name) (form :fields))))
    (def unnamed (seq [[i c] :pairs (form :cards) :when (not (c :name))] (or (card-question c) (string "card " (+ i 1)))))
    (def seen @{})
    (def duplicates @[])
    (each c (form :cards)
      (when (and (c :name) (seen (c :name)) (not (index-of (c :name) duplicates))) (array/push duplicates (c :name)))
      (put seen (c :name) true))
    (unless (and (empty? fields) (empty? unnamed) (empty? duplicates))
      (string "Error: the <booldeck> deck cannot be asked:\n"
              (if (empty? fields) "" (string "- The form also has other controls (" (string/join fields ", ")
                                             "). A form with <booldeck> holds only cards; ask the rest in another call.\n"))
              (if (empty? unnamed) "" (string "- Cards without a `name`: " (string/join unnamed "; ")
                                              ". Each card's answer is submitted under its own name.\n"))
              (if (empty? duplicates) "" (string "- Cards sharing a name: " (string/join duplicates ", ")
                                                 ". Give each card a name of its own.\n"))
              "\nOne card per yes/no question:\n```html\n<booldeck yes=\"Fix\" no=\"Ignore\">\n  <card name=\"n_plus_one\"><p>N+1 queries in /orders</p></card>\n  <card name=\"stale_badge\"><p>Badge count lags after logout</p></card>\n</booldeck>\n```\n\nThen call ask again."))))

(defn- split-radio-text [split]
  (string "Error: a <fieldset> holds radios that each carry a different `name`, so each is a group of its own:\n"
          (string/join (map |(string "- " (if ($ :legend) (string "<fieldset> \"" ($ :legend) "\"") "An untitled <fieldset>")
                                     ": " (string/join ($ :names) ", ")) split) "\n")
          "\n\nA preselected radio of one group is submitted together with the user's pick in another, so the answer holds two values for one question. Give every option of a question the same `name` with its own `value`:\n```html\n<fieldset>\n  <legend>Session store</legend>\n  <label><input type=\"radio\" name=\"store\" value=\"sqlite\" checked> SQLite</label>\n  <label><input type=\"radio\" name=\"store\" value=\"redis\"> Redis</label>\n</fieldset>\n```\n\nQuestions that really are separate get a <fieldset> each. Then call ask again."))

(defn- live-options [f] (filter |(not ($ :disabled)) (f :options)))

# A field as a native question (cell-api `question` arguments): [key text kind options].
(defn- field-plan [f]
  (def options (live-options f))
  (def checked (seq [o :in options :when (o :checked)] (o :value)))
  (cond
    (= :text (f :kind))
    {:field f :kind :text :recommended (unless (empty? (or (f :value) "")) (f :value))}
    # A lone checkbox or a one-option group: yes submits the option's value.
    (= 1 (length options))
    {:field f :kind :yes-no :recommended (not (empty? checked)) :value ((first options) :value)}
    (f :multi)
    {:field f :kind :multi :choices options :recommended (unless (empty? checked) checked)}
    {:field f :kind :single :choices options :recommended (first checked)}))

(defn- number-value [f text]
  (if (and (index-of (f :type) ["number" "range"]) (not (empty? (string/trim text))))
    (or (scan-number (string/trim text)) text)
    text))

(defn- plan-value [plan answer]
  (def f (plan :field))
  (case (plan :kind)
    :text (when (string? answer) (number-value f answer))
    :yes-no (when (= true answer) (plan :value))
    :multi (when (indexed? answer) answer)
    :single answer))

(defn omp-ask-form
  "Asks html (or the legacy questions list) with ask-fn, the cell's `ask` over a form of
  `question`s ((ask-fn questions context) -> {:status :answers :notes}), and returns OMP's
  result text; a cancelled or impossible ask raises OMP's error text."
  [args ask-fn question-fn choice-fn]
  (def html (cond (string? args) args
                  (string? (get args :html)) (args :html)
                  (omp-legacy-questions-html (get args :questions))))
  (unless html (error invalid-ask))
  (def form (omp-parse-form html))
  (def named (filter |($ :name) (form :fields)))
  (def cards (filter |($ :name) (form :cards)))
  (cond
    (deck-problems form) (deck-problems form)
    (and (empty? named) (empty? cards)) no-named-controls
    (not (empty? (form :split-radios))) (split-radio-text (form :split-radios))
    (do
      (def plans (map field-plan named))
      (def questions
        (seq [p :in plans]
          (def f (p :field))
          (question-fn (f :name) (field-question f) :kind (p :kind)
                       :choices (when (p :choices) (map |(choice-fn ($ :value) (unless (= ($ :label) ($ :value)) ($ :label))) (p :choices)))
                       :recommended (p :recommended))))
      (def deck-key "__omp_deck")
      (def deck-question
        (unless (empty? cards)
          (def labels (form :deck))
          (question-fn deck-key
                       (string (or (last (form :context)) "Answer each card.")
                               (if (and labels (not (and (= "Yes" (labels :yes)) (= "No" (labels :no)))))
                                 (string " (yes = " (labels :yes) ", no = " (labels :no) ")") ""))
                       :kind :deck :cards (map card-question cards))))
      (def context (string/join (if deck-question (slice (form :context) 0 -2) (form :context)) "\n\n"))
      (def reply (ask-fn [;questions ;(if deck-question [deck-question] [])] (unless (empty? context) context)))
      (def status (reply :status))
      (case status
        "no_user" (error omp-ask-headless)
        "declined" (error "Ask tool was cancelled by the user")
        "cancelled" (error "Ask tool was cancelled by the user")
        "interrupted" (error "Ask interrupted by message")
        nil)
      (def answers (or (reply :answers) {}))
      (def pairs @[;(form :hidden)])
      (each p plans
        (def value (plan-value p (get answers ((p :field) :name))))
        (unless (nil? value) (array/push pairs [((p :field) :name) value])))
      (when deck-question
        (each [c verdict] (map tuple cards (or (get answers deck-key) []))
          (when (boolean? verdict) (array/push pairs [(c :name) verdict]))))
      (def required-missing
        (some (fn [p] (and ((p :field) :required) (nil? (find |(= ((p :field) :name) ($ 0)) pairs)))) plans))
      (if (and (= "timed_out" status) required-missing)
        timed-out-unanswered
        (let [notes (seq [n :in (or (reply :notes) []) :let [p (find |(= (($ :field) :name) (n :question)) plans)] :when p]
                      (def o (find |(= (n :choice) ($ :value)) (live-options (p :field))))
                      (def given (get answers (n :question)))
                      (def chosen (if (indexed? given) (index-of (n :choice) given) (= given (n :choice))))
                      {:question (field-question (p :field)) :option (if o (o :label) (n :choice))
                       :name (n :question) :value (when chosen (n :choice)) :unchosen (not chosen) :text (n :note)})]
          (omp-ask-result-text (if (= "timed_out" status) :timed-out :answered) pairs notes))))))

# The model's ask tool, running tool/ask in the session (a worker tool,
# agent/worker-tool.janet; waiting for the user does not use up the cell's time).
(def omp-ask-tool
  {:name "ask" :fn "tool/ask" :description omp-ask-description :params omp-ask-params :timeout 60})
