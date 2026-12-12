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

(defn- update [kind delta &opt usage]
  (merge {:type "message_update" :assistantMessageEvent {:type kind :delta delta}}
         (if usage {:contextUsage usage} {})))

(deftest a-runs-events-build-the-session-event-sequence
  # A run's frames in pa-core's session_event order; the live estimate
  # rides the updates once a request measured it.
  (def out @[])
  (var s nil)
  (def build (wire/make-builder |(s :messages) |nil))
  (set s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :on-event |(array/concat out ((build :event) $))
            :script @[{:text "on it" :code "(todo :set [{:text \"check\" :status \"done\"}])"} {:text "done"}]}))
  (defer (agent/close-session s)
    (array/concat out ((build :begin)))
    (agent/run-turn s "go")
    (array/concat out ((build :finish) {:stop "answered"}))
    (is= @["agent_start" "turn_start" "message_start" "message_end" "message_start" "text_start" "text_delta" "text_end"
           "toolcall_start" "toolcall_delta" "toolcall_end" "message_end" "tool_execution_start" "todo_update"
           "tool_execution_end" "message_start" "message_end" "turn_end" "turn_start" "message_start" "text_start"
           "text_delta" "text_end" "message_end" "turn_end" "agent_end"]
         (map |(if (= "message_update" ($ :type)) (get-in $ [:assistantMessageEvent :type]) ($ :type)) out))
    (is= "done" (get-in (find |(= "todo_update" ($ :type)) out) [:items 0 :status]))
    # The second reply's update carries the first reply's reading grown by
    # what it streamed ("done": one token), marked as an estimate.
    (def reading ((find |(= "message_end" ($ :type)) (filter |(get $ :contextUsage) out)) :contextUsage))
    (def tokens (+ (reading :tokens) 1))
    (is= {:tokens tokens :contextWindow (reading :contextWindow) :percent (* 100 (/ tokens (reading :contextWindow))) :estimated true}
         ((find |(= "text_delta" (get-in $ [:assistantMessageEvent :type])) (reverse out)) :contextUsage))
    (is= ["answered" "done"] [((last out) :stop) (get-in (last out) [:messages 3 :content 0 :text])])))

(deftest the-coalescer-sends-the-leading-edge-and-merges-the-rest
  # wire_events tests: the leading edge at once, the rest merged until a
  # full interval passed, a direct frame sending the parked text ahead of it.
  (var now 0)
  (def sent @[])
  (def c (wire/make-coalescer |(array/push sent $) :clock (fn [] now)))
  (is= nil (wire/coalesce c (update "text_delta" "The ")))
  (is= 50 (wire/coalesce c (update "text_delta" "Thames ")))
  (wire/coalesce c (update "text_delta" "flows" {:tokens 9}))
  (set now 49)
  (is= 1 (wire/flush-due c))
  (set now 50)
  (is= nil (wire/flush-due c))
  # An update of another kind sends the parked one first; a block's end
  # goes out at once.
  (wire/coalesce c (update "text_delta" "!"))
  (wire/coalesce c (update "thinking_delta" "hm"))
  (wire/coalesce c {:type "message_update" :assistantMessageEvent {:type "thinking_end"}})
  (is= (freeze @[(update "text_delta" "The ") (update "text_delta" "Thames flows" {:tokens 9}) (update "text_delta" "!")
                 (update "thinking_delta" "hm") {:type "message_update" :assistantMessageEvent {:type "thinking_end"}}])
       (freeze sent)))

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
    (each delta ["The " "Thames"] (wire/coalesce c (update "text_delta" delta)))
    ((mcp-commands/methods "session.mcp_login") rt nil {:id "w1" :server "remote"})
    # The notice arrives at once; parked text behind it would wait on the frozen clock.
    (def frames (seq [_ :range [0 3]] (get (ev/with-deadline 5 (ev/take (sub :chan))) :data)))
    (is= @["The " "Thames" "notify"] (map |(or (get-in $ [:assistantMessageEvent :delta]) ($ :type)) frames))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
