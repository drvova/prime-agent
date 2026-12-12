# What the TUI's pickers ask of the daemon, over the wire's method table:
# the model catalog and the settings switches beside it, the session tree
# and its moves, a fork at an entry, and a saved session's delete.
(use ./harness)
(import ../src/session :as session)
(import ../src/branch_summary :as branch-summary)
(import ../src/log :as log)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)
(import ../src/runtime/schedules :as schedules)
(import ../src/cron/store :as store)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-pickers-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)
# The sessions' folder: apart from the agent dirs, so a session's workspace
# checkpoints never copy the other tests' stores (they grew to gigabytes).
(def work (fresh-dir "work"))

(defn- caller [rt]
  (def conn (rpc/make-conn (fn [_] nil)))
  (fn [method params]
    (def r (rpc/dispatch rt conn {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result)))

(defn- prompt [call rt id text]
  (runtime/wait-task rt ((call "session.prompt" {:id id :text text}) :id) 10))

(deftest the-model-catalog-and-the-settings-switches-read-and-write
  (def dir (fresh-dir "catalog"))
  (spit (string dir "/settings.json") (json/encode {:recentModels ["faux/faux"]}))
  (spit (string dir "/auth-accounts.json")
        (json/encode {:version 1 :providers {:anthropic [{:id "a1" :label "work" :credential {:type "api_key" :key "k"}}]
                                             :xai [{:id "x1" :label "only" :credential {:type "api_key" :key "x"}}]}}))
  # anthropic's named credential sits beside its default; xai's is its only one.
  (spit (string dir "/auth.json") (json/encode {:anthropic {:type "api_key" :key "main"}}))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd work :model "faux" :script []}) :id))
    (def c (call "session.model_catalog" {:id sid}))
    (is= @[{:provider "faux" :id "faux"} "off" ["faux/faux"] [] []]
         (map |(if (indexed? $) (tuple/slice $) $) [(c :current) (c :thinkingLevel) (c :recentModels) (c :favoriteModels) (c :scopedModels)]))
    # Faux needs no key; a model's :ref is what set_model takes.
    (is (index-of "faux" (c :configuredProviders)))
    (def sonnet (find |(= ($ :id) "claude-sonnet-5-5") (c :models)))
    (is= ["anthropic" "claude-sonnet-5-5" 200000 true {:input 3 :output 15 :cacheRead 0.3 :cacheWrite 3.75}
          "pay_as_you_go" "anthropic-messages"]
         [(sonnet :provider) (sonnet :ref) (sonnet :contextWindow) (sonnet :reasoning) (sonnet :cost)
          (sonnet :billing) (sonnet :api)])
    (is= "free" ((find |(= ($ :provider) "faux") (c :models)) :billing))
    (is= @{"anthropic" @["work"] "xai" @["only"]} (c :accounts))
    # Only a provider holding several credentials has the account row's choices.
    (is= [@{"anthropic" @[{:id "a1" :label "work"}]} {}] [(c :accountChoices) (c :sessionAccounts)])
    # A session created with the account the picker chose is pinned to it.
    (def pinned ((call "session.create" {:cwd work :model "faux" :script [] :credential "a1"}) :id))
    (is= {"anthropic" "work"} ((call "session.model_catalog" {:id pinned}) :sessionAccounts))
    (throws (call "session.create" {:cwd work :model "faux" :credential "nope"}) "no stored credential is named 'nope'")
    (is= "high" (last (sonnet :thinkingLevels)))
    (call "settings.set_favorite_models" {:favorites ["anthropic/claude-sonnet-5-5"]})
    (call "settings.set_default_model" {:provider "anthropic" :model "claude-haiku-5-5"})
    (def c2 (call "session.model_catalog" {:id sid}))
    (is= [["anthropic/claude-sonnet-5-5"] "anthropic/claude-haiku-5-5"] [(tuple/slice (c2 :favoriteModels)) (c2 :defaultModel)])
    (throws (call "settings.set_favorite_models" {:favorites "x"}) "requires a favorites array")
    # The settings menu's read, and a write of a row that is no live switch.
    (def s (call "session.settings" {:id sid}))
    (is= [true true "all" "one-at-a-time" "auto" "off" [] 95 "user-only"]
         [(s :autoCompaction) (s :autoRetry) (s :steeringMode) (s :followUpMode) (s :transport) (s :thinkingLevel)
          (s :availableThinkingLevels) (s :compactionThreshold) (s :treeFilterMode)])
    (call "session.set_setting" {:id sid :path "treeFilterMode" :value "all"})
    (call "session.set_transport" {:id sid :transport "websocket"})
    (is= ["all" "web-socket"] [((call "session.settings" {:id sid}) :treeFilterMode)
                                ((call "session.settings" {:id sid}) :transport)])
    (throws (call "session.set_setting" {:id sid :path "shellPath" :value "/bin/zsh"}) "shellPath is not a menu setting")
    (throws (call "session.set_setting" {:id sid :path "compaction.thresholdPercent" :value "lots"}) "not a valid value")))

