# The state a compaction carries as data instead of leaving it to the
# summarizer's prose (pa-core session_engine/compaction_carry): the user's
# own messages (verbatim, newest first, within a token budget), the active
# goal, the open todo items, and the last failure the summarized span shows.
# It rides the compaction row's details (so the next compaction merges it
# instead of re-deriving it from a summary) and is rendered as harness blocks
# after the model-written summary.
#
# The state is {:user-messages [{:text :form}] :goal :open-todos
# :last-failure {:command :error}}, :form "whole" or "excerpt".

(def- max-carried-user-tokens 20000)
(def- carried-user-window-divisor 10)
(def- max-constraints 32)
(def- max-constraint-total-chars 4000)
(def- max-constraint-chars 400)
(def- clipped-mark " […]")
(def- max-open-todos 30)
(def- max-failure-command-chars 300)
(def- max-failure-error-chars 600)
(def- max-failure-lines 8)
(def- failure-line-markers ["panicked" "assertion" "error" "Error" "FAILED" "failed"])
(def- constraint-markers
  ["don't" "do not" "never" "always" "must" "mustn't" "only" "should" "shouldn't" "avoid"
   "prefer" "make sure" "ensure" "required" "require" "requires" "keep" "instead of"
   "rather than" "no longer" "stop" "without" "please" "not allowed"])

(def block-tags "The tags of the blocks `render` writes." ["user-messages" "user-constraints" "open-work"])

(def- unknown-window-sizing-tokens 128000)

(defn sizing-window
  "The window to size a request against: `window`, or 128,000 when it is unknown (0)."
  [window]
  (if (and window (pos? window)) window unknown-window-sizing-tokens))

(defn user-budget-tokens
  "The most tokens the carried user messages take in a `window`-token session."
  [window]
  (min max-carried-user-tokens (math/floor (/ (sizing-window window) carried-user-window-divisor))))

(defn- char-starts
  "The byte offsets where `s`'s UTF-8 characters start."
  [s]
  (seq [i :range [0 (length s)] :when (not= 0x80 (band (s i) 0xC0))] i))

(defn- chars [s] (length (char-starts s)))

