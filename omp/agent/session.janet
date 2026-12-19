# OMP session files, read and written in OMP's own format (oh-my-pi
# packages/coding-agent/src/session: session-entries.ts, session-loader.ts,
# session-migrations.ts, session-context.ts, session-title-slot.ts, session-paths.ts).
#
# A session is JSONL: an optional fixed 256-byte title slot line
# ({"type":"title","v":1,"title","source"?,"updatedAt","pad"}), the header
# ({"type":"session","version":3,"id":<UUIDv7>,"timestamp","cwd",...}) and entries
# ({"type","id":<8 hex>,"parentId","timestamp",...}) forming a tree. The active leaf is the
# last entry (or the activeLeafId it recorded); the model context is rebuilt from the
# leaf's path as buildSessionContext does. Reading is tolerant (malformed lines are counted
# and skipped, v1/v2 files are migrated in memory); writing only ever appends, and a file
# that needed migration is continued in a new v3 file naming it as parentSession, so an
# OMP file is never rewritten.
#
# The runtime's durable history IS the OMP session (open-session-context): context.janet's
# records become OMP entries: messages as "message" entries, evictions, restores and the
# todo list as "custom" entries (customType omp-native/context, and OMP's own user_todo_edit
# with {phases}, from which OMP restores its todo list too), which OMP keeps in the tree but
# never sends to a model.

(def session-version 3)
(def- title-slot-bytes 256)
(def context-custom-type "omp-native/context")
(def todos-custom-type "user_todo_edit")
(def- legacy-todos-custom-type "omp-native/todos")

# --- time, ids, JSON lines -----------------------------------------------------------

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

(defn iso-time [&opt ms]
  (def ms (or ms (now-ms)))
  (def d (os/date (math/floor (/ ms 1000))))
  (string/format "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ" (d :year) (+ 1 (d :month)) (+ 1 (d :month-day))
                 (d :hours) (d :minutes) (d :seconds) (% ms 1000)))

(defn- hex [bytes] (string/join (map |(string/format "%02x" $) bytes)))

# An 8-hex entry id no entry of the session has (OMP: randomUUID().slice(-8)).
(defn new-entry-id [taken]
  (var id (hex (os/cryptorand 4)))
  (while (get taken id) (set id (hex (os/cryptorand 4))))
  id)

# A UUIDv7 session id (OMP: Bun.randomUUIDv7()).
(defn new-session-id [&opt ms]
  (def ms (or ms (now-ms)))
  (def r (os/cryptorand 10))
  (def t (string/format "%012x" (int/u64 ms)))
  (string (string/slice t 0 8) "-" (string/slice t 8 12) "-7" (hex [(r 0)]) (string/slice (hex [(r 1)]) 1) "-"
          (hex [(bor 0x80 (band (r 2) 0x3f))]) (hex [(r 3)]) "-" (hex (buffer/slice r 4 10))))

(defn- file-safe [iso] (->> iso (string/replace-all ":" "-") (string/replace-all "." "-")))

# One JSON object with its keys in the given order, as JSON.stringify writes OMP's
# entries; :null writes null, nil leaves the key out.
(defn- ordered-json [& kvs]
  (def out @"{")
  (var first true)
  (loop [i :range [0 (length kvs) 2] :let [k (kvs i) v (kvs (+ i 1))] :when (not (nil? v))]
    (unless first (buffer/push out ","))
    (set first false)
    (buffer/push out (json-encode k) ":" (if (= v :null) "null" (json-encode v))))
  (string (buffer/push out "}")))

(defn- utf8-length [s] (length s))

# The title slot line: exactly 256 bytes including its newline (serializeTitleSlot).
(defn title-slot [updated-at &opt title source]
  (defn line [title pad] (string (ordered-json "type" "title" "v" 1 "title" title "source" source
                                               "updatedAt" updated-at "pad" pad) "\n"))
  # Cut the title by characters until the slot fits.
  (var t (or title ""))
  (while (> (utf8-length (line t "")) title-slot-bytes)
    (var end (- (length t) 1))
    (while (and (> end 0) (= 0x80 (band (t end) 0xc0))) (-- end))
    (set t (string/slice t 0 (max 0 end))))
  (def bare (line t ""))
  (line t (string/repeat " " (- title-slot-bytes (length bare)))))

# --- session directories -------------------------------------------------------------

(defn- relative-within [root path]
  (cond
    (= root path) ""
    (string/has-prefix? (string root "/") path) (string/slice path (+ 1 (length root)))))

(defn- encode-rel [prefix rel]
  (def enc (->> rel (string/replace-all "/" "-") (string/replace-all "\\" "-") (string/replace-all ":" "-")))
  (cond (empty? enc) prefix
        (string/has-suffix? "-" prefix) (string prefix enc)
        (string prefix "-" enc)))

# The directory name OMP keeps a working directory's sessions under (session-paths.ts):
# "-tmp-<rel>" below the temp root (checked first), "-<rel>" below home, else "--<abs>--",
# with / \ : written as -.
(defn session-dir-name [cwd &named home tmp]
  (def cwd (real-path cwd))
  (def tmp-rel (relative-within (real-path (or tmp "/tmp")) cwd))
  (def home-rel (when home (relative-within (real-path home) cwd)))
  (cond
    tmp-rel (encode-rel "-tmp" tmp-rel)
    home-rel (encode-rel "-" home-rel)
    (string "--" (->> (string/triml cwd "/") (string/replace-all "/" "-") (string/replace-all "\\" "-")
                      (string/replace-all ":" "-")) "--")))

# The directory new sessions of dirs' working directory go to (agent/config.janet data-dirs).
(defn session-dir [dirs]
  (or (dirs :session-dir-override)
      (string (dirs :sessions-root) "/" (session-dir-name (dirs :cwd) :home (dirs :home) :tmp (dirs :tmp)))))

(defn- mkdirs [dir]
  (unless (os/stat dir)
    (def parent (string/slice dir 0 (or (last (string/find-all "/" dir)) 0)))
    (unless (empty? parent) (mkdirs parent))
    (os/mkdir dir)))

# --- spills (OMP's ArtifactManager, session/artifacts.ts) ------------------------------
# Tool output saved past what the model was shown. Spill N is the file N.log in the
# session's local:// root, <session>/local beside <session>.jsonl, made on the first save;
# a new id follows the highest one there. The model reads it back as local://N.log
# (agent/coding-tools.janet); the worker reaches it only through the hosted operations
# spill-save and spill-read (spill-handlers), which touch nothing but that directory.
# A fork copies the spills its history names (fork-session); a delete removes them.

(defn spill-root "The local:// root of the session file at path; nil without one." [path]
  (when (and path (string/has-suffix? ".jsonl" path)) (string (string/slice path 0 -7) "/local")))

