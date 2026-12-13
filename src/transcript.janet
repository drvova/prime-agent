# The session transcript format: the v3 JSONL rows a Rust install wrote
# (`pa_types::session::FileEntry`), kept byte for byte, and the conversation
# they hold.
#
# A transcript is a `session` header line, then one row per line:
#   {"type":"message","id","parentId","timestamp","message":{"role",...}}
#   {"type":"compaction","id","parentId","summary","firstKeptEntryId",...}
#   custom_message, branch_summary, model_change, thinking_level_change,
#   session_info, label, ... (other types are kept, and read by those who
#   know them).
# Rows form a tree through `parentId`; the session's leaf is its last row
# unless a navigation moved it. The conversation is the path from the root
# to the leaf, with its last compaction folded: the summary, the rows it
# kept, then the rows after it.
#
# Lines are stored as they were read (with their newline), so exporting a
# transcript gives back the bytes it was imported from. Rows the Janet
# session writes are encoded with sorted keys.

(import ./std/json :as json)
(import ./compaction :as compaction)
(import ./engine/digest :as digest)

(def format-version "The transcript format version written in a new header." 3)

# ------------------------------------------------------------------
# Lines and rows

(defn split-lines
  ```Cut transcript bytes into lines, each with its newline (the last one
  without, when the bytes do not end in one).```
  [bytes]
  (def out @[])
  (var start 0)
  (each at (string/find-all "\n" bytes)
    (array/push out (string/slice bytes start (inc at)))
    (set start (inc at)))
  (when (< start (length bytes)) (array/push out (string/slice bytes start)))
  out)

(defn parse-row
  "A line's row (an object, keyword keys), or nil for a blank or unreadable line."
  [line]
  (def text (string/trim line))
  (unless (empty? text)
    (def [ok row] (protect (json/decode text)))
    (when (and ok (dictionary? row)) row)))

(defn rows
  "The rows of transcript lines, in file order (unreadable lines skipped)."
  [lines]
  (filter truthy? (map parse-row lines)))

(defn header
  "The transcript's `session` header row, or nil."
  [rows]
  (find |(= ($ :type) "session") rows))

(defn line
  "A row as a transcript line."
  [row]
  (string (json/encode row) "\n"))

# ------------------------------------------------------------------
# Time

(defn now-ms "Wall-clock milliseconds." [] (math/floor (* 1000 (os/clock :realtime))))

(defn iso-time
  "Milliseconds since the epoch as ISO-8601 UTC with milliseconds."
  [ms]
  (def d (os/date (math/floor (/ ms 1000))))
  (string/format "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ" (d :year) (inc (d :month)) (inc (d :month-day))
                 (d :hours) (d :minutes) (d :seconds) (% (math/floor ms) 1000)))

(def- iso-grammar
  (peg/compile
    ~{:n (/ (<- (some :d)) ,scan-number)
      :main (* :n "-" :n "-" :n "T" :n ":" :n ":" :n (? (* "." (<- (some :d)))) (? (set "Zz")))}))

(defn iso-ms
  "Milliseconds of an ISO-8601 UTC time, or nil when it does not read as one."
  [text]
  (when-let [[y mo d h mi s frac] (and (string? text) (peg/match iso-grammar text))]
    (+ (* 1000 (os/mktime {:year y :month (dec mo) :month-day (dec d) :hours h :minutes mi :seconds s}))
       (if frac (math/floor (* 1000 (/ (scan-number frac) (math/pow 10 (length frac))))) 0))))

# ------------------------------------------------------------------
# Content

(defn content-text
  ```The text of a message's `content`: the string itself, or its text blocks
  joined by `sep` (default none); anything else is empty.```
  [content &opt sep]
  (cond
    (string? content) content
    (indexed? content) (string/join (keep |(when (= ($ :type) "text") ($ :text)) content) (or sep ""))
    ""))

(defn user-row-text
  "The text of a user-message row, or nil for any other row."
  [row]
  (def m (get row :message))
  (when (and (= (row :type) "message") (dictionary? m) (= (m :role) "user"))
    (content-text (m :content))))