(defn- dedupe-key [sentence]
  (string/ascii-lower (string/trimr (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\n" " " (string/replace-all "\t" " " sentence)))) " ") ".!")))

(defn- clip-head [text max-chars]
  (def starts (char-starts text))
  (if (<= (length starts) max-chars) text (string (string/slice text 0 (starts max-chars)) clipped-mark)))

(defn- constraint-sentences
  "A message's instruction sentences, verbatim, newest kept within the caps; a question is none."
  [own]
  (def sentences @[])
  (each raw (string/split "\n" own)
    (var line (string/trim raw))
    (each m ["- " "* " "• "] (when (string/has-prefix? m line) (set line (string/slice line (length m)))))
    (var start 0)
    (def n (length line))
    (for i 0 n
      (when (and (index-of (line i) [(chr ".") (chr "!") (chr "?")])
                 (or (= (inc i) n) (index-of (line (inc i)) [(chr " ") (chr "\t")])))
        (array/push sentences (string/trim (string/slice line start (inc i))))
        (set start (inc i))))
    (array/push sentences (string/trim (string/slice line start))))
  (def kept @[])
  (each sentence sentences
    (when (and (not (empty? sentence)) (not (string/has-suffix? "?" sentence)))
      (def words (peg/match ~(any (+ (<- (some (+ (range "az" "AZ" "09" "\x80\xff") "'"))) 1))
                            (string/ascii-lower (string/replace-all "’" "'" sentence))))
      (def joined (string " " (string/join words " ") " "))
      (when (find |(string/find (string " " $ " ") joined) constraint-markers)
        (def clipped (clip-head sentence max-constraint-chars))
        (def key (dedupe-key clipped))
        (def without (filter |(not= (dedupe-key $) key) kept))
        (array/clear kept)
        (array/concat kept without)
        (array/push kept clipped))))
  (while (or (> (length kept) max-constraints)
             (> (sum (map chars kept)) max-constraint-total-chars))
    (array/remove kept 0))
  kept)

(defn- own-words
  "A user message's own words: an expanded skill or attached file dropped."
  [text]
  (var own text)
  (each [open close] [["<skill " "</skill>"] ["<file " "</file>"]]
    (var start (string/find open own))
    (while start
      (if-let [len (string/find close own start)]
        (set own (string (string/slice own 0 start) (string/slice own (+ len (length close)))))
        (set own (string/slice own 0 start)))
      (set start (string/find open own))))
  (string/trim own))

(defn- failure-of-error [error]
  (def named (filter (fn [line] (find |(string/find $ line) failure-line-markers)) (string/split "\n" error)))
  (def text (if (empty? named) (string/trim error)
              (string/join (slice named (max 0 (- (length named) max-failure-lines))) "\n")))
  (def starts (char-starts text))
  (if (<= (length starts) max-failure-error-chars)
    text
    (string clipped-mark (string/slice text (starts (- (length starts) max-failure-error-chars))))))

(defn- last-failure
  "The newest failure in `span` no later success of the same cell cleared, else the previous one unless `span` cleared it."
  [previous span]
  (var current previous)
  (def code-of @{})
  (each m span
    (case (m :role)
      :assistant (each c (get m :calls []) (put code-of (c :id) (string/trim (c :code))))
      :tool (when-let [code (code-of (m :id))]
              (def command (clip-head code max-failure-command-chars))
              (if (m :error)
                (set current {:command command
                              :error (failure-of-error (let [t (get m :text "")]
                                                         (if (string/has-prefix? "error: " t) (string/slice t 7) t)))})
                (when (and current (= (current :command) command)) (set current nil))))))
  current)

(defn carry
  ```The state after a compaction of `span` (the summarized messages), on top
  of `previous`'s, with the live `goal` (a goal table) and `todos` (a list),
  for a session whose model has `window` tokens. The user's messages are the
  user rows that are not the harness's own (:custom, :compaction).```
  [previous span goal todos window]
  (def budget (* 4 (user-budget-tokens window)))
  (def candidates
    @[;(keep (fn [m]
               (when (and (= (m :role) :user) (not (m :custom)) (not (m :compaction)))
                 (def own (own-words (get m :text "")))
                 (unless (empty? own) {:text own :form "whole"})))
             (reverse span))
      ;(get previous :user-messages [])])
  (def kept @[])
  (def seen @{})
  (var remaining budget)
  (var stopped false)
  (loop [c :in candidates :until stopped]
    (def key (dedupe-key (c :text)))
    (unless (seen key)
      (put seen key true)
      (def carried
        (if (and (= (c :form) "whole") (> (chars (c :text)) budget))
          (let [sentences (constraint-sentences (c :text))]
            (unless (empty? sentences) {:text (string/join sentences "\n") :form "excerpt"}))
          c))
      (when carried
        (def size (chars (carried :text)))
        (if (> size remaining)
          (set stopped true)
          (do (-= remaining size) (array/push kept carried))))))
  (table/to-struct
    @{:user-messages (unless (empty? kept) (tuple/slice kept))
      :goal (when (= (get goal :status) "active")
              (let [o (get goal :objective "")] (unless (empty? (string/trim o)) o)))
      :open-todos (let [open (take max-open-todos (filter |(index-of ($ :status) ["pending" "in_progress"]) (or todos [])))]
                    (unless (empty? open) (tuple/slice open)))
      :last-failure (last-failure (get previous :last-failure) span)}))

(defn render
  "The harness blocks for the summary text (empty when nothing is carried)."
  [state]
  (def out @"")
  (when-let [msgs (state :user-messages)]
    (buffer/push out "\n\n<user-messages>\nThe user's own messages from the compacted conversation, verbatim, newest first: [1] is the newest. Each still applies unless the user withdrew it later; where two disagree, the newer one (the lower number) wins.\n")
    (eachp [i m] msgs
      (buffer/push out "\n[" (string (inc i)) "]"
                   (if (= (m :form) "excerpt") " (its instruction sentences only: the message was too long to carry whole)" "")
                   "\n" (m :text) "\n"))
    (buffer/push out "</user-messages>"))
  (when (or (state :goal) (state :open-todos) (state :last-failure))
    (buffer/push out "\n\n<open-work>\nAs the harness recorded it at the compaction; the retained messages below are newer.\n")
    (when-let [g (state :goal)] (buffer/push out "goal: " g "\n"))
    (each t (get state :open-todos [])
      (buffer/push out "todo " (t :id) " [" (t :status) (if (t :phase) (string ", " (t :phase)) "") "]: " (t :text)
                   (if (t :note) (string " (" (t :note) ")") "") "\n"))
    (when-let [f (state :last-failure)]
      (buffer/push out "last failure: " (f :command) "\n" (f :error) "\n"))
    (buffer/push out "</open-work>"))
  (string out))

(defn strip
  "A summary without the carried blocks a previous compaction appended to it."
  [summary]
  (var text summary)
  (each tag block-tags
    (def open (string "\n\n<" tag ">"))
    (def close (string "</" tag ">"))
    (when-let [at (string/find open text)]
      (when-let [end (string/find close text at)]
        (set text (string (string/slice text 0 at) (string/slice text (+ end (length close))))))))
  text)