# The most a save holds: bash's native capture (capabilities.odin MAX_CAP_OUTPUT, 256 KB)
# with its cut marker.
(def spill-max-bytes (+ (* 256 1024) 1024))
# Ids as OMP spells them, without leading zeros; at most 9 digits.
(def- id-peg ~(/ (<- (+ "0" (* (range "19") (between 0 8 :d)))) ,scan-number))
(def- spill-id (peg/compile ~(* ,id-peg -1)))
(def- spill-name (peg/compile ~(* ,id-peg ".log" -1)))
(def- max-spill-id 999999999)

# Whether root and the session directory above it are plain directories (never symlinks:
# a command could swap one for a link out of the directory); with create, makes them.
(defn- spill-dirs? [root create]
  (def session-dir (string/slice root 0 (last (string/find-all "/" root))))
  (var ready true)
  (each dir [session-dir root]
    (case (os/lstat dir :mode)
      :directory nil
      nil (if create
            (do (mkdirs (string/slice dir 0 (last (string/find-all "/" dir)))) (os/mkdir dir))
            (set ready false))
      (errorf "spill directory %s is not a plain directory" dir)))
  ready)

(defn- spill-ids [root] (mapcat |(or (peg/match spill-name $) []) (os/dir root)))

# A new file at path holding text; false when something is there already. Failures name
# their stage as OMP's artifact errors do: open (claiming the file) or write.
(defn- write-new [path text]
  (when (try (do (:close (os/open path :wce)) true)
          ([err] (if (os/lstat path) false (errorf "artifact open failed: %s" err))))
    (try (native/write-atomic path text) ([err] (errorf "artifact write failed: %s" err)))
    true))

(defn spill-save
  "Saves text as the next spill under root; returns its id. Each id's file is claimed
  exclusively first, so a spill is never overwritten."
  [root text]
  (unless (bytes? text) (error "spill-save: no text"))
  (when (> (length text) spill-max-bytes) (errorf "spill-save: over %d bytes" spill-max-bytes))
  (try (spill-dirs? root true) ([err] (errorf "artifact open failed: %s" err)))
  (var id (+ 1 (max -1 ;(spill-ids root))))
  (while (not (do (when (> id max-spill-id) (error "artifact open failed: no spill ids left"))
                (write-new (string root "/" id ".log") text)))
    (++ id))
  (string id))

(defn spill-read "The text of spill id under root." [root id]
  (def [n] (or (peg/match spill-id (or id "")) (errorf "not a spill id: %s" (or id ""))))
  (def path (string root "/" n ".log"))
  (unless (and (spill-dirs? root false) (= :file (os/lstat path :mode)))
    (errorf "Local file not found: local://%d.log" n))
  (slurp path))

(defn spill-handlers
  "The hosted spill operations over root: spill-save (text -> id), where the session may
  run bash, and spill-read (id -> text), where it may read."
  [root access]
  (def handlers @{})
  (when (= :shell access) (put handlers "spill-save" (fn [[text] _] (spill-save root text))))
  (when (index-of access [:read :write :shell]) (put handlers "spill-read" (fn [[id] _] (spill-read root id))))
  handlers)

# Copies the spills of the session file from into the session file to's root (OMP's
# copySessionArtifacts), never overwriting one there.
(defn copy-spills [from to]
  (def source (spill-root from))
  (def dest (spill-root to))
  (when (and source dest (not= source dest) (try (spill-dirs? source false) ([_] false)))
    (spill-dirs? dest true)
    (each id (spill-ids source)
      (def path (string source "/" id ".log"))
      (when (= :file (os/lstat path :mode)) (write-new (string dest "/" id ".log") (slurp path))))))

# Removes the session file's own directory <session> (its spills), as OMP's delete does;
# a symlink is removed, never followed.
(defn remove-session-dir [path]
  (defn remove [p]
    (when (= :directory (os/lstat p :mode))
      (each name (os/dir p) (remove (string p "/" name)))
      (os/rmdir p))
    (when (os/lstat p) (os/rm p)))
  (when (string/has-suffix? ".jsonl" path) (remove (string/slice path 0 -7))))

# --- reading -------------------------------------------------------------------------

(defn- title-slot? [v]
  (and (dictionary? v) (= "title" (v :type)) (= 1 (v :v)) (string? (v :title))
       (string? (v :updatedAt)) (string? (v :pad))))

(defn- migrate [header entries]
  (def version (or (header :version) 1))
  (def unindexed (and (not (empty? entries)) (all |(not (and (string? ($ :id)) (not (empty? ($ :id))))) entries)))
  (when (and (>= version session-version) (not unindexed)) (break false))
  (when (or (< version 2) unindexed)
    # v1 -> v2: ids and a parent chain in file order; compactions name their first kept
    # entry by id instead of by index.
    (def ids @{})
    (var previous nil)
    (each e entries
      (def id (new-entry-id ids))
      (put ids id true)
      (put e :id id)
      (put e :parentId previous)
      (set previous id))
    (each e entries
      (when (and (= "compaction" (e :type)) (number? (e :firstKeptEntryIndex)))
        # The index counts the header as entry 0.
        (def target (get entries (- (e :firstKeptEntryIndex) 1)))
        (when target (put e :firstKeptEntryId (target :id)))
        (put e :firstKeptEntryIndex nil))))
  # v2 -> v3: the hookMessage role is now custom.
  (when (< version 3)
    (each e entries
      (when (and (= "message" (e :type)) (= "hookMessage" (get-in e [:message :role])))
        (put (e :message) :role "custom"))))
  (put header :version session-version)
  true)

# A session file as data: @{:path :header :title :entries [..] :by-id {..} :malformed n
# :migrated bool :size bytes}. Errors when the file has no session header.
(defn read-session [path]
  (def text (string (slurp path)))
  (def lines (string/split "\n" text))
  (def session @{:path path :malformed 0 :migrated false :size (length text) :entries @[] :by-id @{}})
  (var start 0)
  (when (> (length lines) 1)
    (def first-value (try (json-decode (lines 0)) ([_] nil)))
    (when (title-slot? first-value)
      (put session :title-slot first-value)
      (set start 1)))
  (def records @[])
  (for i start (length lines)
    (def line (lines i))
    (unless (empty? (string/trim line))
      (def value (try (json-decode line) ([_] nil)))
      (if (and (dictionary? value) (string? (value :type)))
        (do
          # JSON null decodes to an absent key; a cleared active leaf must stay null.
          (when (string/find "\"activeLeafId\":null" line) (put value :omp/cleared-leaf true))
          (array/push records value))
        (put session :malformed (+ 1 (session :malformed))))))
  (def header (first records))
  (unless (and header (= "session" (header :type)) (string? (header :id)))
    (error (string path " is not an OMP session file (no session header)")))
  (when-let [slot (session :title-slot)]
    (put header :title (unless (empty? (slot :title)) (slot :title)))
    (put header :titleSource (slot :source)))
  (def entries (filter |(not= "session" ($ :type)) (array/slice records 1)))
  # Without a title slot the newest title_change names the session.
  (unless (session :title-slot)
    (when-let [change (find |(and (= "title_change" ($ :type)) (string? ($ :title))) (reverse entries))]
      (put header :title (change :title))
      (put header :titleSource (change :source))))
  (put session :migrated (migrate header entries))
  (put session :header header)
  (put session :entries entries)
  (each e entries (when (string? (e :id)) (put (session :by-id) (e :id) e)))
  session)

