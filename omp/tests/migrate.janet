# `omp migrate` (agent/migrate.janet): Prime-era data into OMP's formats, written through
# the OMP session writer. Rust fixtures (tests/fixtures/rust-sessions): compacted.jsonl,
# crafted from the shapes of pa-core's compaction_retention fixtures; captured-chain.jsonl,
# pa-types' captured entry shapes chained into one branch; foreign-message-shapes.jsonl,
# pa-types' verbatim. The native JDN logs are written here as the daemon wrote them.
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/omp-migrate-" (os/time) "-"
                 (math/floor (* 1e9 (math/random)))))
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(defn fixture [name] (string "tests/fixtures/rust-sessions/" name ".jsonl"))
(defn messages-of [ctx] (map |($ :message) (ctx :history)))
# A value as plain data: key order, mutability and a false :error flag (OMP writes none)
# do not count.
(defn canon [x]
  (cond
    (dictionary? x) (struct ;(mapcat (fn [[k v]] (if (and (= k :error) (= v false)) [] [k (canon v)])) (pairs x)))
    (indexed? x) (tuple ;(map canon x))
    x))
(defn message-count [path] (count |(= "message" ($ :type)) ((omp-read-session path) :entries)))
(defn same-context? [a b] (deep= (canon (visible-messages a)) (canon (visible-messages b))))
# Every file under root with its contents.
(defn tree [root]
  (def out @{})
  (defn walk [p]
    (case (os/stat p :mode)
      :directory (each n (os/dir p) (walk (string p "/" n)))
      :file (put out p (slurp p))))
  (walk root)
  out)