# ------------------------------------------------------------------
# Janet messages <-> rows

(defn message-row
  ```The row a Janet conversation message is saved as. `entry` is
  {:id :parent :ms}; `pricing` (optional) is the model's {:input-price
  :output-price} per million tokens, for an assistant message's cost.
  Returns nil for a message that is not saved as a message row.```
  [m entry &opt pricing]
  (def ms (entry :ms))
  (def message
    (case (m :role)
      :user {:role "user" :content (m :text) :timestamp ms}
      :assistant
      (let [usage (get m :usage {})
            [input output] [(get usage :input 0) (get usage :output 0)]
            [cache-read cache-write] [(get usage :cache-read 0) (get usage :cache-write 0)]
            cost-in (/ (* input (get pricing :input-price 0)) 1e6)
            cost-out (/ (* output (get pricing :output-price 0)) 1e6)]
        {:role "assistant"
         :content [;(if (empty? (get m :text "")) [] [{:type "text" :text (m :text)}])
                   ;(map |{:type "toolCall" :id ($ :id) :name "eval" :arguments {:code ($ :code)}}
                         (get m :calls []))]
         :provider (get m :provider "janet") :model (get m :model "unknown")
         # The prompt cache's reads and writes are kept (the context window's
         # cache section reads them); the pricing has no cache rates.
         :usage {:input input :output output :cacheRead cache-read :cacheWrite cache-write
                 :totalTokens (+ input output cache-read cache-write)
                 :cost {:input cost-in :output cost-out :cacheRead 0 :cacheWrite 0 :total (+ cost-in cost-out)}
                 :billing (usage :billing)}
         :stopReason (cond (m :error) "error" (empty? (get m :calls [])) "stop" "toolUse")
         :errorMessage (m :error)
         :timestamp ms})
      :tool {:role "toolResult" :toolCallId (m :id) :toolName "eval"
             :content [{:type "text" :text (m :text)}
                       ;(map |{:type "image" :data ($ :data) :mimeType ($ :mime)} (get m :images []))]
             :isError (truthy? (m :error)) :timestamp ms
             # Only a cell that wrote a file or ran a command keeps details.
             :details (m :details)}
      nil))
  (cond
    # A harness row (:custom) is a custom_message, as the Rust release keeps its
    # notices; :display marks one the user's views show, :details its data.
    (and (= (m :role) :user) (m :custom))
    {:type "custom_message" :id (entry :id) :parentId (or (entry :parent) :null)
     :timestamp (iso-time ms) :customType (m :custom) :content (m :text) :display (truthy? (m :display))
     :details (m :details)}
    message
    {:type "message" :id (entry :id) :parentId (or (entry :parent) :null)
     :timestamp (iso-time ms) :message message}))

(defn bash-context-text
  "How a user's `!` command (a `bashExecution` row) reads in the model's context."
  [command output]
  (string "Ran `" command "`\n" output))