(deftest the-tree-moves-the-leaf-and-the-snapshot-follows
  (def dir (fresh-dir "tree"))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd work :model "faux" :script [{:text "one"} {:code "(+ 1 2)"} {:text "two"}
                                                                       {:text "again"}]}) :id))
    (prompt call rt sid "first")
    (prompt call rt sid "second")
    (def t (call "session.tree" {:id sid}))
    (is= "user-only" (t :filterMode))
    (is= @[["user" "first"] ["assistant" "one"] ["user" "second"] ["call" "[eval: (+ 1 2)]"] ["tool" "[eval] 3"]
           ["assistant" "two"]]
         (map |[($ :kind) ($ :text)] (t :nodes)))
    (def [u1 a1 u2] (map |($ :id) (t :nodes)))
    (is= (get-in t [:nodes 5 :id]) (t :leaf))
    (is= {:messages @[{:entryId u1 :text "first"} {:entryId u2 :text "second"}]} (call "session.fork_messages" {:id sid}))
    # Re-entering the second prompt: the leaf goes to its parent, its text comes back.
    (is= {:cancelled false :editorText "second"} (call "session.navigate_tree" {:id sid :targetId u2}))
    (is= a1 ((call "session.tree" {:id sid}) :leaf))
    (is= @["first" "one"] (map |(let [c (get-in $ [:message :content])] (if (string? c) c ((first c) :text)))
                               ((call "session.snapshot" {:id sid}) :messages)))
    # The next prompt grows a branch from there.
    (prompt call rt sid "other")
    (def t2 (call "session.tree" {:id sid}))
    (is= a1 ((find |(= ($ :text) "other") (t2 :nodes)) :parentId))
    (is= {:cancelled false} (call "session.navigate_tree" {:id sid :targetId (t2 :leaf)}))
    (throws (call "session.navigate_tree" {:id sid :targetId "nope"}) "Entry nope not found")
    # A fork before the second prompt: a new session with what came before it.
    (def f (call "session.fork" {:id sid :entryId u2 :position "before"}))
    (is= "second" (f :selectedText))
    (is= @["first" "one" session/kernel-reset-notice] (map |($ :text) (call "session.messages" {:id (f :id)})))))

