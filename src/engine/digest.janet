# The harness digest: what the continual harness keeps (memories, skills,
# prompt notes, refinements), as the `[harness-digest]` user message the
# model reads (pa-core session_engine/harness_digest).
#
# The digest is delivered at a cold boundary (a turn's start, and after a
# compaction) only when the state behind it changed since the newest digest
# still in the conversation: each delivered row carries the fingerprint of
# the state it rendered, so an unchanged state is never sent twice and a
# digest a compaction summarized away is sent again. A session whose harness
# keeps nothing is sent nothing.

(import ./context-edits :as context-edits)

(def prefix "The text before a digest's body."
  "[harness-digest]\n\nThe persistent memories produced across this session so far:\n\n<harness_state>\n")
(def suffix "The text after a digest's body." "\n</harness_state>")
(def custom-type "The :custom kind of a digest row." "harness_digest")

(def- kind-order ["prompt" "memory" "skill" "refinement"])
(def- line-chars 160)

(defn render
  "The digest's body for `entries` ([{:kind :name :text} ...])."
  [entries]
  (if (empty? entries)
    "# Continual Harness State\n\nNo saved harness entries yet."
    (let [lines @["# Continual Harness State" ""
                  "The entries below are compact summaries; read one whole with (harness-get kind name) when detail matters."]]
      (each kind kind-order
        (def of-kind (sort-by |($ :name) (filter |(= ($ :kind) kind) entries)))
        (unless (empty? of-kind)
          (array/push lines "" (string kind ": " (length of-kind)))
          (each e of-kind
            (def first-line (or (first (string/split "\n" (string/trim (e :text)))) ""))
            (array/push lines
                        (string "- [" (e :name) "] "
                                (if (> (length first-line) line-chars)
                                  (string (string/slice first-line 0 line-chars) "...")
                                  first-line))))))
      (string/join lines "\n"))))

(defn fingerprint
  "The fingerprint of the state `entries` hold: their kinds, names and texts."
  [entries]
  (context-edits/handle
    (string/join (map |(string ($ :kind) "\0" ($ :name) "\0" ($ :text))
                      (sort-by |(string ($ :kind) "/" ($ :name)) (array ;entries)))
                 "\0\0")))

(defn latest-fingerprint
  "The fingerprint of the newest digest row in `messages`, or nil."
  [messages]
  (var found nil)
  (each m messages (when (= (m :custom) custom-type) (set found (m :fingerprint))))
  found)

(defn deliver
  ```Push the digest of `entries` onto `messages` when its state differs from
  the newest digest there; an empty state is news only once a digest was
  delivered. Returns the pushed row, or nil.```
  [messages entries]
  (def f (fingerprint entries))
  (def latest (latest-fingerprint messages))
  (unless (or (= f latest) (and (nil? latest) (empty? entries)))
    (def body (render entries))
    (def row {:role :user :text (string prefix body suffix) :custom custom-type
              :digest body :fingerprint f})
    (array/push messages row)
    row))
