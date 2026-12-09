# pa-tui's inbound goldens replayed through the Janet TUI
# (crates/pa-tui/tests/goldens/inbound/: each a stream a TUI received from
# the old daemon, recorded on the faux engine, and the frame pa-tui ended
# on, read from there). Each recording is translated to what the Janet
# daemon sends for the same session:
# - the attach reply's snapshot is `session.snapshot`'s answer (its rows,
#   with the older pages pa-tui read scrolling back, `get_messages`, ahead
#   of them: the Janet snapshot holds every row; model, effort, whether a
#   turn runs, its last event's sequence);
# - each `session_event` the Janet stream event for it, numbered with its
#   `meta.sequence`, on `agent/<id>/stream`: a text delta is `text`, a
#   cell's start and end are `call` and `result`, a run's end (`agent_end`)
#   is `turn_end`, a compaction's start and end are `compaction`, the queue
#   view (`session_action_update`) is `queue_update`; a prompt or slash
#   command the user typed (a user `message_start`) is the row the Janet
#   TUI adds itself when it sends one; the rest (thinking, a tool call's
#   argument stream, per-request turns, child updates) has no Janet event;
# - each `roster_update` the `runtime/roster` feed.
# The replies to the other reads (stats, catalog, commands) are the Janet
# daemon's own and are not replayed. A scenario that ended scrolled back
# (attach_paging) presses the scroll-to-top key. The frame the app ends on,
# 100 x 30 with times of day read `##:##`, must hold the conversation
# pa-tui's frame shows (each scenario's lines below, verbatim) and match the
# committed Janet frame under test/goldens/tui-inbound/ (BLESS=1 rewrites
# them).
(use ./harness)
(import ../src/std/json :as json)
(import ../src/tui/app :as app)
(import ../src/tui/chat :as chat)
(import ../src/tui/layout :as layout)

(def- recordings "crates/pa-tui/tests/goldens/inbound")
(def- frames "test/goldens/tui-inbound")

(defn- text-of [content]
  (if (string? content) content (string/join (keep |(when (= ($ :type) "text") ($ :text)) content) "")))

(defn- janet-event
  ```The Janet stream event for old-wire event `e` (nil: none). `seen` counts
  the conversation's messages so far (a compaction replaces them).```
  [e seen]
  (case (e :type)
    "message_update" (let [u (e :assistantMessageEvent)]
                       (when (= (u :type) "text_delta") {:type "text" :delta (u :delta)}))
    "tool_execution_start" {:type "call" :id (e :toolCallId) :code (get-in e [:args :code] "")}
    "tool_execution_end" (let [r (e :result) d (get r :details {})]
                           (if (e :isError)
                             {:type "result" :id (e :toolCallId) :status "error" :error (text-of (r :content))}
                             {:type "result" :id (e :toolCallId) :status (get d :status "ok")
                              :value (d :result) :output (d :stdout)}))
    "agent_end" {:type "turn_end" :stop "stop"}
    "compaction_start" {:type "compaction" :phase "start"}
    "compaction_end" {:type "compaction" :phase "end" :replaced seen}
    "session_action_update" {:type "queue_update"
                             :queue {:steering (get-in e [:actions :steering] []) :followUp (get-in e [:actions :followUps] [])}}))

(defn- replay
  "The app after recording `name`'s frames, in their order, then `keys`."
  [name keys]
  (def a (app/make {:cwd "/tmp/pa-golden/project" :model "faux-1" :env {}}))
  (var sid nil)
  (var seen 0)
  (def recorded (map |((json/decode $) :frame)
                     (string/split "\n" (string/trimr (slurp (string recordings "/" name ".jsonl"))))))
  (def older (mapcat |(get-in $ [:data :messages] [])
                     (filter |(= (get $ :command) "get_messages") recorded)))
  (each f recorded
    (case (f :type)
      "response"
      (when (and (= (f :command) "attach") (f :success))
        (def snap (get-in f [:data :snapshot]))
        (def state (snap :state))
        (set sid (snap :activeSessionId))
        (app/attach a sid {:messages (map |{:message $} [;older ;(snap :messages)]) :model (get-in state [:model :id])
                           :thinkingLevel (state :thinkingLevel) :isStreaming (state :isStreaming)
                           :lastEventSequence (get snap :lastEventSequence 0)}))
      "session_event"
      (let [e (f :event) m (get e :message {})]
        (when (= (e :type) "message_start")
          (++ seen)
          (when (or (= (m :role) "user") (= (m :customType) "session_slash_command"))
            (chat/add (a :chat) @{:kind :user :text (text-of (m :content))})))
        (when-let [d (janet-event e seen)]
          (app/stream-event a {:event (string "agent/" sid "/stream")
                               :data (merge d {:sequence (get-in f [:meta :sequence])})})))
      "roster_update"
      (app/stream-event a {:event "runtime/roster" :data (struct ;(kvs (merge f {:type nil})))})))
  (each k keys (app/key a k))
  a)

(defn- frame-text
  "App `a`'s frame at 100 x 30 as text, times of day as ##:##."
  [a]
  (def scr (layout/frame a 100 30))
  (def text (string/join (map (fn [row] (string/trimr (string/join (map first row)))) (scr :cells)) "\n"))
  (string (peg/replace-all ~(* (range "02") (range "09") ":" (range "05") (range "09")) "##:##" text)))

(def- scenarios
  ```Each scenario's keys after the replay, and what pa-tui's frame shows of
  the conversation, as lines the Janet frame holds too.```
  {"prompt_stream" [[] ["hello" "Hello! I stream this answer in small pieces so the client sees several message updates"]]
   "eval_cell" [[] ["compute it" "The cell computed 42."]]
   "compaction" [[] ["and again" "/compact"]]
   "attach_paging" [["alt+shift+up"] ["answer 003" "q004 asked"]]
   "subagent_roster" [[] ["alpha reported back." "noted"]]})

(eachp [name [keys lines]] scenarios
  (deftest (string "the-" name "-recording-replays-to-its-frame")
    (def text (frame-text (replay name keys)))
    (each l lines (is (string/find l text) (string name " lacks " l ":\n" text)))
    (def path (string frames "/" name ".frame.txt"))
    (if (os/getenv "BLESS")
      (spit path (string text "\n"))
      (is= (string/trimr (slurp path)) text))))

(report)
