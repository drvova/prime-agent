# Import of a Rust prime-agent session into the port's durable context log
# (agent/context.janet). The Rust file (pa-types session.rs) is JSONL: a header line
# ({"type":"session","id","cwd","version"}) then tree entries sharing id/parentId. Every
# line is parsed as JSON data; nothing in the file is evaluated.
#
# The import keeps what the model saw on the session's active branch, as Rust rebuilds it
# (pa-core session/mod.rs build_session_context, session_engine/messages.rs convert_to_llm;
# pa-ai transform_messages.rs runs at each request, as replay-messages): the latest compaction's summary and the messages it kept,
# summaries, `!` commands and custom messages as user text, and user, assistant and tool
# messages with their replay signatures (thinking signatures, Responses text/reasoning
# items, Gemini thought signatures) verbatim and their source (provider, api, model). What it cannot carry over is listed in the
# report, never dropped silently: Chez kernel state, Scheme cell sources (kept as history,
# not re-run), settings rows, other branches, bookkeeping rows and malformed entries.

(def- compaction-prefix "[compaction-summary]\n\nThe conversation history before this point was compacted into the following summary.\nThe retained messages below are authoritative; this summary may lag behind them.\nBackground work may have progressed during compaction; treat resource statuses as last-observed and refresh them before relying on them.\n\n<summary>\n")
(def- branch-prefix "[branch-summary]\n\nThe following is a summary of a branch that this conversation came back from:\n\n<summary>\n")
(def- digest-prefix "[harness-digest]\n\nThe persistent memories produced across this session so far:\n\n<harness_state>\n")
(def- summary-suffix "\n</summary>")
(def- digest-suffix "\n</harness_state>")

# Custom messages Rust never shows the model (convert_to_llm), and those it shows only in
# their newest copy (build_session_context).
(def- bookkeeping-types
  ["session_slash_command" "session_slash_command_result" "compaction_outcome"
   "mcp_connection_outcome" "refinement_outcome" "provider_retry_outcome" "session_fault"
   "model_prompt_error"])
(def- newest-only-types ["harness_digest" "compaction_recent_files"])

(defn- text-block [text] {:type :text :text text})

# Rust's fenced block: a fence longer than any backtick run in the text.
(defn- fenced [text]
  (var longest 0)
  (var run 0)
  (each b text
    (if (= b (chr "`")) (do (++ run) (set longest (max longest run))) (set run 0)))
  (def fence (string/repeat "`" (max 3 (+ longest 1))))
  (string fence "\n" text "\n" fence))

(defn- bash-text [m]
  (def output (or (m :output) ""))
  (def out @"")
  (buffer/push out (if (empty? output) "(no output)" (fenced output)))
  (cond
    (m :cancelled) (buffer/push out "\n\n(command cancelled)")
    (and (number? (m :exitCode)) (not= 0 (m :exitCode)))
    (buffer/push out (string "\n\nCommand exited with code " (m :exitCode))))
  (when (m :truncated)
    (buffer/push out (if (m :fullOutputPath)
                       (string "\n\n[Output truncated. Full output: " (m :fullOutputPath) "]")
                       "\n\n[Output truncated.]")))
  (string "Ran `" (m :command) "`\n" out))

(def- stops {"stop" :stop "length" :length "toolUse" :tool-use "error" :error "aborted" :aborted})

(defn- usage-of [u]
  (when (dictionary? u)
    (usage :input (u :input) :output (u :output) :cache-read (u :cacheRead)
           :cache-write (u :cacheWrite))))

# The import's report: counts per kind of thing not carried over.
(defn- gap [report kind &opt n]
  (put (report :gaps) kind (+ (get-in report [:gaps kind] 0) (or n 1))))

(defn- user-blocks [report content]
  (if (string? content)
    [(text-block content)]
    (seq [b :in (if (indexed? content) content [])]
      (case (get b :type)
        "text" (text-block (string (b :text)))
        "image" {:type :image :mime (b :mimeType) :data (b :data)}
        # Rust sends a block of another shape as its JSON text (user_block_payload Opaque).
        (do (gap report "content blocks of an unknown shape (kept as their JSON text, as Rust sends them)")
          (text-block (json-encode b)))))))

