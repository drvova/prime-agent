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
(import ../harness_ranking :as ranking)

(def prefix "The text before a digest's body."
  "[harness-digest]\n\nThe persistent memories produced across this session so far:\n\n<harness_state>\n")
(def suffix "The text after a digest's body." "\n</harness_state>")
(def custom-type "The :custom kind of a digest row." "harness_digest")

(def- kind-order ["prompt" "memory" "skill" "subagent" "refinement"])
(def- line-chars 160)
(def- refinement-limit 10)

(defn- scope-name [e] (get e :scope "global"))

(defn- entry-line [e]
  (def first-line (or (first (string/split "\n" (string/trim (e :text)))) ""))
  (string "- [" (scope-name e) ":" (e :name) "] "
          (if (> (length first-line) line-chars)
            (string (string/slice first-line 0 line-chars) "...")
            first-line)))

(defn- listed
  ```The entries of one kind, `of-kind`, the digest lists: a refinement's ten
  newest, any other kind's first three in harness_ranking's order (by
  relevance to `terms`, {term weight}, when given).```
  [kind of-kind terms]
  (if (= kind "refinement")
    (reverse (take refinement-limit (reverse (sort-by |[(get $ :at 0) ($ :name)] (array ;of-kind)))))
    (take ranking/digest-entry-limit (ranking/ranked of-kind terms))))

(defn render
  ```The digest's body for `entries` ([{:kind :name :text :scope} ...],
  continual/merged's; an entry without :scope is a cross-session one). Each
  kind shows its first three entries, each named with its scope
  (harness_ranking's order: by relevance to `terms`, {term weight}, when
  given) and counts the rest; refinements show their ten newest. Subagent
  specs say how one is spawned.```
  [entries &opt terms]
  (if (empty? entries)
    "# Continual Harness State\n\nNo saved harness entries yet."
    (let [lines @["# Continual Harness State" ""
                  "Local entries belong to this session; global entries persist across Prime Agent sessions."
                  "The entries below are compact summaries; read one whole with (harness-get kind name) when detail matters."]]
      (each kind kind-order
        (def of-kind (filter |(= ($ :kind) kind) entries))
        (unless (empty? of-kind)
          (array/push lines "" (if (= kind "subagent")
                                 (string kind ": " (length of-kind)
                                         " (invoke a spec by turning it into a concise task prompt and spawning with"
                                         " (rlm-spawn \"<task>\" :name \"<worker>\"); it returns the child's answer)")
                                 (string kind ": " (length of-kind))))
          (def limit (if (= kind "refinement") refinement-limit ranking/digest-entry-limit))
          (when (and (not= kind "refinement") terms (not (empty? terms)) (> (length of-kind) limit))
            (array/push lines "(entries ranked by relevance to the current task; see (harness-query query))"))
          (each e (listed kind of-kind terms) (array/push lines (entry-line e)))
          (when (> (length of-kind) limit)
            (array/push lines (if (= kind "refinement")
                                (string "- +" (- (length of-kind) limit) " older refinement events")
                                (string "- +" (- (length of-kind) limit) " more " kind " entries"))))))
      (string/join lines "\n"))))

(defn shown
  ```The entries the digest of `entries` (ordered by `terms`) lists, kind by
  kind: the ones a delivered digest offers its session (the reuse ledger's
  "offered").```
  [entries &opt terms]
  (mapcat |(listed $ (filter (fn [e] (= (e :kind) $)) entries) terms) kind-order))

(defn query-terms
  ```The digest's relevance terms for `messages` and the prompt `user-text`
  about to join them (nil at a compaction): the active goal's objective, then the newest user and
  assistant texts.```
  [goal messages user-text]
  (def recent (if user-text @[user-text] @[]))
  (loop [i :down-to [(dec (length messages)) 0] :while (< (length recent) 4)]
    (def m (messages i))
    (when (and (index-of (m :role) [:user :assistant]) (nil? (m :custom)) (string? (m :text)))
      (array/push recent (m :text))))
  (ranking/digest-terms (when (= (get goal :status) "active") (goal :objective)) recent))

(defn fingerprint
  "The fingerprint of the state `entries` hold: their scopes, kinds, names and texts."
  [entries]
  (context-edits/handle
    (string/join (map |(string (scope-name $) "\0" ($ :kind) "\0" ($ :name) "\0" ($ :text))
                      (sort-by |(string (scope-name $) "/" ($ :kind) "/" ($ :name)) (array ;entries)))
                 "\0\0")))

(defn latest-fingerprint
  ```The fingerprint of the newest digest in `messages` (a digest row's, or a
  compaction summary's that carries the digest snapshot it was made with),
  or nil.```
  [messages]
  (var found nil)
  (each m messages
    (when (or (= (m :custom) custom-type) (m :compaction))
      (when-let [f (get-in m [:details :stateFingerprint])] (set found f))))
  found)

(defn deliver
  ```Push the digest of `entries` onto `messages` when its state differs from
  the newest digest there; an empty state is news only once a digest was
  delivered. `terms` order each kind's entries; they are not part of the
  state. Returns the pushed row, or nil.```
  [messages entries &opt terms]
  (def f (fingerprint entries))
  (def latest (latest-fingerprint messages))
  (unless (or (= f latest) (and (nil? latest) (empty? entries)))
    (def body (render entries terms))
    (def row {:role :user :text (string prefix body suffix) :custom custom-type
              :details {:digest body :stateFingerprint f}})
    (array/push messages row)
    row))
