# The json print stream's events (`--mode json`): the engine's events and
# the conversation they leave, in the TS `session_event` shape pa-core's
# `session_events::agent_event_json` writes, one object per line:
#
#   agent_start, then per model step turn_start, message_start/_end of the
#   rows the step adds (the prompt, steers, notices), message_start, the
#   streamed message_update deltas (text_*, thinking_*, toolcall_*: a
#   call's start, its arguments' JSON as one delta, its end) and
#   message_end of the model's message, tool_execution_start/_end and
#   message_start/_end of each cell's result, turn_end {message toolResults};
#   agent_end {messages} at the run's end.
#
# A message is the row the transcript keeps for it (transcript/message-row):
# the TS message shape. A cell's tool_execution events are written once its
# result row is in the conversation (the next step's first event, or the
# run's end), in the order the Rust loop writes them.

(import ../transcript :as transcript)
(import ../std/json :as json)

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

(defn message-json
  ```The TS message of Janet conversation message `m` (nil for one that is
  not a message): its transcript row's, a prompt's text as a content block,
  a harness row as a `custom` message, an assistant message naming `model`
  (a catalog entry's :api and :provider).```
  [m model]
  (def ms (now-ms))
  (cond
    (and (= (m :role) :user) (m :custom))
    {:role "custom" :customType (m :custom) :content (m :text) :display (truthy? (m :display))
     :details (or (m :details) :null) :timestamp ms}
    (= (m :role) :user) {:role "user" :content [{:type "text" :text (m :text)}] :timestamp ms}
    (when-let [row (transcript/message-row m {:id "" :ms ms})
               message (row :message)]
      (if (= (m :role) :assistant)
        (merge message {:api (get model :api "faux") :provider (string (get model :provider "faux"))})
        message))))

(defn tool-execution-end
  "The tool_execution_end of a cell's result row (a TS tool result: its text, and details null or {} when it failed)."
  [m]
  {:type "tool_execution_end" :toolCallId (m :id) :toolName "eval"
   :result {:content [{:type "text" :text (m :text)}] :details (if (m :error) {} :null)}
   :isError (truthy? (m :error))})

(defn make-stream
  ```A run's json stream: `emit` receives each event object; `messages` reads
  the session's conversation (an array the engine appends to); `model` is
  the session's catalog entry. Returns @{:begin (fn []) :event (fn [engine-event])
  :finish (fn [])}: begin before the run's first step, event for each engine
  event, finish after the run settled. `reading` (optional) gives the
  fields a conversation row's message_end carries beside its message, from
  the length of the conversation up to that row (the daemon's settled
  context reading).```
  [messages model emit &opt reading]
  (defn row-end [json upto]
    (merge {:type "message_end" :message json}
           (if (and reading (not= (json :role) "custom")) (reading upto) {})))
  (var seen (length (messages)))
  # The streamed model message: its content blocks and the open block's kind.
  (var partial nil)
  (var open-kind nil)
  # The step whose turn is open: its model message and its calls' results.
  (var turn nil)
  (def run @[])
  (defn partial-message []
    {:role "assistant" :content (tuple ;(map |(table/to-struct $) partial)) :api (get model :api "faux")
     :provider (string (get model :provider "faux")) :model (get model :id "faux") :stopReason "stop"
     :timestamp (now-ms)})
  (defn update [delta] (emit {:type "message_update" :message (partial-message) :assistantMessageEvent delta}))
  (defn close-block []
    (when open-kind
      (def i (dec (length partial)))
      (def block (partial i))
      (update (case open-kind
                :text {:type "text_end" :contentIndex i :content (string (block :text))}
                :thinking {:type "thinking_end" :contentIndex i :content (string (block :thinking))}))
      (set open-kind nil)))
  (defn end-turn []
    (when turn
      (emit {:type "turn_end" :message (turn :message) :toolResults (tuple ;(turn :results))})
      (set turn nil)))
  (defn flush
    # The rows the conversation gained since the last flush, up to `upto`
    # (default all): each written as a message, a cell's result behind its
    # tool_execution events.
    [&opt upto]
    (def msgs (messages))
    (when (< (length msgs) seen) (set seen (length msgs)))
    (def upto (min (length msgs) (or upto (length msgs))))
    (for i seen upto
      (def m (msgs i))
      (when-let [json (message-json m model)]
        (when (= (m :role) :tool)
          (def call (find |(= ($ :id) (m :id)) (get-in turn [:calls] [])))
          (emit {:type "tool_execution_start" :toolCallId (m :id) :toolName "eval"
                 :args {:code (get call :code "")}})
          (emit (tool-execution-end m))
          # turn_end's toolResults are the tool results, not their messages: no role.
          (when turn (array/push (turn :results) (table/to-struct (put (merge json) :role nil)))))
        (array/push run json)
        (emit {:type "message_start" :message json})
        (emit (row-end json (inc i)))))
    (set seen (max seen upto)))
  (defn open-step
    # A model step's first event: the last turn's results end it, then the
    # step's turn starts with the rows that lead to it (a prompt, steers),
    # those before `upto` when given.
    [&opt upto]
    (unless partial
      (def msgs (messages))
      (def last-tool (last (seq [i :range [seen (length msgs)] :when (= :tool ((msgs i) :role))] i)))
      (when last-tool (flush (inc last-tool)))
      (end-turn)
      (emit {:type "turn_start"})
      (flush upto)
      (set partial @[])
      (emit {:type "message_start" :message (partial-message)})))
  (defn stream-into [kind key start-type delta-type delta]
    (open-step)
    (unless (= open-kind kind)
      (close-block)
      (array/push partial @{:type (string kind) key @""})
      (set open-kind kind)
      (update {:type start-type :contentIndex (dec (length partial))}))
    (buffer/push ((last partial) key) delta)
    (update {:type delta-type :contentIndex (dec (length partial)) :delta delta}))
  @{:begin (fn [] (emit {:type "agent_start"}))
    :event
    (fn [e]
      (case (e :type)
        :text (stream-into :text :text "text_start" "text_delta" (e :delta))
        :thinking (stream-into :thinking :thinking "thinking_start" "thinking_delta" (e :delta))
        # A call's arguments stream as their JSON text, as a provider's
        # do: the partial block's arguments are empty until its end.
        :call (do (open-step)
                (close-block)
                (def call {:type "toolCall" :id (e :id) :name "eval" :arguments {:code (e :code)}})
                (def block @{:type "toolCall" :id (e :id) :name "eval" :arguments {}})
                (array/push partial block)
                (def i (dec (length partial)))
                (update {:type "toolcall_start" :contentIndex i})
                (update {:type "toolcall_delta" :contentIndex i :delta (string (json/encode (call :arguments)))})
                (put block :arguments (call :arguments))
                (update {:type "toolcall_end" :contentIndex i :toolCall call}))
        # The model's message is in the conversation once its usage is measured.
        :context-usage
        (do (open-step (dec (length (messages))))
          (close-block)
          (def msgs (messages))
          (def m (last msgs))
          (def json (message-json m model))
          (array/push run json)
          (emit (row-end json (length msgs)))
          (set seen (length msgs))
          (set partial nil)
          (set turn @{:message json :calls (get m :calls []) :results @[]}))
        nil))
    :finish
    (fn []
      (when partial (close-block) (set partial nil))
      (flush)
      (end-turn)
      (emit {:type "agent_end" :messages (tuple ;run)}))})