(defn- assistant-block [report b]
  (def sign |(when (string? $) {:signature $}))
  (case (get b :type)
    "text" (merge {:type :text :text (b :text)} (or (sign (b :textSignature)) {}))
    "thinking" (merge {:type :thinking :text (or (b :thinking) "")} (or (sign (b :thinkingSignature)) {})
                      (if (b :redacted) {:redacted true} {}))
    "toolCall" (merge {:type :tool-call :id (or (b :id) "") :name (or (b :name) "") :arguments (b :arguments)}
                      (or (sign (b :thoughtSignature)) {}))
    (do (gap report (string "assistant content block " (string/format "%j" (get b :type)) " (not supported)")) nil)))

# A converted message passes the port's own contract and can be written to its log
# (JDN: an object key that is no valid keyword, e.g. one with spaces, cannot), or is
# reported and left out.
(defn- valid [report message what]
  (cond
    (not (try (do (contract-decode (get message-contracts (message :role)) message) true) ([_] false)))
    (do (gap report (string what " that does not fit the port's message shape")) nil)
    (not (try (string/format "%j" message) ([_] nil)))
    (do (gap report (string what " whose JSON keys the port's log cannot hold")) nil)
    message))

(defn- parse-lines [report text]
  (def lines (string/split "\n" text))
  (seq [[n line] :pairs lines
        :when (not (empty? (string/trim line)))
        :let [value (try (json-decode line) ([_] nil))]
        :when (or (dictionary? value)
                  (do (when (< n (- (length lines) 1)) (gap report "malformed lines (not JSON objects)"))
                    (when (= n (- (length lines) 1)) (gap report "torn final line"))
                    false))]
    value))

# The active branch: the parent chain of the last entry, root first. Version 1 files carry
# no ids; their entries form one chain in file order.
(defn- active-path [report entries]
  (def ids @{})
  (var previous nil)
  (def nodes
    (seq [[i e] :pairs entries]
      (def id (or (e :id) (string "line-" i)))
      (def parent (if (e :id) (e :parentId) previous))
      (set previous id)
      (put ids id i)
      [id parent e]))
  (def path @[])
  (def seen @{})
  (var at (when (not (empty? nodes)) (- (length nodes) 1)))
  (while (and at (not (seen at)))
    (put seen at true)
    (array/push path ((nodes at) 2))
    (set at (get ids ((nodes at) 1))))
  (def off (- (length nodes) (length path)))
  (when (pos? off) (gap report "entries on other branches (only the active branch is imported)" off))
  (reverse path))

# The rows the model saw, in order: as Rust's build_session_context and convert_to_llm.
# Only the newest harness digest and recent-files message count; a compaction's digest
# snapshot yields to a digest written after it and outranks one written before it.
(defn- context-rows [report path]
  (def compaction-at (find-index |(= "compaction" ($ :type)) (reverse path)))
  (def compaction-at (when compaction-at (- (length path) 1 compaction-at)))
  (def newest @{})
  (eachp [i e] path
    (when (and (= "custom_message" (e :type)) (has-value? newest-only-types (e :customType)))
      (put newest (e :customType) i)))
  (def digest-at (newest "harness_digest"))
  (def snapshot (when compaction-at (get (path compaction-at) :harnessDigest)))
  (when (and snapshot (or (nil? digest-at) (< digest-at compaction-at)))
    (put newest "harness_digest" -1))
  (def rows @[])
  (defn row [i]
    (def e (path i))
    (case (e :type)
      "message" (array/push rows (e :message))
      "custom_message"
      (if (and (has-value? newest-only-types (e :customType)) (not= i (newest (e :customType))))
        (gap report (string "superseded " (e :customType) " messages (Rust replays only the newest)"))
        (array/push rows {:role "custom" :customType (e :customType) :content (e :content)}))
      "branch_summary" (when (not (empty? (or (e :summary) "")))
                         (array/push rows {:role "branchSummary" :summary (e :summary)}))))
  (if compaction-at
    (let [c (path compaction-at)
          first-kept (find-index |(= (c :firstKeptEntryId) ($ :id)) (slice path 0 compaction-at))
          start (or first-kept compaction-at)]
      (array/push rows {:role "compactionSummary" :summary (or (c :summary) "") :native (c :native)
                        :harnessDigest (unless (and digest-at (> digest-at compaction-at)) snapshot)})
      (when (nil? first-kept) (gap report "compaction whose first kept entry is missing (nothing before it kept)"))
      (when (pos? start) (gap report "entries summarized by a compaction (replaced by its summary)" start))
      (for i start compaction-at (row i))
      (for i (+ compaction-at 1) (length path) (row i)))
    (for i 0 (length path) (row i)))
  rows)