# The active leaf (resolveSessionLeafId): the last entry, or the leaf it recorded.
(defn session-leaf-id [session]
  (def entries (session :entries))
  (def last-entry (last entries))
  (when last-entry
    (defn leaf-of [e] (cond (e :omp/cleared-leaf) nil (has-key? e :activeLeafId) (e :activeLeafId) (e :id)))
    (def leaf (leaf-of last-entry))
    (cond
      (nil? leaf) nil
      (or (= leaf (last-entry :id)) (get-in session [:by-id leaf])) leaf
      (do
        (var found nil)
        (loop [e :in (reverse entries) :until found]
          (when (= (leaf-of e) (e :id)) (set found (e :id))))
        found))))

# The entries from the root to the leaf (a parent cycle ends the walk).
(defn session-branch [session &opt leaf]
  (def path @[])
  (def seen @{})
  (var at (get-in session [:by-id (if (nil? leaf) (session-leaf-id session) leaf)]))
  (while (and at (not (seen (at :id))))
    (put seen (at :id) true)
    (array/push path at)
    (set at (when (at :parentId) (get-in session [:by-id (at :parentId)]))))
  (reverse path))

# --- context rebuild (buildBranchContext, model context) -----------------------------

(def- context-only-custom-types ["prewalk-plan" "vibe-mode-context" "plan-mode-context"])

(defn- gap [report what &opt n]
  (put (report :gaps) what (+ (get-in report [:gaps what] 0) (or n 1))))

(defn- custom-message [e]
  @{:role "custom" :customType (e :customType) :content (e :content) :display (e :display)
    :details (e :details) :excludeFromContext (e :excludeFromContext) :timestamp (e :timestamp)})

# The OMP-level messages of a branch, each [entry-id message], plus the session state the
# branch sets: {:items :models :thinking-level :mode :report}.
(defn branch-messages [path report]
  (var thinking "off")
  (var thinking-set false)
  (def models @{})
  (var has-default false)
  (var compaction nil)
  (var mode "none")
  (each e path
    (case (e :type)
      "thinking_level_change" (do (set thinking (or (e :thinkingLevel) "off")) (set thinking-set true))
      "model_change" (when (e :model)
                       (def role (or (e :role) "default"))
                       (put models role (e :model))
                       (when (= role "default") (set has-default true)))
      "message" (when (and (= "assistant" (get-in e [:message :role])) (not has-default)
                           (not= "<synthetic>" (get-in e [:message :model])))
                  (put models "default" (string (get-in e [:message :provider]) "/" (get-in e [:message :model]))))
      "compaction" (set compaction e)
      "mode_change" (set mode (if (= "plan_paused" (e :mode)) "none" (e :mode)))
      "custom" (when (= "shake-delta-v1" (e :customType))
                 (gap report "shake rewrites (/shake) are not projected; the original entries are used"))))
  (def reset-at (or (find-index |(= "reset_boundary" ($ :type)) (reverse path)) -1))
  (def reset-at (if (= reset-at -1) -1 (- (length path) 1 reset-at)))
  (def items @[])
  (def rewind-summaries @{})
  (for i 1 (length path)
    (def e (path i))
    (when (and (= "custom_message" (e :type)) (= "rewind-report" (e :customType))
               (= "branch_summary" ((path (- i 1)) :type)))
      (put rewind-summaries ((path (- i 1)) :id) true)))
  (defn append [e]
    (case (e :type)
      "message" (unless (get-in e [:message :retryRecovery]) (array/push items [(e :id) (e :message)]))
      "custom_message" (unless (has-value? context-only-custom-types (e :customType))
                         (array/push items [(e :id) (custom-message e)]))
      "branch_summary" (when (and (string? (e :summary)) (not (empty? (e :summary))) (not (rewind-summaries (e :id))))
                         (array/push items [(e :id) @{:role "branchSummary" :summary (e :summary) :fromId (e :fromId)
                                                      :timestamp (e :timestamp)}]))
      "custom" (when (= "experimental_context_notes" (e :customType))
                 (gap report "context notes (the notebook) are not projected"))))
  (def compaction-at (when compaction (find-index |(= (compaction :id) ($ :id)) path)))
  (def kept-tail @{})
  (cond
    (and (>= reset-at 0) (> reset-at (or compaction-at -1)))
    (for i (+ reset-at 1) (length path) (append (path i)))
    compaction
    (do
      (when (get compaction :preserveData)
        (gap report "provider-native compaction replay (OpenAI/Anthropic remote payloads, snapcompact frames) is not used; its text summary is"))
      (def first-kept (find-index |(= (compaction :firstKeptEntryId) ($ :id)) (array/slice path 0 compaction-at)))
      (array/push items [(compaction :id) @{:role "compactionSummary" :summary (or (compaction :summary) "")
                                            :method (compaction :method) :timestamp (compaction :timestamp)
                                            :details (compaction :details)}])
      (def tail-from (length items))
      (for i (or first-kept compaction-at) compaction-at (append (path i)))
      # The kept tail predates the compaction: its usage is no anchor for the next one.
      (for k tail-from (length items) (put kept-tail ((items k) 0) true))
      (for i (+ compaction-at 1) (length path) (append (path i))))
    (each e path (append e)))
  # Tool calls without a result on this branch are dropped from their turn; a rewritten
  # turn loses redacted thinking and thinking signatures, and an emptied turn goes.
  (def answered @{})
  (each [_ m] items (when (= "toolResult" (m :role)) (put answered (m :toolCallId) true)))
  (var i (- (length items) 1))
  (while (>= i 0)
    (def [id m] (items i))
    (when (= "assistant" (m :role))
      (def content (or (m :content) []))
      (def dangling (count |(and (= "toolCall" ($ :type)) (not (answered ($ :id)))) content))
      (when (pos? dangling)
        (gap report "tool calls without a result on the branch (dropped, as OMP does)" dangling)
        (def kept (seq [b :in content
                        :when (not (or (and (= "toolCall" (b :type)) (not (answered (b :id))))
                                       (= "redactedThinking" (b :type))))]
                    (if (and (= "thinking" (b :type)) (b :thinkingSignature))
                      (put (merge b {}) :thinkingSignature nil) b)))
        (if (empty? kept)
          (array/remove items i)
          (put items i [id (merge m {:content kept})]))))
    (-- i))
  # Errored and aborted turns are not replayed, nor the results of their calls (unless the
  # interrupted-thinking marker follows).
  (set i (- (length items) 1))
  (while (>= i 0)
    (def [_ m] (items i))
    (when (and (= "assistant" (m :role)) (has-value? ["aborted" "error"] (m :stopReason))
               (not (let [next (get items (+ i 1))]
                      (and next (= "custom" ((next 1) :role)) (= "interrupted-thinking" ((next 1) :customType))))))
      (gap report "errored or aborted assistant turns (not replayed, as OMP does)")
      (def calls (seq [b :in (or (m :content) []) :when (= "toolCall" (b :type))] (b :id)))
      (array/remove items i)
      (var j (- (length items) 1))
      (while (>= j i)
        (def [_ r] (items j))
        (when (and (= "toolResult" (r :role)) (has-value? calls (r :toolCallId))) (array/remove items j))
        (-- j)))
    (-- i))
  @{:items items :models models :thinking-level thinking :thinking-set thinking-set :mode mode :report report
    :kept-tail kept-tail})

