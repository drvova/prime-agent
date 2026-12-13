# Ported from pa-core session_engine/wire_events/tests.rs: the payloads a
# turn's events build, compared as one sequence.
(use ./harness)
(import ../src/engine/wire :as wire)
(import ../src/engine/boundary :as boundary)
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
  (def build (wire/make-builder |(s :messages) |{:id "faux" :api "faux" :provider :faux :context 100000}))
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
    # Every conversation row's message_end carries the settled reading; the
    # second reply's update carries the reading its cell's result settled
    # grown by what it streamed ("done": one token), marked as an estimate.
    (is= @["user" "assistant" "toolResult" "assistant"]
         (map |(get-in $ [:message :role]) (filter |(and (= "message_end" ($ :type)) ($ :contextUsage)) out)))
    (def reading ((find |(= "toolResult" (get-in $ [:message :role])) (filter |(= "message_end" ($ :type)) out)) :contextUsage))
    (def tokens (+ (reading :tokens) 1))
    (is= {:tokens tokens :contextWindow (reading :contextWindow) :percent (* 100 (/ tokens (reading :contextWindow)))
          :estimated true :lastRequest (reading :lastRequest)}
         ((find |(= "text_delta" (get-in $ [:assistantMessageEvent :type])) (reverse out)) :contextUsage))
    (is= ["answered" "done"] [((last out) :stop) (get-in (last out) [:messages 3 :content 0 :text])])))

(deftest the-settled-reading-anchors-on-the-last-reply-and-skips-custom-rows
  # wire_events tests: the last reply's usage anchors the reading, the
  # conversation rows after it are estimated (a custom row, as the harness
  # digest, is none); right after a compaction no reply has measured, the
  # tokens are unknown; an unknown window gives no reading.
  (def question {:role :user :text "and what about the next part of it?"})
  (def after (math/ceil (/ (length (question :text)) 4)))
  (def reply {:role :assistant :text "ok" :calls [] :usage {:input 100 :output 10 :cache-read 0 :cache-write 0}})
  (def digest {:role :user :custom "harness_digest" :text (string/repeat "x" 4000)})
  (is= [{:tokens (+ 110 after) :context-window 1000 :percent (* 100 (/ (+ 110 after) 1000))
         :last-request {:input 100 :cacheRead 0 :cacheWrite 0}}
        {:context-window 1000}
        nil]
       [(boundary/settled-context-usage [digest {:role :user :text "hi"} reply question] 1000)
        (boundary/settled-context-usage [{:role :user :text "earlier" :compaction true} question] 1000)
        (boundary/settled-context-usage [question] 0)]))

(deftest a-streaming-estimate-grows-from-the-prompt-its-request-reported
  # wire_events `streaming_context_usage`: a prompt the provider reported
  # (Anthropic's message_start usage) replaces the last reading, and its
  # split is the request's; the reply so far is added by chars/4.
  (def msgs @[])
  (def build (wire/make-builder (fn [] msgs) |{:id "m" :api "faux" :provider :faux :context 1000}))
  ((build :begin))
  # The prompt's row settles a reading of its own (1 token), which the reported prompt replaces.
  (array/push msgs {:role :user :text "hi"})
  ((build :event) {:type :prompt-usage :input 500 :cache-read 200 :cache-write 0})
  (def frames ((build :event) {:type :text :delta "abcdefgh"}))
  (is= {:tokens 702 :contextWindow 1000 :percent (* 100 (/ 702 1000)) :estimated true
        :lastRequest {:input 500 :cacheRead 200 :cacheWrite 0}}
       ((find |(= "text_delta" (get-in $ [:assistantMessageEvent :type])) frames) :contextUsage)))

(deftest a-users-bash-row-counts-nothing-in-the-settled-reading
  # pa-types `estimate_tokens` sizes a row by its content: a `bashExecution`
  # row has none, so a `!` command after the anchoring reply adds nothing.
  (def reply {:role :assistant :text "ok" :calls [] :usage {:input 100 :output 10 :cache-read 0 :cache-write 0}})
  (is= {:tokens 110 :context-window 1000 :percent 11 :last-request {:input 100 :cacheRead 0 :cacheWrite 0}}
       (boundary/settled-context-usage [{:role :user :text "hi"} reply
                                        {:role :user :bash true :text (string "Ran `ls`\n" (string/repeat "x" 400))}]
                                       1000)))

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
