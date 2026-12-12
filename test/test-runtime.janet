(use ./harness)
(import ../src/log :as log)
(import ../src/runtime/bus :as bus)
(import ../src/session :as session)
(import ../src/lease :as lease)
(import ../src/telemetry :as tm)
(import ../src/runtime/lanes :as lanes)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/daemon :as daemon)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-rt-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(deftest bus-never-waits-and-replays-durable-events
  (def st (log/open (string tmp "/bus.wal")))
  (def b (bus/make-bus st))
  (def sub (bus/subscribe b "agent/*" 2))
  (bus/publish b "agent/a/tasks" {:n 1} :durable true)
  (bus/publish b "agent/a/stream" {:n 2})
  (bus/publish b "agent/a/stream" {:n 3})
  (bus/publish b "other" {:n 4})
  (is= [1 2] (tuple/slice (map |(get-in $ [:data :n]) [(ev/take (sub :chan)) (ev/take (sub :chan))])))
  (is= 1 (sub :dropped))
  (is= [{:topic "agent/a/tasks" :seq 1 :data {:n 1} :trust :owner}] (tuple/slice (bus/replay b "agent/a/tasks"))))

(deftest lanes-order-steer-abort-and-pending
  (def st (log/open (string tmp "/lanes.wal")))
  (def ran @[])
  (def gate (ev/chan))
  (def lane (lanes/make-lane st "s1" (fn [t] (array/push ran (t :text)) (when (= (t :text) "slow") (ev/take gate)) :ok)))
  (lanes/submit lane "prompt" "slow")
  (lanes/start lane)
  (ev/sleep 0.01)
  (lanes/submit lane "prompt" "b")
  (lanes/submit lane "steer" "s")
  (def aborted (lanes/abort lane))
  (is= "slow" (aborted :text))
  (ev/sleep 0.02)
  (is= @["slow"] ran)
  (is= "aborted" ((log/get-key st (string "task/" (aborted :id))) :status))
  (lanes/resume lane)
  (ev/sleep 0.05)
  (is= @["slow" "s" "b"] ran)
  # The tasks a dead daemon left queued or running, oldest first; the
  # revival says what becomes of a running one (test-revival.janet).
  (log/put-key st "task/x" {:id "x" :session "s9" :kind "prompt" :text "t" :status "running" :attempts 1 :at 1})
  (log/put-key st "task/y" {:id "y" :session "s9" :kind "prompt" :text "t" :status "queued" :attempts 0 :at 2})
  (log/put-key st "task/z" {:id "z" :session "s9" :kind "prompt" :text "t" :status "done" :attempts 1 :at 3})
  (is= ["x" "y"] (tuple/slice (map |($ :id) (lanes/pending st "s9"))))
  (lanes/stop lane))

(deftest a-task-is-awaited-until-it-settles-or-its-lane-stops
  # A sub-agent's run waits on its task this way, never polling the store.
  (def st (log/open (string tmp "/await.wal")))
  (def gate (ev/chan))
  (def lane (lanes/make-lane st "s1" (fn [t] (when (= (t :text) "held") (ev/take gate)) (t :text))))
  (lanes/start lane)
  (def first-task (lanes/submit lane "prompt" "quick"))
  (is= ["done" "quick"] (let [r (lanes/await-task lane (first-task :id))] [(r :status) (r :result)]))
  (def held (lanes/submit lane "prompt" "held"))
  (def waited (ev/chan 1))
  (ev/go (fn [] (ev/give waited [:settled (lanes/await-task lane (held :id))])))
  (lanes/stop lane)
  (is= [:settled nil] (ev/take waited))
  # Settled before the wait: its record at once.
  (is= "done" ((lanes/await-task lane (first-task :id)) :status)))

(deftest a-continuation-goes-ahead-of-the-steers
  # A revived session's continuation (Rust queues it at the front) runs
  # before the steers its lane holds; a later steer queues behind it.
  (def st (log/open (string tmp "/continuation.wal")))
  (def lane (lanes/make-lane st "s1" (fn [_] :ok)))
  (lanes/submit lane "prompt" "p")
  (lanes/submit lane "steer" "s1")
  (lanes/submit lane "prompt" "continue" :continuation true)
  (lanes/submit lane "steer" "s2")
  (is= ["continue" "s1" "s2" "p"] (tuple/slice (map |($ :text) (lane :queue)))))

