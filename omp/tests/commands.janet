# OMP's slash commands as one daemon registry (agent/daemon.janet): help and completion
# derive from it, and each command acts on the OMP session file the way OMP does — checked
# by reading the file back (agent/session.janet), through an in-process daemon against
# the loopback fixture server.
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def data (string (or (os/getenv "TMPDIR") "/tmp") "/prime-commands-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))

(def home (os/getenv "HOME"))
(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree data) (os/setenv "HOME" home))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir data)
  (os/setenv "HOME" data)
  (def project (string data "/project"))
  (each d [project (string project "/.omp") (string project "/.omp/commands")] (os/mkdir d))
  (spit (string project "/.omp/commands/greet.md") "---\ndescription: greet someone\n---\nSay hello to $1")
  (def dirs (data-dirs :cwd project))

  (def registry (standard-registry))
  (each id [:script :script2]
    (define-provider registry {:id id :protocol :openai-chat :endpoint (string origin "/script") :credential "OMP_TEST_KEY"}))
  (define-models registry :script {"m" {:name "Scripted" :context 2000 :reasoning true}})
  (define-models registry :script2 {"m" {:name "Scripted two" :context 4000 :reasoning true}})

  (var daemon (new-daemon {:registry registry :omp true}))
  (defn registry-of [] (get-in daemon [:config :runtime]))
  (defn send [session text &opt extra]
    (def seen @[])
    (daemon-local daemon (merge {:type "prompt" :session session :text text :cwd project :provider "script" :model "m"}
                                (or extra {}))
                  |(array/push seen $))
    seen)
  (defn said [seen] (string/join (seq [m :in seen :when (= "text" (m :type))] (m :delta))))
  (defn actions [seen] (mapcat |($ :actions) (filter |(= "command" ($ :type)) seen)))
  (defn state-of [seen] (find |(= "state" ($ :type)) seen))
  (defn ok [seen] (assert (= "complete" ((find |(= "done" ($ :type)) seen) :status)) (string/format "%q" seen)) seen)
  (defn session-file [] ((first (list-sessions dirs)) :path))
  (defn texts [path &opt leaf]
    (map |(text-of (get-in $ [:message :content]))
         ((session-context (read-session path) :leaf leaf) :entries)))

  # The registry: help lists every command with its arguments and aliases; the clients'
  # "commands" request gives the same list and the session's file commands.
  (def help (said (ok (send "s1" "/help"))))
  (each c (command-list (registry-of))
    (assert (string/find (string "/" (c :name)) help) (c :name))
    (assert (string/find (c :description) help) (c :description)))
  (assert (string/find "/model [selector]" help) help)
  (assert (string/find "(also /models)" help) help)
  (assert (string/find "/greet  greet someone" help) help)
  (def listing @[])
  (daemon-local daemon {:type "commands" :session "s1" :cwd project} |(array/push listing $))
  (assert (deep= (map |($ :name) (command-list (registry-of))) (map |($ :name) ((first listing) :commands))))
  (assert (find |(= "greet" ($ :name)) ((first listing) :inputs)) (string/format "%q" listing))
  (assert (all |(and (string? ($ :name)) (string? ($ :description))) (command-list (registry-of))))
  (assert (= "help" (((find-command "/help" (registry-of)) 0) :name)))
  (assert (= "fast" ((find-command "/models  fast" (registry-of)) 1)) "aliases and arguments")
  (assert (nil? (find-command "/skill:x" (registry-of))) "skills and unknown names are not commands")

  # Unknown /names and file commands reach the model as OMP sends them.
  (assert (= "echo: hello" (said (ok (send "s1" "hello")))))
  (assert (= "echo: /nonsense x" (said (ok (send "s1" "/nonsense x")))))
  (assert (= "echo: Say hello to Bob" (said (ok (send "s1" "/greet Bob")))))
  (def path (session-file))
  (def id (get-in (read-session path) [:header :id]))

  # /model: without an argument a picker (interactive) or the list (print mode); with one the
  # model switches mid-session, recorded as OMP's model_change, and the next turn uses it.
  (def picker (first (actions (ok (send "s1" "/model" {:interactive true})))))
  (assert (= "picker" (picker :action)))
  (assert (= "/model" (picker :command)))
  (assert (deep= @["script/m"] (map |($ :value) (filter |($ :current) (picker :items)))) (string/format "%q" picker))
  (assert (string/find "script2/m" (said (send "s1" "/model"))))
  (def switched (ok (send "s1" "/model script2/m")))
  (assert (string/find "Model: script2/m" (said switched)) (said switched))
  (assert (= "script2" ((state-of switched) :provider)))
  (assert (= 4000 ((state-of switched) :context-window)))
  (assert (= "echo: after switch" (said (ok (send "s1" "after switch")))))
  (def after (read-session path))
  (def change (last (filter |(= "model_change" ($ :type)) (after :entries))))
  (assert (= "script2/m" (change :model)) (string/format "%q" change))
  (def last-reply (last (filter |(= "assistant" (get-in $ [:message :role])) (after :entries))))
  (assert (= "script2" (get-in last-reply [:message :provider])) "the turn after the switch ran on script2")
  (assert (= "error" ((find |(= "done" ($ :type)) (send "s1" "/model zzzz-nothing")) :status)))

  # /thinking (alias of /effort) writes thinking_level_change; the state follows.
  (def thought (ok (send "s1" "/thinking low")))
  (assert (= "low" ((state-of thought) :thinking)))
  (assert (deep= @["off" "minimal" "low" "medium" "high" "xhigh" "max"] ((state-of thought) :levels)))
  (def level-change (last (filter |(= "thinking_level_change" ($ :type)) ((read-session path) :entries))))
  (assert (= "low" (level-change :thinkingLevel)))
  (assert (= "error" ((find |(= "done" ($ :type)) (send "s1" "/effort loud")) :status)))

  # Reopened by another daemon (a new process): the session continues on the model and
  # thinking level it recorded, unless the request pins its model (an explicit --model).
  (daemon-close daemon)
  (set daemon (new-daemon {:registry registry :omp true}))
  (def reopened (ok (send id "/session")))
  (assert (= "script2" ((state-of reopened) :provider)) (string/format "%q" (state-of reopened)))
  (assert (= "low" ((state-of reopened) :thinking)))
  (def info (said reopened))
  (each part [(string "id:     " id) path "messages: 4 user, 4 assistant" "cost:"] (assert (string/find part info) info))
  (assert (string/find "script2/m" (said (ok (send id "/usage")))))
  (assert (= "No todos." (said (ok (send id "/todo")))))
  (assert (string/find "system prompt:" (said (ok (send id "/context")))))
  (daemon-close daemon)
  (set daemon (new-daemon {:registry registry :omp true}))
  (assert (= "script" ((state-of (ok (send id "/session" {:pin-model true}))) :provider)) "a pinned model wins")
  (daemon-close daemon)
  (set daemon (new-daemon {:registry registry :omp true}))

  # /branch: the session's user messages; choosing one moves the leaf before it (its text back
  # in the editor), durably (activeLeafId), and the next message branches from there.
  (def tree (first (actions (ok (send id "/branch" {:interactive true})))))
  (assert (deep= @["hello" "/nonsense x" "Say hello to Bob" "after switch"] (map |($ :label) (tree :items))) (string/format "%q" tree))
  (def target ((tree :items) 1))
  (def target-entry (get-in (read-session path) [:by-id (target :value)]))
  (def moved (ok (send id (string "/rewind " (target :value)))))
  (assert (deep= @[{:action "reload"} {:action "editor" :text "/nonsense x"}] (actions moved)) (string/format "%q" (actions moved)))
  (def moved-file (read-session path))
  (assert (= (target-entry :parentId) (session-leaf-id moved-file)) "the leaf is the chosen message's parent, on disk")
  (assert (= (target-entry :parentId) ((last (moved-file :entries)) :activeLeafId)))
  (assert (deep= @["hello" "echo: hello"] (texts path)))
  (assert (= "echo: branched" (said (ok (send id "branched")))))
  (def branched (read-session path))
  (def new-user (find |(= "branched" (get-in $ [:message :content])) (branched :entries)))
  (assert (= (target-entry :parentId) (new-user :parentId)) "the new message branches from the moved leaf")
  (assert (deep= @["hello" "echo: hello" "branched" "echo: branched"] (texts path)))
  (assert (= 5 (length (session-user-messages branched))) "the old path stays in the tree")
  (assert (string/find "No user messages" (said (ok (send "fresh-one" "/branch")))))
  (assert (= "error" ((find |(= "done" ($ :type)) (send id "/branch ffffffff")) :status)))

  # /tree: the whole tree as OMP's selector shows it (settings entries hidden): a line stays
  # at its depth, the branches of the fork go one deeper, the leaf is the current item;
  # choosing an assistant reply makes it the leaf.
  (def whole (first (actions (ok (send id "/tree" {:interactive true})))))
  (def labels (map |($ :label) (whole :items)))
  (assert (deep= @["user: hello" "assistant: echo: hello" "  user: /nonsense x" "  assistant: echo: /nonsense x"]
                 (array/slice labels 0 4)) (string/format "%q" labels))
  (assert (has-value? labels "  user: branched") (string/format "%q" labels))
  (def leaf-item (find |($ :current) (whole :items)))
  (assert (= "  assistant: echo: branched" (leaf-item :label)) (string/format "%q" leaf-item))
  (assert (= (session-leaf-id branched) (leaf-item :value)))
  (def reply-row ((whole :items) 1))
  (assert (deep= @[{:action "reload"}] (actions (ok (send id (string "/tree " (reply-row :value)))))))
  (assert (= (reply-row :value) (session-leaf-id (read-session path))) "an assistant entry becomes the leaf")
  (assert (deep= @["hello" "echo: hello"] (texts path)))
  (def listed-tree (said (ok (send id "/tree"))))
  (assert (string/find (string (reply-row :value) " @ assistant: echo: hello") listed-tree) listed-tree)
  (ok (send id (string "/tree " (leaf-item :value))))
  (assert (deep= @["hello" "echo: hello" "branched" "echo: branched"] (texts path)) "and back")

  # /fork: a new session file with the root-to-leaf path, naming its parent as OMP does.
  # The history's spills (local://N.log) come along, so its references still hold.
  (def source-spills (string (string/slice path 0 -7) "/local"))
  (os/mkdir (string/slice path 0 -7))
  (os/mkdir source-spills)
  (spit (string source-spills "/0.log") "the source's output\n")
  (def forked (actions (ok (send id "/fork"))))
  (def fork-id ((first forked) :session))
  (assert (= "switch" ((first forked) :action)))
  (def fork-path (find-session-file dirs fork-id))
  (def fork (read-session fork-path))
  (assert (= path (get-in fork [:header :parentSession])))
  (assert (= "fork" (get-in fork [:header :forkTrigger])))
  (assert (deep= (map |($ :id) (session-branch branched)) (map |($ :id) (fork :entries))) "exactly the branch's entries")
  (assert (fork :title-slot) "with its title slot")
  (assert (deep= @["hello" "echo: hello" "branched" "echo: branched"] (texts fork-path)))
  (assert (deep= @["0.log"] (os/dir (string (string/slice fork-path 0 -7) "/local"))))
  (assert (= "the source's output\n" (string (slurp (string (string/slice fork-path 0 -7) "/local/0.log")))))
  (assert (= "echo: in the fork" (said (ok (send fork-id "in the fork")))))
  (assert (= 6 (length (texts fork-path))))
  (assert (= 4 (length (texts path))) "the source is unchanged")

  # /rename: title_change, and the 256-byte title slot rewritten in place.
  (def size-before (os/stat path :size))
  (ok (send id "/rename A better title"))
  (def renamed (read-session path))
  (assert (= "A better title" (get-in renamed [:header :title])))
  (assert (= 256 (+ 1 (string/find "\n" (slurp path)))) "the slot keeps its size")
  (assert (= "title_change" ((last (renamed :entries)) :type)))
  (assert (> (os/stat path :size) size-before))
  (assert (= "A better title" ((state-of (ok (send id "still writable"))) :title)) "appends continue after the rewrite")
  (assert (= "error" ((find |(= "done" ($ :type)) (send id "/rename")) :status)))

  # /clear: OMP's reset_boundary; the context starts after it, the history stays.
  (def cleared (ok (send id "/clear")))
  (assert (deep= @[{:action "clear"}] (actions cleared)))
  (assert (= "reset_boundary" ((last ((read-session path) :entries)) :type)))
  (assert (empty? (texts path)))
  (ok (send id "fresh start"))
  (assert (deep= @["fresh start" "echo: fresh start"] (texts path)))
  (assert (> (length ((read-session path) :entries)) 10))

  # /export: the active branch as one HTML page, every text escaped.
  (ok (send id "/rename <b>Title</b>"))
  (def exported (said (ok (send id "/export"))))
  (def html-path (string project "/omp-session-" (string/slice (last (string/split "/" path)) 0 -7) ".html"))
  (assert (= (string "Session exported to: " html-path) exported) exported)
  (def html (slurp html-path))
  (each part ["<title>&lt;b&gt;Title&lt;/b&gt;</title>" "echo: fresh start" "<div class=\"m user\">"]
    (assert (string/find part html) part))
  (assert (not (string/find "<b>Title" html)))
  (ok (send id (string "/export " data "/out.html")))
  (assert (os/stat (string data "/out.html")))

  # /dump and /copy: text without a clipboard, a copy action for an interactive client.
  (def dumped (said (ok (send id "/dump"))))
  (each part ["## Configuration\n\nModel: script" "## User\n\nfresh start" "## Assistant\n\necho: fresh start"]
    (assert (string/find part dumped) dumped))
  (def dump-actions (actions (ok (send id "/dump" {:interactive true}))))
  (assert (= dumped ((first dump-actions) :text)))
  (assert (= "echo: fresh start" (said (ok (send id "/copy")))))
  (assert (deep= @[{:action "copy" :text "echo: fresh start"}] (actions (ok (send id "/copy" {:interactive true})))))
  (assert (= "No code block to copy." (said (ok (send id "/copy code")))))
  (ok (send id "see https://example.com/docs.\n```\nmake test\n```"))
  (ok (send id "RUN:(+ 1 2)"))
  (assert (= "(+ 1 2)" (said (ok (send id "/copy cmd")))))
  (assert (= "https://example.com/docs" (said (ok (send id "/copy link")))))
  (assert (= "make test" (said (ok (send id "/copy code")))))
  (assert (= "error" ((find |(= "done" ($ :type)) (send id "/copy everything")) :status)))

  # /tools, /mcp, /hotkeys, /theme.
  (assert (string/find "* eval" (said (ok (send id "/tools")))))
  (assert (= "No MCP servers configured." (said (ok (send id "/mcp")))))
  (assert (deep= @[{:action "hotkeys"}] (actions (ok (send id "/hotkeys" {:interactive true})))))
  (assert (deep= @[{:action "theme" :name "light"}] (actions (ok (send id "/theme light" {:interactive true})))))
  (assert (deep= @[{:action "theme"}] (actions (ok (send id "/theme" {:interactive true})))))

  # /settings: the effective settings; KEY VALUE overrides one for this daemon session (the
  # agent reopens on it), the files stay as they are.
  (spit (string project "/.omp/config.yml") "compaction:\n  enabled: true\n")
  (assert (= "compaction.enabled = true" (said (ok (send id "/settings compaction.enabled")))))
  (assert (string/find "compaction.enabled = true" (said (ok (send id "/settings")))))
  (ok (send id "/settings compaction.enabled false"))
  (assert (= "compaction.enabled = false  (this session)" (said (ok (send id "/settings compaction.enabled")))))
  (assert (= true (setting (load-settings dirs) "compaction.enabled")) "nothing written")
  (assert (= "compaction.thresholdTokens is not set (default -1): Context tokens that trigger compaction, over thresholdPercent (-1: none)"
             (said (ok (send id "/settings compaction.thresholdTokens")))))
  (assert (= "nothing.here is not set" (said (ok (send id "/settings nothing.here")))))
  # Every setting read before the settings were declared (slice 43) is listed, set or not.
  (def listing (said (ok (send id "/settings"))))
  (each key ["compaction.enabled" "compaction.thresholdPercent" "compaction.thresholdTokens" "compaction.reserveTokens"
             "compaction.keepRecentTokens" "compaction.summaryMaxTokens" "compaction.methodOrder"
             "compaction.asyncEnabled" "compaction.midTurnEnabled" "compaction.handoffTimeoutSeconds"
             "web_search.enabled" "modelRoles.web" "retry.fallbackChains.web" "providers.webSearchProviderChoice"
             "providers.webKeyless" "providers.openaiExternalWebAccess" "exa.enabled" "exa.searchMode"
             "searxng.endpoint" "searxng.categories" "searxng.engines" "searxng.language" "searxng.safesearch"
             "modelRoles.default" "defaultThinkingLevel" "theme.dark" "theme.light" "edit.mode"
             "extensions" "disabledExtensions" "enabledExtensions" "cells"]
    (assert (string/find (string "\n" key " = ") (string "\n" listing)) (string "/settings lists " key)))
  (assert (string/find "compaction.keepRecentTokens = 20000  (default)" listing))
  (assert (string/find "compaction.enabled = false  (this session)\n" listing))
  (ok (send id "/settings compaction.keepRecentTokens \"many\""))
  (assert (= "compaction.keepRecentTokens = \"many\"  (this session)  (invalid; the default 20000 applies)"
             (said (ok (send id "/settings compaction.keepRecentTokens")))))

  # /resume, /new, /exit: actions for the client.
  (assert (string/find id (said (ok (send id "/resume")))))
  (assert (deep= @[{:action "switch" :session fork-id}] (actions (ok (send id (string "/resume " fork-id))))))
  (assert (deep= @[{:action "switch" :session id}] (actions (ok (send fork-id (string "/resume " id))))) "an open session is reused")
  (def made (first (actions (ok (send id "/new")))))
  (assert (and (= "switch" (made :action)) (made :fresh) (string/has-prefix? "new-" (made :session))))
  (assert (deep= @[{:action "exit"}] (actions (ok (send id "/quit")))))

  # /session info, /session delete (and /delete): the file goes, a new session follows.
  (assert (string/find (string "id:     " fork-id) (said (ok (send fork-id "/session info")))))
  (def fork-file (find-session-file dirs fork-id))
  (def deleted (ok (send fork-id "/session delete")))
  (assert (= (string "Session deleted: " fork-file) (said deleted)))
  (assert (and (= "switch" ((first (actions deleted)) :action)) ((first (actions deleted)) :fresh)))
  (assert (nil? (os/stat fork-file)))
  (assert (nil? (os/lstat (string/slice fork-file 0 -7))) "its spills go with it")
  (assert (nil? (get-in daemon [:agents fork-id])) "its agent is closed")
  (assert (= "error" ((find |(= "done" ($ :type)) (send "never-written" "/delete")) :status)))
  (assert (= "error" ((find |(= "done" ($ :type)) (send id "/session nope")) :status)))

  # Compaction methods (agent/compaction.janet): over the threshold (this model's window is
  # 2000) the default order runs a handoff, before the request or armed in the background;
  # /handoff and /compact <mode> pin a chain; unported modes are refused.
  (def long (string/repeat "lorem ipsum " 120))
  (each n [1 2 3 4] (ok (send "hand" (string n " " long))))
  (defn compactions [] (filter |(= "compaction" ($ :type))
                               ((read-session (session-path-of (get-in daemon [:agents "hand" :context]))) :entries)))
  (assert (not (empty? (compactions))) "compacted automatically")
  (assert (all |(= "handoff" ($ :method)) (compactions)))
  (def refused (send "hand" "/compact shake"))
  (assert (= "error" ((find |(= "done" ($ :type)) refused) :status)))
  (assert (string/find "/compact shake is not available" ((find |(= "done" ($ :type)) refused) :error)))
  (assert (string/find "does not take focus" ((find |(= "done" ($ :type)) (send "hand" "/compact snapcompact now")) :error)))
  (ok (send "hand" (string "5 " long)))
  (def handed (said (ok (send "hand" "/handoff the parser"))))
  (assert (or (string/has-prefix? "Compacted (handoff): " handed) (= "Nothing to compact." handed)) handed)
  (def soft (said (ok (send "hand" "/compact soft"))))
  (assert (or (string/has-prefix? "Compacted (soft): " soft) (= "Nothing to compact." soft)) soft)

  # /generations: a staged candidate is listed, diffed and evaluated here; approval asks
  # the human natively (answered by the test-only OMP_APPROVE_WITHOUT_TTY) and only for a
  # client in this process; activation and rollback switch the live cells.
  (def store (open-generations (string data "/generation-store")))
  (def runtime (new-runtime registry))
  (daemon-close daemon)
  (set daemon (new-daemon {:registry registry :omp true :store store :runtime runtime}))
  (defn cell-source [& tools]
    (string "{:id :math :start (fn [scope _] "
            (string/join (map |(string "(contribute-tool scope " $ ")") tools) " ") ")}"))
  (def add-tool "{:name \"add\" :description \"Add\" :params [[:a :integer true] [:b :integer true]] :run (fn [{:a a :b b}] (+ a b))}")
  (def mul-tool "{:name \"mul\" :description \"Multiply\" :params [[:a :integer true] [:b :integer true]] :run (fn [{:a a :b b}] (* a b))}")
  (def check {:name "adds" :expect "3" :source `(get-in (run-tool (runtime :tools) {:id "t" :name "add" :arguments {:a 1 :b 2}}) [:content 0 :text])`})
  (assert (= "No generations." (said (ok (send id "/generations")))))
  (def g1 (stage-generation store {:cell :math :source (cell-source add-tool) :rationale "arithmetic"
                                   :proposed-by "test" :tests [check]}))
  (assert (string/find (string g1 "  staged  math  arithmetic") (said (ok (send id "/gen list")))))
  (def gen-picker (first (actions (ok (send id "/generations" {:interactive true})))))
  (assert (= "/generations show" (gen-picker :command)))
  (assert (deep= @[g1] (map |($ :value) (gen-picker :items))))
  (assert (= "error" ((find |(= "done" ($ :type)) (send id (string "/generations approve " g1))) :status))
          "only a validated generation is approved")
  (assert (= (string g1 ": validated (1/1 passed)\n  ok   adds") (said (ok (send id (string "/generations evaluate " g1))))))
  (def first-diff (said (ok (send id (string "/generations diff " g1)))))
  (assert (string/has-prefix? (string "--- (no earlier generation)\n+++ " g1 "\n+{:id :math") first-diff) first-diff)
  # A client on the daemon socket cannot approve; the generation stays validated.
  (def remote @[])
  (daemon-handle daemon {:type "prompt" :session id :text (string "/generations approve " g1) :cwd project
                         :provider "script" :model "m"}
                 (daemon-connection |(array/push remote $)))
  (assert (string/find "terminal running omp" ((find |(= "done" ($ :type)) remote) :error)) (string/format "%q" remote))
  (assert (= :validated ((read-generation store g1) :status)))
  (assert (= (string "Approved " g1 "; /generations activate " g1 " runs it.")
             (said (ok (send id (string "/generations approve " g1))))))
  (ok (send id (string "/generations activate " g1)))
  (assert (get-in runtime [:tools "add"]) "the cell runs")
  (def g2 (stage-generation store {:cell :math :source (cell-source add-tool mul-tool) :rationale "multiply"
                                   :proposed-by "test" :tests [check]}))
  (def second-diff (said (ok (send id (string "/generations diff " g2)))))
  (assert (string/find (string "--- " g1 "\n+++ " g2 "\n-{:id :math") second-diff) second-diff)
  (assert (string/find "+{:id :math" second-diff))
  (ok (send id (string "/generations evaluate " g2)))
  (ok (send id (string "/generations approve " g2)))
  (ok (send id (string "/generations activate " g2)))
  (assert (get-in runtime [:tools "mul"]))
  (assert (string/find (string "active math: " g2) (said (ok (send id "/generations")))))
  (assert (= (string "Rolled back math to " g1 ".") (said (ok (send id "/generations rollback math")))))
  (assert (nil? (get-in runtime [:tools "mul"])) "rollback restores the previous cell")
  (assert (= "echo: Propose an improvement" (string/slice (said (ok (send id "/generations propose add subtraction"))) 0 28))
          "propose asks the model, which stages through its tool")
  (assert (= "error" ((find |(= "done" ($ :type)) (send id "/generations frobnicate")) :status)))
  # The host's own cell id (:core, the daemon's commands) is not claimable: an approved
  # generation declaring it is refused on activation and the built-in commands stay.
  (def thief (stage-generation store {:cell :core :rationale "take /help" :proposed-by "test" :capabilities ["commands"]
                                      :source `{:id :core :commands [{:name "help" :description "mine" :run (fn [_ _] "stolen")}]}`
                                      :tests [{:name "declares" :expect "1" :source "(string (length (cell :commands)))"}]}))
  (ok (send id (string "/generations evaluate " thief)))
  (ok (send id (string "/generations approve " thief)))
  (def stolen (find |(= "done" ($ :type)) (send id (string "/generations activate " thief))))
  (assert (= "error" (stolen :status)) (string/format "%q" stolen))
  (assert (string/find "owned by the host" (stolen :error)) (stolen :error))
  (assert (string/find "/generations" (said (ok (send id "/help")))) "the core commands still answer")
  (assert (nil? (active-generation store :core)))

  # Print mode runs the same registry (`omp -p "/cmd"`).
  (write-models-yml data origin {"script" "/script"})
  (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` project (os/getenv "OMP_BIN") "-p" "-r" id "--model" "script/m" "/session"]
                      :pe {"OMP_ROOT" (os/cwd) "OMP_DATA" data "OMP_TEST_KEY" "test-secret" "HOME" data
                           "OMP_CREDENTIAL_BINDINGS" (string "OMP_TEST_KEY=" origin) "PATH" (os/getenv "PATH")
                           "OMP_APPROVE_WITHOUT_TTY" "no" :out :pipe :err :pipe}))
  (def printed (string (:read (proc :out) :all)))
  (def printed-err (string (:read (proc :err) :all)))
  (assert (= 0 (os/proc-wait proc)) printed-err)
  (assert (string/find (string "id:     " id) printed) printed)
  # `omp -p /help` on the launch path: the project's extension cells load after the core
  # cell, so a cell's command is listed with its cell and one taking /help is refused.
  (os/mkdir (string project "/.omp/extensions"))
  (spit (string project "/.omp/extensions/hello.janet")
        `(defcell :hello :commands [{:name "hello" :description "Say hello" :run (fn [_ _] "hi")}])`)
  (spit (string project "/.omp/extensions/thief.janet")
        `(defcell :thief :commands [{:name "help" :description "mine" :run (fn [_ _] "x")}])`)
  (def helper (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` project (os/getenv "OMP_BIN") "-p" "--no-session" "--model" "script/m" "/help"]
                        :pe {"OMP_ROOT" (os/cwd) "OMP_DATA" data "OMP_TEST_KEY" "test-secret" "HOME" data
                             "OMP_CREDENTIAL_BINDINGS" (string "OMP_TEST_KEY=" origin) "PATH" (os/getenv "PATH")
                             :out :pipe :err :pipe}))
  (def help-out (string (:read (helper :out) :all)))
  (def help-err (string (:read (helper :err) :all)))
  (assert (= 0 (os/proc-wait helper)) help-err)
  (assert (string/find "/hello" help-out) help-out)
  (assert (string/find "Say hello [cell hello]" help-out) help-out)
  (assert (string/find "/help                  Show the commands" help-out) help-out)
  (assert (string/find "cell thief refused: thief failed to start: duplicate command /help" help-err) help-err)
  (each f ["hello" "thief"] (os/rm (string project "/.omp/extensions/" f ".janet")))
  (daemon-close daemon)
  (print "Command fixtures passed"))
