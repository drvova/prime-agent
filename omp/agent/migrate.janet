# `omp migrate [--apply] [RUST-SESSION ...]`: the one-time move of Prime-era data into OMP's
# formats. Self-contained: once nobody has such data, delete this file, its MODULES line,
# its verb in agent/cli.janet and tests/migrate.janet (tests/compat.janet's Rust fixtures
# ride on rust-messages here and go with it).
#
# What it converts, without touching the originals:
#   - the native daemon's JDN session logs ($OMP_DATA/sessions/NAME.jdn: one record per line,
#     [:entry id message meta] [:hide id] [:show id] [:todos list] [:compaction ...]);
#   - Rust prime-agent sessions named on the command line (a .jsonl file, or a session id
#     looked up under Rust's agent dir); they are not searched for, since Rust's JSONL is
#     OMP's v3 shape and its default directory is OMP's own;
#   - $OMP_DATA/providers.jdn, into models.yml when that is lossless.
# Each session is replayed through the context API (agent/context.janet) into a new OMP
# session (open-session-context), so the OMP session writer is the only serializer. A dry run
# replays into memory: it checks and counts everything and writes nothing. Done
# migrations are recorded in $OMP_DATA/migrated.json (source -> session); a recorded
# source whose session still exists is skipped.
#
# The Rust session file (pa-types session.rs) is JSONL: a header line
# ({"type":"session","id","cwd","version"}) then tree entries sharing id/parentId. Every
# line is parsed as JSON data; nothing in the file is evaluated. What carries over is what
# the model saw on the active branch, as Rust rebuilds it (pa-core session/mod.rs
# build_session_context, session_engine/messages.rs convert_to_llm, pa-ai
# transform_messages.rs): the latest compaction's summary and the messages it kept,
# summaries, `!` commands and custom messages as user text, and user, assistant and tool
# messages with their replay signatures verbatim. What cannot carry over is reported, never
# dropped silently: Chez kernel state, Scheme cell sources (kept as history, not re-run),
# settings rows, other branches, bookkeeping rows and malformed entries.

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

# A migration's report: counts per kind of thing not carried over.
(defn- gap [report kind &opt n]
  (put (report :gaps) kind (+ (get-in report [:gaps kind] 0) (or n 1))))

(defn- user-blocks [report content]
  (if (string? content)
    [(text-content content)]
    (seq [b :in (if (indexed? content) content [])]
      (case (get b :type)
        "text" (text-content (string (b :text)))
        "image" {:type :image :mime (b :mimeType) :data (b :data)}
        # Rust sends a block of another shape as its JSON text (user_block_payload Opaque).
        (do (gap report "content blocks of an unknown shape (kept as their JSON text, as Rust sends them)")
          (text-content (json-encode b)))))))

(defn- assistant-block [report b]
  (def sign |(when (string? $) {:signature $}))
  (case (get b :type)
    "text" (merge {:type :text :text (b :text)} (or (sign (b :textSignature)) {}))
    "thinking" (merge {:type :thinking :text (or (b :thinking) "")} (or (sign (b :thinkingSignature)) {})
                      (if (b :redacted) {:redacted true} {}))
    "toolCall" (merge {:type :tool-call :id (b :id) :name (b :name) :arguments (b :arguments)}
                      (or (sign (b :thoughtSignature)) {}))
    (do (gap report (string "assistant content block " (string/format "%j" (get b :type)) " (not supported)")) nil)))

# A converted message passes the port's own contract, or is reported and left out.
(defn- valid [report message what]
  (if (try (do (contract-decode (get message-contracts (message :role)) message) true) ([_] false))
    message
    (do (gap report (string what " that does not fit the port's message shape")) nil)))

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
  (when (pos? off) (gap report "entries on other branches (only the active branch is migrated)" off))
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
   "git_state" "git state rows" "tool_started" "tool trace rows (the results are migrated)"
   "tool_progress" "tool trace rows (the results are migrated)"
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