(deftest the-daemon-serves-authenticated-clients
  (def dir (fresh-dir "d1"))
  (def d (daemon/start dir))
  (defer ((d :stop))
    # A wrong token is refused.
    (def raw (net/connect "127.0.0.1" (string (d :port))))
    (rpc/write-json raw {:id 0 :method "hello" :params {:token "nope"}})
    (is= "unauthorized" ((json/decode ((rpc/line-reader raw))) :error))
    (is= "600" (string/slice (string/format "%o" ((os/stat (string dir "/daemon.token")) :int-permissions)) -4))
    (def c (daemon/connect dir))
    (def call (c :call))
    (def {:id sid} (call "session.create" {:cwd tmp :model "faux" :env {"A" "1"}
                                           :script [{:text "on it" :code "(+ 40 2)"} {:text "42"}]}))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def t (call "session.prompt" {:id sid :text "answer?"}))
    (def done (call "task.wait" {:id (t :id) :timeout 10}))
    (is= ["done" "42"] [(done :status) (get-in done [:result :text])])
    # The stream's turn events in the Rust daemon's session_event shape, behind the subscription's backfilled marker;
    # the queue view's updates ride the same stream.
    (is= "backfilled" ((ev/take (c :events)) :event))
    (def types @[])
    (while (not= "agent_end" (last types))
      (def data ((ev/take (c :events)) :data))
      (case (data :type)
        "queue_update" nil
        "message_update" (array/push types (get-in data [:assistantMessageEvent :type]))
        "message_start" (array/push types (string "start:" (get-in data [:message :role])))
        "message_end" (array/push types (string "end:" (get-in data [:message :role])))
        (array/push types (data :type))))
    (is= @["agent_start" "turn_start" "start:user" "end:user" "start:assistant" "text_start" "text_delta" "text_end"
           "toolcall_start" "toolcall_delta" "toolcall_end" "end:assistant" "tool_execution_start" "tool_execution_end"
           "start:toolResult" "end:toolResult" "turn_end" "turn_start" "start:assistant" "text_start" "text_delta"
           "text_end" "end:assistant" "turn_end" "agent_end"]
         types)
    (is= ["user" "assistant" "tool" "assistant"] (tuple/slice (map |($ :role) (call "session.messages" {:id sid}))))
    (throws (call "session.prompt" {:id "nope" :text "x"}) "no open session nope")
    (throws (call "bogus" {}) "unknown method bogus")
    ((c :close))))

(deftest a-run-that-ends-early-ends-on-the-stream
  (def dir (fresh-dir "dfail"))
  (def work (fresh-dir "dfail-work"))
  (def d (daemon/start dir))
  (defer ((d :stop))
    (def c (daemon/connect dir))
    (def call (c :call))
    # One turn: a cell that holds until <work>/go exists, which never does.
    (def {:id sid} (call "session.create" {:cwd work :model "faux"
                                           :script [{:code `(bash "until [ -f go ]; do sleep 0.02; done")`}]}))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (defn next-of [type]
      (var found nil)
      (ev/with-deadline 10
        (while (nil? found)
          (def data ((ev/take (c :events)) :data))
          (when (= type (or (get-in data [:assistantMessageEvent :type]) (get data :type))) (set found data))))
      found)
    # An aborted run ends as aborted.
    (call "session.prompt" {:id sid :text "hold"})
    (next-of "toolcall_end")
    (call "session.abort" {:id sid})
    (def aborted (next-of "agent_end"))
    (is= ["aborted" nil] [(aborted :stop) (aborted :error)])
    (call "session.resume" {:id sid})
    # A failed one ends with its reason: the faux model, out of turns,
    # refuses the first request, before any row.
    (def t (call "session.prompt" {:id sid :text "anyone?"}))
    (is= "failed" ((call "task.wait" {:id (t :id) :timeout 10}) :status))
    (def failed (next-of "agent_end"))
    (is= ["error" "provider: the faux script is exhausted"] [(failed :stop) (failed :error)])
    ((c :close))))

(deftest a-failed-model-call-leaves-an-assistant-error-row-the-model-never-reads
  (def rt (runtime/make-runtime (fresh-dir "error-row")))
  (def second @{:text "fine"})
  (runtime/open-session rt "e1" {:create true :cwd tmp :model "faux" :script @[{:error "provider: boom"} second]})
  (is= "failed" ((runtime/wait-task rt ((runtime/prompt rt "e1" "first") :id) 10) :status))
  (def row (get-in (last (session/transcript-rows (rt :store) "e1")) [:message]))
  (is= ["assistant" "error" "provider: boom" []]
       [(row :role) (row :stopReason) (row :errorMessage) (row :content)])
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "e1" "second") :id) 10) :status))
  # The next request carries the prompts, not the error row.
  (is= @[[:user "first"] [:user "second"]]
       (map |[($ :role) ($ :text)] (filter |(not (string/has-prefix? "[harness]" (get $ :text ""))) (second :seen))))
  (runtime/shutdown rt))

