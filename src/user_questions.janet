# `ask`, `question` and `choice`: a cell asks the user and waits for the
# answer inside the turn (pa-core's `prompts/capabilities/user.md` and
# `host_api/interaction.scm`). One question is a string with optional
# choices; a form is a list of `question`s, answered one at a time. The form
# goes to the session's interaction hub through the host call "user.ask"
# (the daemon's: src/runtime/interaction.janet) as the wire form of
# src/question_form.janet; one question is open at a time. When nobody can
# answer (no client that takes questions is attached: a headless run, a
# sub-agent) the hub answers "no_user" at once and the recommendations are
# the answers.

(use ./dsl)
(import ./question_form :as form)

(def- kind-names {:text "text" :single "single" :multi "multi" :yes-no "yes_no" :deck "deck"})

(def-tool choice
  ```One option of a `question`: `value` is what its answer carries, `label`
  what the user reads (the value when absent), and :description one line
  under it.```
  [value :string &opt label [:maybe :string] &named description [:maybe :string]]
  {:value value :label label :description description})

(def-tool question
  ```One question of a form `ask`: `key` (a keyword) names its answer, `text`
  asks it. :kind is :single (one of :choices, the default with choices),
  :multi (any of them), :text (typed, the default without choices), :yes-no,
  or :deck (a yes, no or skip for each of :cards, a list of strings: for many
  quick calls, such as which of these files to keep). :choices are strings
  or `choice`s. :recommended is preselected, and is the answer on a timeout
  or when nobody can answer: a choice's value, a list for :multi, true or
  false for :yes-no, a list of true, false or :skip for :deck.```
  [key [:or :keyword :string] text :string &named choices [:maybe [:array :any]]
   kind [:maybe [:enum :text :single :multi :yes-no :deck]] recommended [:maybe :any]
   cards [:maybe [:array :string]]]
  (each c (or choices [])
    (unless (or (string? c) (and (dictionary? c) (string? (c :value))))
      (error "question: a choice is a string or a `choice`")))
  {:question-key (keyword key) :text text :kind (or kind (if choices :single :text))
   :choices choices :recommended recommended :cards cards
   # false is a recommendation too (a yes/no question's no).
   :recommends (not (nil? recommended))})

(defn- wire-answer
  "A question's answer as the hub takes it: an array of strings."
  [kind value]
  (cond
    (= kind :yes-no) [(if value form/yes form/no)]
    (or (nil? value) (and (indexed? value) (empty? value))) []
    (= kind :deck) (map |(cond (= $ :skip) form/skip $ form/yes form/no) value)
    (indexed? value) (tuple/slice value)
    [value]))

(def-tool ask
  ```Ask the user and wait inside the turn, for a decision only the user can
  make or a step only the user can take (approve a prompt on their screen,
  sign in, connect a device). With `question` a string, `choices` (a list of
  at least two strings) makes it a choice question; the user may still type
  an answer of their own; :multi true lets them pick several; :default is
  the answer on a timeout or when nobody can answer. Returns {:status
  :answer}: :answer a string, a list with :multi, or nil. With `question` a
  list of `question`s, the user answers them as one form, one at a time: ask
  related decisions together, each with your recommendation, as in
  (ask [(question :db "Which database?" :choices [(choice "pg" "Postgres"
  :description "already in compose") (choice "sqlite" "SQLite")]
  :recommended "pg") (question :tests "Run the slow suite?" :kind :yes-no)]
  :context "The cache needs a store; compose already runs Postgres.").
  A form returns {:status :answers :notes}: :answers maps each answered
  question's key to its answer (a string; a list for :multi; true or false
  for :yes-no; a list of true, false or :skip for :deck), and :notes the
  notes the user wrote on options, each {:question :choice :note}.
  :context is markdown shown above the questions; :timeout is in seconds,
  and the user's keys restart it; on a timeout the form sends what the user
  has chosen so far, else the recommendations. :status is "answered",
  "declined", "timed_out", "no_user" (at once, with the defaults, when
  nobody can answer: decide reversible choices yourself and report open
  questions in your final answer), "interrupted" (the user started a
  message of their own: the answers so far, and their message follows), or
  "cancelled".```
  {:effect :exec}
  [question [:or :string [:array :any] [:map :any]] &opt choices [:maybe [:array :string]] &named multi [:boolean false]
   default [:maybe :any] timeout [:maybe :number] context [:maybe :string]]
  (def one (string? question))
  (when one
    (when (and multi (not choices)) (error "ask: :multi needs choices")))
  (unless one
    (when (or choices multi (not (nil? default)))
      (error "ask: a form of questions takes no choices, :multi or :default of its own; give each question its own")))
  (def questions (cond one [] (dictionary? question) [question] question))
  (each q questions
    (unless (and (dictionary? q) (q :question-key)) (error "ask: each question of a form is made with `question`")))
  (def kinds (if one [(cond (not choices) :text multi :multi :single)] (map |($ :kind) questions)))
  (def items
    (if one
      [{:text question :kind (kind-names (first kinds))
        :choices (map |{:value $} (or choices []))
        :default (wire-answer (first kinds) default)}]
      (map (fn [q]
             {:key (string (q :question-key)) :text (q :text) :kind (kind-names (q :kind))
              :choices (map |(if (string? $) {:value $} $) (or (q :choices) []))
              :default (if (q :recommends) (wire-answer (q :kind) (q :recommended)) [])
              :cards (or (q :cards) [])})
           questions)))
  (def asked (try (form/check-form {:items items :context context :timeout timeout})
               ([e] (error (string "ask: " e)))))
  (def reply ((ctx :host-call) "user.ask" asked))
  (def status (reply :status))
  # Nobody could answer: the recommendations are the answers.
  (def given (if (= status "no_user") (form/defaults asked) (get reply :answers [])))
  (if one
    (let [answer (get given 0 [])]
      {:status status
       :answer (cond (empty? answer) (when (and multi (= status "answered")) [])
                     multi (tuple/slice answer)
                     (first answer))})
    (let [keys (map |($ :question-key) questions)]
      {:status status
       :answers (table/to-struct
                  (tabseq [[i a] :pairs given :when (and (< i (length keys)) (not (empty? a)))]
                    # The answer as the cell reads it, from the hub's strings.
                    (keys i) (case (kinds i)
                               :multi (tuple/slice a)
                               :yes-no (= form/yes (first a))
                               :deck (map |(case $ form/yes true form/no false :skip) a)
                               (first a))))
       :notes (map |{:question (keys ($ :item)) :choice ($ :choice) :note ($ :note)}
                   (get reply :notes []))})))
