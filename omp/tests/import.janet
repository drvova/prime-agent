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
                   "errored or aborted assistant turns (Rust does not replay them)" 1
                   "unanswered tool calls (given a \"No result provided\" error result, as Rust replays them)" 1
                   "bookkeeping messages session_slash_command" 1
                   "tool results without a matching call (Rust does not replay them)" 1}
                 (report :gaps))
          (string/format "%j" (report :gaps)))
  (def text (import-report-text report))
  (assert (string/find "Chez Scheme kernel state" text))
  (assert (string/find "2 eval cells kept as history only" text))

  # The log reopens as the context the model saw in Rust.
  (def ctx (open-context log))
  (def messages (map |($ :message) (ctx :history)))
  (assert (= 10 (length messages)))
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
  (assert (= "continue" (get-in messages [5 :content 0 :text])))
  (assert (= (json-encode {:role :tool-result :id "call_9|fc_9" :name "eval" :error true
                           :content [{:type :text :text "No result provided"}]})
             (json-encode (messages 7))))
  (assert (= (json-encode {:type :image :mime "image/png" :data "QQ=="}) (json-encode (get-in messages [8 :content 1]))))
  (assert (= "msg_final" (get-in messages [9 :content 0 :signature])))
  (assert (= (json-encode {:phases [{:name "Tasks" :tasks [{:content "Add the flag" :status "completed"}
                                                         {:content "Wire dry-run output" :status "in_progress"}
                                                         {:content "Update docs" :status "pending"}]}]})
             (json-encode (ctx :todos))) "Rust's todo list is read as OMP's phases")
  (def meta ((get (ctx :history) 6) :meta))
  (assert (and (= "openai" (meta :provider)) (= "gpt-5" (meta :model)) (= :tool-use (meta :stop))
               (= 3415 (get-in meta [:usage :input]))))

  # Replay: the Responses reasoning item, the hashed text id with its phase and the
  # call|item id reach OpenAI as Rust sends them.
  (def r (standard-registry))
  (def body (json-decode ((provider-request r :openai {:model "gpt-5.5" :messages (visible-messages ctx)}) :body)))
  (def items (body :input))
  (def reasoning (find |(= "reasoning" ($ :type)) items))
  (assert (= "gAAAA==" (reasoning :encrypted_content)))
  (def commentary (find |(= "Printing the plan." (get-in $ [:content 0 :text])) items))
  (assert (= (string "msg_" (short-hash (string "msg_" (string/repeat "0123456789abcdef" 5)))) (commentary :id)))
  (assert (= "commentary" (commentary :phase)))
  (def call (find |(= "call_9" ($ :call_id)) items))
  (assert (and (= "call_9" (call :call_id)) (= "fc_9" (call :id))))
  # OMP's catalog: nothing asked sends no effort; thinking off sends the lowest effort
  # (reasoningDisableMode lowest-effort; gpt-5.5's ladder starts at low).
  (assert (nil? (body :reasoning)) "gpt-5.5 without an effort")
  (def off (json-decode ((provider-request r :openai {:model "gpt-5.5" :reasoning :off :messages (visible-messages ctx)}) :body)))
  (assert (= `{"effort":"low"}` (json-encode (off :reasoning))) "gpt-5.5 with thinking off")
  # Anthropic replays the signed thinking block.
  (def claude (json-decode ((provider-request r :anthropic {:model "claude-opus-5-5" :messages (visible-messages ctx)}) :body)))
  (assert (some |(and (dictionary? $) (= "thinking" ($ :type)) (= "EqQBCkYIBxgCKkBsig==" ($ :signature)))
                (get-in claude [:messages 1 :content])))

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
  (assert (= 2 (foreign :messages)))
  (assert (= 1 (get-in foreign [:gaps "message-level toolCalls lists (a foreign shape Rust does not replay)"])))
  (assert (= 1 (get-in foreign [:gaps "tool results without a matching call (Rust does not replay them)"])))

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
  (def env {"OMP_ROOT" (os/cwd) "OMP_DATA" (string dir "/data") "HOME" dir
            "PRIME_AGENT_CODING_AGENT_DIR" (string dir "/agent")})
  (defn prime [& args]
    (def proc (os/spawn [(os/getenv "OMP_BIN") ;args] :pe (merge env {:out :pipe :err :pipe})))
    (def out (:read (proc :out) :all))
    (def err (:read (proc :err) :all))
    {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})
  (def run (prime "import" "0197a3c2"))
  (assert (= 0 (run :exit)) (run :err))
  (assert (string/find "Imported Rust session 0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (run :out)))
  (assert (string/find "--session rust-0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (run :out)))
  (assert (= 10 (length ((open-context (string dir "/data/sessions/rust-0197a3c2-5d1e-7a10-8b2c-3d4e5f607182.jdn")) :history))))
  (def again (prime "import" "0197a3c2"))
  (assert (and (= 1 (again :exit)) (string/find "already exists" (again :err))))
  (def named (prime "import" "--session" "demo" (fixture "compacted")))
  (assert (= 0 (named :exit)) (named :err))
  (def missing (prime "import" "ffffffff"))
  (assert (and (= 1 (missing :exit)) (string/find "export-jsonl" (missing :err)))))

(print "Rust session import fixtures passed")