(deftest a-users-prompt-cancels-a-goal-continuations-backoff-window
  # goal_driver: a consult inside the no-progress backoff window mints
  # nothing, so a user's turn then runs as itself; the continuation it
  # replaced was never sent, nor counted as used.
  (def rt (runtime/make-runtime (fresh-dir "goal-backoff")))
  (def after @{:text "Here."})
  (def e (runtime/open-session rt "g1" {:create true :cwd tmp :model "faux"
                                        :script @[{:code `(goal :start "finish")`} {:text ""} after
                                                  {:code `(goal :complete true)`} {:text "Done."}]}))
  (def s (e :session))
  (def first-task (runtime/prompt rt "g1" "go"))
  (def deadline (+ (os/clock :monotonic) 10))
  (while (and (nil? (get-in s [:goal :backoff-until])) (< (os/clock :monotonic) deadline)) (ev/sleep 0.01))
  (def second-task (runtime/prompt rt "g1" "where are we?"))
  (is= ["done" "done"] [((runtime/wait-task rt (first-task :id) 10) :status)
                        ((runtime/wait-task rt (second-task :id) 10) :status)])
  # The user's answer had output: the goal goes on behind the one
  # continuation actually sent, after it.
  (is= ["where are we?" 1 "complete"] [((last (after :seen)) :text) (get-in s [:goal :continuations-used])
                                       (get-in s [:goal :status])])
  (runtime/shutdown rt))

(deftest a-compaction-on-a-parked-lane-is-refused-at-once
  # queue.rs: a parked queue holds every task, so a compaction would wait for a resume.
  (def rt (runtime/make-runtime (fresh-dir "compact-parked")))
  (runtime/open-session rt "p1" {:create true :cwd tmp :model "faux" :script @[{:text "hi"}]})
  (runtime/abort rt "p1")
  (throws (runtime/compact rt "p1") "session p1's queue is parked: resume it before compacting")
  (runtime/shutdown rt))

(deftest one-daemon-per-agent-dir
  (def dir (fresh-dir "d2"))
  (def d (daemon/start dir))
  (defer ((d :stop))
    (throws (daemon/start dir) "already active in daemon")))

(deftest a-restarted-daemon-revives-unfinished-work
  (def dir (fresh-dir "d3"))
  (def rt (runtime/make-runtime dir))
  (def e (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:text "redone"}]}))
  # Simulate a death mid-task: a task stored as running, the lease left behind.
  (log/put-key (rt :store) "task/t1" {:id "t1" :session "s1" :kind "prompt" :text "redo"
                                      :status "running" :attempts 1 :at (os/time)})
  (lanes/stop (e :lane))
  (session/close (e :session))
  (tm/shutdown (rt :telemetry))
  (log/close (rt :store))
  (def stale (lease/lease-directory dir (string dir "/sessions/s1.jsonl")))
  (os/mkdir stale)
  (spit (string stale "/owner.json") (json/encode {:version 1 :token "t" :pid 2147483632 :sessionPath "s1"}))
  (def d (daemon/start dir))
  (defer ((d :stop))
    (is= @["s1"] (d :revived))
    (def t (runtime/wait-task (d :runtime) "t1" 10))
    # The revived session answers from its own faux script.
    (is= ["done" 2 "redone"] [(t :status) (t :attempts) (get-in t [:result :text])])))

