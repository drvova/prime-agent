# Import of Rust session files (agent/import.janet) into the durable context log.
# Fixtures (tests/fixtures/rust-sessions): compacted.jsonl, crafted from the shapes of
# pa-core's compaction_retention fixtures; captured-chain.jsonl, pa-types' captured
# entry shapes chained into one branch; foreign-message-shapes.jsonl, pa-types' verbatim.
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/prime-import-" (os/time) "-"
                 (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(defn fixture [name] (string "tests/fixtures/rust-sessions/" name ".jsonl"))

(defer (remove-tree dir)
  (os/mkdir dir)
  (def log (string dir "/compacted.jdn"))
  (def report (import-rust-session (fixture "compacted") log))
  (assert (= "0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (report :session)))
  (assert (= "/work/demo" (report :cwd)))
  (assert (= "openai/gpt-5" (report :model)))
  (assert (= 2 (report :scheme-cells)))
  (assert (not (os/stat (string log ".importing"))))
  # Every row left out is counted in the report.
  (assert (deep= @{"entries on other branches (only the active branch is imported)" 1
                   "entries summarized by a compaction (replaced by its summary)" 4
                   "thinking level changes (pass the port's options instead)" 1
                   "model changes (choose --provider/--model when resuming)" 1
                   "Chez kernel state notices (the definitions they list do not exist in the port)" 1
                   "superseded harness_digest messages (Rust replays only the newest)" 1
                   "bookkeeping messages session_slash_command" 1}
                 (report :gaps))
          (string/format "%j" (report :gaps)))
  (def text (import-report-text report))
  (assert (string/find "Chez Scheme kernel state" text))
  (assert (string/find "2 eval cells kept as history only" text))

  # The log reopens as the context Rust kept: replay (below) repairs it as Rust's does.
  (def ctx (open-context log))
  (def messages (map |($ :message) (ctx :history)))
  (assert (= 11 (length messages)))
  (assert (= (string "[compaction-summary]\n\nThe conversation history before this point was compacted into the following summary.\n"
                     "The retained messages below are authoritative; this summary may lag behind them.\n"
                     "Background work may have progressed during compaction; treat resource statuses as last-observed and refresh them before relying on them.\n\n"
                     "<summary>\nAdded a dry_run field to Args in crates/cli/src/deploy.rs. Constraint: never print secrets.\n</summary>")
             (get-in messages [0 :content 0 :text]))
          "the summary yields its digest snapshot to the newer digest message")
  (assert (= "EqQBCkYIBxgCKkBsig==" (get-in messages [1 :content 0 :signature])) "thinking signature kept")
  (assert (= "call_0002" (get-in messages [2 :id])))
  (assert (= "Ran `cargo test -p cli`\n```\ntest result: FAILED. 1 failed\n```\n\nCommand exited with code 101"
             (get-in messages [3 :content 0 :text])))
  (assert (= "[harness-digest]\nprefer small diffs; run cargo test -p cli" (get-in messages [4 :content 0 :text])))
  (assert (deep= @[:error "partial answer"] (map |(get-in (messages 5) $) [[:stop] [:content 0 :text]]))
          "the errored turn is kept with its stop")
  (assert (= "continue" (get-in messages [6 :content 0 :text])))
  (assert (= :user (get-in messages [8 :role])) "the call of entry 7 has no result in the history")
  (assert (= (json-encode {:type :image :mime "image/png" :data "QQ=="}) (json-encode (get-in messages [8 :content 1]))))
  (assert (deep= @[:tool-result "call_missing"] (map (messages 9) [:role :id])) "the orphan result is kept")
  (assert (= "msg_final" (get-in messages [10 :content 0 :signature])))
  (assert (= (json-encode {:items [{:id "1" :text "Add the flag" :status "done"}
                                   {:id "2" :text "Wire dry-run output" :status "in_progress"}
                                   {:id "3" :text "Update docs" :status "pending"}]})
             (json-encode (ctx :todos))))
  # Provenance travels on the message (Rust's api names become the port's protocols).
  (def entry (get (ctx :history) 7))
  (assert (deep= @[:openai :openai-responses "gpt-5"] (map (entry :message) [:provider :api :model])))
  (assert (and (= :tool-use (get-in entry [:message :stop])) (= 3415 (get-in entry [:meta :usage :input]))))
  (assert (deep= @[:anthropic :anthropic-messages "claude-x"] (map (messages 1) [:provider :api :model])))

  # Replay to the same model: the Responses reasoning item, the hashed text id with its
  # phase and the call|item id reach OpenAI as Rust sends them.
  (def r (standard-registry))
  (defn body-for [provider model]
    (json-decode ((provider-request r provider {:model model :messages (visible-messages ctx)}) :body)))
  (def body (body-for :openai "gpt-5"))
  (def items (body :input))
  (def reasoning (find |(= "reasoning" ($ :type)) items))
  (assert (= "gAAAA==" (reasoning :encrypted_content)))
  (def commentary (find |(= "Printing the plan." (get-in $ [:content 0 :text])) items))
  (assert (= (string "msg_" (short-hash (string "msg_" (string/repeat "0123456789abcdef" 5)))) (commentary :id)))
  (assert (= "commentary" (commentary :phase)))
  (def call (find |(= "call_9" ($ :call_id)) items))
  (assert (and (= "call_9" (call :call_id)) (= "fc_9" (call :id))))
  # Replayed as Rust replays it: the errored turn and the orphan result left out, the
  # unanswered call answered with an error before the next prompt.
  (def outputs (filter |(= "function_call_output" ($ :type)) items))
  (assert (deep= @["call_0002" "call_9"] (map |($ :call_id) outputs)))
  (assert (= "No result provided" ((last outputs) :output)))
  (assert (= "and the docs?" (get-in items [(+ 1 (index-of (last outputs) items)) :content 0 :text])))
  (assert (not (string/find "partial answer" (json-encode items))))
  (assert (not (string/find "stray" (json-encode items))))
  # Another OpenAI model gets the reasoning as text and the call without its fc_ item id.
  (def other (body-for :openai "gpt-5.5"))
  (assert (= `{"effort":"none"}` (json-encode (other :reasoning))) "gpt-5.5 without an effort is asked not to think")
  (assert (not (find |(= "reasoning" ($ :type)) (other :input))))
  (assert (find |(= "Check the output path." (get-in $ [:content 0 :text])) (other :input)))
  (def other-call (find |(= "call_9" ($ :call_id)) (other :input)))
  (assert (and other-call (nil? (other-call :id))))
  # Anthropic replays the signed thinking block to the model that wrote it, as text to another.
  (defn claude-first [model] (get-in (body-for :anthropic model) [:messages 1 :content 0]))
  (assert (= {:type "thinking" :thinking "The flag goes in Args." :signature "EqQBCkYIBxgCKkBsig=="}
             (table/to-struct (claude-first "claude-x"))))
  (assert (= {:type "text" :text "The flag goes in Args."} (table/to-struct (claude-first "claude-opus-5-5"))))

  # An existing session is never overwritten.
  (assert (fails? |(import-rust-session (fixture "compacted") log)))

  # Every captured Rust entry shape imports or is reported.
  (def chain (import-rust-session (fixture "captured-chain") (string dir "/chain.jdn")))
  (assert (= 7 (chain :messages)))
  (each kind ["`!!` commands kept out of the model's context" "tree labels" "git state rows"
              "custom rows \"thread_goal_state\" (Rust extension data)" "unknown rows \"agent_status\""
              "content blocks of an unknown shape (kept as their JSON text, as Rust sends them)"
              "compaction whose first kept entry is missing (nothing before it kept)"]
    (assert (get-in chain [:gaps kind]) kind))
  (def foreign (import-rust-session (fixture "foreign-message-shapes") (string dir "/foreign.jdn")))
  (assert (= 3 (foreign :messages)) "the result without a call is kept; replay leaves it out")
  (assert (= 1 (get-in foreign [:gaps "message-level toolCalls lists (a foreign shape Rust does not replay)"])))

  # Untrusted content is data: code in a message stays text, keys the log cannot hold
  # are reported, a file without a header is refused.
  (def hostile (string dir "/hostile.jsonl"))
  (spit hostile (string `{"type":"session","id":"h","timestamp":"t","cwd":"/"}` "\n"
                        `{"type":"message","id":"1","parentId":null,"timestamp":"t","message":{"role":"user","content":"(os/exit 7) ~,(error \"x\")","timestamp":1}}` "\n"
                        `{"type":"message","id":"2","parentId":"1","timestamp":"t","message":{"role":"assistant","content":[{"type":"toolCall","id":"c","name":"eval","arguments":{"a b)(os/exit 3":1}}],"stopReason":"toolUse","timestamp":2}}` "\n"
                        "not json\n"
                        `{"type":"message","id":"3","parentId":"2","timestamp":"t","message":{"role":"user","content":"ok","timestamp":3}}` "\n"))
  (def h (import-rust-session hostile (string dir "/hostile.jdn")))
  (assert (= "(os/exit 7) ~,(error \"x\")" (get-in (open-context (string dir "/hostile.jdn")) [:history 0 :message :content 0 :text])))
  (assert (= 1 (get-in h [:gaps "an assistant message whose JSON keys the port's log cannot hold"])))
  (assert (= 1 (get-in h [:gaps "malformed lines (not JSON objects)"])))
  (spit hostile `{"type":"message","id":"1","message":{"role":"user","content":"x"}}`)
  (assert (fails? |(import-rust-session hostile (string dir "/none.jdn"))))

  # Session lookup by id under the Rust agent dir, and the CLI command.
  (os/mkdir (string dir "/agent"))
  (os/mkdir (string dir "/agent/sessions"))
  (os/mkdir (string dir "/agent/sessions/project"))
  (spit (string dir "/agent/sessions/project/s.jsonl") (slurp (fixture "compacted")))
  (os/mkdir (string dir "/data"))
  (def env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" (string dir "/data") "HOME" dir
            "PRIME_AGENT_CODING_AGENT_DIR" (string dir "/agent")})
  (defn prime [& args]
    (def proc (os/spawn [(os/getenv "PRIME_ODIN") ;args] :pe (merge env {:out :pipe :err :pipe})))
    (def out (:read (proc :out) :all))
    (def err (:read (proc :err) :all))
    {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})
  (def run (prime "import" "0197a3c2"))
  (assert (= 0 (run :exit)) (run :err))
  (assert (string/find "Imported Rust session 0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (run :out)))
  (assert (string/find "--session rust-0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (run :out)))
  (assert (= 11 (length ((open-context (string dir "/data/sessions/rust-0197a3c2-5d1e-7a10-8b2c-3d4e5f607182.jdn")) :history))))
  (def again (prime "import" "0197a3c2"))
  (assert (and (= 1 (again :exit)) (string/find "already exists" (again :err))))
  (def named (prime "import" "--session" "demo" (fixture "compacted")))
  (assert (= 0 (named :exit)) (named :err))
  # The agent dir is the one the settings come from (settings.odin): a leading ~/ is the
  # home directory, as in Rust's get_agent_dir.
  (def tilde (let [proc (os/spawn [(os/getenv "PRIME_ODIN") "import" "--session" "tilde" "0197a3c2"]
                                  :pe (merge env {"PRIME_AGENT_CODING_AGENT_DIR" "~/agent" :out :pipe :err :pipe}))]
               [(:read (proc :out) :all) (:read (proc :err) :all) (os/proc-wait proc)]))
  (assert (= 0 (tilde 2)) (string (tilde 1)))
  (assert (string/find "Imported Rust session 0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (tilde 0)) (string (tilde 0)))
  (def missing (prime "import" "ffffffff"))
  (assert (and (= 1 (missing :exit)) (string/find "no Rust session matches ffffffff" (missing :err))))

  # Rust's agent.db (tests/fixtures/rust-db, written by the Rust release: make-agent-db.sh):
  # a session it created natively, and the fixture files its boot import stored. Read from
  # the database, each imports exactly as its JSONL file does.
  (def agent (string dir "/db-agent"))
  (os/mkdir agent)
  (spit (string agent "/agent.db") (slurp "tests/fixtures/rust-db/agent.db"))
  (os/setenv "PRIME_AGENT_TRANSCRIPT_DB_DIR" nil)
  (defn same-import [source jsonl what]
    (def [a b] [(string dir "/" what "-db.jdn") (string dir "/" what "-file.jdn")])
    (def from-db (import-rust-session source a))
    (def from-file (import-rust-session (fixture jsonl) b))
    (assert (string/has-prefix? (string (source :db) " (/tmp/prime-rust-db-fixture/agent/sessions/") (from-db :source)) what)
    (assert (deep= (put (table/clone from-db) :source nil) (put (table/clone from-file) :source nil)) what)
    (assert (deep= (slurp a) (slurp b)) what)
    from-db)
  (each [selector jsonl] [["0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" "compacted"] ["captured-chain" "captured-chain"]
                          ["foreign-shapes" "foreign-message-shapes"] ["01a28a53" "rust-native"]]
    (def source (rust-session-source selector "/nowhere" agent))
    (assert (= agent (string/slice (source :db) 0 (length agent))) selector)
    (same-import source jsonl jsonl))
  (def native (map |($ :message) ((open-context (string dir "/rust-native-db.jdn")) :history)))
  (assert (deep= @["[bench:hello:fx1] say hello" "Hello from the bench."]
                 (map |(get-in $ [:content 0 :text]) (slice native -3))))
  # --resume's order: exact, then prefix (hex ids also suffix), each in this cwd first.
  (defn id-for [selector cwd] ((rust-session-source selector cwd agent) :id))
  (assert (= "0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (id-for "0197a3c2" "/work/demo")))
  (assert (= "0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (id-for "0197a3c2" "/work/./demo/")))
  (assert (= "0197a3c2-0000-7000-8000-000000000001" (id-for "0197A3C2" "/work/other")))
  (assert (= "0197a3c2-0000-7000-8000-000000000001" (id-for "000000000001" "/work/demo")) "a global suffix match")
  (assert (= "0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (id-for "0197a3c25d1e7a108b2c3d4e5f607182" "/work/other")) "a global exact match beats a local prefix")
  (def ambiguous (protect (rust-session-source "0197a3c2" "/elsewhere" agent)))
  (assert (and (not (ambiguous 0)) (string/find "ambiguous session 0197a3c2" (ambiguous 1))) (ambiguous 1))
  (assert (not ((protect (rust-session-source "chain" "/nowhere" agent)) 0)) "a plain id matches by prefix only")
  # A path is read from the database when it holds that locator; a file it does not hold
  # is read as a file, and found by id beside the database's sessions.
  (assert ((rust-session-source "/tmp/prime-rust-db-fixture/agent/sessions/other-project.jsonl" nil agent) :db))
  (os/mkdir (string agent "/sessions"))
  (spit (string agent "/sessions/loose.jsonl") (string `{"type":"session","id":"loose-1","timestamp":"t","cwd":"/w"}` "\n"))
  (assert (= (string agent "/sessions/loose.jsonl") ((rust-session-source "loose" "/nowhere" agent) :path)))
  # The CLI finds the native session by id.
  (def db-env (merge env {"PRIME_AGENT_CODING_AGENT_DIR" agent}))
  (def by-id (let [proc (os/spawn [(os/getenv "PRIME_ODIN") "import" "01a28a53-3540"] :pe (merge db-env {:out :pipe :err :pipe}))]
               [(:read (proc :out) :all) (:read (proc :err) :all) (os/proc-wait proc)]))
  (assert (= 0 (by-id 2)) (string (by-id 1)))
  (assert (string/find "Imported Rust session 01a28a53-3540-763e-bf31-51e45a5fa172 from " (by-id 0)))
  (assert (deep= (slurp (string dir "/rust-native-file.jdn"))
             (slurp (string dir "/data/sessions/rust-01a28a53-3540-763e-bf31-51e45a5fa172.jdn"))))

  # A running Rust agent: its commits wait in agent.db-wal and it may hold a write
  # transaction. The import reads the last commit and writes nothing; a database locked
  # against readers is reported after the busy timeout. Python's sqlite3 plays the writer.
  (def python (try (do (def p (os/spawn ["python3" "-I" "-c" "import sqlite3"] :p)) (= 0 (os/proc-wait p))) ([_] false)))
  (if (not python)
    (print "skipped: the live-writer checks need python3 with sqlite3")
    (do
      (def live (string dir "/live"))
      (os/mkdir live)
      (spit (string live "/agent.db") (slurp "tests/fixtures/rust-db/agent.db"))
      (defn writer [script]
        (def proc (os/spawn ["python3" "-I" "-c" script (string live "/agent.db")] :p {:in :pipe :out :pipe}))
        (assert (= "ready\n" (string (:read (proc :out) 6))) "the writer is ready")
        proc)
      (def holder (writer ```
import sqlite3, sys
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("pragma wal_autocheckpoint=0")
c.execute("delete from transcript_lines where transcript in (select id from transcripts where session = 'foreign-shapes')")
c.execute("delete from transcripts where session = 'foreign-shapes'")
c.execute("begin immediate")
c.execute("delete from transcript_lines")
print("ready", flush=True)
sys.stdin.read()
c.execute("rollback")
```))
      (def before (map |(slurp (string live "/agent.db" $)) ["" "-wal"]))
      (assert (> (length (before 1)) 0) "the commit is in the WAL")
      (same-import (rust-session-source "0197a3c2-5d1e" "/nowhere" live) "compacted" "live")
      (assert (not ((protect (rust-session-source "foreign-shapes" "/nowhere" live)) 0)) "the WAL's commit is read")
      (assert (deep= before (map |(slurp (string live "/agent.db" $)) ["" "-wal"])) "nothing written")
      (:close (holder :in))
      (assert (= 0 (os/proc-wait holder)))
      (def locker (writer ```
import sqlite3, sys
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("pragma locking_mode=exclusive")
c.execute("begin exclusive")
print("ready", flush=True)
sys.stdin.read()
c.execute("rollback")
```))
      (def locked (protect (rust-session-source "0197a3c2-5d1e" "/nowhere" live)))
      (assert (and (not (locked 0)) (string/find "database is locked" (locked 1))) (string (locked 1)))
      (:close (locker :in))
      (assert (= 0 (os/proc-wait locker)))
      # Seventh review: a database whose transcripts is a view (here an endless one) is
      # refused before any of its rows are read.
      (def hostile (string dir "/hostile"))
      (os/mkdir hostile)
      (def made (os/spawn ["python3" "-I" "-c" ```
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.executescript("""CREATE TABLE transcript_lines(transcript INTEGER, seq INTEGER, bytes BLOB);
INSERT INTO transcript_lines VALUES(-1, 0, 'x');
CREATE VIEW transcripts AS WITH RECURSIVE r(id, locator) AS (SELECT 1, 'x' UNION ALL SELECT id + 1, 'x' FROM r) SELECT id, locator FROM r;""")
c.commit()
``` (string hostile "/agent.db")] :p))
      (assert (= 0 (os/proc-wait made)))
      (def refused (protect (rust-session-source "abc" "/nowhere" hostile)))
      (assert (and (not (refused 0)) (string/find "not both tables" (refused 1))) (string (refused 1))))))

# Seventh review: whatever a database file holds, one statement stops at a deadline and
# its result at a row and a byte cap; the schema is not trusted.
(do
  # A copy: opening the fixture in place would leave its -wal and -shm files beside it.
  (def scratch (string (or (os/getenv "TMPDIR") "/tmp") "/prime-sqlite-limits-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
  (os/mkdir scratch)
  (def db (string scratch "/agent.db"))
  (spit db (slurp "tests/fixtures/rust-db/agent.db"))
  (os/setenv "PRIME_SQLITE_TEST_LIMITS" "300,1000,100000")
  (defer (do (os/setenv "PRIME_SQLITE_TEST_LIMITS" nil)
           (each f (os/dir scratch) (os/rm (string scratch "/" f)))
           (os/rmdir scratch))
    (defn refusal [sql] (let [[ok err] (protect (native/sqlite-read db sql))] (assert (not ok) sql) (string err)))
    (def endless "WITH RECURSIVE r(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM r) ")
    (assert (string/find "ran longer than 300 ms" (refusal (string endless "SELECT count(*) FROM r"))))
    (assert (string/find "exceeds 1000 rows" (refusal (string endless "SELECT x FROM r LIMIT 5000"))))
    (assert (string/find "exceeds 100000 bytes" (refusal (string endless "SELECT zeroblob(1000) FROM r LIMIT 200"))))
    (assert (deep= @[@[0]] (native/sqlite-read db "PRAGMA trusted_schema")))))

(print "Rust session import fixtures passed")
