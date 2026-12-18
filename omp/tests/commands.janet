# OMP's slash commands as one daemon registry (agent/daemon.janet): help and completion
# derive from it, and each command acts on the OMP session file the way OMP does — checked
# by reading the file back (agent/omp-session.janet), through an in-process daemon against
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
  (def dirs (omp-dirs :cwd project))

  (def registry (standard-registry))
  (each id [:script :script2]
    (define-provider registry {:id id :protocol :openai-chat :endpoint (string origin "/script") :credential "OMP_TEST_KEY"}))
  (define-models registry :script {"m" {:name "Scripted" :context 2000 :reasoning true}})
  (define-models registry :script2 {"m" {:name "Scripted two" :context 4000 :reasoning true}})

  (var daemon (new-daemon {:registry registry :omp true}))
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
  (defn session-file [] ((first (omp-list-sessions dirs)) :path))
  (defn texts [path &opt leaf]
    (map |(text-of (get-in $ [:message :content]))
         ((omp-session-context (omp-read-session path) :leaf leaf) :entries)))

  # The registry: help lists every command with its arguments and aliases; the clients'
  # "commands" request gives the same list and the session's file commands.
  (def help (said (ok (send "s1" "/help"))))
  (each c (command-list)
    (assert (string/find (string "/" (c :name)) help) (c :name))
    (assert (string/find (c :description) help) (c :description)))
  (assert (string/find "/model [selector]" help) help)
  (assert (string/find "(also /models)" help) help)
  (assert (string/find "/greet  greet someone" help) help)
  (def listing @[])
  (daemon-local daemon {:type "commands" :session "s1" :cwd project} |(array/push listing $))
  (assert (deep= (map |($ :name) (command-list)) (map |($ :name) ((first listing) :commands))))
  (assert (find |(= "greet" ($ :name)) ((first listing) :inputs)) (string/format "%q" listing))
  (assert (all |(and (string? ($ :name)) (string? ($ :description))) (command-list)))
  (assert (= "help" (((find-command "/help") 0) :name)))
  (assert (= "fast" ((find-command "/models  fast") 1)) "aliases and arguments")
  (assert (nil? (find-command "/skill:x")) "skills and unknown names are not commands")

  # Unknown /names and file commands reach the model as OMP sends them.
  (assert (= "echo: hello" (said (ok (send "s1" "hello")))))
  (assert (= "echo: /nonsense x" (said (ok (send "s1" "/nonsense x")))))
  (assert (= "echo: Say hello to Bob" (said (ok (send "s1" "/greet Bob")))))
  (def path (session-file))
  (def id (get-in (omp-read-session path) [:header :id]))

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
  (def after (omp-read-session path))
  (def change (last (filter |(= "model_change" ($ :type)) (after :entries))))
  (assert (= "script2/m" (change :model)) (string/format "%q" change))
  (def last-reply (last (filter |(= "assistant" (get-in $ [:message :role])) (after :entries))))
  (assert (= "script2" (get-in last-reply [:message :provider])) "the turn after the switch ran on script2")
  (assert (= "error" ((find |(= "done" ($ :type)) (send "s1" "/model zzzz-nothing")) :status)))

  # /thinking (alias of /effort) writes thinking_level_change; the state follows.
  (def thought (ok (send "s1" "/thinking low")))
  (assert (= "low" ((state-of thought) :thinking)))
  (assert (deep= @["off" "minimal" "low" "medium" "high" "xhigh" "max"] ((state-of thought) :levels)))
  (def level-change (last (filter |(= "thinking_level_change" ($ :type)) ((omp-read-session path) :entries))))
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

  # /tree: the session's user messages; choosing one moves the leaf before it (its text back
  # in the editor), durably (activeLeafId), and the next message branches from there.
  (def tree (first (actions (ok (send id "/tree" {:interactive true})))))
  (assert (deep= @["hello" "/nonsense x" "Say hello to Bob" "after switch"] (map |($ :label) (tree :items))) (string/format "%q" tree))
  (def target ((tree :items) 1))
  (def target-entry (get-in (omp-read-session path) [:by-id (target :value)]))
  (def moved (ok (send id (string "/tree " (target :value)))))
  (assert (deep= @[{:action "reload"} {:action "editor" :text "/nonsense x"}] (actions moved)) (string/format "%q" (actions moved)))
  (def moved-file (omp-read-session path))
  (assert (= (target-entry :parentId) (omp-leaf-id moved-file)) "the leaf is the chosen message's parent, on disk")
  (assert (= (target-entry :parentId) ((last (moved-file :entries)) :activeLeafId)))
  (assert (deep= @["hello" "echo: hello"] (texts path)))
  (assert (= "echo: branched" (said (ok (send id "branched")))))
  (def branched (omp-read-session path))
  (def new-user (find |(= "branched" (get-in $ [:message :content])) (branched :entries)))
  (assert (= (target-entry :parentId) (new-user :parentId)) "the new message branches from the moved leaf")
  (assert (deep= @["hello" "echo: hello" "branched" "echo: branched"] (texts path)))
  (assert (= 5 (length (omp-user-messages branched))) "the old path stays in the tree")
  (assert (string/find "No user messages" (said (ok (send "fresh-one" "/tree")))))
  (assert (= "error" ((find |(= "done" ($ :type)) (send id "/tree ffffffff")) :status)))

  # /fork: a new session file with the root-to-leaf path, naming its parent as OMP does.
  (def forked (actions (ok (send id "/fork"))))
  (def fork-id ((first forked) :session))
  (assert (= "switch" ((first forked) :action)))
  (def fork-path (omp-session-file dirs fork-id))
  (def fork (omp-read-session fork-path))
  (assert (= path (get-in fork [:header :parentSession])))
  (assert (= "fork" (get-in fork [:header :forkTrigger])))
  (assert (deep= (map |($ :id) (omp-branch branched)) (map |($ :id) (fork :entries))) "exactly the branch's entries")
  (assert (fork :title-slot) "with its title slot")
  (assert (deep= @["hello" "echo: hello" "branched" "echo: branched"] (texts fork-path)))
  (assert (= "echo: in the fork" (said (ok (send fork-id "in the fork")))))
  (assert (= 6 (length (texts fork-path))))
  (assert (= 4 (length (texts path))) "the source is unchanged")

  # /rename: title_change, and the 256-byte title slot rewritten in place.
  (def size-before (os/stat path :size))
  (ok (send id "/rename A better title"))
  (def renamed (omp-read-session path))
  (assert (= "A better title" (get-in renamed [:header :title])))
  (assert (= 256 (+ 1 (string/find "\n" (slurp path)))) "the slot keeps its size")
  (assert (= "title_change" ((last (renamed :entries)) :type)))
  (assert (> (os/stat path :size) size-before))
  (assert (= "A better title" ((state-of (ok (send id "still writable"))) :title)) "appends continue after the rewrite")
  (assert (= "error" ((find |(= "done" ($ :type)) (send id "/rename")) :status)))

  # /clear: OMP's reset_boundary; the context starts after it, the history stays.
  (def cleared (ok (send id "/clear")))
  (assert (deep= @[{:action "clear"}] (actions cleared)))
  (assert (= "reset_boundary" ((last ((omp-read-session path) :entries)) :type)))
  (assert (empty? (texts path)))
  (ok (send id "fresh start"))
  (assert (deep= @["fresh start" "echo: fresh start"] (texts path)))
  (assert (> (length ((omp-read-session path) :entries)) 10))

  # /resume, /new, /exit: actions for the client.
  (assert (string/find id (said (ok (send id "/resume")))))
  (assert (deep= @[{:action "switch" :session fork-id}] (actions (ok (send id (string "/resume " fork-id))))))
  (assert (deep= @[{:action "switch" :session id}] (actions (ok (send fork-id (string "/resume " id))))) "an open session is reused")
  (def made (first (actions (ok (send id "/new")))))
  (assert (and (= "switch" (made :action)) (made :fresh) (string/has-prefix? "new-" (made :session))))
  (assert (deep= @[{:action "exit"}] (actions (ok (send id "/quit")))))

  # Compaction methods (agent/compaction.janet): over the threshold (this model's window is
  # 2000) the default order runs a handoff, before the request or armed in the background;
  # /handoff and /compact <mode> pin a chain; unported modes are refused.
  (def long (string/repeat "lorem ipsum " 120))
  (each n [1 2 3 4] (ok (send "hand" (string n " " long))))
  (defn compactions [] (filter |(= "compaction" ($ :type))
                               ((omp-read-session (omp-context-path (get-in daemon [:agents "hand" :context]))) :entries)))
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

  # Print mode runs the same registry (`omp -p "/cmd"`).
  (spit (string data "/providers.jdn")
        (string/format "%j" [{:id :script :protocol :openai-chat :endpoint (string origin "/script") :credential "OMP_TEST_KEY"}]))
  (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` project (os/getenv "OMP_BIN") "-p" "-r" id "--model" "script/m" "/session"]
                      :pe {"OMP_ROOT" (os/cwd) "OMP_DATA" data "OMP_TEST_KEY" "test-secret" "HOME" data
                           "OMP_CREDENTIAL_BINDINGS" (string "OMP_TEST_KEY=" origin) "PATH" (os/getenv "PATH")
                           "OMP_APPROVE_WITHOUT_TTY" "no" :out :pipe :err :pipe}))
  (def printed (string (:read (proc :out) :all)))
  (def printed-err (string (:read (proc :err) :all)))
  (assert (= 0 (os/proc-wait proc)) printed-err)
  (assert (string/find (string "id:     " id) printed) printed)
  (daemon-close daemon)
  (print "Command fixtures passed"))