(def- other-entry-kinds
  {"thinking_level_change" "thinking level changes (pass the port's options instead)"
   "service_tier_change" "service tier changes (not supported)"
   "model_change" "model changes (choose --provider/--model when resuming)"
   "label" "tree labels" "session_info" "session names" "session_state" "session state rows"
   "git_state" "git state rows" "tool_started" "tool trace rows (the results are imported)"
   "tool_progress" "tool trace rows (the results are imported)"
   "child_usage_attributed" "subagent usage rows"})

(defn- note-other-entries [report path]
  (each e path
    (def kind (e :type))
    (cond
      (index-of kind ["message" "custom_message" "branch_summary" "compaction" "session"]) nil
      (= kind "custom")
      (unless (= "session_todo_list" (e :customType))
        (gap report (string "custom rows " (string/format "%j" (e :customType)) " (Rust extension data)")))
      (gap report (get other-entry-kinds kind (string "unknown rows " (string/format "%j" kind)))))))

# Provenance: Rust's api names as the port's protocols (another api, one the port lacks,
# keeps its name and so never matches a target).
(def- protocol-of-api {"openai-completions" :openai-chat "openai-responses" :openai-responses
                       "anthropic-messages" :anthropic-messages "google-generative-ai" :gemini})

(def- id-peg (peg/compile ~(* (some (+ (range "az" "AZ" "09") (set "._-"))) -1)))

(defn- source-of [m]
  (def id |(when (and (string? $) (peg/match id-peg $)) $))
  {:provider (when-let [p (id (m :provider))] (keyword p))
   :api (when-let [a (id (m :api))] (get protocol-of-api a (keyword a)))
   :model (when (and (string? (m :model)) (not (empty? (m :model)))) (m :model))})

# Rows -> port messages, exactly as Rust stored them: errored and aborted turns (with
# their stop), unnamed tool calls, unanswered calls and orphan results are kept, and
# replay-messages (agent/model.janet) repairs them for each request as Rust's transform does.
(defn- convert [report rows]
  (def out @[])
  (defn user [blocks]
    (when-let [m (valid report {:role :user :content blocks} "a user message")]
      (array/push out [m nil])))
  (each m rows
    (case (m :role)
      "user" (user (user-blocks report (m :content)))
      "assistant"
      (do
        (when (m :toolCalls) (gap report "message-level toolCalls lists (a foreign shape Rust does not replay)"))
        (def stop (get stops (m :stopReason) :stop))
        (def content (filter truthy? (map |(assistant-block report $) (or (m :content) []))))
        (unless (empty? content)
          (when-let [msg (valid report (merge {:role :assistant :content content :stop stop} (source-of m))
                                "an assistant message")]
            (array/push out [msg {:imported "rust" :usage (usage-of (m :usage))}]))))
      "toolResult"
      (when-let [msg (valid report {:role :tool-result :id (or (m :toolCallId) "") :name (or (m :toolName) "")
                                    :content (user-blocks report (m :content)) :error (truthy? (m :isError))}
                            "a tool result")]
        (array/push out [msg nil]))
      "bashExecution"
      (if (m :excludeFromContext)
        (gap report "`!!` commands kept out of the model's context")
        (user [(text-block (bash-text m))]))
      "custom"
      (cond
        (has-value? bookkeeping-types (m :customType)) (gap report (string "bookkeeping messages " (m :customType)))
        (string/has-prefix? "ipython_state" (or (m :customType) ""))
        (gap report "Chez kernel state notices (the definitions they list do not exist in the port)")
        (user (user-blocks report (m :content))))
      "branchSummary" (user [(text-block (string branch-prefix (m :summary) summary-suffix))])
      "compactionSummary"
      (do
        (when (m :native) (gap report "provider-native compaction payloads (the text summary is used)"))
        (def digest (if (m :harnessDigest) (string digest-prefix (m :harnessDigest) digest-suffix "\n\n") ""))
        (user [(text-block (string digest compaction-prefix (m :summary) summary-suffix))]))
      (gap report (string "messages with role " (string/format "%j" (m :role))))))
  out)