# --- OMP messages -> this runtime's messages (agent/model.janet) ---------------------

(def- branch-summary-template ["Branch-return summary:\n\n<summary>\n" "\n</summary>"])
(def- compaction-summary-template
  ["Prior model work/tool state available.\nMUST build on prior work; NEVER duplicate prior work.\n\n<summary>\n"
   "\n</summary>"])
(def- handoff-summary-template
  [(string "Context replaced. The <handoff> below is a handoff document a prior instance of you wrote from the full conversation. It is your own working memory, not user input.\n"
           "- First person inside it refers to you (the prior instance).\n"
           "- \"Next Steps\" is your own resumed plan; re-check it against the latest user message before acting.\n"
           "- The handoff already exists and is complete: NEVER write another handoff document unless the user explicitly asks.\n"
           "MUST build on prior work; NEVER duplicate prior work.\n\n<handoff>\n")
   "\n</handoff>"])

# The user message a compaction summary becomes (compaction-summary-context.md, or
# handoff-summary-context.md for method "handoff").
(defn compaction-summary-message [summary &opt method]
  {:role :user :content [{:type :text :text (string ;(interpose summary (if (= "handoff" method) handoff-summary-template
                                                                          compaction-summary-template)))}]})

(def- blob-ref-peg (peg/compile ~(* "blob:sha256:" (<- (repeat 64 (+ (range "09") (range "af")))) -1)))

# Image data as base64: inline, or read from the blob store for a blob:sha256: reference.
(defn- image-data [data blobs-dir report]
  (if-let [[hash] (and (string? data) (peg/match blob-ref-peg data))]
    (let [bytes (when blobs-dir (try (slurp (string blobs-dir "/" hash)) ([_] nil)))]
      (if bytes (base64-encode bytes) (do (gap report "images whose blob is missing (left out)") nil)))
    data))


(defn- content-blocks [content opts report what]
  (if (string? content)
    [(text-content content)]
    (tuple/slice (seq [b :in (if (indexed? content) content [])
          :let [block (case (get b :type)
                        "text" (when (string? (b :text)) (text-content (b :text)))
                        "image" (when-let [data (image-data (b :data) (opts :blobs-dir) report)]
                                  {:type :image :mime (or (b :mimeType) "image/png") :data data})
                        (do (gap report (string what " content blocks of type " (string/format "%j" (get b :type))
                                                " (not supported)")) nil))]
          :when block]
      block))))

(defn- assistant-content [m report]
  (tuple/slice (seq [b :in (or (m :content) [])
        :let [block
              (case (b :type)
                "text" (when (string? (b :text))
                         (merge (text-content (b :text)) (if (string? (b :textSignature)) {:signature (b :textSignature)} {})))
                "thinking" (merge {:type :thinking :text (or (b :thinking) "")}
                                  (if (string? (b :thinkingSignature)) {:signature (b :thinkingSignature)} {}))
                "redactedThinking" {:type :thinking :text "" :signature (or (b :data) "") :redacted true}
                "toolCall" (merge {:type :tool-call :id (b :id) :name (b :name)
                                   :arguments (if (dictionary? (b :arguments)) (b :arguments) @{})}
                                  (if (string? (b :thoughtSignature)) {:signature (b :thoughtSignature)} {}))
                (do (gap report (string "assistant content blocks of type " (string/format "%j" (b :type))
                                        " (not supported)")) nil))]
        :when block]
    (if (table? block) (table/to-struct block) block))))

(def- stop-reasons {"stop" :stop "length" :length "toolUse" :tool-use "error" :error "aborted" :aborted})

(defn- usage-from [u]
  (when (dictionary? u)
    (def out (usage :input (or (u :input) 0) :output (or (u :output) 0) :cache-read (or (u :cacheRead) 0)
                    :cache-write (or (u :cacheWrite) 0) :reasoning (or (u :reasoningTokens) 0)))
    (when-let [c (u :cost)]
      (when (dictionary? c)
        (put out :cost @{:input (or (c :input) 0) :output (or (c :output) 0) :cache-read (or (c :cacheRead) 0)
                         :cache-write (or (c :cacheWrite) 0) :total (or (c :total) 0)})))
    out))

(defn- fenced-output [output]
  (if (and (string? output) (not (empty? output))) (string "```\n" output "\n```") "(no output)"))

# One OMP message as zero or more [message meta] of this runtime (convertToLlm; the
# developer role, which this vocabulary lacks, is sent as user text).
(defn- convert-message [m opts report]
  (defn user [blocks] (if (empty? blocks) [] [[{:role :user :content blocks}
                                                (when (number? (m :timestamp)) {:timestamp (m :timestamp)})]]))
  (case (m :role)
    "user" (user (content-blocks (m :content) opts report "user"))
    "developer" (user (content-blocks (m :content) opts report "developer"))
    "assistant"
    (let [content (assistant-content m report)]
      (if (empty? content) []
        [[{:role :assistant :content content}
          {:usage (usage-from (m :usage)) :stop (get stop-reasons (m :stopReason) :stop) :model (m :model)
           :provider (m :provider) :api (m :api) :response-id (m :responseId) :request-id (m :requestId)}]]))
    "toolResult" [[(merge {:role :tool-result :id (string (m :toolCallId)) :name (string (or (m :toolName) ""))
                           :content (content-blocks (m :content) opts report "tool result")}
                          (if (m :isError) {:error true} {}) (if (m :useless) {:useless true} {}))
                   nil]]
    "custom" (if (m :excludeFromContext) [] (user (content-blocks (m :content) opts report "custom message")))
    "hookMessage" (user (content-blocks (m :content) opts report "custom message"))
    "branchSummary" (user [(text-content (string ;(interpose (m :summary) branch-summary-template)))])
    "compactionSummary"
    [[(compaction-summary-message (m :summary) (m :method))
      {:compaction-summary {:summary (m :summary) :details (m :details) :method (m :method)}}]]
    "bashExecution"
    (if (m :excludeFromContext) []
      (do
        (when (m :meta) (gap report "bash output notices (truncation, limits) are not rendered"))
        (user [(text-content (string "Ran `" (m :command) "`\n" (fenced-output (m :output))
                                   (cond (m :cancelled) "\n\n(command cancelled)"
                                         (and (number? (m :exitCode)) (not= 0 (m :exitCode)))
                                         (string "\n\n[exit code " (m :exitCode) "]")
                                         "")))])))
    "pythonExecution"
    (if (m :excludeFromContext) []
      (user [(text-content (string "Ran Python:\n```python\n" (m :code) "\n```\n"
                                 (if (and (string? (m :output)) (not (empty? (m :output))))
                                   (string "Output:\n```\n" (m :output) "\n```") "(no output)")
                                 (cond (m :cancelled) "\n\n(execution cancelled)"
                                       (and (number? (m :exitCode)) (not= 0 (m :exitCode)))
                                       (string "\n\nExecution failed with code " (m :exitCode))
                                       "")))]))
    "fileMention"
    (let [files (or (m :files) [])
          wrap |(string "<file path=\"" ($ :path) "\">" (if ($ :content) (string "\n" ($ :content) "\n") "\n") "</file>")
          texts (filter |(not (or ($ :image) ($ :audio) ($ :video))) files)
          media (filter |(or ($ :image) ($ :audio) ($ :video)) files)]
      (unless (empty? media) (gap report "file mentions of images, audio or video (only their text is kept)"))
      (user (if (empty? texts) [] [(text-content (string/join (map wrap texts) "\n"))])))
    (do (gap report (string "messages of role " (string/format "%j" (m :role)) " (not supported)")) [])))

