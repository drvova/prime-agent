# Ported from pa-core session_engine/wire_events/tests.rs: the payloads a
# turn's events build, compared as one sequence.
(use ./harness)
(import ../src/engine/wire :as wire)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/runtime/bus :as bus)
(import ../src/runtime/mcp_commands :as mcp-commands)
(import ../src/mcp_client :as mcp)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-wire-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest the-context-usage-estimate-rides-the-next-text
  (def build (wire/make-builder))
  (is= {:type "text" :delta "a"} (build {:type :text :delta "a"}))
  (is (nil? (build {:type :context-usage :tokens 10 :context-window 100 :percent 10})))
  (is= {:type "text" :delta "b" :contextUsage {:tokens 10 :contextWindow 100 :percent 10}}
       (build {:type :text :delta "b"})))

(deftest a-turns-events-build-one-wire-sequence
  (def out @[])
  (def build (wire/make-builder))
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :on-event |(when-let [w (build $)] (array/push out w))
            :script @[{:text "on it" :code "(todo :set [{:text \"check\" :status \"done\"}])"} {:text "done"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "go")
    (is= @["text" "call" "todo_update" "result" "text"] (map |($ :type) out))
    (is= "done" (get-in out [2 :items 0 :status]))
    (is (get-in out [4 :contextUsage :tokens]))))

(deftest the-coalescer-sends-the-leading-edge-and-merges-the-rest
  # wire_events tests: the leading edge at once, the rest merged until a
  # full interval passed, a direct frame sending the parked text ahead of it.
  (var now 0)
  (def sent @[])
  (def c (wire/make-coalescer |(array/push sent $) :clock (fn [] now)))
  (is= nil (wire/coalesce c {:type "text" :delta "The "}))
  (is= 50 (wire/coalesce c {:type "text" :delta "Thames "}))
  (wire/coalesce c {:type "text" :delta "flows" :contextUsage {:tokens 9}})
  (set now 49)
  (is= 1 (wire/flush-due c))
  (set now 50)
  (is= nil (wire/flush-due c))
  (wire/coalesce c {:type "text" :delta "!"})
  (wire/coalesce c {:type "call" :id "c1"})
  (is= @[{:type "text" :delta "The "} {:type "text" :delta "Thames flows" :contextUsage {:tokens 9}}
         {:type "text" :delta "!"} {:type "call" :id "c1"}]
       sent))

(deftest the-flush-interval-shortens-while-subscribers-keep-up-and-backs-off-on-lag-or-drops
  (def p (wire/make-pacer 0))
  (def intervals @[(wire/pacer-interval p)])
  (var now 0)
  (each [backlog dropped] [[0 0] [0 0] [80 0] [0 0] [0 5] [0 5]]
    (+= now 1000)
    (wire/pacer-observe p backlog dropped now)
    (array/push intervals (wire/pacer-interval p)))
  (is= @[50 45 41 83 71 100 83] intervals))

(deftest a-login-notice-never-overtakes-the-text-parked-ahead-of-it
  # Every frame of a session's stream goes through its coalescer: the MCP
  # login's notice sends the parked text first (it once went to the bus
  # directly, ahead of that text).
  (var now 0)
  (def rt @{:bus (bus/make-bus nil) :sessions @{}})
  (def sub (bus/subscribe (rt :bus) "agent/w1/stream"))
  (def m (mcp/manager (types/make-scope :cwd tmp) {}))
  (def c (wire/make-coalescer |(bus/publish (rt :bus) "agent/w1/stream" $) :clock (fn [] now)))
  (put rt :sessions @{"w1" @{:session @{:mcp m} :coalescer c}})
  (defer (do (mcp/close m) (set now 1000) (wire/flush-due c))
    (each delta ["The " "Thames"] (wire/coalesce c {:type "text" :delta delta}))
    ((mcp-commands/methods "session.mcp_login") rt nil {:id "w1" :server "remote"})
    # The notice arrives at once; parked text behind it would wait on the frozen clock.
    (def frames (seq [_ :range [0 3]] (get (ev/with-deadline 5 (ev/take (sub :chan))) :data)))
    (is= @["The " "Thames" "notify"] (map |(or ($ :delta) ($ :type)) frames))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
