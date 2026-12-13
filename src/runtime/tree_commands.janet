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
#     :label the newest label a `label` entry gave it, :labelTime its time.
#   session.navigate_tree {id targetId summarize customInstructions
#     replaceInstructions label restoreFiles filesOnly}  the open session's
#     leaf moves onto the entry (a user or custom message is re-entered: the
#     leaf goes to its parent and its text comes back as :editorText). A
#     running turn is aborted first and the lane resumed after the move.
#     With summarize the branch it leaves is summarized on the session's
#     model (customInstructions adds a focus, or with replaceInstructions
#     stands in for the summary's own instructions) into a branch_summary
#     entry, the new leaf (:summaryEntry; see src/branch_summary.janet),
#     which `label` labels; without a summary `label` labels the target.
#     Answers {:cancelled false :editorText :summaryEntry}; the target being
#     the leaf already, {:cancelled false}; a summary aborted
#     (session.abort_branch_summary) before it was written, {:cancelled true
#     :aborted true}, the session left where it was.
#   session.abort_branch_summary {id}  aborts the summary a navigation of
#     the session runs, if one does.
#     With restoreFiles the workspace goes back to the target's checkpoint
#     (src/checkpoints.janet `rewind`): :files is {:restored n :removed
#     [...] :conflicts [...]}, the conflicts the paths changed outside the
#     session and left alone, or {:error}; absent when nothing at or before
#     the target was recorded. With filesOnly too, only the files go back.
#   session.changes {id scope path}  the files the open session changed in
#     its latest turn (scope "turn", the default) or since it began
#     ("session"), up to the workspace now, from its checkpoints:
#     {:scope :start :files [{:path :added :removed}]}, with path its :diff.
#   session.label {id entry label}  a `label` entry naming the entry (a
#     missing or blank label removes it), under the leaf, which moves to it.
#     Answers {:session :entry :label}.
#   session.fork_messages {id}  the fork selector's list: {:messages
#     [{:entryId :text}]}, the user messages with text, in file order.
#   session.last_assistant_text {id}  the /copy text: {:text}, the newest
#     assistant text on the branch to the leaf (nil when there is none).
#
#   session.fork_entry {id entryId position}  the open session goes on from
#     its branch up to the entry under its own id (pa-runtime
#     `daemon/handlers/replace.rs`): up to and with it for position "at",
#     else up to a user message's parent, whose text comes back. Its whole
#     transcript before is kept as a saved session of its own (:archive), a
#     running turn is aborted first, the lane held for the move, and the
#     session is built again from the new transcript with a fresh kernel, as
#     a crash's rebuild is; its stream and its lane go on. Answers
#     {:cancelled false :selectedText :archive}.
#
#   session.import_jsonl {id inputPath cwdOverride}  the open session goes
#     on from the transcript file at inputPath under its own id, in
#     cwdOverride, else the working directory the file's header names, else
#     its own; its transcript before is kept as a saved session of its own
#     (:archive), and it is rebuilt as a fork_entry's is. Answers
#     {:cancelled false :archive}. A missing file is refused as "File not
#     found: <path>" with :info {:code "session_import_file_not_found"
#     :filePath}; a working directory that does not exist with the
#     missing-cwd text and :info {:code "missing_session_cwd" :issue
#     {:sessionFile :sessionCwd :fallbackCwd}}, :sessionFile the session's
#     own transcript locator (the Janet store keeps no copy of the file).
#     A file with no session header is refused as "no session header in
#     <path>". Every refusal replaces nothing.
#
# A copy into a new session is `session.fork {id entryId position}` (src/runtime/rpc.janet).

(import ../session :as session)
(import ../transcript :as transcript)
(import ../navigation :as navigation)
(import ../checkpoints :as checkpoints)
(import ../settings :as settings)
(import ./runtime :as runtime)
(import ./entries :as entries)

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
  (def [label at] (get labels (row :id) []))
  {:id (row :id) :parentId (row :parentId) :kind kind :text (one-line text) :label label :labelTime at})

(defn tree
  "session.tree (see above) over a session's transcript rows and its leaf."
  [rows leaf]
  (def labels @{})
  (each r rows
    (when (and (= (r :type) "label") (string? (r :targetId)))
      (put labels (r :targetId) (let [l (r :label)] (when (and (string? l) (not (empty? l))) [l (r :timestamp)])))))
  {:leaf leaf :nodes (map |(node $ labels) (filter transcript/entry? rows))})

