# The json print stream's event shapes against the Rust release's
# (test/fixtures/agent_event_json.json, from pa-core session_events.rs and
# pa-cli's print_runtime_e2e tests).
(import ./harness :prefix "")
(import ../src/std/json :as json)
(import ../src/engine/agent_events :as agent-events)

(def fixture (json/decode (slurp "test/fixtures/agent_event_json.json")))
(def model {:id "faux" :provider :faux :api "faux"})

(defn- wire [x] (json/decode (json/encode x)))

(defn- run-stream
  "Drive a stream over `messages` with `steps` (fn [] performed in order); its events, as JSON reads them."
  [messages steps]
  (def out @[])
  (def s (agent-events/make-stream (fn [] messages) model |(array/push out (wire $))))
  ((s :begin))
  (each step steps (step s))
  ((s :finish))
  out)

(deftest the-streamed-deltas-are-the-rust-wire-shapes
  (def messages @[])
  (def events
    (run-stream messages
                [(fn [s] (array/push messages {:role :user :text "hi"}))
                 (fn [s] ((s :event) {:type :text :delta "answer"}))
                 (fn [s] ((s :event) {:type :thinking :delta "the reasoning"}))
                 (fn [s] ((s :event) {:type :call :id "call-1" :code "1 + 1"}))
                 (fn [s] (array/push messages {:role :assistant :text "answer" :calls [{:id "call-1" :code "1 + 1"}]})
                   ((s :event) {:type :context-usage}))]))
  (is= (fixture :assistantMessageEvents)
       (tuple ;(keep |(get $ :assistantMessageEvent) events)))
  # The update carries the partial message so far.
  (is= [{:type "text" :text "answer"}]
       (get-in (find |(= "text_delta" (get-in $ [:assistantMessageEvent :type])) events) [:message :content])))

(deftest a-cell-result-is-a-tool-execution-end-with-its-error-flag
  (is= (fixture :toolExecutionEnds)
       [(wire (agent-events/tool-execution-end {:role :tool :id "call-1" :text "ok"}))
        (wire (agent-events/tool-execution-end {:role :tool :id "call-1" :text "synthetic failure" :error true}))]))

(deftest a-run-streams-the-ts-event-sequence
  (def messages @[])
  (def events
    (run-stream messages
                [(fn [s] (array/push messages {:role :user :text "hi"}))
                 (fn [s] ((s :event) {:type :text :delta "json answer"}))
                 (fn [s] (array/push messages {:role :assistant :text "json answer" :calls []})
                   ((s :event) {:type :context-usage}))]))
  (is= (fixture :eventTypesWithoutUpdates)
       (tuple ;(filter |(not= "message_update" $) (map |($ :type) events)) ))
  (def user (find |(and (= "message_start" ($ :type)) (= "user" (get-in $ [:message :role]))) events))
  (is= "hi" (get-in user [:message :content 0 :text]))
  (def answer (find |(and (= "message_end" ($ :type)) (= "assistant" (get-in $ [:message :role]))) events))
  (is= ["json answer" "stop"] [(get-in answer [:message :content 0 :text]) (get-in answer [:message :stopReason])]))

(deftest a-turns-tool-results-are-results-not-messages
  # pa-core's turn_end carries each ToolResult as it is: no role.
  (def messages @[])
  (def events
    (run-stream messages
                [(fn [s] (array/push messages {:role :user :text "hi"}))
                 (fn [s] ((s :event) {:type :call :id "call-1" :code "(+ 1 2)"}))
                 (fn [s] (array/push messages {:role :assistant :text "" :calls [{:id "call-1" :code "(+ 1 2)"}]})
                   ((s :event) {:type :context-usage}))
                 (fn [s] (array/push messages {:role :tool :id "call-1" :text "3"}))]))
  (is= [{:toolCallId "call-1" :toolName "eval" :content [{:type "text" :text "3"}] :isError false}]
       (tuple ;(map |(table/to-struct (put (merge $) :timestamp nil)) (get (find |(= "turn_end" ($ :type)) events) :toolResults)))))

(report)