# Where Rust keeps sessions (pa-core session/store): the agent dir, resolved once natively
# as Rust's get_agent_dir does (settings.odin: $PRIME_AGENT_CODING_AGENT_DIR with a leading
# ~/ expanded, else ~/.prime/agent), the directory the global settings come from; a caller
# may name another. The transcript store
# is its SQLite database, <agent dir>/agent.db (under $PRIME_AGENT_TRANSCRIPT_DB_DIR, Rust's
# test seam, <sha256 of the agent dir>.db), each transcript byte for byte under its locator,
# the canonical <sessions dir>/<file>.jsonl path. JSONL files it does not hold (sessions
# from before the database, or `"transcriptStore": "file"`) are read as files.
(defn- rust-agent-dir []
  (assert ((native/settings) :dir) "HOME or PRIME_AGENT_CODING_AGENT_DIR required"))

(defn- realpath [p] (try (os/realpath p) ([_] nil)))

(defn- rust-database [dir]
  (def isolated (os/getenv "PRIME_AGENT_TRANSCRIPT_DB_DIR"))
  (def db (if (and isolated (not (empty? isolated)))
            (string isolated "/" (native/sha256 (or (realpath dir) dir)) ".db")
            (string dir "/agent.db")))
  (when (= :file (os/stat db :mode)) db))

# The database's rows: transcripts arrived in schema 2 (pa-log schema.rs). Opened
# read-only (sqlite.odin), so a running Rust agent may go on writing it. Both tables must
# be tables (a view, whatever it computes, is not Rust's schema).
(defn- db-read [db sql & params]
  (def tables (native/sqlite-read db "SELECT name, type FROM sqlite_master WHERE name IN ('transcripts', 'transcript_lines') AND type IN ('table', 'view')"))
  (cond
    (not (find |(= "transcript_lines" ($ 0)) tables)) @[]
    (not (and (= 2 (length tables)) (all |(= "table" ($ 1)) tables)))
    (errorf "%s: transcripts and transcript_lines are not both tables; not Rust's schema" db)
    (native/sqlite-read db sql ;params)))

(defn- header-of [line]
  (def header (try (json-decode (or line "")) ([_] nil)))
  (when (and (dictionary? header) (= "session" (header :type)) (string? (header :id))) header))

(defn- source-of-header [header source]
  (merge source {:id (header :id) :cwd (if (string? (header :cwd)) (header :cwd) "")}))

# Every transcript the database holds, by its header line (pa-log transcripts.rs: line 0).
(defn- db-sessions [db]
  (seq [[locator line] :in (db-read db "SELECT t.locator, l.bytes FROM transcripts t JOIN transcript_lines l ON l.transcript = t.id AND l.seq = 0")
        :let [header (header-of line)] :when header]
    (source-of-header header {:db db :locator locator :label (string db " (" locator ")")})))

(defn- file-session [path]
  (when-let [header (with [f (file/open path :r)] (header-of (file/read f :line)))]
    (source-of-header header {:path path :label path})))