(deftest a-move-summarizes-the-branch-it-leaves-and-rewinds-the-files
  (def dir (fresh-dir "rewind"))
  (def work (fresh-dir "rewind-work"))
  (defn file [name] (string work "/" name))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (spit (file "a.txt") "v1")
    (def sid ((call "session.create" {:cwd work :model "faux"
                                      :script [{:text "one"} {:text "two"} {:text "explored the second idea"}]}) :id))
    (prompt call rt sid "first")
    (spit (file "a.txt") "v2")
    (spit (file "b.txt") "made for the second")
    (prompt call rt sid "second")
    # Written after the session's last record: someone else's change.
    (spit (file "c.txt") "not the session's")
    (def [u1 a1 u2 a2] (map |($ :id) ((call "session.tree" {:id sid}) :nodes)))
    (def r (call "session.navigate_tree" {:id sid :targetId a1 :summarize true :customInstructions "the files"
                                          :restoreFiles true}))
    (def t (call "session.tree" {:id sid}))
    (def summary (find |(= ($ :kind) "branch_summary") (t :nodes)))
    (is= {:cancelled false :summaryEntry (summary :id)
          :files {:restored 1 :removed ["b.txt"] :conflicts ["c.txt"]}}
         r)
    (is= [(summary :id) a1] [(t :leaf) (summary :parentId)])
    (def row (find |(= ($ :type) "branch_summary") (session/transcript-rows (rt :store) sid)))
    (is= [(string branch-summary/preamble "explored the second idea") a2 "faux"]
         [(row :summary) (row :fromId) (row :provider)])
    # The summarizer read the branch left (the second prompt and its answer), not the first.
    (is= @[true false true]
         (map |(truthy? (string/find $ (branch-summary/request-text
                                         (branch-summary/collect (session/transcript-rows (rt :store) sid) a2 a1)
                                         "the files")))
              ["[User]: second" "[User]: first" "Additional focus: the files"]))
    (is= @["v1" nil "not the session's"]
         (map |(when (os/stat (file $)) (string (slurp (file $)))) ["a.txt" "b.txt" "c.txt"]))
    # Files only: the conversation stays where it is.
    (is= {:cancelled false :files {:restored 2 :removed [] :conflicts ["c.txt"]}}
         (call "session.navigate_tree" {:id sid :targetId u2 :restoreFiles true :filesOnly true}))
    (is= [(summary :id) "v2"] [((call "session.tree" {:id sid}) :leaf) (string (slurp (file "a.txt")))])))

(deftest the-changes-panel-reads-a-turns-and-the-sessions-files-from-the-checkpoints
  (def dir (fresh-dir "changes"))
  (def work (fresh-dir "changes-work"))
  (spit (string work "/a.txt") "one\n")
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd work :model "faux"
                                      :script [{:code "(fs-write \"a.txt\" \"one\\ntwo\\n\")"} {:text "first done"}
                                               {:code "(fs-write \"b.txt\" \"new\\n\")"} {:text "second done"}]}) :id))
    (prompt call rt sid "first")
    (prompt call rt sid "second")
    (def turn (call "session.changes" {:id sid}))
    (is= ["turn" [{:path "b.txt" :added 1 :removed 0}]] [(turn :scope) (turn :files)])
    (def whole (call "session.changes" {:id sid :scope "session" :path "a.txt"}))
    (is= [{:path "a.txt" :added 1 :removed 0} {:path "b.txt" :added 1 :removed 0}] (whole :files))
    (is (string/find "\n+two" (whole :diff)) (whole :diff))))

(deftest a-turn-that-compacts-still-notes-its-first-entry-for-a-rewind
  # A compaction inside the turn moves the turn's prompt from the position
  # it had when the turn started; the index still notes it (a move back to
  # before that prompt rewinds to the workspace before it).
  (def dir (fresh-dir "rewind-compacted"))
  (def work (fresh-dir "rewind-compacted-work"))
  # The compaction keeps only the turn's own messages.
  (spit (string dir "/settings.json") `{"compaction": {"keepRecentTokens": 1}}`)
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd work :model "faux"
                                      :script [{:text "one"}
                                               {:code "(compact)"}
                                               {:text "the summary"} {:text "two"}]}) :id))
    (prompt call rt sid "first")
    (prompt call rt sid "second")
    (is (find |(= "compaction" ($ :type)) (session/transcript-rows (rt :store) sid)) "the turn compacted")
    (def [u1 a1 u2] (map |($ :id) ((call "session.tree" {:id sid}) :nodes)))
    # The index (one per workspace store under the agent dir's checkpoints/)
    # notes each turn's prompt and its leaf.
    (def store (string dir "/checkpoints/" (first (os/dir (string dir "/checkpoints")))))
    (def noted (map |(first (string/split " " $))
                    (filter |(not= $ "") (string/split "\n" (slurp (string store "/index-" sid))))))
    (is= @[u1 a1 u2 ((call "session.tree" {:id sid}) :leaf)] noted)))