(deftest stdio-rpc-and-acp
  (def [in-r in-w] (os/pipe))
  (def [out-r out-w] (os/pipe))
  (def rt (runtime/make-runtime (fresh-dir "rpc")))
  (ev/go (fn [] (rpc/run-stdio rt in-r out-w)))
  (def next-line (rpc/line-reader out-r))
  (rpc/write-json in-w {:id 1 :method "session.create" :params {:cwd tmp :model "faux" :script [{:text "hi"}]}})
  (def sid (get-in (json/decode (next-line)) [:result :id]))
  (rpc/write-json in-w {:id 2 :method "session.prompt" :params {:id sid :text "x"}})
  (def tid (get-in (json/decode (next-line)) [:result :id]))
  (rpc/write-json in-w {:id 3 :method "task.wait" :params {:id tid}})
  (is= "hi" (get-in (json/decode (next-line)) [:result :result :text]))
  (ev/close in-w)
  (runtime/shutdown rt)
  (def [ai aw] (os/pipe))
  (def [ao aow] (os/pipe))
  (def rt2 (runtime/make-runtime (fresh-dir "acp")))
  (ev/go (fn [] (rpc/run-acp rt2 ai aow)))
  (def acp-line (rpc/line-reader ao))
  (rpc/write-json aw {:jsonrpc "2.0" :id 1 :method "initialize" :params {:protocolVersion 1}})
  (is= 1 (get-in (json/decode (acp-line)) [:result :protocolVersion]))
  (rpc/write-json aw {:jsonrpc "2.0" :id 2 :method "session/new" :params {:cwd tmp :mcpServers []}})
  (def acp-sid (get-in (json/decode (acp-line)) [:result :sessionId]))
  (is acp-sid)
  # A prompt's session/update notifications come from the session events:
  # the reply's text, its call as its block ends, the cell's result.
  (runtime/open-session rt2 "acp-s" {:create true :cwd tmp :model "faux"
                                     :script @[{:text "on it" :code "(+ 1 2)"} {:text "done"}]})
  (runtime/stop-session rt2 "acp-s")
  (rpc/write-json aw {:jsonrpc "2.0" :id 3 :method "session/load" :params {:sessionId "acp-s" :cwd tmp :mcpServers []}})
  (is= :null (get (json/decode (acp-line)) :result :missing))
  (rpc/write-json aw {:jsonrpc "2.0" :id 4 :method "session/prompt" :params {:sessionId "acp-s" :prompt [{:type "text" :text "go"}]}})
  (def updates @[])
  (var reply nil)
  (while (nil? reply)
    (def msg (json/decode (acp-line)))
    (if (= 4 (msg :id)) (set reply msg) (array/push updates (get-in msg [:params :update]))))
  (def call-id (get (find |(= "tool_call" ($ :sessionUpdate)) updates) :toolCallId))
  (is= [{:sessionUpdate "agent_message_chunk" :content {:type "text" :text "on it"}}
        {:sessionUpdate "tool_call" :toolCallId call-id :title "eval" :kind "execute" :status "in_progress"
         :rawInput {:code "(+ 1 2)"}}
        {:sessionUpdate "tool_call_update" :toolCallId call-id :status "completed"
         :content [{:type "content" :content {:type "text" :text "3"}}]}
        {:sessionUpdate "agent_message_chunk" :content {:type "text" :text "done"}}
        "end_turn"]
       [;updates (get-in reply [:result :stopReason])])
  (ev/close aw)
  (runtime/shutdown rt2))

(defn- filter-props
  "An event's own properties, without the platform ones."
  [props]
  (tabseq [[k v] :pairs props :when (or (= k "session_id") (string/has-prefix? "readonly_" k))] k v))

(deftest a-sessions-telemetry-reaches-its-sinks-with-its-kernel-facts-counted
  (def sunk (ev/chan 64))
  (def sink {:name "test" :send (fn [_ events] (each e events (ev/give sunk e)) :sent)})
  (def rt (runtime/make-runtime (fresh-dir "facts") :telemetry-sinks [sink]))
  (spit (string tmp "/fact-note.txt") "x\n")
  (runtime/open-session rt "f1" {:create true :cwd tmp :model "faux"
                                 :script @[{:code `(bash "cat fact-note.txt")`} {:text "done"}]})
  (def t (runtime/prompt rt "f1" "go"))
  (runtime/wait-task rt (t :id) 10)
  (runtime/stop-session rt "f1")
  (tm/flush (rt :telemetry))
  (def seen @{})
  (while (pos? (ev/count sunk)) (let [e (ev/take sunk)] (put seen (e :name) (e :properties))))
  (def sid (get-in seen ["agent started" "session_id"]))
  (is (string? sid))
  (is= {"session_id" sid "outcome" "success" "trigger" "prompt" "stop_reason" "stop" "turn_count" 2}
       (table/to-struct (tabseq [k :in ["session_id" "outcome" "trigger" "stop_reason" "turn_count"]]
                          k (get-in seen ["agent run completed" k]))))
  (is= {"session_id" sid "readonly_cache_hit_count" 0 "readonly_cache_miss_count" 1
        "readonly_cache_fs_read_hit_count" 0 "readonly_cache_fs_read_miss_count" 0}
       (table/to-struct (filter-props (seen "agent readonly cache"))))
  (is (number? (get-in seen ["agent session ended" "duration_ms"])))
  # Its requests' transport choices ride their own event (the faux model has no websocket mode).
  (is= {"session_id" sid "responses_auto_sse_no_websocket_wire_count" 2 "responses_websocket_request_count" 0}
       (table/to-struct (tabseq [k :in ["session_id" "responses_auto_sse_no_websocket_wire_count" "responses_websocket_request_count"]]
                          k (get-in seen ["agent responses transport" k]))))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