(defn row-message
  ```The Janet conversation message a row stands for (carrying :entry-id),
  or nil for a row the model does not see.```
  [row]
  (def id (row :id))
  (case (row :type)
    "message"
    (let [m (row :message)]
      (case (get m :role)
        "user" {:role :user :text (content-text (m :content)) :entry-id id}
        "assistant"
        (let [blocks (if (indexed? (m :content)) (m :content) [])
              usage (get m :usage {})]
          {:role :assistant :entry-id id
           :text (content-text (m :content))
           :calls (tuple/slice (keep |(when (= ($ :type) "toolCall")
                                        (let [args (get $ :arguments {})]
                                          {:id ($ :id) :code (if (string? (get args :code)) (args :code) (json/encode-string args))}))
                                     blocks))
           :model (m :model)
           :error (when (= "error" (m :stopReason)) (get m :errorMessage ""))
           :usage {:input (get usage :input 0) :output (get usage :output 0)}})
        "toolResult" {:role :tool :id (m :toolCallId) :text (content-text (m :content)) :entry-id id
                      :error (when (= true (m :isError)) true)
                      :details (when (dictionary? (m :details)) (m :details))
                      :images (when (indexed? (m :content))
                                (let [xs (keep |(when (= ($ :type) "image") {:data ($ :data) :mime ($ :mimeType)})
                                               (m :content))]
                                  (unless (empty? xs) (tuple/slice xs))))}
        # A `!!` command's row stays out of the model's context.
        "bashExecution" (unless (m :excludeFromContext)
                          {:role :user :entry-id id :bash true
                           :text (bash-context-text (get m :command "") (get m :output ""))})
        nil))
    # A display-only notice (a broken rule map, an MCP login's outcome) is
    # the user's to read, never the model's.
    "custom_message" (let [text (content-text (row :content))]
                       (unless (or (empty? text) (index-of (row :customType) ["model_prompt_error" "mcp_connection_outcome"]))
                         {:role :user :text text :entry-id id :custom (row :customType)
                          :display (when (row :display) true) :details (row :details)}))
    "branch_summary" {:role :user :entry-id id
                      :text (string "[Summary of a branch the conversation left]\n" (get row :summary ""))}
    nil))

# ------------------------------------------------------------------
# The tree

(defn entry?
  "Whether a row is an entry of the tree: it has an id and is not the header (whose id is the session's)."
  [row]
  (and (string? (row :id)) (not= (row :type) "session")))

(defn leaf
  "The id of the transcript's leaf: its last entry, or :null."
  [rows]
  (or (last (keep |(when (entry? $) ($ :id)) rows)) :null))

(defn branch
  ```The rows on the path from the root to `leaf` (an entry id, :null for the
  root itself; default the transcript's leaf), oldest first.```
  [rows &opt leaf-id]
  (def by-id (tabseq [r :in rows :when (entry? r)] (r :id) r))
  (def path @[])
  (var at (by-id (if (nil? leaf-id) (leaf rows) leaf-id)))
  (def seen @{})
  (while (and at (not (seen (at :id))))
    (put seen (at :id) true)
    (array/insert path 0 at)
    (set at (by-id (at :parentId))))
  path)

(defn context
  ```The conversation (Janet messages) on the branch to `leaf` (default the
  transcript's leaf), its last compaction folded: the summary, the messages
  from the compaction's first kept entry, then those after it.

  Only the newest harness digest rides it (pa-core `build_session_context`):
  older digest rows are regenerable copies and are left out. A compaction's
  digest snapshot (`harnessDigest`, from a Rust release) is the newest when
  no digest row follows the compaction: every digest row is left out and the
  summary opens with the snapshot, carrying its fingerprint; a digest row
  after the compaction outranks it.```
  [rows &opt leaf-id]
  (def path (branch rows leaf-id))
  (defn digest? [i] (and (= (get (path i) :type) "custom_message") (= (get (path i) :customType) digest/custom-type)))
  (def at (last (keep |(when (= (get (path $) :type) "compaction") $) (range (length path)))))
  (def newest-digest (last (filter digest? (range (length path)))))
  (def snapshot (when (and at (string? ((path at) :harnessDigest)) (or (nil? newest-digest) (< newest-digest at)))
                  (path at)))
  (def keep-digest (unless snapshot newest-digest))
  (defn messages-of [from to]
    (keep |(unless (and (digest? $) (not= $ keep-digest)) (row-message (path $))) (range from to)))
  (if (nil? at)
    (messages-of 0 (length path))
    (let [c (path at)
          first-kept (c :firstKeptEntryId)
          start (or (find-index |(= ($ :id) first-kept) (slice path 0 at)) at)
          summary @{:role :user :compaction true :entry-id (c :id)
                    :text (string (if snapshot (string digest/prefix (c :harnessDigest) digest/suffix "\n\n") "")
                                  compaction/summary-prefix (c :summary))}]
      (when (and snapshot (string? (c :harnessStateFingerprint)))
        (put summary :details {:stateFingerprint (c :harnessStateFingerprint)}))
      # The provider's own compaction rides the summary, with the digest
      # snapshot ahead of its companion text (pa-core messages.rs).
      (when-let [native (c :native)]
        (put summary :native
             (struct ;(kvs native)
                     :companion (string (if snapshot (string digest/prefix (c :harnessDigest) digest/suffix "\n\n") "")
                                        (get native :companion "")))))
      @[(table/to-struct summary) ;(messages-of start at) ;(messages-of (inc at) (length path))])))