(deftest a-move-whose-summary-fails-leaves-the-lane-running
  (def dir (fresh-dir "summary-fails"))
  (def rt (runtime/make-runtime dir))
  (def conn (rpc/make-conn (fn [_] nil)))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    # The second turn waits on a question; nothing is left in the script for the summary.
    (def sid ((call "session.create" {:cwd work :model "faux" :script [{:text "one"} {:code "(ask \"Go?\")"}]}) :id))
    (prompt call rt sid "first")
    (rpc/dispatch rt conn {:id 1 :method "session.attach" :params {:id sid :userQuestions true}})
    (def sub (bus/subscribe (rt :bus) (string "agent/" sid "/stream")))
    (call "session.prompt" {:id sid :text "second"})
    (ev/with-deadline 10 (while (not= "question_open" (get-in (ev/take (sub :chan)) [:data :type]))))
    (def a1 (get-in (call "session.tree" {:id sid}) [:nodes 1 :id]))
    (throws (call "session.navigate_tree" {:id sid :targetId a1 :summarize true}) "faux script is exhausted")
    (is= false ((runtime/queue-view rt sid) :parked))))

(deftest a-summary-can-be-aborted-and-a-move-labels-its-summary-or-its-target
  (def dir (fresh-dir "summary-abort"))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (def gate (ev/chan 1))
  (def summary-step @{:text "never written" :gate gate})
  (def kept-step @{:text "kept"})
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd work :model "faux"
                                      :script [{:text "one"} {:text "two"}]}) :id))
    # Steps that hold a channel or record what they saw go on the live script
    # (a created session's script is kept as JSON).
    (array/push (get-in rt [:sessions sid :session :script]) summary-step kept-step)
    (prompt call rt sid "first")
    (prompt call rt sid "second")
    (def [u1 a1 u2 a2] (map |($ :id) ((call "session.tree" {:id sid}) :nodes)))
    # The summary waits on its gate; the abort ends the move with nothing written.
    (def moved (ev/chan 1))
    (ev/go (fn [] (ev/give moved (call "session.navigate_tree" {:id sid :targetId a1 :summarize true}))))
    (while (nil? (summary-step :seen)) (ev/sleep 0.01))
    (is= nil (call "session.abort_branch_summary" {:id sid}))
    (is= {:cancelled true :aborted true} (ev/take moved))
    (is= a2 ((call "session.tree" {:id sid}) :leaf))
    # Replaced instructions stand alone; the label goes on the summary.
    (def r (call "session.navigate_tree" {:id sid :targetId a1 :summarize true :customInstructions "only the files"
                                          :replaceInstructions true :label "explored"}))
    (def nodes ((call "session.tree" {:id sid}) :nodes))
    (is= "explored" ((find |(= ($ :id) (r :summaryEntry)) nodes) :label))
    (is (string/has-suffix? "</conversation>\n\nonly the files" ((first (kept-step :seen)) :text)))
    # Without a summary the label goes on the target.
    (call "session.navigate_tree" {:id sid :targetId u1 :label "start"})
    (is= "start" ((find |(= ($ :id) u1) ((call "session.tree" {:id sid}) :nodes)) :label))))