(defn label
  ```session.label (see above): a `label` entry under session `id`'s leaf
  naming entry `target` (an empty or nil `text` removes its label); an open
  session's leaf moves to it.```
  [rt id target text]
  (def s (get-in rt [:sessions id :session]))
  (when s (session/save-new-messages (rt :store) s))
  (unless (session/record (rt :store) id) (errorf "no saved session %s" id))
  (def rows (session/transcript-rows (rt :store) id))
  (def taken (if s (s :entry-ids) (tabseq [r :in rows :when (transcript/entry? r)] (r :id) true)))
  (unless (taken target) (errorf "the session has no entry %s" target))
  (def text (when (and (string? text) (not (empty? (string/trim text)))) (string/trim text)))
  (def entry (transcript/new-entry-id taken))
  (session/append-line (rt :store) id
                       (transcript/line {:type "label" :id entry :parentId (if s (s :leaf) (transcript/leaf rows))
                                         :timestamp (transcript/iso-time (transcript/now-ms)) :targetId target :label text}))
  (put taken entry true)
  (when s (put s :leaf entry))
  {:session id :entry target :label text})

(defn- summaries
  "The runtime's running branch summaries: session id -> {:fiber :aborted}."
  [rt]
  (or (rt :branch-summaries) (put rt :branch-summaries @{}))
  (rt :branch-summaries))

(defn navigate
  "session.navigate_tree (see above)."
  [rt id target p]
  (def entry (or (entries/live rt id) (errorf "session %s is not open" id)))
  (def s (entry :session))
  (def files-only (and (p :restoreFiles) (p :filesOnly)))
  (def running (truthy? (get-in entry [:lane :running])))
  (when running (runtime/abort rt id))
  # The lane resumes however the move ends (a summary's model call can fail).
  (defer (when running (runtime/resume rt id))
    (session/save-new-messages (rt :store) s)
    (def r (if (or files-only (= target (s :leaf)))
             {:cancelled false}
             # The move runs on a fiber of its own: an abort cancels it while
             # its summary is asked for, before anything is written.
             (let [done (ev/chan 1)
                   run @{:aborted false}
                   _ (put run :fiber (ev/go (fn [] (session/navigate (rt :store) s target :summarize (p :summarize)
                                                                     :custom (p :customInstructions)
                                                                     :replace (p :replaceInstructions)))
                                            nil done))
                   _ (put (summaries rt) id run)
                   [status f] (ev/take done)]
               (put (summaries rt) id nil)
               (cond
                 (and (run :aborted) (= status :error)) {:cancelled true :aborted true}
                 (= status :error) (propagate (fiber/last-value f) f)
                 (let [point (fiber/last-value f)
                       entry (when (point :summary) (point :leaf))]
                   (when-let [text (p :label)] (label rt id (or entry target) text))
                   {:cancelled false :editorText (point :text) :summaryEntry entry})))))
    # The files go back once the conversation moved: to the workspace as the
    # target's turn found it (a re-entered prompt) or settled it, else as the
    # nearest recorded entry before it.
    (def files
      (when (and (p :restoreFiles) (not (r :aborted)))
        (if-let [dir (s :checkpoints)]
          (try
            (let [rows (session/transcript-rows (rt :store) id)
                  path (reverse (map |($ :id) (transcript/branch rows target)))]
              (when-let [w (checkpoints/rewind dir (s :scope) id path)]
                {:restored (w :restored) :removed (w :removed) :conflicts (w :kept)}))
            ([err] {:error (string err)}))
          {:error "workspace checkpoints are off for this session (the checkpoints setting)"})))
    (if files (struct ;(kvs r) :files files) r)))