# The model context of a session's active branch (or of leaf) in this runtime's messages:
# @{:entries [{:entry omp-id :message m :meta meta}] :models :thinking-level :mode :gaps}.
(defn session-context [session &named leaf blobs-dir]
  (def report @{:gaps @{}})
  (def branch (branch-messages (session-branch session leaf) report))
  (def entries @[])
  (each [id m] (branch :items)
    (each [message meta] (convert-message m {:blobs-dir blobs-dir} report)
      (def meta (if (get-in branch [:kept-tail id]) (merge (or meta {}) {:compacted-tail true}) meta))
      (if (try (do (contract-decode (get message-contracts (message :role)) message) true) ([_] false))
        (array/push entries {:entry id :message message :meta (merge (or meta {}) {:entry id})})
        (gap report "messages that do not fit this runtime's message shape"))))
  @{:entries entries :models (branch :models) :thinking-level (branch :thinking-level) :mode (branch :mode)
    :thinking-set (branch :thinking-set) :gaps (report :gaps)})

# --- this runtime's messages -> OMP ---------------------------------------------------

(def protocol-api-names
  {:openai-chat "openai-completions" :openai-responses "openai-responses"
   :anthropic-messages "anthropic-messages" :gemini "google-generative-ai"})

(def- stop-names {:stop "stop" :length "length" :tool-use "toolUse" :error "error" :aborted "aborted"})

(defn- session-blocks [blocks]
  (seq [b :in blocks]
    (case (b :type)
      :text {:type "text" :text (b :text)}
      :image {:type "image" :data (b :data) :mimeType (b :mime)})))

(defn- session-usage [u]
  (def u (or u (usage)))
  (def c (or (u :cost) {}))
  {:input (or (u :input) 0) :output (or (u :output) 0) :cacheRead (or (u :cache-read) 0)
   :cacheWrite (or (u :cache-write) 0) :totalTokens (or (u :total) 0)
   :cost {:input (or (c :input) 0) :output (or (c :output) 0) :cacheRead (or (c :cache-read) 0)
          :cacheWrite (or (c :cache-write) 0) :total (or (c :total) 0)}})

# A message of this runtime as OMP's AgentMessage. meta: {:usage :stop :model} from the
# loop; model: {:provider :api :model} defaults for assistant turns.
(defn session-message [message &opt meta model ms]
  (def meta (or meta {}))
  (def model (or model {}))
  (def ms (or ms (meta :timestamp) (now-ms)))
  (case (message :role)
    :user (let [content (message :content)]
            {:role "user"
             :content (if (and (one? (length content)) (= :text ((first content) :type)))
                        ((first content) :text)
                        (session-blocks content))
             :timestamp ms})
    :assistant
    {:role "assistant"
     :content (seq [b :in (message :content)]
                (case (b :type)
                  :text (merge {:type "text" :text (b :text)} (if (b :signature) {:textSignature (b :signature)} {}))
                  :thinking (if (b :redacted)
                              {:type "redactedThinking" :data (or (b :signature) "")}
                              (merge {:type "thinking" :thinking (b :text)}
                                     (if (b :signature) {:thinkingSignature (b :signature)} {})))
                  :tool-call (merge {:type "toolCall" :id (b :id) :name (b :name) :arguments (b :arguments)}
                                    (if (b :signature) {:thoughtSignature (b :signature)} {}))))
     :api (let [api (or (meta :api) (model :api) "unknown")] (string (get protocol-api-names api api)))
     :provider (string (or (meta :provider) (model :provider) "unknown"))
     :model (string (or (meta :model) (model :model) "unknown"))
     :usage (session-usage (meta :usage))
     :stopReason (get stop-names (meta :stop) "stop")
     :errorMessage (meta :error-message)
     :responseId (meta :response-id)
     :requestId (meta :request-id)
     :timestamp ms}
    :tool-result {:role "toolResult" :toolCallId (message :id) :toolName (message :name)
                  :content (session-blocks (message :content)) :isError (truthy? (message :error))
                  :useless (when (message :useless) true) :timestamp ms}))

# --- writing -------------------------------------------------------------------------

(defn- header-line [header]
  (string (ordered-json "type" "session" "version" (header :version) "id" (header :id) "title" (header :title)
                        "titleSource" (header :titleSource) "timestamp" (header :timestamp) "cwd" (header :cwd)
                        "parentSession" (header :parentSession) "forkTrigger" (header :forkTrigger))
          "\n"))

(def- entry-head-keys [:type :id :parentId :timestamp])
# Fields in the order OMP's constructors write them (JSON.stringify keeps insertion
# order); other fields follow sorted.
(def- entry-field-order
  {"compaction" [:summary :shortSummary :firstKeptEntryId :tokensBefore :tokensAfter :method :details]})

# One entry as OMP writes it: type, id, parentId (null at the root), timestamp, then the
# entry's own fields.
(defn entry-line [entry]
  (def ordered (filter |(has-key? entry $) (get entry-field-order (entry :type) [])))
  (def rest [;ordered ;(sort (filter |(not (or (has-value? entry-head-keys $) (has-value? ordered $) (= :omp/cleared-leaf $)))
                                     (keys entry)))])
  (string (ordered-json "type" (entry :type) "id" (entry :id) "parentId" (if (nil? (entry :parentId)) :null (entry :parentId))
                        "timestamp" (entry :timestamp)
                        ;(mapcat |[(string $) (entry $)] rest))
          "\n"))

