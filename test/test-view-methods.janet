# The daemon methods the TUI's views read and drive: the user's `!` commands
# (runtime/user_bash), the agents view's controls (runtime/agent_controls)
# and the context window's breakdown (runtime/context_breakdown).
(use ./harness)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)
(import ../src/session :as session)
(import ../src/transcript :as transcript)
(import ../src/std/json :as json)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-view-methods-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn call [rt method params]
  (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
  (if (r :error) (error (r :error)) (r :result)))

(defn- next-of [sub type]
  (ev/with-deadline 10
    (var d nil)
    (while (not= type (get d :type)) (set d ((ev/take (sub :chan)) :data)))
    d))

(deftest a-bang-command-runs-on-the-stream-and-joins-the-context
  (def rt (runtime/make-runtime (string tmp "/a")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:text "seen it"}]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/stream"))
  (throws (call rt "session.bash" {:id "s1" :command "  "}) "a command cannot be empty")
  (is= {:started true} (call rt "session.bash" {:id "s1" :command "echo hi; exit 3"}))
  (is= "echo hi; exit 3" ((next-of sub "bash_start") :command))
  (def end (next-of sub "bash_end"))
  (is= [3 "hi\n" false false] [(end :exitCode) (end :output) (end :cancelled) (end :truncated)])
  # `!!` stays out of the model's context; both rows are in the transcript.
  (call rt "session.bash" {:id "s1" :command "echo secret" :excludeFromContext true})
  (next-of sub "bash_end")
  (def texts (map |($ :text) (filter |(= ($ :role) :user) (get-in rt [:sessions "s1" :session :messages]))))
  (is= @["Ran `echo hi; exit 3`\nhi\n"] texts)
  (def rows (filter |(= "bashExecution" (get-in $ [:message :role])) (session/transcript-rows (rt :store) "s1")))
  (is= @[["echo hi; exit 3" false] ["echo secret" true]]
       (map |[(get-in $ [:message :command]) (get-in $ [:message :excludeFromContext])] rows))
  # A reopened session reads the same context back.
  (runtime/stop-session rt "s1")
  (runtime/open-session rt "s1" {:script @[{:text "ok"}]})
  (is= "Ran `echo hi; exit 3`\nhi\n"
       (get-in rt [:sessions "s1" :session :messages 0 :text]))
  # One command at a time; an abort kills it.
  (call rt "session.bash" {:id "s1" :command "sleep 30"})
  (throws (call rt "session.bash" {:id "s1" :command "echo 2"}) "A bash command is already running in this session")
  (is= {:aborted true} (call rt "session.abort_bash" {:id "s1"}))
  (is= [true nil] (let [e (next-of sub "bash_end")] [(e :cancelled) (e :exitCode)]))
  (is= {:aborted false} (call rt "session.abort_bash" {:id "s1"}))
  (runtime/shutdown rt))

(deftest a-transient-bang-command-is-named-on-the-stream-and-leaves-no-row
  (def rt (runtime/make-runtime (string tmp "/t")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:text "ok"}]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/stream"))
  (call rt "session.bash" {:id "s1" :command "echo pane" :transient true :runId "side-bash-1"})
  (is= @{:type "bash_start" :command "echo pane" :excluded true :transient true :runId "side-bash-1" :sequence 1}
       (next-of sub "bash_start"))
  (is= ["side-bash-1" "pane\n"] (let [e (next-of sub "bash_end")] [(e :runId) (e :output)]))
  (is= @[] (filter |(= "bashExecution" (get-in $ [:message :role])) (session/transcript-rows (rt :store) "s1")))
  (is= @[] (get-in rt [:sessions "s1" :session :messages]))
  (runtime/shutdown rt))

(deftest a-bang-commands-run-id-is-echoed-on-its-events-when-it-is-not-transient
  (def rt (runtime/make-runtime (string tmp "/r")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:text "ok"}]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/stream"))
  (call rt "session.bash" {:id "s1" :command "echo chat" :runId "bang-1"})
  (is= @{:type "bash_start" :command "echo chat" :excluded false :runId "bang-1" :sequence 1}
       (next-of sub "bash_start"))
  (is= ["bang-1" nil] (let [e (next-of sub "bash_end")] [(e :runId) (e :transient)]))
  (runtime/shutdown rt))

(deftest a-running-bang-commands-output-streams-before-it-ends
  (def rt (runtime/make-runtime (string tmp "/g")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:text "ok"}]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/stream"))
  (call rt "session.bash" {:id "s1" :command "echo first; sleep 30"})
  # The command is still running when its first line arrives.
  (is= "first\n" ((next-of sub "bash_output") :chunk))
  (is (get-in rt [:sessions "s1" :user-bash]))
  (call rt "session.abort_bash" {:id "s1"})
  (is= "first\n" ((next-of sub "bash_end") :output))
  (runtime/shutdown rt))

(deftest stopping-a-session-kills-its-bang-command-and-writes-nothing-after
  # The stopped session's lifetime has ended: the killed command's row is
  # not appended to its transcript.
  (def rt (runtime/make-runtime (string tmp "/e")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:text "ok"}]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/stream"))
  (call rt "session.bash" {:id "s1" :command "sleep 30"})
  (next-of sub "bash_start")
  (def run (get-in rt [:sessions "s1" :user-bash]))
  (runtime/stop-session rt "s1")
  (is= [true nil] (let [e (next-of sub "bash_end")] [(e :cancelled) (e :exitCode)]))
  (is (not= :alive (fiber/status (run :fiber))))
  (is= @[] (filter |(= "bashExecution" (get-in $ [:message :role])) (session/transcript-rows (rt :store) "s1")))
  (runtime/shutdown rt))