(defn fork-entry
  "session.fork_entry (see above)."
  [rt id target position]
  (def entry (or (entries/live rt id) (errorf "session %s is not open" id)))
  (def lane (entry :lane))
  (def was-parked (lane :parked))
  (runtime/abort rt id)
  (defer (unless was-parked (runtime/resume rt id))
    (def store (rt :store))
    (session/save-new-messages store (entry :session))
    # A point the fork rules refuse is refused before the session closes.
    (navigation/fork-point (find |(= ($ :id) target) (session/transcript-rows store id)) position)
    # The lease stays held from the close to the open, so no other process
    # takes the session between them; a failed rewrite opens it again as it was.
    (def held (get-in entry [:session :lease]))
    (session/close (entry :session) :keep-lease true)
    (def opts (merge (entry :opts) {:lease held}))
    (def [ok r] (protect (session/fork-in-place store id (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))
                                                target position)))
    (put entry :session (session/open store id opts))
    (unless ok (error r))
    {:cancelled false :selectedText (r :selected-text) :archive (r :archive)}))

(defn import-jsonl
  "session.import_jsonl (see above)."
  [rt id input cwd-override]
  (def entry (or (entries/live rt id) (errorf "session %s is not open" id)))
  (unless (= :file (os/stat input :mode))
    (error {:message (string "File not found: " input)
            :info {:code "session_import_file_not_found" :filePath input}}))
  (def imported (transcript/current-lines (transcript/split-lines (slurp input))))
  (def store (rt :store))
  (def rec (session/record store id))
  (def header (or (transcript/header (transcript/rows imported))
                  (errorf "no session header in %s" input)))
  (def header-cwd (get header :cwd ""))
  (def cwd (or cwd-override (unless (empty? header-cwd) header-cwd)))
  (when (and cwd (not= :directory (os/stat cwd :mode)))
    (error {:message (string "Stored session working directory does not exist: " cwd "\nSession file: " (rec :locator)
                             "\nCurrent working directory: " (rec :cwd))
            :info {:code "missing_session_cwd"
                   :issue {:sessionFile (rec :locator) :sessionCwd cwd :fallbackCwd (rec :cwd)}}}))
  (def was-parked ((entry :lane) :parked))
  (runtime/abort rt id)
  (defer (unless was-parked (runtime/resume rt id))
    (session/save-new-messages store (entry :session))
    # The lease stays held from the close to the open, as fork-entry's.
    (def held (get-in entry [:session :lease]))
    (session/close (entry :session) :keep-lease true)
    (def [ok archive] (protect (session/import-in-place store id (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))
                                                        imported (or cwd (rec :cwd)))))
    (put entry :session (session/open store id (merge (entry :opts) {:lease held})))
    (unless ok (error archive))
    {:cancelled false :archive archive}))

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
    "session.navigate_tree" (fn [rt conn p] (navigate rt (need p :id) (need p :targetId) p))
    "session.fork_entry" (fn [rt conn p] (fork-entry rt (need p :id) (need p :entryId) (p :position)))
    "session.import_jsonl" (fn [rt conn p] (import-jsonl rt (need p :id) (need p :inputPath) (p :cwdOverride)))
    "session.label" (fn [rt conn p] (label rt (or (p :session) (need p :id)) (need p :entry) (p :label)))
    # The session changes panel: the files the open session changed in its
    # latest turn or since it began, and one file's diff (src/checkpoints.janet `changes`).
    "session.changes"
    (fn [rt conn p]
      (def id (need p :id))
      (def s (or (get (entries/live rt id) :session) (errorf "session %s is not open" id)))
      (def dir (or (s :checkpoints) (error "workspace checkpoints are off for this session (the checkpoints setting)")))
      (checkpoints/changes dir (s :scope) id (get p :scope "turn") (p :path)))
    "session.last_assistant_text"
    (fn [rt conn p]
      (def id (need p :id))
      (def s (get-in rt [:sessions id :session]))
      (when s (session/save-new-messages (rt :store) s))
      {:text (navigation/last-assistant-text (session/transcript-rows (rt :store) id) (when s (s :leaf)))})
    "session.abort_branch_summary"
    (fn [rt conn p]
      (when-let [run (get (summaries rt) (need p :id))
                 _ (not= :dead (fiber/status (run :fiber)))]
        (put run :aborted true)
        (ev/cancel (run :fiber) "branch summary aborted"))
      nil)
    "session.fork_messages"
    (fn [rt conn p]
      (def id (need p :id))
      # An open session's messages not saved yet (a running turn's prompt) are listed too.
      (when-let [entry (get-in rt [:sessions id])] (session/save-new-messages (rt :store) (entry :session)))
      {:messages (navigation/fork-messages (session/transcript-rows (rt :store) id))})})
