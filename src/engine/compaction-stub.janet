# Compaction without a summary call (`compaction.strategy: "stub"`, pa-core
# session_engine/compaction_stub): the turns a compaction removes are
# replaced by a stub built from their own rows, with no model request, so
# the same history always gives the same bytes and a compaction costs
# nothing to run.
#
# The stub keeps, oldest first: each removed user prompt's first line; each
# removed `eval` call's plan note (its code's first `#` comment line, else
# the start of its first line) with its call id; and each final reply's
# first line. It counts what was removed and says how to read it back: the
# removed rows stay in the transcript, and `history-read` reads this
# session's own rows. The previous compaction's text rides at its head, so
# nothing an earlier compaction kept is lost. The whole stub is capped: past
# `max-chars` the oldest removed lines go first, and the stub says how many.
# An explicit `(compact :focus ...)` asks for a summary, so it still
# summarizes.

(def max-chars "The most characters a stub takes, the previous compaction's text included." 12000)
(def- previous-max-chars 6000)
(def- line-max-chars 200)

(defn- chars [s] (count |(not= 0x80 (band $ 0xC0)) s))

(defn- cut
  # `text` cut to `max` characters, with … where it was cut.
  [text max]
  (if (<= (chars text) max)
    text
    (do (var n 0) (var at 0)
      (while (< n (dec max))
        (++ at)
        (while (and (< at (length text)) (= 0x80 (band (text at) 0xC0))) (++ at))
        (++ n))
      (string (string/slice text 0 at) "…"))))

(defn- first-line
  # The first non-empty line of `text`, at most 200 characters.
  [text]
  (cut (or (find |(not (empty? $)) (map string/trim (string/split "\n" (or text "")))) "(empty)") line-max-chars))

(defn- plan-note
  # A cell's plan note: its first `#` comment line without the hashes, else
  # the start of its first line.
  [code]
  (def lines (filter |(not (empty? $)) (map string/trim (string/split "\n" code))))
  (if-let [comment (find |(string/has-prefix? "#" $) lines)]
    (first-line (string/triml comment "#"))
    (first-line (or (first lines) "(empty)"))))

(defn stub-summary
  ```The stub that stands in for the conversation messages `removed` (Janet
  conversation rows; the harness's own rows and the earlier summary are
  skipped), after `previous` (the previous compaction's text, or nil), for
  session `session-id`.```
  [removed previous session-id]
  (def lines @[])
  (var prompts 0)
  (var calls 0)
  (var replies 0)
  (each m removed
    (case (m :role)
      :user (unless (or (m :custom) (m :compaction))
              (++ prompts)
              (array/push lines (string "- user: " (first-line (m :text)))))
      :assistant (do
                   (each c (get m :calls [])
                     (++ calls)
                     (array/push lines (string "  - eval " (c :id) ": " (plan-note (get c :code "")))))
                   (when (and (empty? (get m :calls [])) (not (empty? (string/trim (get m :text "")))))
                     (++ replies)
                     (array/push lines (string "  - reply: " (first-line (m :text))))))
      nil))
  (defn counted [n one many] (if (= n 1) (string "1 " one) (string n " " many)))
  (def head (string "[compacted without a summary: " (counted prompts "user prompt" "user prompts") ", "
                    (counted calls "tool call" "tool calls") " and " (counted replies "reply" "replies")
                    " were removed from the context. Their full rows stay in this session's transcript: read them with `(history-read :session \""
                    session-id "\" :limit 50)`; a call's id below names its cell there.]"))
  (def prev (when previous (string "\n\n## Before the previous compaction\n\n" (cut (string/trim previous) previous-max-chars))))
  (def budget (max 0 (- max-chars (+ (chars head) (if prev (chars prev) 0) 64))))
  # The newest lines are kept first: past the cap, the oldest go.
  (def kept @[])
  (var used 0)
  (loop [line :in (reverse lines) :let [size (inc (chars line))] :until (> (+ used size) budget)]
    (+= used size)
    (array/insert kept 0 line))
  (def omitted (- (length lines) (length kept)))
  (string head (or prev "") "\n\n## Removed turns\n"
          (if (pos? omitted) (string "\n(" omitted " older lines omitted)") "")
          ;(map |(string "\n" $) kept)))