(deftest a-bang-command-during-a-turn-is-steered-into-it
  (def rt (runtime/make-runtime (string tmp "/f")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux"
                                 :script @[{:code `(bash "sleep 2")`} {:text "saw it"}]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/stream"))
  (def task (runtime/prompt rt "s1" "wait"))
  (next-of sub "tool_execution_start")
  (call rt "session.bash" {:id "s1" :command "echo steered"})
  (next-of sub "bash_end")
  (runtime/wait-task rt (task :id) 20)
  (def texts (map |($ :text) (filter |(= ($ :role) :user) (get-in rt [:sessions "s1" :session :messages]))))
  (is (find |(= $ "Ran `echo steered`\nsteered\n") texts) texts)
  # The steer is the turn's: no row of its own was saved beside it.
  (is= @[] (filter |(= "bashExecution" (get-in $ [:message :role])) (session/transcript-rows (rt :store) "s1")))
  (runtime/shutdown rt))

(deftest paused-messages-are-refused-and-a-child-is-cancelled
  (def rt (runtime/make-runtime (string tmp "/b")))
  (runtime/open-session rt "p1" {:create true :cwd tmp :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:code `(while true (+ 1 1))`}])}
                                 :script @[{:code `(rlm-spawn "spin" :background true :name "spinner")`} {:text "spawned"}]})
  (runtime/wait-task rt ((runtime/prompt rt "p1" "go") :id) 10)
  (is= {:paused false} (call rt "agent_messages" {:id "p1"}))
  (is= {:paused true} (call rt "agent_messages.pause" {:id "p1"}))
  (throws (call rt "session.send" {:id "p1" :message "hello"}) "Agent messaging is paused")
  (is= {:paused false} (call rt "agent_messages.resume" {:id "p1"}))
  (is= "sent" ((call rt "session.send" {:id "p1" :message "hello"}) :deliveryStatus))
  (def [child] (call rt "session.children" {:id "p1"}))
  (is= "running" (child :status))
  (throws (call rt "session.cancel_child" {:id "p1"}) "childId is required")
  (is= ["spinner" "cancelled"] (let [r (call rt "session.cancel_child" {:id "p1" :childId (child :id)})] [(r :name) (r :status)]))
  (runtime/shutdown rt))

(deftest the-context-breakdown-counts-what-fills-the-context
  (def rt (runtime/make-runtime (string tmp "/c")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:code "(+ 1 2)"} {:text "three"}]})
  (runtime/wait-task rt ((runtime/prompt rt "s1" "add") :id) 10)
  (def b (call rt "session.context_breakdown" {:id "s1"}))
  (is= ["faux" 4 true] [(b :model) (b :messages) (b :autoCompact)])
  (def c (b :categories))
  # Each category's estimate rounds up on its own.
  (is (<= (b :tokens) (+ (c :system) (c :user) (c :assistant) (c :results)) (+ (b :tokens) 4)) b)
  (is (pos? (c :results)) c)
  (is= {:enabled true :dropped @[] :notes {}} (b :edits))
  (runtime/shutdown rt))

(deftest the-context-breakdown-reads-the-cache-compactions-and-sub-agents
  (def rt (runtime/make-runtime (string tmp "/e")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux"
                                 :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:code `(agent-receive :timeout 600)`}])}
                                 :script @[{:code `(rlm-spawn "wait" :background true :name "waiter")`
                                            :usage {:input 100 :output 5 :cache-write 300}}
                                           {:text "spawned" :usage {:input 20 :output 3 :cache-read 300}}]})
  (runtime/wait-task rt ((runtime/prompt rt "s1" "go") :id) 10)
  # A compaction as the transcript keeps it (this conversation is too short to compact).
  (session/append-line (rt :store) "s1"
                       (transcript/line {:type "compaction" :id "c1" :parentId (get-in rt [:sessions "s1" :session :leaf])
                                         :timestamp "2026-12-01T10:00:00.000Z" :summary "earlier" :tokensBefore 5000}))
  (def b (call rt "session.context_breakdown" {:id "s1"}))
  # The cache totals are the session's own; the last request's alone beside them.
  (is= {:input 120 :output 8 :cacheRead 300 :cacheWrite 300 :lastRequest {:input 20 :cacheRead 300 :cacheWrite 0}}
       (b :cache))
  (is= {:count 1 :last {:tokensBefore 5000 :atMs (transcript/iso-ms "2026-12-01T10:00:00.000Z")}} (b :compaction))
  (is= @[{:label "waiter" :depth 1 :status "running" :cost 0}]
       (map |(table/to-struct (put (put (merge $) :contextTokens nil) :contextWindow nil)) (b :agents)))
  (is (pos? (get-in b [:agents 0 :contextTokens])) b)
  (runtime/shutdown rt))

(deftest a-launch-environment-from-the-wire-is-read-by-name
  # JSON objects decode with keyword keys; the session scope's names are
  # strings (a faux child's script, PRIME_AGENT_FAUX_CHILD_SCRIPT, is read so).
  (def rt (runtime/make-runtime (string tmp "/d")))
  (def params (json/decode (json/encode {:cwd tmp :model "faux" :env {"GREETING" "hi"}})))
  (def id ((call rt "session.create" params) :id))
  (is= "hi" (types/scope-getenv (get-in rt [:sessions id :session :scope]) "GREETING"))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
