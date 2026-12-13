# The W5 verifier: a Rust install's transcripts (agent.db through the
# sqlite3 program, and a JSONL session file) imported once, listed, resumed
# and written by a Janet session, and exported back byte for byte.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/session_files :as files)
(import ../src/catalog :as catalog)
(import ../src/transcript :as transcript)
(import ../src/runtime/daemon :as daemon)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/daemon_log :as daemon-log)
(import ../src/agent_db :as agent-db)
(import ../src/ai/models :as models)
(import ../src/compaction :as compaction)
(import ./sqlite3_standin :as standin)

(def here (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/test-session-files.janet"))))
(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-files-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(def fixture (string (slurp (string here "/fixtures/rust-session.jsonl"))))
(def fixture-id "0198a2b4-7c1e-7000-8000-000000000001")

(def db-transcript
  (string `{"type":"session","id":"db-session","timestamp":"2026-10-02T09:00:00.000Z","cwd":"/tmp","version":3}` "\n"
          `{"type":"message","id":"d1","parentId":null,"timestamp":"2026-10-02T09:00:01.000Z","message":{"role":"user","content":"kept in the database","timestamp":1790931601000}}` "\n"))

(defn- no-checkpoints
  ```The fixture's sessions run in /tmp: with workspace checkpoints on, each
  turn would copy all of /tmp into the agent dir.```
  [dir]
  (spit (string dir "/settings.json") `{"checkpoints": false}`))

(defn- hex [bytes] (string/join (map |(string/format "%02X" $) bytes)))

(defn- agent-dir-with-install
  ```An agent dir as a Rust install leaves it: a JSONL session file, and an
  agent.db that holds another transcript (served by a stand-in for the
  sqlite3 program, which answers with sqlite3's -json output and records
  how it was called).```
  [name]
  (def dir (string tmp "/" name))
  (os/mkdir dir)
  (no-checkpoints dir)
  (os/mkdir (string dir "/sessions"))
  (os/mkdir (string dir "/sessions/--tmp--"))
  (spit (string dir "/sessions/--tmp--/" fixture-id ".jsonl") fixture)
  (spit (string dir "/agent.db") "SQLite format 3\0")
  (def lines (transcript/split-lines db-transcript))
  (def locator (string dir "/sessions/--tmp--/db-session.jsonl"))
  (standin/install (string dir "/bin")
                   [[agent-db/tables-query (standin/json-output ["name"] [["sessions"] ["transcript_lines"] ["transcripts"]])]
                    [agent-db/locators-query (standin/json-output ["locator" "us"] [[locator 1790931601000000]])]
                    [(agent-db/transcripts-query [locator])
                     (standin/json-output ["locator" "hex"] (map |[locator (hex $)] lines))]])
  dir)

(deftest a-rust-install-is-imported-once
  (def dir (agent-dir-with-install "once"))
  (def st (log/open (string dir "/agent.wal")))
  (def env {"PATH" (string dir "/bin:/usr/bin:/bin")})
  (def file (string dir "/sessions/--tmp--/" fixture-id ".jsonl"))
  (def db-locator (string dir "/sessions/--tmp--/db-session.jsonl"))
  (defn args-of [queries]
    (string/join (map |(string/format "-batch\n-init\n/dev/null\n-readonly\n-json\n%s/agent.db\n%s\n" dir $) queries)))
  (is= {:imported @[file db-locator] :skipped @[] :failed @[] :bytes (+ (length fixture) (length db-transcript))}
       (files/import-all st dir :env env))
  (is= (args-of [agent-db/tables-query agent-db/locators-query (agent-db/transcripts-query [db-locator])])
       (string (slurp (string dir "/bin/args"))))
  # Imported once: the next boot reads the names alone, no transcript's lines.
  (os/rm (string dir "/bin/args"))
  (is= {:imported @[] :skipped @[file db-locator] :failed @[] :bytes 0} (files/import-all st dir :env env))
  (is= (args-of [agent-db/tables-query agent-db/locators-query]) (string (slurp (string dir "/bin/args"))))
  # Without the sqlite3 program only the files are read.
  (def st2 (log/open (string dir "/other.wal")))
  (is= {:imported @[file] :skipped @[] :failed @[] :bytes (length fixture)}
       (files/import-all st2 dir :env {"PATH" "/nonexistent"}))
  (log/close st2)
  # A sqlite3 that fails is reported, and the files still come in.
  (spit (string dir "/bin/sqlite3") "#!/bin/sh\necho 'Error: file is not a database' >&2\nexit 1\n")
  (def st3 (log/open (string dir "/third.wal")))
  (is= {:imported @[file] :skipped @[] :failed @[[(string dir "/agent.db") "sqlite3: Error: file is not a database"]]
        :bytes (length fixture)}
       (files/import-all st3 dir :env env))
  (log/close st3)
  (log/close st))

(deftest an-older-databases-entries-table-is-imported
  # A database migration 2 never ran on keeps its sessions as entries rows:
  # one imported from a file (its locator), one written there (a locator
  # under sessions/), each with or without its file's final newline.
  (def dir (string tmp "/entries"))
  (os/mkdir dir)
  (spit (string dir "/agent.db") "SQLite format 3\0")
  (def lines (transcript/split-lines db-transcript))
  (def source (string dir "/old/imported.jsonl"))
  (def written-header `{"type":"session","id":"written","timestamp":"2026-10-03T09:00:00.000Z","cwd":"/tmp","version":3}`)
  (standin/install (string dir "/bin")
                   [[agent-db/tables-query (standin/json-output ["name"] [["entries"] ["events"] ["sessions"]])]
                    [agent-db/sessions-only-query
                     (standin/json-output ["id" "source" "trailing"] [["db-session" source 1] ["written" nil 0]])]
                    [(agent-db/entries-query ["db-session" "written"])
                     (standin/json-output ["id" "hex"]
                                          [;(map |["db-session" (hex (string/trimr $ "\n"))] lines)
                                           ["written" (hex written-header)]])]])
  (def st (log/open (string dir "/agent.wal")))
  (is= {:imported @[source (string dir "/sessions/written.jsonl")] :skipped @[] :failed @[]
        :bytes (+ (length db-transcript) (length written-header))}
       (files/import-all st dir :env {"PATH" (string dir "/bin")}))
  (is= db-transcript (string/join (session/lines st "db-session")))
  (def out (string tmp "/entries-out"))
  (files/export-jsonl st out :session "written")
  (is= written-header (string (slurp (string out "/written.jsonl"))))
  (log/close st))

(deftest a-version-1-transcript-is-migrated-as-it-comes-in
  # A transcript the TypeScript build wrote (version 1: no header version,
  # entries without ids), which a Rust build migrates and rewrites when it
  # loads it: its rows get ids chained in file order, its compaction's
  # index the id of the entry it keeps from, its header version 3.
  (def dir (string tmp "/v1"))
  (os/mkdir dir)
  (def st (log/open (string dir "/agent.wal")))
  (defer (log/close st)
    (is= :imported
         (files/import-transcript st (string dir "/sessions/v1.jsonl")
                                  (string `{"type":"session","id":"v1-session","timestamp":"2025-01-01T00:00:00.000Z","cwd":"/w"}` "\n"
                                          `{"type":"message","timestamp":"2025-01-01T00:00:01.000Z","message":{"role":"user","content":"first"}}` "\n"
                                          `{"type":"message","timestamp":"2025-01-01T00:00:02.000Z","message":{"role":"user","content":"kept"}}` "\n"
                                          `{"type":"compaction","timestamp":"2025-01-01T00:00:03.000Z","summary":"so far","firstKeptEntryId":"","tokensBefore":10,"details":{"firstKeptEntryIndex":2}}` "\n"
                                          `{"type":"message","timestamp":"2025-01-01T00:00:04.000Z","message":{"role":"user","content":"after"}}` "\n")))
    (def rows (session/transcript-rows st "v1-session"))
    (def [h first-row kept compaction after] rows)
    (is= [3 :null (first-row :id) (kept :id) (compaction :id) (kept :id)]
         [(h :version) (first-row :parentId) (kept :parentId) (compaction :parentId) (after :parentId) (compaction :firstKeptEntryId)])
    (is= @[(string compaction/summary-prefix "so far") "kept" "after"]
         (map |($ :text) (session/load-messages st "v1-session")))))

(deftest a-version-1-migration-reads-only-details-and-skips-rows-rust-does-not-model
  # pa-core's migrate_v1_to_v2 edge cases: a row Rust keeps as Unknown (a
  # type it does not model, or a compaction missing its required fields)
  # takes an id the next row's parent names but keeps its line; only
  # `details.firstKeptEntryIndex` is read (a top-level one stays as it
  # was); index 0 is the header, whose id is the session's.
  (def rows
    (transcript/rows
      (transcript/current-lines
        @[`{"type":"session","id":"v1","timestamp":"2025-01-01T00:00:00.000Z","cwd":"/w"}`
          `{"type":"message","timestamp":"2025-01-01T00:00:01.000Z","message":{"role":"user","content":"first"}}`
          `{"type":"note","text":"kept as written"}`
          `{"type":"message","timestamp":"2025-01-01T00:00:02.000Z","message":{"role":"user","content":"kept"}}`
          `{"type":"compaction","summary":"a","firstKeptEntryId":"","tokensBefore":1,"details":{"firstKeptEntryIndex":0}}`
          `{"type":"compaction","summary":"b","firstKeptEntryId":"","tokensBefore":1,"firstKeptEntryIndex":1,"details":{"firstKeptEntryIndex":3}}`
          `{"type":"compaction","summary":"c","firstKeptEntryIndex":1}`])))
  (def [h first-row note kept from-header from-details unmodelled] rows)
  (is= [{:type "note" :text "kept as written"} true
        "v1" (kept :id) 1 {:type "compaction" :summary "c" :firstKeptEntryIndex 1}]
       [(json/decode (transcript/line note)) (and (string? (kept :parentId)) (not= (kept :parentId) (first-row :id)))
        (from-header :firstKeptEntryId) (from-details :firstKeptEntryId) (from-details :firstKeptEntryIndex)
        (json/decode (transcript/line unmodelled))]))

(deftest an-imported-session-is-listed-resumed-written-and-exported
  (def dir (agent-dir-with-install "resume"))
  (def st (log/open (string dir "/agent.wal")))
  (files/import-all st dir :env {"PATH" (string dir "/bin")})
  (def file (string dir "/sessions/--tmp--/" fixture-id ".jsonl"))
  # Listed: the catalog folds the imported rows, the most recently written
  # first (the file, written now, after the database's transcript).
  (def rows ((catalog/page st) :rows))
  (is= @[fixture-id "db-session"] (map |($ :id) rows))
  (def row (first rows))
  (is= {:path file :id fixture-id :cwd "/tmp" :rlmDepth 0 :created "2026-10-01T10:00:00.000Z"
        :modified "2026-10-01T10:00:05.000Z" :messageCount 4 :firstMessage "What does deploy.rs export?"
        :state :null :name "deploy question" :model {:provider "anthropic" :modelId "claude-x"}
        :usage {:inputTokens 7215 :outputTokens 320 :cost (+ 0.0145 0.0117)}}
       row)
  # Exported untouched: the file's own bytes, its missing last newline included.
  (def out1 (string tmp "/out1"))
  (is= {:written @[(string out1 "/" fixture-id ".jsonl")] :unchanged @[] :failed @[]}
       (files/export-jsonl st out1 :session "0198a2b4"))
  (is= fixture (string (slurp (string out1 "/" fixture-id ".jsonl"))))
  # Resumed: the transcript's conversation and the one-time notice, on the
  # model it names, though this build's catalog lacks it: built on its
  # provider's template (as Rust's build_fallback_model does), not the
  # :model given for a session without one.
  # The transcript's working directory is /tmp, which is no project
  # workspace: the turn records no checkpoint of it (src/checkpoints.janet).
  (def s (session/open st fixture-id {:dir dir :model "faux" :script @[{:text "Still `deploy`."}]}))
  (is= ["What does deploy.rs export?" "Reading it." "pub fn deploy() {}" "It exports `deploy`." session/kernel-reset-notice]
       (tuple/slice (map |($ :text) (s :messages))))
  (is= "anthropic/claude-x" (s :model-id))
  (is= {:id "claude-x" :name "claude-x" :provider :anthropic :api "anthropic-messages"}
       (let [m (models/find-model "anthropic/claude-x")] {:id (m :id) :name (m :name) :provider (m :provider) :api (m :api)}))
  # The turn below runs offline, on the faux model the session switches to.
  (put s :model-id "faux")
  # Written: the turn's rows hang under the imported leaf.
  (session/turn st s "and now?")
  (session/close s)
  (def saved (session/transcript-rows st fixture-id))
  (is= ["00000005" "user" "assistant"]
       [(get-in saved [6 :parentId]) (get-in saved [7 :message :role]) (get-in saved [8 :message :role])])
  (is= "and now?" (get-in saved [7 :message :content]))
  # Exported again: the original bytes, a newline, then the new rows; a Rust
  # reader parses every line.
  (def out2 (string tmp "/out2"))
  (is= {:written @[(string out2 "/sessions/--tmp--/" fixture-id ".jsonl") (string out2 "/sessions/--tmp--/db-session.jsonl")]
        :unchanged @[] :failed @[]}
       (files/export-jsonl st out2 :base dir))
  (def exported (string (slurp (string out2 "/sessions/--tmp--/" fixture-id ".jsonl"))))
  (is (string/has-prefix? (string fixture "\n") exported))
  (is= (length saved) (length (transcript/split-lines exported)))
  (is= db-transcript (string (slurp (string out2 "/sessions/--tmp--/db-session.jsonl"))))
  # A file already there: the same bytes are unchanged, others are refused.
  (is= {:written @[] :unchanged @[(string out1 "/db-session.jsonl")] :failed @[]}
       (do (spit (string out1 "/db-session.jsonl") db-transcript)
         (files/export-jsonl st out1 :session "db-")))
  (is= {:written @[] :unchanged @[] :failed @[[file (string out1 "/" fixture-id ".jsonl exists with other content")]]}
       (files/export-jsonl st out1 :session fixture-id))
  (throws (files/export-jsonl st out1 :session "nope") "no saved session has the id nope")
  # A relative `out` gets its directories made as an absolute one does.
  (def here-before (os/cwd))
  (os/cd tmp)
  (def relative (defer (os/cd here-before) (files/export-jsonl st "rel/out" :session "db-")))
  (is= {:written @["rel/out/db-session.jsonl"] :unchanged @[] :failed @[]} relative)
  (is= db-transcript (string (slurp (string tmp "/rel/out/db-session.jsonl"))))
  (session/create st :cwd "/tmp" :id "db-other")
  (throws (files/export-jsonl st out1 :session "db") "db is the start of several session ids: db-other, db-session")
  (log/close st))

(deftest a-cold-process-folds-only-what-the-info-sidecar-does-not-hold
  (def st (log/open (string tmp "/sidecar.wal")))
  (files/import-transcript st "/x/side.jsonl" fixture)
  (def key (string "catalog/info/" fixture-id))
  # A cold fold keeps its state for the next process.
  (def row (catalog/info st fixture-id))
  (def kept (log/get-key st key))
  (is= [catalog/info-sidecar-version (length (session/lines st fixture-id))] [(kept :version) (kept :consumed)])
  (put st :catalog nil)
  (is= row (catalog/info st fixture-id))
  # The next process starts from the kept state and folds only the rows
  # appended since: a kept count of 40 messages shows through.
  (def unhex |(let [b @""] (loop [i :range [0 (length $) 2]] (buffer/push-byte b (scan-number (string/slice $ i (+ i 2)) 16))) b))
  (def acc (unmarshal (unhex (kept :state))))
  (put acc :message-count 40)
  (log/put-key st key (merge kept {:state (string/join (map |(string/format "%02x" $) (marshal acc)))}))
  (put st :catalog nil)
  (session/append-line st fixture-id
                       `{"type":"message","id":"00000006","parentId":"00000005","timestamp":"2026-10-01T10:00:06.000Z","message":{"role":"user","content":"more","timestamp":1790848806000}}`)
  (is= 41 ((catalog/info st fixture-id) :messageCount))
  # One whose last folded line is not the transcript's is a cold fold.
  (log/put-key st key (merge (log/get-key st key) {:last-crc 0}))
  (put st :catalog nil)
  (is= 5 ((catalog/info st fixture-id) :messageCount))
  (log/close st))

(deftest a-fork-copies-the-branch-to-its-point
  (def st (log/open (string tmp "/fork.wal")))
  (files/import-transcript st "/x/s.jsonl" fixture)
  (def before (session/fork-transcript st fixture-id "f1" :entry-id "00000005" :position "at"))
  (is= {:id "f1"} before)
  (is= ["00000001" "00000002" "00000003" "00000004" "00000005"]
       (tuple/slice (map |($ :id) (drop 1 (session/transcript-rows st "f1")))))
  (is= "/x/s.jsonl" ((first (session/transcript-rows st "f1")) :parentSession))
  (def at-user (session/fork-transcript st fixture-id "f2" :entry-id "00000001"))
  (is= {:id "f2" :selected-text "What does deploy.rs export?"} at-user)
  (is= 1 (length (session/transcript-rows st "f2")))
  (throws (session/fork-transcript st fixture-id "f3" :entry-id "00000002") "Invalid entry ID for forking")
  (log/close st))

(deftest a-navigation-moves-the-leaf-and-new-rows-branch-from-it
  (def dir (string tmp "/navigate"))
  (os/mkdir dir)
  (no-checkpoints dir)
  (def st (log/open (string dir "/agent.wal")))
  (files/import-transcript st (string dir "/sessions/n.jsonl") fixture)
  (def s (session/open st fixture-id {:dir dir :model "faux" :script @[{:text "Again."}]}))
  (put s :model-id "faux")
  # Onto the tool result: it becomes the leaf, and the conversation ends there.
  (is= {:leaf "00000003"} (session/navigate st s "00000003"))
  (is= ["What does deploy.rs export?" "Reading it." "pub fn deploy() {}"]
       (tuple/slice (map |($ :text) (s :messages))))
  # Onto the first user message: re-entered, its text handed back, the leaf at the root.
  (is= {:leaf :null :text "What does deploy.rs export?"} (session/navigate st s "00000001"))
  (is= @[] (s :messages))
  (throws (session/navigate st s "nope") "Entry nope not found")
  # The next turn's rows start a new branch from the root.
  (session/turn st s "a new question")
  (session/close s)
  (def rows (session/transcript-rows st fixture-id))
  (def asked (find |(= (get-in $ [:message :content]) "a new question") rows))
  (is= :null (asked :parentId))
  (is= ["a new question" "Again."]
       (tuple/slice (map |($ :text) (session/load-messages st fixture-id))))
  (log/close st))

(deftest the-daemon-imports-at-boot-off-its-serving-path
  (def dir (agent-dir-with-install "daemon"))
  (def d (daemon/start dir :launch-env {"PATH" (string dir "/bin")}))
  (defer ((d :stop))
    (def report (ev/with-deadline 30 (ev/take (d :imported))))
    (is= 2 (length (report :imported)))
    (is= [fixture-id "db-session"] (tuple/slice (sort (map |($ :id) (runtime/list-sessions (d :runtime))))))
    # The report reaches the daemon log.
    (is= @[(string/format "runtime daemon: transcript import: 2 session file(s) imported (%d bytes), 0 already stored, 0 failed"
                          (+ (length fixture) (length db-transcript)))]
         (map |(string/slice $ 25) (filter |(string/find "transcript import" $)
                                           (string/split "\n" (slurp (daemon-log/path dir))))))))

(deftest a-stop-ends-a-held-boot-import
  # history_import.rs a_stop_ends_a_held_boot_import: a daemon's stop ends
  # its boot import at the next file, and no transcript lands.
  (def dir (string tmp "/held-import"))
  (os/mkdir dir)
  (os/mkdir (string dir "/sessions"))
  (spit (string dir "/sessions/" fixture-id ".jsonl") fixture)
  (def hold (string dir "/hold"))
  (spit hold "")
  (def d (daemon/start dir :launch-env {"PRIME_AGENT_TEST_IMPORT_HOLD" hold}))
  (def stopped (protect
                 (ev/with-deadline 30 (while (not (os/stat (string hold ".held"))) (ev/sleep 0.02)))
                 (ev/with-deadline 30 ((d :stop)))))
  (os/rm hold)
  (is= [true true] [(first stopped) (truthy? (d :stopped))])
  (def st (log/open (string dir "/agent.wal")))
  (defer (log/close st)
    (is= [nil nil] [(log/get-key st (string "session/" fixture-id))
                    (log/get-key st (string "import/" dir "/sessions/" fixture-id ".jsonl"))])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