# A writer appends entries under the current leaf. For a new session (or one continued
# from a migrated file) the title slot, header and copied entries are written with the
# first entry, so a session nobody wrote to leaves no file.
(defn new-session-writer [dir cwd &named parent copy-entries leaf title title-source]
  (def ms (now-ms))
  (def iso (iso-time ms))
  (def id (new-session-id ms))
  (def header @{:type "session" :version session-version :id id :timestamp iso :cwd cwd
                :title title :titleSource (when title title-source)})
  (when parent (put header :parentSession parent) (put header :forkTrigger "fork"))
  (def taken @{})
  (each e (or copy-entries []) (put taken (e :id) true))
  @{:path (string dir "/" (file-safe iso) "_" id ".jsonl") :dir dir :header header :ids taken
    :leaf leaf :pending (string (title-slot iso title (when title title-source)) (header-line header)
                                ;(map entry-line (or copy-entries [])))
    :size nil})

(defn session-writer [session]
  (def taken @{})
  (each e (session :entries) (put taken (e :id) true))
  @{:path (session :path) :header (session :header) :ids taken :leaf (session-leaf-id session)
    :size (session :size)})

# Appends one entry (fields beyond type/id/parentId/timestamp) under the leaf; the new
# entry becomes the leaf. Refuses when the file changed since it was read or last written
# (another omp process writes it): OMP then continues in a new file too.
(defn session-append [writer type fields &opt ms]
  (def id (new-entry-id (writer :ids)))
  (def entry (merge fields {:type type :id id :parentId (writer :leaf) :timestamp (iso-time ms)}))
  (def line (entry-line entry))
  (def path (writer :path))
  (if-let [pending (writer :pending)]
    (do
      (assert (not (os/stat path)) (string "session file already exists: " path))
      (mkdirs (writer :dir))
      (native/append path (string pending line))
      (put writer :pending nil)
      (put writer :size (+ (length pending) (length line))))
    (do
      (assert (= (writer :size) (os/stat path :size))
              (string "the OMP session " path " changed on disk (another omp process writes it); reopen it"))
      (native/append path line)
      (put writer :size (+ (writer :size) (length line)))))
  (put (writer :ids) id true)
  (put writer :leaf id)
  entry)

# Writes a new writer's title slot and header (and copied entries) now, without an entry.
(defn writer-flush [writer]
  (when-let [pending (writer :pending)]
    (assert (not (os/stat (writer :path))) (string "session file already exists: " (writer :path)))
    (mkdirs (writer :dir))
    (native/append (writer :path) pending)
    (put writer :pending nil)
    (put writer :size (length pending)))
  writer)

(def leaf-custom-type "omp-native/leaf")

# Moves the writer's leaf to leaf (an entry id, or nil for before the root) as OMP's
# branch()/resetLeaf() do, so the next append starts a branch there. The move is made
# durable at once with an off-branch marker under the leaf that records it as activeLeafId
# (resolveSessionLeafId replays it), as OMP's off-branch entries record the leaf they left.
(defn move-leaf [writer leaf]
  (put writer :leaf leaf)
  (session-append writer "custom" {:customType leaf-custom-type :activeLeafId (if (nil? leaf) :null leaf)})
  (put writer :leaf leaf))

# Renames the session (setSessionName with source "user"): a title_change entry, then the
# fixed 256-byte title slot rewritten in place when the file starts with one (the file's
# size does not change, so appends continue). Returns true when the slot was rewritten.
(defn set-session-title [writer title &opt previous]
  (def entry (session-append writer "title_change" {:title title :previousTitle previous :source "user"}))
  (def path (writer :path))
  (def slot (title-slot (entry :timestamp) title "user"))
  (def head (with [f (file/open path :rb)] (file/read f title-slot-bytes)))
  (if (and head (= title-slot-bytes (length head)) (= title-slot-bytes (length slot))
           (= (- title-slot-bytes 1) (string/find "\n" head))
           (title-slot? (try (json-decode (string/slice head 0 (- title-slot-bytes 1))) ([_] nil))))
    (do
      (with [f (file/open path :r+b)]
        (file/seek f :set 0)
        (file/write f slot)
        (file/flush f))
      true)
    false))

# A new session file holding the path from the root to leaf (createBranchedSession with
# trigger "fork"): labels dropped, recorded leaves cleared, the header naming the source
# file as parentSession. Written at once; returns the writer.
(defn fork-session [session leaf dir cwd]
  (def path (session-branch session leaf))
  (def kept (seq [e :in path :when (not= "label" (e :type))]
              (if (or (has-key? e :activeLeafId) (e :omp/cleared-leaf))
                (let [copy (merge e {})] (put copy :activeLeafId nil) (put copy :omp/cleared-leaf nil) copy)
                e)))
  (def h (session :header))
  (def writer (new-session-writer dir cwd :parent (session :path) :copy-entries kept
                              :leaf (get (last kept) :id) :title (h :title) :title-source (h :titleSource)))
  (writer-flush writer)
  # The copied history names the source's spills (local://N.log); a failed copy does not
  # fail the fork (OMP logs it).
  (try (copy-spills (session :path) (writer :path)) ([_] nil))
  writer)

# The user messages of the whole tree in file order (OMP's /tree and /branch selectors):
# [{:id :parent :text :on-branch}].
(defn session-user-messages [session]
  (def branch (tabseq [e :in (session-branch session)] (e :id) true))
  (seq [e :in (session :entries)
        :when (and (= "message" (e :type)) (= "user" (get-in e [:message :role])))
        :let [c (get-in e [:message :content])
              text (if (string? c) c (string/join (seq [b :in (or c []) :when (= "text" (get b :type))] (b :text)) "\n"))]]
    {:id (e :id) :parent (e :parentId) :text text :on-branch (truthy? (branch (e :id)))}))

(defn- content-text [c]
  (if (bytes? c) c (string/join (seq [b :in (or c []) :when (and (dictionary? b) (= "text" (b :type)))] (b :text)))))

# Entry kinds OMP's tree selector hides in its default filter (tree-selector.tsx SETTINGS_ENTRIES).
(def- tree-settings-entries
  {"label" true "custom" true "model_change" true "model_usage" true "thinking_level_change" true
   "service_tier_change" true "model_preset" true "sampling_change" true "title_change" true
   "credential_pin" true "session_init" true "ttsr_injection" true "mode_change" true "reset_boundary" true})

