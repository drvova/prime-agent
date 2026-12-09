# A session's tree on the daemon (pa-runtime `daemon/handlers/tree.rs`), by
# the rules of src/navigation.janet:
#
#   session.tree {id}  the /tree selector's nodes: {:leaf :filterMode (the
#     treeFilterMode setting the selector opens on) :nodes [{:id
#     :parentId :kind :text :label}]}, every entry of the transcript in file
#     order. :kind is user, assistant, call (an assistant message that only
#     calls tools), tool, compaction, branch_summary,
#     model, thinking, title, label, custom or the row's own type; :text is
#     the entry's one-line summary (at most `summary-chars` characters), and
#     :label the newest label a `label` entry gave it.
#   session.navigate_tree {id targetId}  the open session's leaf moves onto
#     the entry (a user or custom message is re-entered: the leaf goes to its
#     parent and its text comes back as :editorText). A running turn is
#     aborted first and the lane resumed after the move. Answers {:cancelled
#     false :editorText}; the target being the leaf already, {:cancelled false}.
#   session.fork_messages {id}  the fork selector's list: {:messages
#     [{:entryId :text}]}, the user messages with text, in file order.
#
# A fork at an entry is `session.fork {id entryId position}` (src/runtime/rpc.janet).

(import ../session :as session)
(import ../transcript :as transcript)
(import ../navigation :as navigation)
(import ../settings :as settings)
(import ./runtime :as runtime)

(def summary-chars "The most characters a node's summary keeps." 200)

(defn- one-line [text]
  (def words (filter |(not (empty? $)) (string/split " " (string/replace-all "\t" " " (string/replace-all "\n" " " (or text ""))))))
  (def s (string/join words " "))
  (if (> (length s) summary-chars) (string (string/slice s 0 summary-chars) "...") s))

(defn node
  "The tree node of transcript row `row` (an entry), with `labels` (entry id -> label)."
  [row labels]
  (def m (get row :message))
  (def [kind text]
    (case (row :type)
      "message"
      (case (get m :role)
        "user" ["user" (transcript/content-text (m :content) " ")]
        "assistant" (let [t (transcript/content-text (m :content) " ")
                          calls (if (indexed? (m :content)) (filter |(= ($ :type) "toolCall") (m :content)) [])]
                      # An assistant message that only calls tools is a call node.
                      [(if (and (empty? t) (not (empty? calls))) "call" "assistant")
                       (if (and (empty? t) (not (empty? calls)))
                                     (string/join (map |(string "[" ($ :name) ": "
                                                                (let [a (get $ :arguments {})]
                                                                  (if (string? (get a :code)) (a :code) (string/format "%j" a)))
                                                                "]")
                                                       calls) " ")
                                     t)])
        "toolResult" ["tool" (string "[" (get m :toolName "tool") "] " (transcript/content-text (m :content) " "))]
        "bashExecution" ["user" (string "[bash]: " (get m :command ""))]
        [(string (get m :role "message")) ""])
      "compaction" ["compaction" (string "[compaction: " (div (get row :tokensBefore 0) 1000) "k tokens]")]
      "branch_summary" ["branch_summary" (string "[branch summary]: " (get row :summary ""))]
      "model_change" ["model" (string "[model: " (get row :modelId "") "]")]
      "thinking_level_change" ["thinking" (string "[thinking: " (get row :thinkingLevel "") "]")]
      "session_info" ["title" (string "[title: " (get row :name "") "]")]
      "label" ["label" (string "[label: " (get row :label "") "]")]
      "custom_message" ["custom" (string "[" (get row :customType "custom") "]: "
                                         (transcript/content-text (row :content) " "))]
      [(string (row :type)) (string "[" (row :type) "]")]))
  {:id (row :id) :parentId (row :parentId) :kind kind :text (one-line text) :label (labels (row :id))})

(defn tree
  "session.tree (see above) over a session's transcript rows and its leaf."
  [rows leaf]
  (def labels @{})
  (each r rows
    (when (and (= (r :type) "label") (string? (r :targetId)))
      (put labels (r :targetId) (let [l (r :label)] (when (and (string? l) (not (empty? l))) l)))))
  {:leaf leaf :nodes (map |(node $ labels) (filter transcript/entry? rows))})

(defn navigate
  "session.navigate_tree (see above)."
  [rt id target]
  (def entry (or (get-in rt [:sessions id]) (errorf "session %s is not open" id)))
  (def s (entry :session))
  (def running (truthy? (get-in entry [:lane :running])))
  (when running (runtime/abort rt id))
  (session/save-new-messages (rt :store) s)
  (def r (if (= target (s :leaf))
           {:cancelled false}
           {:cancelled false :editorText ((session/navigate (rt :store) s target) :text)}))
  (when running (runtime/resume rt id))
  r)

(defn- need [p k] (or (get p k) (errorf "missing parameter %s" k)))

(def methods
  "The tree methods."
  @{"session.tree"
    (fn [rt conn p]
      (def id (need p :id))
      (def entry (get-in rt [:sessions id]))
      (when entry (session/save-new-messages (rt :store) (entry :session)))
      (def rec (or (session/record (rt :store) id) (errorf "no saved session %s" id)))
      (def rows (session/transcript-rows (rt :store) id))
      (merge (tree rows (if entry (get-in entry [:session :leaf]) (transcript/leaf rows)))
             {:filterMode (settings/tree-filter-mode (settings/open (rt :dir) :cwd (rec :cwd)))}))
    "session.navigate_tree" (fn [rt conn p] (navigate rt (need p :id) (need p :targetId)))
    "session.fork_messages"
    (fn [rt conn p]
      (def id (need p :id))
      # An open session's messages not saved yet (a running turn's prompt) are listed too.
      (when-let [entry (get-in rt [:sessions id])] (session/save-new-messages (rt :store) (entry :session)))
      {:messages (navigation/fork-messages (session/transcript-rows (rt :store) id))})})