(deftest a-fork-at-an-entry-replaces-the-session-under-its-id
  (def dir (fresh-dir "fork-entry"))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd work :model "faux" :script [{:text "one"} {:text "two"} {:text "after"}]}) :id))
    (prompt call rt sid "first")
    (prompt call rt sid "second")
    (def [u1 a1 u2] (map |($ :id) ((call "session.tree" {:id sid}) :nodes)))
    (throws (call "session.fork_entry" {:id sid :entryId a1 :position "before"}) "Invalid entry ID for forking")
    (def held (get-in rt [:sessions sid :session :lease]))
    (def r (call "session.fork_entry" {:id sid :entryId u2 :position "before"}))
    (is= [false "second"] [(r :cancelled) (r :selectedText)])
    # The lease taken at the open is the one held after: never let go between.
    (is= [(held :token) (held :token)]
         [(get-in rt [:sessions sid :session :lease :token]) ((json/decode (slurp (string (held :dir) "/owner.json"))) :token)])
    # The session goes on under its id from what came before the prompt, with
    # a fresh kernel; its whole conversation is kept as a saved session.
    (is= @["first" "one" session/kernel-reset-notice] (map |($ :text) (call "session.messages" {:id sid})))
    (is= @["user" "assistant" "custom"] (map |($ :kind) ((call "session.tree" {:id sid}) :nodes)))
    (is= @["first" "one" "second" "two"] (map |($ :text) (filter |(index-of ($ :kind) ["user" "assistant"])
                                                                   ((call "session.tree" {:id (r :archive)}) :nodes))))
    (prompt call rt sid "third")
    (is= @["first" "one" "third" "after"]
         (map |($ :text) (filter |(and (index-of ($ :kind) ["user" "assistant"]) (not (string/has-prefix? "[" ($ :text))))
                                ((call "session.tree" {:id sid}) :nodes))))))

(deftest a-label-names-an-entry-under-the-leaf-and-a-blank-one-removes-it
  (def dir (fresh-dir "label"))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd work :model "faux" :script [{:text "one"} {:text "two"}]}) :id))
    (prompt call rt sid "first")
    (def u1 (get-in (call "session.tree" {:id sid}) [:nodes 0 :id]))
    (is= {:session sid :entry u1 :label "start"} (call "session.label" {:id sid :entry u1 :label " start "}))
    (def t (call "session.tree" {:id sid}))
    (def row (last (t :nodes)))
    (is= ["label" "[label: start]" (row :id)] [(row :kind) (row :text) (t :leaf)])
    (is= "start" (get-in t [:nodes 0 :label]))
    (is (string? (get-in t [:nodes 0 :labelTime])))
    # The next turn grows under the label entry; a blank label removes it.
    (prompt call rt sid "second")
    (is= (row :id) ((find |(= ($ :text) "second") ((call "session.tree" {:id sid}) :nodes)) :parentId))
    (call "session.label" {:id sid :entry u1 :label ""})
    (is= nil (get-in (call "session.tree" {:id sid}) [:nodes 0 :label]))
    (throws (call "session.label" {:id sid :entry "nope" :label "x"}) "the session has no entry nope")))

(deftest the-fork-list-holds-an-open-sessions-unsaved-prompt
  (def dir (fresh-dir "fork-unsaved"))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def sid ((call "session.create" {:cwd work :model "faux" :script [{:text "one"}]}) :id))
    (prompt call rt sid "first")
    # A running turn's prompt is in the session's messages before the turn saves it.
    (array/push (get-in rt [:sessions sid :session :messages]) {:role :user :text "still running"})
    (is= @["first" "still running"] (map |($ :text) ((call "session.fork_messages" {:id sid}) :messages)))))

(deftest the-conversation-search-counts-the-needle-in-prompts-and-replies
  (def dir (fresh-dir "search-text"))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def a ((call "session.create" {:cwd work :model "faux" :script [{:text "the Parser is fixed"}]}) :id))
    (prompt call rt a "fix the parser, the PARSER")
    (def b ((call "session.create" {:cwd work :model "faux" :script [{:text "done"}]}) :id))
    (prompt call rt b "rename a file")
    (is= {:hits @[{:id a :count 3}]} (call "sessions.search_text" {:text "parser"}))
    (is= {:hits @[]} (call "sessions.search_text" {:text "parser" :ids [b]}))
    # A running turn's prompt, not saved yet, is searched too.
    (array/push (get-in rt [:sessions b :session :messages]) {:role :user :text "and the parser"})
    (is= {:hits @[{:id b :count 1}]} (call "sessions.search_text" {:text "parser" :ids [b]}))))

