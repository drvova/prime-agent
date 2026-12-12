# runtime_daemon_e2e's replace.rs against the Janet daemon: a session's
# whole-session replacements over a daemon connection, `session.fork_entry
# {entryId position}` (before a user message, at an entry, onto a missing
# entry, before an entry that is no user message) and `session.import_jsonl`
# (a missing file, a file with no session header, a file whose working
# directory is gone, the same file with the working directory overridden),
# answer as the Rust golden (`daemon_goldens/replacements`) records them
# (the headerless file as import_jsonl's header read refuses it), with its
# errorInfo as the reply's info; each goes on under the same id (the transcript replaced is
# kept as a saved session of its own), and the session's subscriber from
# before the first replacement hears its next turn, which the import keeps.
(use ./harness)
(use ./daemon_bed)
(import ../src/std/json :as json)

(def- at "2026-11-01T00:00:00.000Z")

(defn- jsonl "Rows as transcript text." [rows] (string (string/join (map json/encode rows) "\n") "\n"))

(defn- message [id parent role text]
  {:type "message" :id id :parentId (or parent :null) :timestamp at
   :message (merge {:role role :content [{:type "text" :text text}] :timestamp 1000}
                   (if (= role "assistant")
                     {:api "faux" :provider "faux" :model "faux" :stopReason "stop"
                      :usage {:input 1 :output 1 :cacheRead 0 :cacheWrite 0 :totalTokens 2
                              :cost {:input 0 :output 0 :cacheRead 0 :cacheWrite 0 :total 0}}}
                     {}))})

(defn- seed
  "tree.rs's seeded transcript (u1 a1 u2 a2) of session `id` in `cwd`, under agent dir `dir`'s sessions."
  [dir cwd id]
  (os/mkdir (string dir "/sessions"))
  (spit (string dir "/sessions/" id ".jsonl")
        (jsonl [{:type "session" :version 3 :id id :timestamp at :cwd cwd}
                (message "u1" nil "user" "first question") (message "a1" "u1" "assistant" "first answer")
                (message "u2" "a1" "user" "second question") (message "a2" "u2" "assistant" "second answer")])))

(defn- importable
  "A question and its answer, in a working directory that does not exist, kept outside the sessions dir."
  [gone]
  (def d (fresh-dir "imports"))
  (def t "2026-11-02T00:00:00.000Z")
  (spit (string d "/import.jsonl")
        (jsonl [{:type "session" :version 3 :id "0199a000-0000-7000-8000-00000000000f" :timestamp t :cwd gone}
                {:type "message" :id "i1" :parentId :null :timestamp t
                 :message {:role "user" :content "imported question" :timestamp 1}}
                (merge (message "i2" "i1" "assistant" "imported answer") {:timestamp t})]))
  # A transcript's rows without the header a session file starts with.
  (spit (string d "/headerless.jsonl") (jsonl [(message "h1" nil "user" "no header")]))
  d)

(defn- message-ids [call id]
  (map |($ :id) (filter |(index-of ($ :kind) ["user" "assistant"]) ((call "session.tree" {:id id}) :nodes))))

(deftest the-replacements-answer-and-fork-as-their-golden
  (with-daemon [c call dir "replace"]
    (def sid "0199a000-0000-7000-8000-00000000000d")
    (def gone (string root "/gone"))
    (seed dir root sid)
    (call "sessions.import" {})
    (call "session.open" {:id sid :script [{:text "after the import"}]})
    # The session's one subscriber, from before its first replacement.
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def imports (importable gone))
    (def locator (string dir "/sessions/" sid ".jsonl"))
    (def archives @[])
    (def answers
      (seq [[method params] :in [["session.fork_entry" {:entryId "u2"}]
                                 ["session.last_assistant_text" {}]
                                 ["session.fork_entry" {:entryId "a1" :position "at"}]
                                 ["session.fork_entry" {:entryId "missing" :position "at"}]
                                 ["session.fork_entry" {:entryId "a1"}]
                                 ["session.fork_messages" {}]
                                 ["session.import_jsonl" {:inputPath (string imports "/none.jsonl")}]
                                 ["session.import_jsonl" {:inputPath (string imports "/headerless.jsonl")}]
                                 ["session.import_jsonl" {:inputPath (string imports "/import.jsonl")}]
                                 ["session.import_jsonl" {:inputPath (string imports "/import.jsonl") :cwdOverride root}]
                                 ["session.last_assistant_text" {}]
                                 ["session.fork_messages" {}]]]
        (try (let [r (call method (merge {:id sid} params))]
               # The archives' ids are fresh: the first's transcript is read below.
               (if (and (dictionary? r) (r :archive))
                 (do (array/push archives (r :archive)) (table/to-struct (merge r {:archive "archive"})))
                 r))
          ([err] (if (dictionary? err) err {:message err})))))
    (is= @[{:cancelled false :selectedText "second question" :archive "archive"}
           {:text "first answer"}
           {:cancelled false :archive "archive"}
           {:message "Invalid entry ID for forking"}
           {:message "Invalid entry ID for forking"}
           {:messages [{:entryId "u1" :text "first question"}]}
           {:message (string "File not found: " imports "/none.jsonl")
            :info {:code "session_import_file_not_found" :filePath (string imports "/none.jsonl")}}
           {:message (string "no session header in " imports "/headerless.jsonl")}
           {:message (string "Stored session working directory does not exist: " gone "\nSession file: " locator
                             "\nCurrent working directory: " root)
            :info {:code "missing_session_cwd" :issue {:sessionFile locator :sessionCwd gone :fallbackCwd root}}}
           {:cancelled false :archive "archive"}
           {:text "imported answer"}
           {:messages [{:entryId "i1" :text "imported question"}]}]
         answers)
    # A replacement keeps what it replaced: the seeded transcript is the
    # oldest archive, as it was.
    (is= @["u1" "a1" "u2" "a2"] (message-ids call (first archives)))
    # The session runs on from the import under its id: its subscriber hears
    # the turn, and the transcript keeps it.
    (def t (call "publish" {:topic (string "agent/" sid "/input") :data {:text "and now" :kind "prompt"}}))
    (frames-until c |(= "agent_end" (stream-type $)))
    (is= "done" ((call "task.wait" {:id (t :task) :timeout 20}) :status))
    (is= @[["user" "imported question"] ["assistant" "imported answer"] ["user" "and now"] ["assistant" "after the import"]]
         (filter |(not (string/has-prefix? "[" (last $))) (conversation call sid)))
    (is= root ((call "session.snapshot" {:id sid :shape "state"}) :cwd))))

(remove-root)
(report)