(defn- session-files [dir]
  (def out @[])
  (defn walk [d]
    (each name (or (try (os/dir d) ([_] nil)) [])
      (def p (string d "/" name))
      (case (os/lstat p :mode)
        :directory (walk p)
        :file (when (string/has-suffix? ".jsonl" name) (array/push out p)))))
  (walk dir)
  out)

# A locator as Rust's store keys it (session/store/sqlite.rs `key`): the canonical
# directory (absolute when it does not exist) joined with the file name.
(defn- locator-of [path]
  (def target (or (realpath path) path))
  (def cut (last (string/find-all "/" target)))
  (def [dir name] (if cut [(string/slice target 0 cut) (string/slice target (+ cut 1))] ["." target]))
  (def dir (or (realpath (if (empty? dir) "/" dir)) dir))
  (string (if (string/has-prefix? "/" dir) dir (string (os/cwd) "/" dir)) (if (= "/" dir) "" "/") name))

(defn- rust-sessions [agent-dir]
  (def db (rust-database agent-dir))
  (def stored (if db (db-sessions db) @[]))
  (def held (tabseq [s :in stored] (s :locator) true))
  (array/concat stored
                (seq [f :in (session-files (string agent-dir "/sessions"))
                      :unless (held (locator-of f))
                      :let [s (file-session f)] :when s]
                  s)))

(defn rust-session-text
  "A Rust session's bytes: from the database when it holds the session, else its file."
  [source]
  (if (source :db)
    (string/join (map first (db-read (source :db) "SELECT l.bytes FROM transcript_lines l JOIN transcripts t ON l.transcript = t.id WHERE t.locator = ?1 ORDER BY l.seq"
                                      (source :locator))))
    (slurp (source :path))))

