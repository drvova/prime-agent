# Turn boundaries: work a cell asks for that runs once the cells of a
# model turn have finished, never between a call and its result (pa-core
# session_engine/turn_boundary).
#
# A compaction a cell requests is scheduled: the request's instructions win,
# a request without any keeps what was already scheduled. The engine takes
# it after the step's cells, before its next model request; an aborted turn
# drops what it scheduled.

(import ../std/json :as json)

(defn schedule-compaction
  "Schedule a compaction for the next boundary of session `s`."
  [s instructions]
  (def current (s :pending-compaction))
  (put s :pending-compaction {:instructions (or instructions (get current :instructions))}))

(defn take-compaction
  "The scheduled compaction ({:instructions}), consumed; nil when none."
  [s]
  (def p (s :pending-compaction))
  (put s :pending-compaction nil)
  p)

(defn- chars [s] (count |(not= 0x80 (band $ 0xC0)) s))

(defn- row-tokens
  # A conversation row's chars/4 estimate as pa-types' `estimate_tokens`
  # sizes its wire row: text, thinking and each call's name and JSON
  # arguments by characters, an image as 4,800. A user's `!` command (:bash,
  # a `bashExecution` row) has no content there, so it counts nothing.
  [m]
  (def text (if (m :bash)
              0
              (+ (chars (get m :text ""))
                 (* 4800 (length (get m :images [])))
                 (sum (map |(chars (get $ :text "")) (get m :thinking [])))
                 (sum (map |(+ (length "eval") (chars (json/encode {:code ($ :code)}))) (get m :calls []))))))
  (math/ceil (/ text 4)))

(defn- reply-usage
  # The usage a settled reply reports (pa-types `valid_assistant_usage`):
  # nil for a row that is no reply, a failed one, or one without usage.
  [m]
  (when (and (= (m :role) :assistant) (not (m :error))) (m :usage)))

(defn- usage-tokens [u] (+ (get u :input 0) (get u :output 0) (get u :cache-read 0) (get u :cache-write 0)))

(defn settled-context-usage
  ```The session's context reading after a settled row (pa-core wire_events
  `settled_context_usage`), over conversation `messages` (oldest first) on a
  `window`-token model: {:tokens :context-window :percent :last-request}.
  It reads the conversation rows only (prompts, replies, cell results, `!`
  commands, which count nothing; never the harness's custom rows): the last valid reply's
  reported usage anchors it and the rows after that anchor are estimated
  by chars/4, with :last-request that reply's prompt split. Right after a
  compaction that no usable reply has measured since, the tokens (and
  percent) are unknown. nil when the window is unknown.```
  [messages window]
  (when (and window (pos? window))
    (def rows (filter |(index-of ($ :role) [:user :assistant :tool]) (filter |(nil? ($ :custom)) messages)))
    (def compaction (find-index |($ :compaction) (reverse rows)))
    (if (and compaction
             (not (when-let [u (find reply-usage (reverse (array/slice rows (- (length rows) compaction))))]
                    (pos? (usage-tokens (reply-usage u))))))
      {:context-window window}
      (let [rows (filter |(not ($ :compaction)) rows)
            anchor (find-index reply-usage (reverse rows))]
        (def [tokens last-request]
          (if anchor
            (let [at (- (length rows) anchor 1)
                  u (reply-usage (rows at))]
              [(+ (usage-tokens u) (sum (map row-tokens (array/slice rows (inc at)))))
               {:input (get u :input 0) :cacheRead (get u :cache-read 0) :cacheWrite (get u :cache-write 0)}])
            [(sum (map row-tokens rows)) nil]))
        {:tokens tokens :context-window window :percent (* 100 (/ tokens window)) :last-request last-request}))))

(defn context-usage
  ```The settled context reading of session `s` on `model`
  (`settled-context-usage` over its conversation and the model's window),
  nil when the window is unknown.```
  [s model]
  (settled-context-usage (s :messages) (model :context)))