# An entry's row text as OMP's tree selector words it (entryParts), on one line.
(defn- tree-entry-text [e]
  (def m (e :message))
  (defn one-line [s] (string/trim (string/replace-all "\t" " " (string/replace-all "\n" " " (or s "")))))
  (if (and (= "message" (e :type)) m)
    (case (m :role)
      "user" (string "user: " (one-line (content-text (m :content))))
      "developer" (string "developer: " (one-line (content-text (m :content))))
      "assistant" (let [t (one-line (content-text (m :content)))]
                    (string "assistant: " (cond (not (empty? t)) t (= "aborted" (m :stopReason)) "(aborted)"
                                                (m :errorMessage) (one-line (m :errorMessage)) "(no content)")))
      "toolResult" (string "[" (or (m :toolName) "tool") "]")
      "bashExecution" (string "[bash]: " (one-line (m :command)))
      (string "[" (m :role) "]"))
    (case (e :type)
      "compaction" (string "[compaction: " (math/round (/ (or (e :tokensBefore) 0) 1000)) "k tokens]")
      "branch_summary" (string "[branch summary]: " (one-line (e :summary)))
      "custom_message" (string "[" (e :customType) "]: " (one-line (content-text (e :content))))
      "label" (string "[label: " (or (e :label) "(cleared)") "]")
      (string "[" (string/replace-all "_" " " (e :type)) "]"))))

# The whole session tree as OMP's /tree selector lists it in its default filter, depth
# first in file order: [{:id :depth :text :user :on-branch :leaf}]. A line of entries
# stays at its depth; the branches of a fork go one deeper. Entries the filter hides
# (settings, empty assistant turns other than the leaf) pass their children up.
(defn session-tree-rows [session]
  (def by-id (session :by-id))
  (def children @{})
  (def roots @[])
  (each e (session :entries)
    (when (string? (e :id))
      (if (and (e :parentId) (by-id (e :parentId)))
        (array/push (or (children (e :parentId)) (let [a @[]] (put children (e :parentId) a) a)) e)
        (array/push roots e))))
  (def leaf (session-leaf-id session))
  (def branch (tabseq [e :in (session-branch session)] (e :id) true))
  (defn shown? [e]
    (def m (e :message))
    (cond
      (tree-settings-entries (e :type)) false
      (and m (= "assistant" (m :role)) (not= leaf (e :id))
           (empty? (string/trim (content-text (m :content))))
           (index-of (m :stopReason) [nil "stop" "toolUse"])) false
      true))
  # The shown entries under a list of entries, hidden ones replaced by theirs (iterative:
  # a long session nests thousands deep).
  (defn shown-under [entries]
    (def out @[])
    (def stack (reverse entries))
    (while (not (empty? stack))
      (def e (array/pop stack))
      (if (shown? e) (array/push out e) (array/concat stack (reverse (or (children (e :id)) [])))))
    out)
  (def rows @[])
  (def stack (map |[$ 0] (reverse (shown-under roots))))
  (while (not (empty? stack))
    (def [e depth] (array/pop stack))
    (def m (e :message))
    (array/push rows {:id (e :id) :depth depth :text (tree-entry-text e)
                      :user (and m (= "message" (e :type)) (= "user" (m :role)) (content-text (m :content)))
                      :on-branch (truthy? (branch (e :id))) :leaf (= leaf (e :id))})
    (def kids (shown-under (or (children (e :id)) [])))
    (def next-depth (if (> (length kids) 1) (+ depth 1) depth))
    (each k (reverse kids) (array/push stack [k next-depth])))
  rows)

# --- export: the active branch as one self-contained HTML page (OMP's /export) --------

(defn- html-escape [s]
  (->> (string s) (string/replace-all "&" "&amp;") (string/replace-all "<" "&lt;")
       (string/replace-all ">" "&gt;") (string/replace-all "\"" "&quot;")))

(def- export-css
  `body{font:14px/1.5 system-ui,sans-serif;max-width:60rem;margin:2rem auto;padding:0 1rem;background:#fff;color:#222}
@media(prefers-color-scheme:dark){body{background:#16181d;color:#ddd}.m{border-color:#333}pre{background:#0f1115}}
h1{font-size:1.3rem}.meta{color:#888;font-size:12px}.m{border-left:3px solid #ccc;margin:1rem 0;padding:.3rem .8rem}
.user{border-color:#febc38}.assistant{border-color:#4ca1ff}.tool{border-color:#89d281}.error{border-color:#ff5c61}
.note{border-color:#b281d6}.role{font-weight:600;font-size:12px;text-transform:uppercase;color:#888}
pre{white-space:pre-wrap;word-break:break-word;background:#f5f5f5;padding:.5rem;border-radius:4px}
.text{white-space:pre-wrap}details{color:#888}`)

# The page for a session's active branch: user, assistant (text, thinking, tool calls),
# tool results, bash runs, compaction and branch summaries and custom messages; every
# text escaped.
(defn session-html [session]
  (def h (session :header))
  (def out @"")
  (defn put-block [class role & parts]
    (buffer/push out "<div class=\"m " class "\"><div class=\"role\">" (html-escape role) "</div>" ;parts "</div>\n"))
  (defn text-div [t] (string "<div class=\"text\">" (html-escape t) "</div>"))
  (buffer/push out "<!doctype html>\n<html><head><meta charset=\"utf-8\"><title>"
               (html-escape (or (h :title) (h :id))) "</title><style>" export-css "</style></head><body>\n"
               "<h1>" (html-escape (or (h :title) "Session")) "</h1>\n<div class=\"meta\">session "
               (html-escape (h :id)) " · " (html-escape (or (h :cwd) "")) " · " (html-escape (or (h :timestamp) ""))
               "</div>\n")
  (each e (session-branch session)
    (def m (e :message))
    (if (and (= "message" (e :type)) m)
      (case (m :role)
        "user" (put-block "user" "user" (text-div (content-text (m :content))))
        "developer" (put-block "note" "developer" (text-div (content-text (m :content))))
        "assistant"
        (put-block (if (m :errorMessage) "assistant error" "assistant")
                   (string "assistant" (if (m :model) (string " · " (m :provider) "/" (m :model)) ""))
                   ;(seq [b :in (if (indexed? (m :content)) (m :content) []) :when (dictionary? b)]
                      (case (b :type)
                        "text" (text-div (b :text))
                        "thinking" (string "<details><summary>thinking</summary>" (text-div (b :thinking)) "</details>")
                        "toolCall" (string "<div>tool call <b>" (html-escape (b :name)) "</b></div><pre>"
                                           (html-escape (json-encode (or (b :arguments) {}))) "</pre>")
                        ""))
                   (if (m :errorMessage) (text-div (m :errorMessage)) ""))
        "toolResult" (put-block (if (m :isError) "tool error" "tool") (string "result · " (or (m :toolName) "tool"))
                                "<pre>" (html-escape (content-text (m :content))) "</pre>")
        "bashExecution" (put-block "tool" "bash" "<pre>$ " (html-escape (m :command)) "\n" (html-escape (or (m :output) "")) "</pre>")
        (put-block "note" (string (m :role)) (text-div (content-text (m :content)))))
      (case (e :type)
        "compaction" (put-block "note" (string "compaction · " (or (e :tokensBefore) 0) " tokens before") (text-div (e :summary)))
        "branch_summary" (put-block "note" "branch summary" (text-div (e :summary)))
        "custom_message" (put-block "note" (string (e :customType)) (text-div (content-text (e :content))))
        nil)))
  (buffer/push out "</body></html>\n")
  (string out))