# --resume's selector (pa-core session/discovery.rs resolve_session_path): a path (a
# separator or a .jsonl suffix) as given, read from the database when it holds that
# locator; else an id, matched exactly (dashes and case ignored), then by prefix (hex ids
# also by suffix), each first among the sessions that ran in cwd, then among all. Sessions
# without a cwd are not matched by id.
(defn- normalized-id [id] (string/ascii-lower (string/replace-all "-" "" id)))
(defn- hex-id [id]
  (def n (normalized-id id))
  (when (peg/match '(* (some (+ (range "09") (range "af"))) -1) n) n))
(defn- partial-match? [candidate selector]
  (def [c s] [(hex-id candidate) (hex-id selector)])
  (if (and c s)
    (or (string/has-prefix? s c) (string/has-suffix? s c))
    (string/has-prefix? selector candidate)))
(defn- path-parts [p]
  (filter |(not (or (= "" $) (= "." $)))
          (string/split "/" (if (string/has-prefix? "/" p) p (string (os/cwd) "/" p)))))

(defn rust-session-source
  "The Rust session a selector names: {:id :cwd :label} with :db and :locator, or :path.
  It is looked up from cwd (default this directory) under agent-dir (default Rust's)."
  [selector &opt cwd agent-dir]
  (default cwd (os/cwd))
  (default agent-dir (rust-agent-dir))
  (if (or (string/find "/" selector) (string/find "\\" selector)
          (string/has-suffix? ".jsonl" (string/ascii-lower selector)))
    (let [db (rust-database agent-dir)
          locator (locator-of selector)
          stored (when db (find |(= locator ($ :locator)) (db-sessions db)))]
      (cond
        stored stored
        (not (os/stat selector)) (errorf "no such file: %s" selector)
        (or (file-session selector) (errorf "%s is not a Rust session file (no session header line)" selector))))
    (let [sessions (filter |(not (empty? ($ :cwd))) (rust-sessions agent-dir))
          here (path-parts cwd)
          local (filter |(deep= here (path-parts ($ :cwd))) sessions)
          wanted (normalized-id selector)
          exact? |(= wanted (normalized-id ($ :id)))
          partial? |(partial-match? ($ :id) selector)]
      (defn pick [found]
        (when (> (length found) 1)
          (errorf "ambiguous session %s: matches %s" selector (string/join (map |($ :id) found) ", ")))
        (first found))
      (or (pick (filter exact? local)) (pick (filter exact? sessions))
          (pick (filter partial? local)) (pick (filter partial? sessions))
          (errorf "no Rust session matches %s in %s or under %s/sessions" selector
                  (or (rust-database agent-dir) "agent.db (none)") agent-dir)))))

# Reads a Rust session (a file path, or a source from rust-session-source) and writes its
# import to the context log at `log`, which must not exist yet. Returns the report:
# {:session :cwd :messages :todos :model :scheme-cells :gaps}.
(defn import-rust-session [source log]
  (assert (not (os/stat log)) (string "refusing to overwrite " log))
  (def source (if (string? source) {:path source :label source} source))
  (def report @{:gaps @{} :source (source :label)})
  (def entries (parse-lines report (rust-session-text source)))
  (def header (find |(= "session" ($ :type)) entries))
  (assert header "not a Rust session file: no session header line")
  (put report :session (header :id))
  (put report :cwd (header :cwd))
  (def path (active-path report (filter |(not= "session" ($ :type)) entries)))
  (note-other-entries report path)
  (def messages (convert report (context-rows report path)))
  (when-let [last-model (last (filter |(get-in $ [0 :model]) messages))]
    (put report :model (string (get-in last-model [0 :provider]) "/" (get-in last-model [0 :model]))))
  # Cell sources: the Rust eval tool ran Chez Scheme; the calls stay as history only.
  (def calls (seq [[m] :in messages :when (= :assistant (m :role)) b :in (m :content)
                   :when (and (= :tool-call (b :type)) (not= "" (string/trim (b :name))))]
               (b :name)))
  (put report :scheme-cells (count |(= "eval" $) calls))
  (each name (distinct (filter |(not= "eval" $) calls))
    (gap report (string "calls to " (string/format "%j" name) ", a tool the port does not have (kept as history)")
         (count |(= name $) calls)))
  (def todos (last (filter |(and (= "custom" ($ :type)) (= "session_todo_list" ($ :customType))) path)))
  # Written under a temporary name, renamed into place once complete.
  (def partial (string log ".importing"))
  (when (os/stat partial) (os/rm partial))
  (native/append partial "")
  (def ctx (new-context partial))
  (try
    (do
      (each [m meta] messages (record-entry ctx m meta))
      (when todos
        (try (do ((todo-handler ctx) ["set" (json-encode (todos :data))] nil) (put report :todos true))
          ([_] (gap report "a todo list the port refuses (not imported)")))))
    ([err] (os/rm partial) (error err)))
  (put report :messages (length (ctx :history)))
  (os/rename partial log)
  report)

(defn import-report-text [report]
  (def lines @[(string "Imported Rust session " (report :session) " from " (report :source))
               (string "  " (report :messages) " messages"
                       (if (report :todos) " and the todo list" "")
                       "; it ran in " (report :cwd)
                       (if (report :model) (string " with " (report :model)) ""))])
  (array/push lines "Not migrated:")
  (array/push lines "  - Chez Scheme kernel state (definitions and values made by earlier cells): eval sessions start empty")
  (when (pos? (report :scheme-cells))
    (array/push lines (string "  - " (report :scheme-cells) " eval cells kept as history only: their Chez Scheme source is not translated or re-run (the port's eval runs Janet)")))
  (each [kind n] (sort (pairs (report :gaps)))
    (array/push lines (string "  - " n " " kind)))
  (string/join lines "\n"))

# The port's session name for a Rust session id.
(defn import-session-name [id]
  (def name (string/trim (peg/replace-all '(some (if-not (+ (range "az" "09") "-") 1)) "-" (string/ascii-lower id)) "-"))
  (string "rust-" (if (empty? name) "session" name)))

# Rust conversation messages (pa-types AgentMessage JSON) as port messages, with the
# report of what was left out: the conversion import uses, for one message list.
(defn rust-messages [rows]
  (def report @{:gaps @{}})
  [(map first (convert report rows)) (report :gaps)])
