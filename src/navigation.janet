# The session-tree moves and the reads beside them
# (`pa_core::session::navigation`, `replacement`): where a navigation lands
# and the text it hands back to the editor, where a fork starts, the user
# messages the fork selector lists, and the text `/copy` reads. They apply to
# a transcript's rows as stored ({:type :id :parentId ...}); the session
# (src/session.janet) moves its leaf by them.

(import ./transcript :as transcript)

(defn- parent-of [row]
  (def p (row :parentId))
  (if (string? p) p :null))

(defn navigation-point
  ```Where a navigation to the row `target` puts the leaf, and the text it
  hands back: a user message, or a custom message, is re-entered with the
  leaf at its parent (its text handed back; a custom message's only when it
  has some); any other row becomes the leaf itself. Returns {:leaf :text}.```
  [target]
  (if-let [text (transcript/user-row-text target)]
    {:leaf (parent-of target) :text text}
    (if (= (target :type) "custom_message")
      {:leaf (parent-of target)
       :text (let [c (target :content)]
               (cond (string? c) c
                     (indexed? c) (let [t (transcript/content-text c)] (unless (empty? t) t))))}
      {:leaf (target :id)})))

(defn fork-point
  ```Where a fork onto the row `target` (nil when the session has no such
  entry) starts: `position` "at" keeps the entry and everything before it;
  any other position forks before a user message, whose text is handed back.
  Returns {:leaf :selected-text}; raises "Invalid entry ID for forking".```
  [target position]
  (unless target (error "Invalid entry ID for forking"))
  (if (= position "at")
    {:leaf (target :id)}
    (if-let [text (transcript/user-row-text target)]
      {:leaf (parent-of target) :selected-text text}
      (error "Invalid entry ID for forking"))))

(defn fork-messages
  "The fork selector's list over the rows (file order): [{:entryId :text}] per user message with text."
  [rows]
  (keep |(let [text (transcript/user-row-text $)]
           (when (and text (not (empty? text))) {:entryId ($ :id) :text text}))
        rows))

(defn last-assistant-text
  ```The newest assistant message's text that is not empty on the branch to
  the leaf (text blocks joined by a space), nil when there is none.```
  [rows &opt leaf]
  (def texts (keep |(let [m (get $ :message)]
                      (when (and (= ($ :type) "message") (= (get m :role) "assistant"))
                        (let [t (transcript/content-text (m :content) " ")] (unless (empty? t) t))))
                   (transcript/branch rows leaf)))
  (last texts))