# Rows -> port messages, with Rust's replay repairs: errored and aborted turns, unnamed
# tool calls and orphan results are left out; an unanswered call gets an error result.
(defn- convert [report rows]
  (def out @[])
  (var pending @[])
  (var answered @{})
  (defn settle []
    (each call pending
      (unless (answered (call :id))
        (gap report "unanswered tool calls (given a \"No result provided\" error result, as Rust replays them)")
        (array/push out [{:role :tool-result :id (call :id) :name (call :name) :error true
                          :content [(text-content "No result provided")]} nil])))
    (set pending @[])
    (set answered @{}))
  (defn user [blocks]
    (settle)
    (when-let [m (valid report {:role :user :content blocks} "a user message")]
      (array/push out [m nil])))
  (each m rows
    (case (m :role)
      "user" (user (user-blocks report (m :content)))
      "assistant"
      (do
        (settle)
        (when (m :toolCalls) (gap report "message-level toolCalls lists (a foreign shape Rust does not replay)"))
        (def stop (get stops (m :stopReason) :stop))
        (def blocks (filter truthy? (map |(assistant-block report $) (or (m :content) []))))
        (def unnamed (count |(and (= :tool-call ($ :type)) (empty? (string/trim (or ($ :name) "")))) blocks))
        (when (pos? unnamed) (gap report "tool calls without a name (Rust drops them)" unnamed))
        (def content (filter |(not (and (= :tool-call ($ :type)) (empty? (string/trim (or ($ :name) ""))))) blocks))
        (cond
          (index-of stop [:error :aborted]) (gap report "errored or aborted assistant turns (Rust does not replay them)")
          (empty? content) nil
          (when-let [msg (valid report {:role :assistant :content content} "an assistant message")]
            (def calls (filter |(= :tool-call ($ :type)) content))
            (unless (empty? calls) (set pending calls))
            (array/push out [msg {:imported "rust" :provider (m :provider) :api (m :api) :model (m :model)
                                  :stop stop :usage (usage-of (m :usage))}]))))
      "toolResult"
      (if (some |(= (m :toolCallId) ($ :id)) pending)
        (let [call (find |(= (m :toolCallId) ($ :id)) pending)
              msg (valid report {:role :tool-result :id (m :toolCallId) :name (or (m :toolName) (call :name))
                                 :content (user-blocks report (m :content)) :error (truthy? (m :isError))}
                         "a tool result")]
          (when msg
            (put answered (m :toolCallId) true)
            (array/push out [msg nil])))
        (gap report "tool results without a matching call (Rust does not replay them)"))
      "bashExecution"
      (if (m :excludeFromContext)
        (gap report "`!!` commands kept out of the model's context")
        (user [(text-content (bash-text m))]))
      "custom"
      (cond
        (has-value? bookkeeping-types (m :customType)) (gap report (string "bookkeeping messages " (m :customType)))
        (string/has-prefix? "ipython_state" (or (m :customType) ""))
        (gap report "Chez kernel state notices (the definitions they list do not exist in the port)")
        (user (user-blocks report (m :content))))
      "branchSummary" (user [(text-content (string branch-prefix (m :summary) summary-suffix))])
      "compactionSummary"
      (do
        (when (m :native) (gap report "provider-native compaction payloads (the text summary is used)"))
        (def digest (if (m :harnessDigest) (string digest-prefix (m :harnessDigest) digest-suffix "\n\n") ""))
        (user [(text-content (string digest compaction-prefix (m :summary) summary-suffix))]))
      (gap report (string "messages with role " (string/format "%j" (m :role))))))
  (settle)
  out)

# Rust's session files: <agent dir>/sessions, recursively. The agent dir is
# $PRIME_AGENT_CODING_AGENT_DIR or ~/.omp/agent (pa-cli config.rs).
(defn- rust-sessions-dir []
  (string (or (os/getenv "PRIME_AGENT_CODING_AGENT_DIR")
              (string (assert (os/getenv "HOME") "HOME required") "/.omp/agent"))
          "/sessions"))

(defn rust-session-id
  "The session id in a Rust session file's header line, or nil."
  [file]
  (with [f (file/open file :r)]
    (def line (file/read f :line))
    (def header (try (json-decode (or line "")) ([_] nil)))
    (when (and (dictionary? header) (= "session" (header :type)) (string? (header :id))) (header :id))))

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

(defn- normalized-id [id] (string/ascii-lower (string/replace-all "-" "" id)))

# A path (separators or a .jsonl suffix), else a session id or id prefix as Rust's
# --resume selector matches it (pa-core session/discovery.rs).
(defn rust-session-path [selector]
  (if (or (string/find "/" selector) (string/has-suffix? ".jsonl" (string/ascii-lower selector)))
    selector
    (let [dir (rust-sessions-dir)
          headers (seq [f :in (session-files dir) :let [id (rust-session-id f)] :when id] [id f])
          wanted (normalized-id selector)
          exact (filter |(= wanted (normalized-id ($ 0))) headers)
          partial (filter |(or (string/has-prefix? wanted (normalized-id ($ 0)))
                               (string/has-suffix? wanted (normalized-id ($ 0)))) headers)
          found (if (empty? exact) partial exact)]
      (cond
        (one? (length found)) ((first found) 1)
        (empty? found)
        (errorf "no Rust session file matches %s under %s; Rust keeps sessions in its agent.db by default: export one with `prime-agent export-jsonl --session %s --out DIR` and migrate the file"
                selector dir selector)
        (errorf "ambiguous session %s: matches %s" selector (string/join (map first found) ", "))))))

