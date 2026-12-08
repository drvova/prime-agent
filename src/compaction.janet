# Context compaction: when a conversation nears its model's context window,
# the older part is replaced by a model-written summary and the recent part is
# kept as it was.
#
# The cut never separates a model message from its cells' results: it lands
# on a user message. The transcript keeps every message; compaction appends a
# marker record ({:role :compaction :summary s :kept n}) that loading folds.

(import ./ai/providers :as providers)

(def summary-prefix
  "How a compaction summary opens, as the model sees it."
  "[Summary of the earlier conversation, written when it was compacted]\n")

(def- summarizer-system
  ```You summarize a coding agent's conversation so it can continue without
the original. Keep: the user's goals and constraints, decisions made, files
and functions touched (paths and names exactly), kernel definitions the agent
relies on, results obtained, errors still open, and the next steps. Be
concise; use headings and bullets. Do not invent anything.```)

(defn- message-text [m]
  (string (get m :text "")
          (string/join (map |(string "\n(eval)\n" ($ :code)) (get m :calls [])))))

(defn estimate-tokens
  "A token estimate for messages (and an optional system text): bytes / 4."
  [messages &opt system]
  (math/ceil (/ (+ (length (or system "")) (sum (map |(length (message-text $)) messages))) 4)))

(defn cut-point
  ```The index of the first message to keep so that about `keep-tokens` of
  the recent conversation stays, moved back to a user message. 0 when there
  is nothing to cut.```
  [messages keep-tokens]
  (var i (length messages))
  (var acc 0)
  (while (and (pos? i) (< acc keep-tokens))
    (-- i)
    (+= acc (estimate-tokens [(messages i)])))
  # Land on a user message (never between a model message and its results).
  (while (and (pos? i) (not= ((messages i) :role) :user)) (-- i))
  i)

(defn- render [messages]
  (string/join
    (map (fn [m]
           (string "## " (case (m :role) :user "User" :assistant "Assistant" :tool "Cell result" (string (m :role)))
                   "\n" (message-text m)))
         messages)
    "\n\n"))

(defn summarize
  "Ask the model for a summary of `messages`; returns {:text :usage}."
  [target messages &named instructions script]
  (def ask (string "Summarize this conversation so far.\n"
                   (if instructions (string "Focus: " instructions "\n") "")
                   "\n" (render messages)))
  (def turn (providers/stream-turn target {:system summarizer-system :max-tokens 4096
                                           :messages [{:role :user :text ask}] :script script}))
  {:text (get-in turn [:message :text] "") :usage (turn :usage)})

(defn compacted
  ```The conversation after compacting at `cut` with `summary`: the summary
  as a user message, then the kept messages.```
  [messages cut summary]
  @[{:role :user :text (string summary-prefix summary) :compaction true}
    ;(slice messages cut)])

(defn fold
  "Apply the compaction markers in a saved transcript (in order)."
  [records]
  (def out @[])
  (each r records
    (if (= (r :role) :compaction)
      (let [kept (slice out (max 0 (- (length out) (r :kept))))]
        (array/clear out)
        (array/concat out (compacted kept 0 (r :summary))))
      (array/push out r)))
  out)
