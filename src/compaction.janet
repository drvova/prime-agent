# Context compaction: when a conversation nears its model's context window,
# the older part is replaced by a model-written summary and the recent part is
# kept as it was.
#
# The cut never separates a model message from its cells' results: it lands
# on a user message. The transcript keeps every message; compaction appends a
# marker record ({:role :compaction :summary s :kept n}) that loading folds.

(import ./ai/providers :as providers)
(import ./engine/compaction-carry :as carry)
(import ./engine/compaction-files :as files)
(import ./engine/image-budget :as image-budget)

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
  ```A token estimate for messages (and an optional system text): bytes / 4,
  plus their images. With :request {:api :max-in-context} the images are
  sized as that request's provider sizes them (src/engine/image-budget.janet:
  the formula by pixel size, an evicted image as its placeholder); without,
  each counts a flat estimate.```
  [messages &opt system &named request]
  (+ (math/ceil (/ (+ (length (or system "")) (sum (map |(length (message-text $)) messages))) 4))
     (image-budget/tokens messages (when request (get request :api "")) (get request :max-in-context))))

# ------------------------------------------------------------------
# When a compaction is due (pa-core session_engine/compaction)

(def default-threshold-percent "Past this share of the window a compaction always fires." 95)
(def default-reserve-tokens "Headroom kept under the combined input+output ceiling." 16384)
(def default-keep-recent-tokens "The recent conversation a compaction keeps." 20000)
(def default-background-percent "The share of the compaction point where the summary starts in the background." 85)
(def combined-limit-headroom-floor "The smallest headroom under the combined ceiling (the estimate's error)." 4096)

(defn- valid-percent? [p] (and (number? p) (= p p) (<= 1 p 100)))

(defn threshold
  ```The effective compaction threshold in tokens for a `window`-token model
  whose requests ask for `max-output` tokens: the requested percentage of
  the window, floored by what a compaction retains (the kept tail, two
  summary reserves, the carried user messages and the re-read files) so a
  low percentage never re-summarizes the same context, and capped so the
  output budget and the headroom still fit. `settings` is {:threshold-percent
  :reserve-tokens :keep-recent-tokens}; an invalid percentage is 95.```
  [window max-output settings]
  (def percent (let [p (settings :threshold-percent)] (if (valid-percent? p) p default-threshold-percent)))
  (def reserve (get settings :reserve-tokens default-reserve-tokens))
  (def requested (math/floor (* window (/ percent 100))))
  (def floor (+ (get settings :keep-recent-tokens default-keep-recent-tokens) (* 2 reserve)
                (carry/user-budget-tokens window) (files/budget-tokens window) 1))
  (min (max requested floor) (max 0 (- window max-output (max reserve combined-limit-headroom-floor)))))

(defn should-compact?
  "Whether `tokens` of context are past the threshold (never with compaction off or an unknown window)."
  [tokens window max-output settings]
  (and (not= false (settings :enabled)) (pos? window)
       (let [t (threshold window max-output settings)] (and (pos? t) (> tokens t)))))

(defn background-due?
  ```Whether `tokens` sit past the soft threshold (:background-percent of the
  effective one; off when nil) but not yet past the effective one: a summary
  can start in the background, and the compaction that comes due adopts it.```
  [tokens window max-output settings]
  (when-let [p (settings :background-percent)]
    (and (not= false (settings :enabled)) (pos? window)
         (> tokens (math/floor (* (threshold window max-output settings) (/ p 100))))
         (not (should-compact? tokens window max-output settings)))))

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
                   # A previous summary is updated without the blocks it carried.
                   "\n" (message-text (if (m :compaction) (merge m {:text (carry/strip (m :text))}) m))))
         messages)
    "\n\n"))

(def summary-max-tokens "The output budget of a summary request." 4096)

(defn summarize
  "Ask the model for a summary of `messages`; returns {:text :usage}."
  [target messages &named instructions script]
  (def ask (string "Summarize this conversation so far.\n"
                   (if instructions (string "Focus: " instructions "\n") "")
                   "\n" (render messages)))
  # A helper call: the turn the user waits on is admitted first.
  (def turn (providers/stream-turn target {:system summarizer-system :max-tokens summary-max-tokens :priority :helper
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