# Rust conversation messages (pa-types AgentMessage JSON) as port messages, with the
# report of what was left out: the conversion a Rust session's migration uses.
(defn rust-messages [rows]
  (def report @{:gaps @{}})
  [(map first (convert report rows)) (report :gaps)])

# --- sources as context records ---------------------------------------------------------

# A Rust session file as context records and its report {:source :session :cwd :model
# :scheme-cells :gaps}.
(defn- rust-records [path]
  (def report @{:gaps @{} :source path})
  (def entries (parse-lines report (slurp path)))
  (def header (find |(= "session" ($ :type)) entries))
  (assert header "not a Rust session file: no session header line")
  (put report :session (header :id))
  (put report :cwd (header :cwd))
  (def path (active-path report (filter |(not= "session" ($ :type)) entries)))
  (note-other-entries report path)
  (def messages (convert report (context-rows report path)))
  (when-let [last-model (last (filter |(get-in $ [1 :model]) messages))]
    (put report :model (string (get-in last-model [1 :provider]) "/" (get-in last-model [1 :model]))))
  # Cell sources: the Rust eval tool ran Chez Scheme; the calls stay as history only.
  (def calls (seq [[m] :in messages :when (= :assistant (m :role)) b :in (m :content)
                   :when (= :tool-call (b :type))]
               (b :name)))
  (let [n (count |(= "eval" $) calls)]
    (when (pos? n) (gap report "eval cells kept as history only (their Chez Scheme source is not translated or re-run)" n)))
  (gap report "Chez Scheme kernel state (definitions made by earlier cells): eval sessions start empty")
  (each name (distinct (filter |(not= "eval" $) calls))
    (gap report (string "calls to " (string/format "%j" name) ", a tool the port does not have (kept as history)")
         (count |(= name $) calls)))
  (def records (seq [[i [m meta]] :pairs messages] [:entry i m meta]))
  (when-let [todos (last (filter |(and (= "custom" ($ :type)) (= "session_todo_list" ($ :customType))) path))]
    (if-let [list (try (todo-from-items (todos :data)) ([_] nil))]
      (array/push records [:todos list])
      (gap report "a todo list the port refuses (not migrated)")))
  [records report])

# A JDN session log as its records. The text after the final newline is a torn append (a
# crash mid-write), or empty; any other malformed line refuses the log.
(defn- jdn-records [path]
  (def lines (string/split "\n" (slurp path)))
  (def records
    (seq [line :in (array/slice lines 0 -2)]
      (def values (try (parse-all line) ([_] nil)))
      (assert (and values (one? (length values)) (indexed? (values 0))) "malformed history record")
      (values 0)))
  [records @{:source path :session (string/slice (last (string/split "/" path)) 0 -5) :gaps @{}}])

# Replays records through the context API: into an OMP context this writes the session.
(defn- replay [ctx records]
  (each record records
    (match (tuple ;record)
      [:entry id message meta] (do (assert (= id (length (ctx :history))) "history ids must be consecutive")
                                 (record-entry ctx message meta))
      [:hide id] (evict-entry ctx id)
      [:show id] (restore-entry ctx id)
      # Earlier logs kept the older {:items ...} shape.
      [:todos list] (set-todos ctx (if (get list :items) (todo-from-items list) list))
      [:compaction first-kept message fields] (compact-history ctx first-kept message fields)
      _ (error "malformed history record")))
  ctx)

# Writes records as a new OMP session of dirs' cwd: {:id :path}, or nil when there is
# nothing to write. A failed write removes its own partial file.
(defn- write-session [records dirs title]
  (def ctx (open-session-context nil :dirs dirs))
  (def writer (get-in ctx [:omp :writer]))
  (def written |(and (nil? (writer :pending)) (os/stat (writer :path))))
  (try (do (replay ctx records) (sync-context ctx))
    ([err] (when (written) (os/rm (writer :path))) (error err)))
  (when (written)
    (set-session-title writer title)
    (native/sync (writer :path))
    {:id (get-in writer [:header :id]) :path (writer :path)}))

# --- providers.jdn -> models.yml --------------------------------------------------------

(def- api-names {:openai-chat "openai-completions" :openai-responses "openai-responses"
                 :anthropic-messages "anthropic-messages" :gemini "google-generative-ai"})