(deftest a-session-created-under-a-parent-names-its-transcript
  (def dir (fresh-dir "parent"))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (runtime/shutdown rt)
    (def p ((call "session.create" {:cwd work :model "faux" :script []}) :id))
    (def c ((call "session.create" {:cwd work :model "faux" :script [] :parent p}) :id))
    (def rows (tabseq [r :in ((call "sessions.summaries" {}) :sessions)] (r :id) r))
    (is= [nil (get-in rows [p :path])] [(get-in rows [p :parentSessionPath]) (get-in rows [c :parentSessionPath])])
    (throws (call "session.create" {:cwd work :model "faux" :parent "session_none"}) "no session session_none")))

(deftest a-deleted-sessions-file-goes-to-the-trash-when-a-trash-program-is-there
  (def dir (fresh-dir "trash"))
  (def bin (fresh-dir "trash-bin"))
  (def bin-dir (fresh-dir "trash-can"))
  # A `trash` that moves its operand into the can.
  (spit (string bin "/trash") (string "#!/bin/sh\nshift\nmv \"$1\" " bin-dir "/\n"))
  (os/chmod (string bin "/trash") 8r755)
  (def path (os/getenv "PATH"))
  (def rt (runtime/make-runtime dir))
  (def call (caller rt))
  (defer (do (os/setenv "PATH" path) (runtime/shutdown rt))
    (defn saved-file []
      (def id ((call "session.create" {:cwd work :model "faux" :script []}) :id))
      (def locator ((session/record (rt :store) id) :locator))
      (os/execute ["mkdir" "-p" (string/slice locator 0 (last (string/find-all "/" locator)))] :p)
      (spit locator "{}\n")
      id)
    (def a (saved-file))
    (def b (saved-file))
    (def [file-a file-b] (map |((session/record (rt :store) $) :locator) [a b]))
    (os/setenv "PATH" (string bin ":" path))
    (is= {:session a :deleted true :trash true} (call "session.delete" {:id a}))
    (is= [nil @[(string a ".jsonl")]] [(os/stat file-a) (os/dir bin-dir)])
    # Without one, the file is unlinked.
    (os/setenv "PATH" "/nonexistent")
    (is= [{:session b :deleted true :trash false} nil] [(call "session.delete" {:id b}) (os/stat file-b)])))

(deftest a-saved-session-is-deleted-with-its-jobs
  (def dir (fresh-dir "delete"))
  (def rt (runtime/make-runtime dir))
  (def sch (schedules/start rt))
  (def call (caller rt))
  (defer (do (schedules/stop sch) (runtime/shutdown rt))
    (def sid ((call "session.create" {:cwd work :model "faux" :script [{:text "ok"}]}) :id))
    (prompt call rt sid "hello")
    (call "schedule.add" {:id sid :schedule "every 10m" :prompt "ping"})
    (def keep ((call "session.create" {:cwd work :model "faux" :script []}) :id))
    (is= {:session sid :deleted true :trash false} (call "session.delete" {:id sid}))
    (is= @[keep] (map |($ :id) ((call "sessions.summaries" {}) :sessions)))
    (is= nil (session/record (rt :store) sid))
    (is (empty? (log/read-stream (rt :store) (string "jsonl/" sid))))
    (is= @["cancelled"] (map |($ :status) (filter |(= ($ :activeSessionId) sid) (store/read-jobs (sch :store)))))
    (throws (call "session.delete" {:id sid}) (string "no saved session " sid))
    # The store reopens without it.
    (def again (log/open (string dir "/agent.wal")))
    (is= nil (get-in again [:streams (string "jsonl/" sid)]))
    (log/close again)))

(os/execute ["rm" "-rf" tmp] :p)
(report)