(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree dir))
  (os/mkdir dir)
  (def dirs (merge (omp-dirs :env {"HOME" dir} :cwd dir) {:session-dir-override (string dir "/scratch")}))

  # --- a Rust session: the context the model saw in Rust ---------------------------------
  (def [records report] (rust-records (fixture "compacted")))
  (assert (= "0197a3c2-5d1e-7a10-8b2c-3d4e5f607182" (report :session)))
  (assert (= "/work/demo" (report :cwd)))
  (assert (= "openai/gpt-5" (report :model)))
  # Every row left out is counted in the report.
  (assert (deep= @{"entries on other branches (only the active branch is migrated)" 1
                   "entries summarized by a compaction (replaced by its summary)" 4
                   "thinking level changes (pass the port's options instead)" 1
                   "model changes (choose --provider/--model when resuming)" 1
                   "Chez kernel state notices (the definitions they list do not exist in the port)" 1
                   "superseded harness_digest messages (Rust replays only the newest)" 1
                   "errored or aborted assistant turns (Rust does not replay them)" 1
                   "unanswered tool calls (given a \"No result provided\" error result, as Rust replays them)" 1
                   "bookkeeping messages session_slash_command" 1
                   "tool results without a matching call (Rust does not replay them)" 1
                   "eval cells kept as history only (their Chez Scheme source is not translated or re-run)" 2
                   "Chez Scheme kernel state (definitions made by earlier cells): eval sessions start empty" 1}
                 (report :gaps))
          (string/format "%j" (report :gaps)))
  (def ctx (replay (new-context) records))
  (def messages (messages-of ctx))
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
  (def rust-todos (json-encode {:phases [{:name "Tasks" :tasks [{:content "Add the flag" :status "completed"}
                                                               {:content "Wire dry-run output" :status "in_progress"}
                                                               {:content "Update docs" :status "pending"}]}]}))
  (assert (= rust-todos (json-encode (ctx :todos))) "Rust's todo list is read as OMP's phases")
  (def meta ((get (ctx :history) 6) :meta))
  (assert (and (= "openai" (meta :provider)) (= "gpt-5" (meta :model)) (= :tool-use (meta :stop))
               (= 3415 (get-in meta [:usage :input]))))

  # Written as an OMP session, it reopens as the same context: the writer is the one
  # serializer, and nothing is lost on the way.
  (def written (write-session records dirs "rust test"))
  (def reopened (open-omp-context (written :path) :dirs dirs))
  (assert (= (written :id) (get-in reopened [:omp :session-id])))
  (assert (same-context? ctx reopened)
          (string/format "the OMP session changes the context:\n%j\n%j" (visible-messages ctx) (visible-messages reopened)))
  (assert (= rust-todos (json-encode {:phases (omp-todo-phases (reopened :todos))})))
  (assert (= "rust test" (get-in (omp-read-session (written :path)) [:header :title])))

  # Replay from the migrated session: the Responses reasoning item, the hashed text id with
  # its phase and the call|item id reach OpenAI as Rust sends them.
  (def r (standard-registry))
  (def body (json-decode ((provider-request r :openai {:model "gpt-5.5" :messages (visible-messages reopened)}) :body)))
  (def items (body :input))
  (def reasoning (find |(= "reasoning" ($ :type)) items))
  (assert (= "gAAAA==" (reasoning :encrypted_content)))
  (def commentary (find |(= "Printing the plan." (get-in $ [:content 0 :text])) items))
  (assert (= (string "msg_" (short-hash (string "msg_" (string/repeat "0123456789abcdef" 5)))) (commentary :id)))
  (assert (= "commentary" (commentary :phase)))
  (def call (find |(= "call_9" ($ :call_id)) items))
  (assert (and (= "call_9" (call :call_id)) (= "fc_9" (call :id))))
  # Anthropic replays the signed thinking block.
  (def claude (json-decode ((provider-request r :anthropic {:model "claude-opus-5-5" :messages (visible-messages reopened)}) :body)))
  (assert (some |(and (dictionary? $) (= "thinking" ($ :type)) (= "EqQBCkYIBxgCKkBsig==" ($ :signature)))
                (get-in claude [:messages 1 :content])))

  # Every captured Rust entry shape migrates or is reported.
  (def [chain-records chain] (rust-records (fixture "captured-chain")))
  (assert (= 7 (length ((replay (new-context) chain-records) :history))))
  (each kind ["`!!` commands kept out of the model's context" "tree labels" "git state rows"
              "custom rows \"thread_goal_state\" (Rust extension data)" "unknown rows \"agent_status\""
              "content blocks of an unknown shape (kept as their JSON text, as Rust sends them)"
              "compaction whose first kept entry is missing (nothing before it kept)"]
    (assert (get-in chain [:gaps kind]) kind))
  (def [foreign-records foreign] (rust-records (fixture "foreign-message-shapes")))
  (assert (= 2 (length ((replay (new-context) foreign-records) :history))))
  (assert (= 1 (get-in foreign [:gaps "message-level toolCalls lists (a foreign shape Rust does not replay)"])))
  (assert (= 1 (get-in foreign [:gaps "tool results without a matching call (Rust does not replay them)"])))

  # Untrusted content is data: code in a message stays text, any JSON key survives (the
  # OMP file is JSON), a malformed line is reported, a file without a header is refused.
  (def hostile (string dir "/hostile.jsonl"))
  (spit hostile (string `{"type":"session","id":"h","timestamp":"t","cwd":"/"}` "\n"
                        `{"type":"message","id":"1","parentId":null,"timestamp":"t","message":{"role":"user","content":"(os/exit 7) ~,(error \"x\")","timestamp":1}}` "\n"
                        `{"type":"message","id":"2","parentId":"1","timestamp":"t","message":{"role":"assistant","content":[{"type":"toolCall","id":"c","name":"eval","arguments":{"a b)(os/exit 3":1}}],"stopReason":"toolUse","timestamp":2}}` "\n"
                        "not json\n"
                        `{"type":"message","id":"3","parentId":"2","timestamp":"t","message":{"role":"user","content":"ok","timestamp":3}}` "\n"))
  (def [hostile-records h] (rust-records hostile))
  (def hostile-written (open-omp-context ((write-session hostile-records dirs "h") :path) :dirs dirs))
  (assert (= "(os/exit 7) ~,(error \"x\")" (get-in hostile-written [:history 0 :message :content 0 :text])))
  (def odd-args (get-in hostile-written [:history 1 :message :content 0 :arguments]))
  (assert (deep= @["a b)(os/exit 3"] (map string (keys odd-args))) (string/format "%q" odd-args))
  (assert (= 1 (get-in h [:gaps "malformed lines (not JSON objects)"])))
  (spit hostile `{"type":"message","id":"1","message":{"role":"user","content":"x"}}`)
  (assert (fails? |(rust-records hostile)))

  # --- a native JDN log: every record kind, replayed through the context API -------------
  (def jdn-log (string dir "/demo.jdn"))
  (defn user [text] {:role :user :content [{:type :text :text text}]})
  (spit jdn-log (string
                  ;(map |(string/format "%j\n" $)
                       [[:entry 0 (user "exact: \"q\"\nnul \x00") nil]
                        [:entry 1 {:role :assistant :content [{:type :tool-call :id "c1" :name "eval" :arguments {:code "1"}}]}
                         {:provider :local :model "glm" :stop :tool-use :usage (usage :input 3 :output 1)}]
                        [:entry 2 {:role :tool-result :id "c1" :name "eval" :content [{:type :text :text "big"}]} nil]
                        [:hide 2]
                        [:entry 3 {:role :assistant :content [{:type :text :text "done"}]} {:provider :local :model "glm" :stop :stop}]
                        [:todos {:items [{:id "1" :text "old" :status "done" :phase "Q"}]}]
                        [:entry 4 (user "next") nil]
                        [:compaction 3 (omp-compaction-summary-message "SUMMARY") {:summary "SUMMARY" :tokensBefore 99}]
                        [:entry 5 {:role :assistant :content [{:type :text :text "after"}]} {:provider :local :model "glm" :stop :stop}]])
                  # A torn final append (a crash mid-write) is ignored.
                  "[:entry 6 {:role :user :con"))
  (def [jdn-recs jdn-report] (jdn-records jdn-log))
  (assert (= "demo" (jdn-report :session)))
  (def jdn-ctx (replay (new-context) jdn-recs))
  (assert (= 6 (length (jdn-ctx :history))))
  (def jdn-written (write-session jdn-recs dirs "demo"))
  (def jdn-reopened (open-omp-context (jdn-written :path) :dirs dirs))
  (assert (same-context? jdn-ctx jdn-reopened)
          (string/format "%j\n%j" (visible-messages jdn-ctx) (visible-messages jdn-reopened)))
  # The file holds every record: all six messages (exact bytes), the eviction, the compaction.
  (def file-entries ((omp-read-session (jdn-written :path)) :entries))
  (def file-messages (seq [e :in file-entries :when (= "message" (e :type))] (e :message)))
  (assert (= 6 (length file-messages)))
  (assert (= "exact: \"q\"\nnul \x00" (get-in file-messages [0 :content])))
  (assert (find |(and (= "custom" ($ :type)) (get-in $ [:data :hide])) file-entries) "the eviction carries over")
  (assert (= "SUMMARY" ((find |(= "compaction" ($ :type)) file-entries) :summary)))
  (assert (string/find "old" (json-encode (jdn-reopened :todos))))
  # Corruption anywhere but the final line refuses the log; so do skipped ids and code.
  (each bad ["[:entry 0 {:role :user :con\n[:entry 1 nil nil]\n"
             "[:entry 1 {:role :user :content [{:type :text :text \"skipped id\"}]} nil]\n"
             "[:hide 0]\n" "(os/exit 3)\n"]
    (spit (string dir "/bad.jdn") bad)
    (assert (fails? |(replay (new-context) ((jdn-records (string dir "/bad.jdn")) 0))) bad))

  # --- providers.jdn: models.yml when lossless, else instructions ------------------------
  (def lossless (providers-yaml [{:id :local :protocol :openai-chat :endpoint (string origin "/v1") :credential "OMP_TEST_KEY"
                                  :headers {"x-a" "b"}}
                                 {:id :local :models {"glm" {:context 1000 :max-output 100 :reasoning false :cost [1 2 0 0]}}}]))
  (assert (deep= @[:local] (lossless :ids)) (string/format "%q" lossless))
  (def decls (omp-provider-declarations (omp-models-redacted "models.yml" (lossless :yaml))))
  (assert (= (json-encode decls)
             (json-encode [{:id :local :protocol :openai-chat :endpoint (string origin "/v1") :credential "omp:local"
                            :headers {"x-a" "b"} :models {"glm" {:context 1000 :max-output 100 :reasoning false :cost [1 2 0 0]}}}]))
          (string/format "%j" decls))
  (def lossy (providers-yaml [{:id :fast :protocol :openai-chat :endpoint "http://x/v1" :shape 1}
                              {:id :ollama :models {"m" {:context 1}}}
                              {:id :ok :protocol :gemini :endpoint "http://y" :models {"g" {:speed 2}}}]))
  (assert (= 3 (length (lossy :losses))) (string/format "%q" lossy))
  (assert (nil? (lossy :yaml)))

  # --- the command: dry run, apply, re-run, resume ---------------------------------------
  (def home (string dir "/home"))
  (def data (string home "/data"))
  (def project (string home "/project"))
  (each d [home data (string data "/sessions") project (string home "/agent") (string home "/agent/sessions")
           (string home "/agent/sessions/p")]
    (os/mkdir d))
  (spit (string data "/sessions/demo.jdn") (slurp jdn-log))
  (spit (string home "/agent/sessions/p/s.jsonl") (slurp (fixture "compacted")))
  (spit (string data "/providers.jdn")
        (string/format "%j" [{:id :local :protocol :openai-chat :endpoint (string origin "/v1") :credential "OMP_TEST_KEY"}
                             {:id :local :models {"glm" {:cost [1 2 0 0]}}}]))
  (def env {"OMP_ROOT" (os/cwd) "OMP_DATA" data "HOME" home "PATH" (os/getenv "PATH")
            "PRIME_AGENT_CODING_AGENT_DIR" (string home "/agent") "OMP_TEST_KEY" "test-secret"
            "OMP_CREDENTIAL_BINDINGS" (string "OMP_TEST_KEY=" origin) "OMP_APPROVAL_KEY_FILE" (string dir "/approval.key")})
  (defn omp [& args]
    (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` project (os/getenv "OMP_BIN") ;args]
                        :pe (merge env {:out :pipe :err :pipe})))
    (def out (:read (proc :out) :all))
    (def err (:read (proc :err) :all))
    {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})
  (def originals (tree home))

  (def dry (omp "migrate" "0197a3c2"))
  (assert (= 0 (dry :exit)) (string (dry :out) (dry :err)))
  (each expected ["Would migrate (dry run" "native session" "demo.jdn -> a new OMP session of" "6 messages"
                  "Rust session" "s.jsonl -> a new OMP session of" "10 messages, last model openai/gpt-5"
                  "not carried over: 1 entries on other branches" "providers.jdn -> " "models.yml (providers local)"]
    (assert (string/find expected (dry :out)) (string expected " missing:\n" (dry :out))))
  (assert (deep= originals (tree home)) "a dry run writes nothing")

  (def applied (omp "migrate" "--apply" "0197a3c2"))
  (assert (= 0 (applied :exit)) (string (applied :out) (applied :err)))
  (def omp-dirs-here (omp-dirs :cwd project :env {"HOME" home}))
  (def sessions (omp-list-sessions omp-dirs-here))
  (assert (= 2 (length sessions)) (string/format "%q\n%s" sessions (applied :out)))
  (def by-title (tabseq [s :in sessions] (s :title) s))
  (assert (= 6 (message-count ((by-title "demo") :path))))
  (assert (= 10 (message-count ((by-title "rust 0197a3c2-5d1e-7a10-8b2c-3d4e5f607182") :path))))
  (eachp [path text] originals (assert (deep= text (slurp path)) (string path " changed")))
  (assert (string/find "providers:\n  \"local\":" (slurp (string home "/.omp/agent/models.yml"))))
  (assert (os/stat (string data "/migrated.json")))

  # Idempotent: a second run skips everything already migrated.
  (def after-apply (tree home))
  (def rerun (omp "migrate" "--apply" "0197a3c2"))
  (assert (= 0 (rerun :exit)) (rerun :out))
  (assert (= 3 (length (string/find-all "  skip " (rerun :out)))) (rerun :out))
  (assert (= 2 (length (omp-list-sessions omp-dirs-here))))
  (assert (deep= after-apply (tree home)) "a re-run writes nothing")

  # A migrated session resumes on OMP's launch path with the migrated provider.
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (def demo-id ((by-title "demo") :id))
  (def resumed (omp "-r" demo-id "-p" "--model" "local/glm" "hi"))
  (assert (= 0 (resumed :exit)) (string (resumed :out) (resumed :err)))
  (assert (string/find "; cost $" (resumed :err)) (resumed :err))
  (assert (= 8 (message-count ((by-title "demo") :path))) "the turn continues the migrated session")

  # An unknown Rust session is refused with how to export one.
  (def missing (omp "migrate" "ffffffff"))
  (assert (and (= 1 (missing :exit)) (string/find "export-jsonl" (missing :err))) (string (missing :out) (missing :err))))

(print "Migration fixtures passed")