(defn new-entry-id
  "A short random entry id (8 hex digits) not in the table `taken`."
  [taken]
  (var id nil)
  (while (or (nil? id) (taken id))
    (set id (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
  id)

(def- modelled-rows
  ``The row types pa-types' FileEntry models, each with the fields its
  payload requires and a check of each: a row of another type, or one
  missing a field or holding the wrong kind of value there, is the
  FileEntry::Unknown a Rust load keeps verbatim.``
  (let [str |(string? $) num |(number? $) obj |(dictionary? $) any |(not= nil $)]
    {"message" {:message |(and (dictionary? $)
                               (index-of ($ :role) ["user" "assistant" "toolResult" "bashExecution"
                                                    "custom" "branchSummary" "compactionSummary"]))}
     "tool_started" {:toolCallId str :toolName str :args any}
     "tool_progress" {:toolCallId str :toolName str :elapsedMs num}
     "thinking_level_change" {:thinkingLevel str}
     "service_tier_change" {}
     "model_change" {:provider str :modelId str}
     "compaction" {:summary str :firstKeptEntryId str :tokensBefore num}
     "branch_summary" {:fromId str :summary str}
     "custom" {:customType str}
     "child_usage_attributed" {:targetId str :childUsage obj :aggregateUsage obj}
     "label" {:targetId str}
     "session_info" {}
     "session_state" {:state obj}
     "git_state" {:git obj}
     "custom_message" {:customType str :content any :display boolean?}}))

(defn current-lines
  ```Transcript `lines` in the current format (format-version), as a Rust
  build migrates and rewrites a file it loads (pa-core session
  `migrate_to_current_version`): unchanged when the header names version 3
  or later (or there is no header). Version 2's header says 3 (v3 only
  renamed a role neither build reads). Version 1 (a header without a
  version) has entries without ids, migrated as pa-core's `migrate_v1_to_v2`:
  every row after the header takes an id (new-entry-id) in file order, and a
  modelled row (modelled-rows) gets it with the row before's id as its
  parent; a row Rust does not model keeps its line as it was, though its id
  is still taken (the next row's parent names it). A compaction's
  `details.firstKeptEntryIndex` (an index into the rows, the header 0) then
  becomes its `firstKeptEntryId`: the id of the row there (the header's is
  the session's id; one that has none leaves it as it was).
  A migrated transcript is written whole, its unreadable lines dropped.```
  [lines]
  (def parsed (rows lines))
  (def version (get (header parsed) :version 1))
  (if (or (nil? (header parsed)) (>= version format-version))
    lines
    (let [taken @{}
          out (map |(merge $) parsed)
          modelled? (fn [r]
                      (when-let [fields (modelled-rows (r :type))]
                        (all |((fields $) (r $)) (keys fields))))]
      (var prev :null)
      (each r out
        (cond
          (= (r :type) "session") (put r :version format-version)
          (< version 2) (let [id (new-entry-id taken)]
                          (put taken id true)
                          (when (modelled? r)
                            (put r :id id)
                            (put r :parentId prev))
                          (set prev id))))
      (when (< version 2)
        (each r out
          (when (and (= (r :type) "compaction") (modelled? r))
            (def index (get-in r [:details :firstKeptEntryIndex]))
            (when-let [target (and (nat? index) (get out index))
                       id (target :id)]
              (put r :firstKeptEntryId id)))))
      (def migrated (map line out))
      # The file's final newline stays as it was.
      (unless (string/has-suffix? "\n" (last lines))
        (put migrated (dec (length migrated)) (string/slice (last migrated) 0 -2)))
      migrated)))