(def- model-keys {:reasoning "reasoning" :context "contextWindow" :max-output "maxTokens"})

(defn- yaml-model [id info]
  (def fields @[(string "      - id: " (json-encode id))])
  (eachp [k v] info
    (if (= k :cost)
      (let [[i o r w] v]
        (array/push fields (string/format "        cost: {input: %j, output: %j, cacheRead: %j, cacheWrite: %j}" i o r w)))
      (array/push fields (string "        " (model-keys k) ": " (json-encode v)))))
  (string/join fields "\n"))

# Why a model's metadata has no models.yml form, or nil.
(defn- model-loss [info]
  (cond
    (not (dictionary? info)) "model metadata that is not a table"
    (find |(not (or (model-keys $) (= :cost $))) (keys info))
    (string/format "model field %j (models.yml has reasoning, contextWindow, maxTokens and cost)"
                   (find |(not (or (model-keys $) (= :cost $))) (keys info)))
    (and (info :cost) (not (and (indexed? (info :cost)) (= 4 (length (info :cost))) (all number? (info :cost)))))
    "a cost that is not [input output cache-read cache-write]"))

# providers.jdn's declarations as models.yml text: {:yaml text :ids [..]} when every entry
# converts without loss, else {:yaml text-of-those-that-do :losses [[id why] ..]}.
(defn- providers-yaml [declarations]
  (def losses @[])
  (def providers @[])
  (def by-id @{})
  (each d declarations
    (def id (get d :id))
    (def loss
      (cond
        (not (and (dictionary? d) (keyword? id))) "an entry without a keyword :id"
        (and (d :models) (nil? (d :protocol)))
        (if (by-id id) nil "model metadata for a provider this file does not declare (a standard provider's models.yml entry would replace its endpoint)")
        (find |(not (index-of $ [:id :protocol :endpoint :credential :models :headers])) (keys d))
        (string/format "field %j (models.yml has baseUrl, api, apiKey, headers and models)"
                       (find |(not (index-of $ [:id :protocol :endpoint :credential :models :headers])) (keys d)))
        (nil? (api-names (d :protocol))) (string/format "protocol %j" (d :protocol))
        (not (string? (d :endpoint))) "no :endpoint string"
        (not (or (nil? (d :credential)) (string? (d :credential)))) "a :credential that is not a variable name"
        (not (all string? (values (or (d :headers) {})))) "a header whose value is not a string"
        (by-id id) "a second declaration of the same id"))
    (def model-losses (seq [[m info] :pairs (or (d :models) {}) :let [why (model-loss info)] :when why] why))
    (cond
      loss (array/push losses [id loss])
      (not (empty? model-losses)) (array/push losses [id (first model-losses)])
      (by-id id) (merge-into ((by-id id) :models) (d :models))
      (let [p @{:id id :d d :models (merge @{} (or (d :models) {}))}]
        (put by-id id p)
        (array/push providers p))))
  (def text @"providers:\n")
  (each {:id id :d d :models models} providers
    (buffer/push text "  " (json-encode (string id)) ":\n"
                 "    baseUrl: " (json-encode (d :endpoint)) "\n"
                 "    api: " (json-encode (api-names (d :protocol))) "\n")
    (when (d :credential) (buffer/push text "    apiKey: " (json-encode (d :credential)) "\n"))
    (unless (empty? (or (d :headers) {}))
      (buffer/push text "    headers:\n")
      (eachp [k v] (d :headers) (buffer/push text "      " (json-encode (string k)) ": " (json-encode v) "\n")))
    (if (empty? models)
      (buffer/push text "    models: []\n")
      (buffer/push text "    models:\n" (string/join (seq [[m info] :pairs models] (yaml-model m info)) "\n") "\n")))
  (if (empty? losses)
    {:yaml (string text) :ids (map |($ :id) providers)}
    {:yaml (unless (empty? providers) (string text)) :losses losses}))

# --- the command --------------------------------------------------------------------------

(defn- marker-file [] (string (data-dir) "/migrated.json"))

(defn- read-marker []
  (def file (marker-file))
  (if (os/stat file) (merge @{} (json-decode (slurp file))) @{}))

(defn- write-marker [marker]
  (def file (marker-file))
  (spit (string file ".tmp") (json-encode marker))
  (os/rename (string file ".tmp") file))

# The marker's record of source ({:kind :session :path}; JSON keys read as keywords).
(defn- migrated [marker source] (get marker (keyword source)))

(defn- done? [marker source]
  (when-let [m (migrated marker source)] (or (nil? (m :path)) (os/stat (m :path)))))

