# OMP session files (agent/omp-session.janet): reading, the context rebuild, appending in
# OMP's v3 format, and the runtime's context persisted as the OMP session itself.
# Fixtures (tests/fixtures/omp/sessions) are written as OMP's SessionManager writes them:
# JSON.stringify key order, the 256-byte title slot, v3 headers and 8-hex entry ids.
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/omp-session-" (os/time) "-"
                 (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(defn fixture [name] (string "tests/fixtures/omp/sessions/" name ".jsonl"))
(defn copy [name to] (spit to (slurp (fixture name))) to)
(defn texts [entries] (map |(get-in $ [:message :content 0 :text]) entries))
(defn lines-of [path] (filter |(not (empty? $)) (string/split "\n" (slurp path))))

# --- reading and rebuilding ----------------------------------------------------------

(def basic (omp-read-session (fixture "basic")))
(assert (= "019adf80-5c00-7000-8000-0000000000a1" (get-in basic [:header :id])))
(assert (= "Fix the parser" (get-in basic [:header :title])) "the title slot names the session")
(assert (= "user" (get-in basic [:header :titleSource])))
(assert (not (basic :migrated)))
(assert (= "a0000008" (omp-leaf-id basic)))
(assert (= 8 (length (omp-branch basic))) "the abandoned branch is not on the path")
(def ctx1 (omp-session-context basic))
(assert (= "anthropic/claude-sonnet-4-5" (get-in ctx1 [:models "default"])))
(assert (= "high" (ctx1 :thinking-level)))
(def m (map |($ :message) (ctx1 :entries)))
(assert (= 5 (length m)))
(assert (deep= [{:type :text :text "Find the bug in parse.ts"}] (get-in m [0 :content])))
(assert (deep= {:type :thinking :text "Look at the file." :signature "sig-1"} (get-in m [1 :content 0])))
(assert (deep= {:type :tool-call :id "toolu_01" :name "read" :arguments @{:path "parse.ts"}} (get-in m [1 :content 2])))
(assert (= :tool-use (get-in ctx1 [:entries 1 :meta :stop])))
(assert (= 120 (get-in ctx1 [:entries 1 :meta :usage :total])))
(assert (deep= @{:role :tool-result :id "toolu_01" :name "read"
                :content [{:type :text :text "export const x = 1;"}]} (m 2)))
(assert (= "msg_1" (get-in m [3 :content 0 :signature])))
(assert (deep= {:type :image :mime "image/png" :data "iVBORw0KGgo="} (get-in m [4 :content 1])))
(assert (deep= @["a0000003" "a0000004" "a0000005" "a0000006" "a0000008"] (map |($ :entry) (ctx1 :entries))))
(assert (empty? (ctx1 :gaps)))

# The latest compaction: its summary first, then the entries it kept and those after it.
(def compacted (omp-session-context (omp-read-session (fixture "compaction"))))
(assert (= 4 (length (compacted :entries))))
(assert (= (string "Prior model work/tool state available.\nMUST build on prior work; NEVER duplicate prior work.\n\n"
                   "<summary>\nSteps one and two are done.\n</summary>")
           (get-in compacted [:entries 0 :message :content 0 :text])))
(assert (= "c0000008" (get-in compacted [:entries 0 :entry])))
(assert (deep= @["Step three" "Did step three." "Step four"] (array/slice (texts (compacted :entries)) 1)))

# A reset boundary after the compaction hides both; branch summaries, custom messages and
# bash rows become user text; aborted turns go with their results; dangling calls go.
(def reset-session (omp-read-session (fixture "reset")))
(assert (= 2 (reset-session :malformed)) "malformed lines are skipped and counted")
(def reset (omp-session-context reset-session))
(assert (deep= @["Branch-return summary:\n\n<summary>\nTried approach A; it failed.\n</summary>"
                 "Remember the style guide."
                 "Ran `ls`\n```\na.txt\n```\n\n[exit code 2]"
                 "Run the tool"
                 "plan"
                 "A"]
               (texts (reset :entries))))
(def turn (get-in reset [:entries 4 :message]))
(assert (deep= [{:type :thinking :text "plan"} {:type :text :text "Calling two tools."}
                {:type :tool-call :id "call_a" :name "read" :arguments @{}}]
               (turn :content))
        "a rewritten turn loses redacted thinking and signatures, and its dangling call")
(assert (= 1 (get-in reset [:gaps "errored or aborted assistant turns (not replayed, as OMP does)"])))
(assert (= 1 (get-in reset [:gaps "tool calls without a result on the branch (dropped, as OMP does)"])))

# Version 1: ids and parents are assigned in memory, the compaction's index becomes an id
# and hookMessage is read as custom.
(def v1 (omp-read-session (fixture "v1")))
(assert (v1 :migrated))
(assert (= 3 (get-in v1 [:header :version])))
(assert (all |(peg/match '(* (repeat 8 :h) -1) ($ :id)) (v1 :entries)))
(def v1-context (omp-session-context v1))
(assert (deep= @["Prior model work/tool state available.\nMUST build on prior work; NEVER duplicate prior work.\n\n<summary>\nv1 summary\n</summary>"
                 "old two" "from a hook"]
               (texts (v1-context :entries))))

# An off-branch last entry keeps the leaf it recorded.
(def side (omp-read-session (fixture "active-leaf")))
(assert (= "f0000002" (omp-leaf-id side)))
(assert (deep= @["main" "main answer"] (texts ((omp-session-context side) :entries))))

(assert (try (do (omp-read-session "tests/fixtures/omp/sessions/../../../yaml.janet") false) ([_] true))
        "a file without a session header is refused")

# --- names, ids, lines ---------------------------------------------------------------

(assert (= "-work-demo" (omp-session-dir-name "/home/u/work/demo" :home "/home/u" :tmp "/nonexistent-tmp")))
(assert (= "-" (omp-session-dir-name "/home/u" :home "/home/u" :tmp "/nonexistent-tmp")))
(assert (= "-tmp-x-y" (omp-session-dir-name "/nonexistent-tmp/x/y" :home "/home/u" :tmp "/nonexistent-tmp")))
(assert (= "-tmp" (omp-session-dir-name "/nonexistent-tmp" :home "/" :tmp "/nonexistent-tmp")) "temp is checked before home")
(assert (= "--srv-repo-a--" (omp-session-dir-name "/srv/repo/a" :home "/home/u" :tmp "/nonexistent-tmp")))
(assert (peg/match '(* (repeat 8 :h) "-" (repeat 4 :h) "-7" (repeat 3 :h) "-" (set "89ab") (repeat 3 :h) "-" (repeat 12 :h) -1)
                   (omp-session-id)))
(assert (string/has-prefix? "019ad95a-d500-7" (omp-session-id 1764583200000)) "UUIDv7 leads with the time")
(assert (= "2025-12-01T10:00:00.000Z" (omp-iso-time 1764583200000)))
(assert (= 256 (length (omp-title-slot "2026-12-01T10:00:00.000Z"))))
(assert (= 256 (length (omp-title-slot "2026-12-01T10:00:00.000Z" (string/repeat "é" 300) "auto"))) "long titles are cut")
(assert (= "QUJD" (omp-base64 "ABC")))
(assert (= "QUI=" (omp-base64 "AB")))

# --- writing: the runtime's context as the OMP session --------------------------------

(defer (remove-tree dir)
  (os/mkdir dir)
  (def home (string dir "/home"))
  (os/mkdir home)
  (def dirs (omp-dirs :env {"HOME" home "TMPDIR" "/nonexistent-tmp"} :cwd (string home "/project")))

  # Continue an existing session: the context is its model context, appends chain under
  # the leaf, and the file stays OMP's.
  (def path (copy "basic" (string dir "/basic.jsonl")))
  (def before (slurp path))
  (def ctx (open-omp-context path :dirs dirs :model {:provider "openai" :api :openai-responses}))
  (assert (= 5 (length (ctx :history))))
  (assert (= "a0000006" (get-in ctx [:history 3 :meta :entry])))
  (record-entry ctx {:role :user :content [{:type :text :text "next"}]})
  (record-entry ctx {:role :assistant :content [{:type :text :text "ok"}
                                                {:type :tool-call :id "call_1" :name "eval" :arguments {:code "(+ 1 2)"}}]}
                {:usage (usage :input 10 :output 5) :stop :tool-use :model "gpt-5"})
  (record-entry ctx {:role :tool-result :id "call_1" :name "eval" :content [{:type :text :text "3"}]})
  (evict-entry ctx 2)
  (set-todos ctx {:phases [{:name "Tasks" :tasks [{:content "write tests" :status "in_progress"}]}]})
  (sync-context ctx)
  (assert (string/has-prefix? before (slurp path)) "appends only")
  (def new-lines (array/slice (lines-of path) (length (lines-of (fixture "basic")))))
  (def new-entries (map json-decode new-lines))
  (assert (deep= @["message" "model_change" "message" "message" "custom" "custom"] (map |($ :type) new-entries)))
  (assert (= "a0000008" ((first new-entries) :parentId)) "the first append hangs under the leaf")
  (for i 1 (length new-entries)
    (assert (= ((new-entries (- i 1)) :id) ((new-entries i) :parentId)) "each entry chains to the previous"))
  (each line new-lines
    (assert (peg/match '(* "{\"type\":\"" (thru "\",\"id\":\"") (repeat 8 :h) "\",\"parentId\":\"" (repeat 8 :h)
                           "\",\"timestamp\":\"" :d :d :d :d "-") line)
            "type, id, parentId, timestamp lead every entry, as OMP writes them"))
  (assert (= "openai/gpt-5" ((new-entries 1) :model)))
  (def omp-assistant ((new-entries 2) :message))
  (assert (= "openai-responses" (omp-assistant :api)))
  (assert (= "openai" (omp-assistant :provider)))
  (assert (= "toolUse" (omp-assistant :stopReason)))
  (assert (= 15 (get-in omp-assistant [:usage :totalTokens])))
  (assert (= 0 (get-in omp-assistant [:usage :cost :total])))
  (assert (deep= @{:type "toolCall" :id "call_1" :name "eval" :arguments @{:code "(+ 1 2)"}}
                 (get-in omp-assistant [:content 1])))
  (assert (deep= @{:role "toolResult" :toolCallId "call_1" :toolName "eval" :isError false
                   :content @[@{:type "text" :text "3"}] :timestamp (get-in new-entries [3 :message :timestamp])}
                 ((new-entries 3) :message)))
  (assert (= "next" (get-in new-entries [0 :message :content])) "a lone text prompt is written as a string")
  (assert (= "a0000005" (get-in new-entries [4 :data :hide])) "evictions name the OMP entry")
  (assert (and (= "user_todo_edit" (get-in new-entries [5 :customType]))
               (= "write tests" (get-in new-entries [5 :data :phases 0 :tasks 0 :content])))
          "the todo list is written as OMP's own user_todo_edit snapshot, which OMP restores")

  # Read back: OMP's rebuild sees the appended turn; the runtime reopens the same context,
  # with the eviction and the todo list.
  (def reread (omp-read-session path))
  (assert (= (get-in new-entries [5 :id]) (omp-leaf-id reread)))
  (def rebuilt (omp-session-context reread))
  (assert (= 8 (length (rebuilt :entries))))
  (assert (= "openai/gpt-5" (get-in rebuilt [:models "default"])))
  (def again (open-omp-context path :dirs dirs))
  (assert (= (json-encode (map |($ :message) (ctx :history))) (json-encode (map |($ :message) (again :history))))
          "the reopened history is the one recorded")
  (assert (get-in again [:hidden 2]))
  (assert (= "write tests" (get-in again [:todos :phases 0 :tasks 0 :content])))
  (assert (= "[result hidden; recall history entry 2]"
             (get-in (visible-messages again) [2 :content 0 :text])) "selective eviction survives the reopen")
  (assert (= "export const x = 1;" (get-in (recall-entry again 2) [:message :content 0 :text])) "exact recall")
  (restore-entry again 2)
  (assert (not (get-in (open-omp-context path :dirs dirs) [:hidden 2])))

  # Another writer (OMP itself) appended: the runtime refuses to interleave.
  (def stale (open-omp-context path :dirs dirs))
  (spit path "{\"type\":\"label\",\"id\":\"e0000001\",\"parentId\":null,\"timestamp\":\"2026-12-01T10:00:00.000Z\"}\n" :a)
  (assert (try (do (record-entry stale {:role :user :content [{:type :text :text "x"}]}) false) ([_] true)))

  # A new session for the working directory: nothing is written until the first entry,
  # then the title slot, the header and the entry.
  (def fresh (open-omp-context nil :dirs dirs :model {:provider "anthropic" :api :anthropic-messages}))
  (def fresh-path (omp-context-path fresh))
  (assert (string/has-prefix? (string home "/.omp/agent/sessions/-project/") fresh-path))
  (assert (peg/match '(* (thru "/-project/") :d :d :d :d "-" :d :d "-" :d :d "T" :d :d "-" :d :d "-" :d :d "-" :d :d :d "Z_"
                         (thru ".jsonl") -1) fresh-path))
  (assert (not (os/stat fresh-path)))
  (sync-context fresh)
  (record-entry fresh {:role :user :content [{:type :text :text "hello"} {:type :image :mime "image/png" :data "AAAA"}]})
  (record-entry fresh {:role :assistant :content [{:type :thinking :text "" :signature "enc" :redacted true}
                                                  {:type :text :text "hi" :signature "s1"}]}
                {:usage (usage :input 1 :output 1) :stop :stop :model "claude-opus-5-5"})
  (sync-context fresh)
  (def raw (slurp fresh-path))
  (assert (= 256 (length (string/slice raw 0 (+ 1 (string/find "\n" raw))))))
  (def fresh-lines (lines-of fresh-path))
  (def header (json-decode (fresh-lines 1)))
  (assert (string/has-prefix? "{\"type\":\"session\",\"version\":3,\"id\":\"" (fresh-lines 1)))
  (assert (= (string home "/project") (header :cwd)))
  (assert (= (get-in fresh [:omp :session-id]) (header :id)))
  (assert (string/has-prefix? "{\"type\":\"message\"" (fresh-lines 2)))
  (assert (string/find "\"parentId\":null" (fresh-lines 2)) "the root entry's parentId is null")
  (def fresh-session (omp-read-session fresh-path))
  (def fresh-context (omp-session-context fresh-session))
  (assert (= (json-encode (map |($ :message) (fresh :history))) (json-encode (map |($ :message) (fresh-context :entries))))
          "round trip")
  (assert (= "anthropic/claude-opus-5-5" (get-in fresh-context [:models "default"])))
  (assert (deep= @{:type "redactedThinking" :data "enc"}
                 (get-in fresh-session [:entries 2 :message :content 0])))
  (assert (= fresh-path (omp-latest-session dirs)))
  (assert (= (header :id) (get-in (omp-list-sessions dirs) [0 :id])))

  # A file that needed migration is continued in a new v3 file; the old one is untouched.
  (def old (copy "v1" (string dir "/v1.jsonl")))
  (def old-bytes (slurp old))
  (def migrated (open-omp-context old :dirs dirs))
  (assert (= 3 (length (migrated :history))))
  (record-entry migrated {:role :user :content [{:type :text :text "continue"}]})
  (sync-context migrated)
  (assert (deep= old-bytes (slurp old)))
  (def continued (omp-read-session (omp-context-path migrated)))
  (assert (not (continued :migrated)))
  (assert (= "019adf80-5c00-7000-8000-0000000000a4" (get-in continued [:header :parentSession])))
  (assert (deep= @["Prior model work/tool state available.\nMUST build on prior work; NEVER duplicate prior work.\n\n<summary>\nv1 summary\n</summary>"
                   "old two" "from a hook" "continue"]
                 (texts ((omp-session-context continued) :entries))))

  # The agent loop runs on an OMP-backed context unchanged.
  (def looped (open-omp-context nil :dirs dirs :model {:provider "openai" :api :openai-chat}))
  (def agent @{:context looped :model "gpt-5" :budget 3 :tools {} :nested true
               :call (fn [request on-event]
                       {:role :assistant :content [{:type :text :text "done"}] :stop :stop
                        :usage (usage :input 3 :output 1) :model "gpt-5"})})
  (assert (= :complete ((agent-turn agent "do it") :status)))
  (def looped-context (omp-session-context (omp-read-session (omp-context-path looped))))
  (assert (deep= @["do it" "done"] (texts (looped-context :entries)))))