# --- the runtime's context, persisted as the OMP session -----------------------------

(defn- context-backend [writer ctx-ids model]
  (def state @{:writer writer :ids ctx-ids :model model})
  (defn append [type fields] (session-append writer type fields))
  (defn model-change [meta]
    (def m (state :model))
    (def provider (or (meta :provider) (m :provider)))
    (def id (or (meta :model) (m :model)))
    (when (and provider id)
      (def name (string provider "/" id))
      (unless (= name (m :current))
        (append "model_change" {:model name})
        (put m :current name))))
  (put state :append
       (fn [record]
         (match (tuple ;record)
           [:entry id message meta]
           (do
             (when (= :assistant (message :role)) (model-change (or meta {})))
             (def entry (append "message" {:message (session-message message meta (state :model))}))
             (put ctx-ids id (entry :id)))
           [:hide id] (append "custom" {:customType context-custom-type :data {:hide (ctx-ids id)}})
           [:show id] (append "custom" {:customType context-custom-type :data {:show (ctx-ids id)}})
           [:todos list] (append "custom" {:customType todos-custom-type :data {:phases (get list :phases [])}})
           [:compaction first-kept _ fields]
           (append "compaction" (merge fields {:firstKeptEntryId (ctx-ids first-kept)})))))
  (put state :sync (fn [] (when (os/stat (writer :path)) (native/sync (writer :path)))))
  state)

# A context (agent/context.janet) whose durable history is an OMP session file.
#   path: an existing session to continue, or nil for a new session of dirs' cwd
#   dirs: agent/config.janet data-dirs (session directory and blob store)
#   model: {:provider :api :model} recorded on assistant turns that carry none
# The context holds the active branch's model context (compaction summaries, branch
# summaries and custom messages included) with each entry's OMP id in its meta (:entry);
# appends chain under the leaf. Evictions, restores and todos written by an earlier run are
# replayed. (ctx :omp) holds {:path :session-id :gaps :migrated-from}.
(defn open-session-context [path &named dirs model]
  (def dirs (or dirs (data-dirs)))
  (def model (merge (or model {}) @{}))
  (def ctx (new-context))
  (def ctx-ids @[])
  (var writer nil)
  (def info @{:gaps @{}})
  (if (and path (os/stat path))
    (let [session (read-session path)
          rebuilt (session-context session :blobs-dir (dirs :blobs-dir))]
      (put info :gaps (rebuilt :gaps))
      (when (pos? (session :malformed)) (put (info :gaps) "malformed lines (skipped)" (session :malformed)))
      (put model :current (get-in rebuilt [:models "default"]))
      # The branch's model and thinking level, restored when the session is reopened.
      (put info :models (rebuilt :models))
      (when (rebuilt :thinking-set) (put info :thinking-level (rebuilt :thinking-level)))
      (each item (rebuilt :entries)
        (array/push ctx-ids (item :entry))
        (array/push (ctx :history) {:id (length (ctx :history)) :message (item :message) :meta (item :meta)}))
      # Evictions, restores and the todo list, as recorded on this branch.
      (def position (tabseq [[i id] :pairs ctx-ids] id i))
      (each e (session-branch session)
        (def m (if (= "message" (e :type)) (or (e :message) {}) {}))
        (cond
          (and (= "custom" (e :type)) (= context-custom-type (e :customType)))
          (let [d (or (e :data) {})]
            (when-let [i (position (d :hide))] (put (ctx :hidden) i true))
            (when-let [i (position (d :show))] (put (ctx :hidden) i nil)))
          # OMP's own list snapshots (tools/todo.ts canonicalTodoPhases: user_todo_edit
          # entries and its todo tool's results) and this port's earlier record;
          # agent/todo.janet reads either shape.
          (and (= "custom" (e :type)) (index-of (e :customType) [todos-custom-type legacy-todos-custom-type]))
          (when (dictionary? (e :data)) (put ctx :todos (e :data)))
          (and (= "toolResult" (m :role)) (= "todo" (m :toolName)) (not (m :isError))
               (not= "view" (get-in m [:details :op])) (indexed? (get-in m [:details :phases])))
          (put ctx :todos {:phases (get-in m [:details :phases])})))
      (if (session :migrated)
        (do
          (set writer (new-session-writer (string/slice path 0 (last (string/find-all "/" path)))
                                      (or (get-in session [:header :cwd]) (dirs :cwd))
                                      :parent (get-in session [:header :id])
                                      :copy-entries (session :entries) :leaf (session-leaf-id session)))
          (try (copy-spills path (writer :path)) ([_] nil))
          (put info :migrated-from path))
        (set writer (session-writer session))))
    (set writer (if path
                  (merge (new-session-writer (string/slice path 0 (or (last (string/find-all "/" path)) 0)) (dirs :cwd))
                         {:path path})
                  (new-session-writer (session-dir dirs) (dirs :cwd)))))
  (put info :session-id (get-in writer [:header :id]))
  (put info :writer writer)
  (put ctx :omp info)
  (put ctx :backend (context-backend writer ctx-ids model))
  ctx)

(defn session-path-of [ctx] (get-in ctx [:omp :writer :path]))

# --- listing -------------------------------------------------------------------------

# The sessions of dirs' working directory, newest first: [{:path :id :timestamp :cwd :title}].
(defn list-sessions [dirs]
  (def dir (session-dir dirs))
  (def out @[])
  (each name (or (try (os/dir dir) ([_] nil)) [])
    (when (string/has-suffix? ".jsonl" name)
      (def path (string dir "/" name))
      (when-let [s (try (read-session path) ([_] nil))]
        (def h (s :header))
        (array/push out {:path path :id (h :id) :timestamp (h :timestamp) :cwd (h :cwd) :title (h :title)
                         :mtime (os/stat path :modified)}))))
  (sort-by |(- ($ :mtime)) out))

# The most recently written session of the working directory (omp -c), or nil.
(defn latest-session [dirs] (get (first (list-sessions dirs)) :path))

# The session of dirs' working directory whose id is id (or starts with it, as OMP's
# --resume matches), or a path to a session file itself; nil when there is none.
(defn find-session-file [dirs id]
  (cond
    (nil? id) nil
    (and (string/has-suffix? ".jsonl" id) (os/stat id)) id
    (let [rows (list-sessions dirs)]
      (get (or (find |(= id ($ :id)) rows)
               (let [hits (filter |(and ($ :id) (string/has-prefix? id ($ :id))) rows)]
                 (when (one? (length hits)) (first hits))))
           :path))))