(defn- gap-lines [report]
  (seq [[kind n] :in (sort (pairs (report :gaps)))] (string "      not carried over: " n " " kind)))

(def migrate-usage "omp migrate [--apply] [RUST-SESSION-FILE|ID ...]")

(defn migrate-command [args]
  (def apply (has-value? args "--apply"))
  (def named (filter |(not= "--apply" $) args))
  (each a named (assert (not (string/has-prefix? "-" a)) (string "usage: " migrate-usage)))
  (def marker (read-marker))
  (def cwd (os/cwd))
  (def dirs (data-dirs :cwd cwd))
  (def sessions-dir (string (data-dir) "/sessions"))
  # Each source: {:kind :source :read (fn [] [records report]) :cwd? :title?}.
  (def sessions
    [;(seq [f :in (sorted (or (try (os/dir sessions-dir) ([_] nil)) [])) :when (string/has-suffix? ".jdn" f)]
        (def path (string sessions-dir "/" f))
        {:kind "native session" :source path :read |(jdn-records path) :cwd cwd :title (string/slice f 0 -5)})
     ;(seq [selector :in named]
        (def path (os/realpath (rust-session-path selector)))
        {:kind "Rust session" :source path :read |(rust-records path)})])
  (var failed false)
  (print (if apply "Migrating" "Would migrate (dry run; omp migrate --apply writes)") ". Originals are not changed.")
  (each s sessions
    (def source (s :source))
    (if (done? marker source)
      (print "  skip " (s :kind) " " source ": already migrated to " ((migrated marker source) :session))
      (try
        (do
          (def [records report] ((s :read)))
          # The Rust session's own directory when it exists here, else this one.
          (def target-cwd (or (s :cwd) (if (= :directory (os/stat (or (report :cwd) "") :mode)) (report :cwd) cwd)))
          (def messages (length ((replay (new-context) records) :history)))
          (def title (or (s :title) (string "rust " (report :session))))
          (if apply
            (let [written (write-session records (data-dirs :cwd target-cwd) title)]
              (put marker (keyword source) {:kind (s :kind) :session (get written :id) :path (get written :path)})
              (write-marker marker)
              (print "  " (s :kind) " " source " -> " (if written (string (written :id) " (" (written :path) ")") "nothing (empty)")))
            (print "  " (s :kind) " " source " -> a new OMP session of " target-cwd))
          (print "      " messages " messages" (if (report :model) (string ", last model " (report :model)) ""))
          (each line (gap-lines report) (print line)))
        ([err] (set failed true) (print "  " (s :kind) " " source ": refused: " err)))))
  # providers.jdn
  (def providers-file (string (data-dir) "/providers.jdn"))
  (when (os/stat providers-file)
    (def models-file (string (dirs :agent-dir) "/models.yml"))
    (def existing (find os/stat (map |(string (dirs :agent-dir) "/models." $) ["yml" "yaml" "json"])))
    (def declarations (try (parse (slurp providers-file)) ([_] nil)))
    (def converted (when (indexed? declarations) (providers-yaml declarations)))
    (cond
      (done? marker providers-file)
      (print "  skip " providers-file ": already converted to " ((migrated marker providers-file) :path))
      (nil? converted)
      (do (set failed true) (print "  " providers-file ": refused: not a JDN list of provider declarations"))
      (or (converted :losses) existing)
      (do
        (print "  " providers-file " is no longer read. Declare its providers in "
               (or existing models-file) " yourself:")
        (each [id why] (or (converted :losses) [])
          (print "    " (or id "?") ": cannot be converted without loss: " why
                 "; declare it under providers: (baseUrl, api, apiKey, models) or as a cell's :providers (CELLS.md)"))
        (when (converted :yaml)
          (print "    " (if existing (string existing " exists; add") "add") " these entries:\n" (converted :yaml))))
      apply
      (do
        (var at "")
        (each part (string/split "/" (dirs :agent-dir)) (set at (string at part "/")) (os/mkdir at))
        (spit models-file (converted :yaml))
        (put marker (keyword providers-file) {:kind "providers" :path models-file})
        (write-marker marker)
        (print "  " providers-file " -> " models-file " (providers " (string/join (map string (converted :ids)) ", ") ")"))
      (print "  " providers-file " -> " models-file " (providers " (string/join (map string (converted :ids)) ", ") ")")))
  (when (and (empty? sessions) (not (os/stat providers-file)))
    (print "  nothing to migrate"))
  (when apply
    (print "Resume a migrated session with: omp -r ID (from its directory)."))
  (if failed 1 0))
