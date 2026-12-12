# The Codex websocket transport and its connection-anchored continuation
# (pa-ai openai_codex_responses websocket and mod tests, responses_websocket).
(use ./harness)
(import ./provider_fixtures :as fx)
(import ./ws_server :as wss)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/responses-websocket :as ws)
(import ../src/ai/models :as models)
(import ../src/ai/oauth :as oauth)
(import ../src/std/json :as json)

(def token (string "header." (oauth/base64url (json/encode-string {"https://api.openai.com/auth" {"chatgpt_account_id" "acct_mock"}})) ".sig"))

(def model {:id "gpt-5.1-codex" :provider :openai-codex :api "openai-codex-responses"
            :context 272000 :max-output 128000 :input-price 1 :output-price 10 :reasoning true :input ["text"]})

(defn continuation [body items]
  {:body body :response-id "resp_1" :items items :connection-id 42})

(deftest computes-the-input-delta-for-matching-bodies
  (is= {:model "gpt" :previous_response_id "resp_1" :input [{:type "new"}]}
       (ws/cached-body (continuation {:model "gpt" :input [{:type "a"}]} [{:type "assistant_item"}])
                       {:model "gpt" :input [{:type "a"} {:type "assistant_item"} {:type "new"}]} 42)))

(deftest rejects-the-delta-when-the-body-or-the-prefix-differs-or-the-connection-is-another
  (def next {:model "gpt" :input [{:type "a"} {:type "y"}]})
  (is= [{:model "other" :input [{:type "a"} {:type "b"}]} next next]
       [(ws/cached-body (continuation {:model "gpt" :input [{:type "a"}]} [])
                        {:model "other" :input [{:type "a"} {:type "b"}]} 42)
        (ws/cached-body (continuation {:model "gpt" :input [{:type "a"}]} [{:type "x"}]) next 42)
        (ws/cached-body (continuation {:model "gpt" :input [{:type "a"}]} []) next 7)]))

(defn response-events [id message-id text]
  [{:type "response.created" :response {:id id}}
   {:type "response.output_item.added" :output_index 0
    :item {:type "message" :id message-id :role "assistant" :status "in_progress" :content []}}
   {:type "response.output_text.delta" :output_index 0 :content_index 0 :delta text}
   {:type "response.output_item.done"
    :item {:type "message" :id message-id :role "assistant" :status "completed" :content [{:type "output_text" :text text}]}}
   {:type "response.completed" :response {:id id :status "completed" :usage {:input_tokens 5 :output_tokens 3 :total_tokens 8}}}])

(defn scripted-server
  ```A Codex websocket server: connection i answers its requests with
  scripts[i]'s event lists in turn, each request's `response.create` body
  captured. Returns [server bodies base-url].```
  [scripts]
  (def bodies @[])
  (var connection -1)
  (def server
    (wss/serve
      (fn [peer _]
        (def script (scripts (++ connection)))
        (each events script
          (def frame ((peer :recv)))
          (array/push bodies (json/decode (frame :data)))
          (each e events ((peer :send) (json/encode-string e)))
          (when (= "error" ((last events) :type))
            ((peer :send-raw) (wss/server-frame 0x88 "\x03\xE8"))))
        ((peer :recv)))))
  [server bodies (string "http://127.0.0.1:" (wss/port-of server))])

(defn target-for [base id]
  (models/register (merge model {:id id :base-url base}))
  (models/target (types/make-scope :cwd "/tmp") id :key token))

(def stale-error {:type "error" :error {:type "invalid_request_error" :code "previous_response_not_found"
                                         :message "Previous response with id 'resp_1' not found."}})

(deftest a-follow-up-rides-the-sessions-connection-as-a-delta
  (def [server bodies base] (scripted-server [[(response-events "resp_1" "msg_1" "Hello")
                                                (response-events "resp_2" "msg_2" "Done")]]))
  (defer (:close server)
    (def target (target-for base "codex-ws-delta"))
    (def session "session-delta")
    (def first-turn (providers/stream-turn target {:session-id session :messages [{:role :user :text "Say hello"}]}))
    (def second-turn (providers/stream-turn target {:session-id session
                                                    :messages [{:role :user :text "Say hello"} (first-turn :message)
                                                               {:role :user :text "Now finish"}]}))
    (ws/close-session session)
    (is= ["Hello" "Done"] [(get-in first-turn [:message :text]) (get-in second-turn [:message :text])])
    (is= [nil "resp_1"] [(get-in bodies [0 :previous_response_id]) (get-in bodies [1 :previous_response_id])])
    (is= [{:role "user" :content [{:type "input_text" :text "Now finish"}]}] (get-in bodies [1 :input]))
    (is= ["response.create" "response.create"] [(get-in bodies [0 :type]) (get-in bodies [1 :type])])
    (is= {:websocket-requests 2 :connections-created 1 :connections-reused 1
          :full-context-requests 1 :delta-requests 1}
         (ws/counts session))))

(deftest a-stale-continuation-after-metadata-is-sent-again-whole-on-a-fresh-connection
  (def [server bodies base]
    (scripted-server [[(response-events "resp_1" "msg_1" "Hello")
                       [{:type "response.created" :response {:id "resp_stale"}}
                        {:type "response.in_progress" :response {:id "resp_stale"}}
                        {:type "codex.response.metadata" :headers {}}
                        {:type "responsesapi.websocket_timing" :elapsed_ms 1}
                        stale-error]]
                      [(response-events "resp_2" "msg_2" "Done")]]))
  (defer (:close server)
    (def target (target-for base "codex-ws-stale"))
    (def session "session-stale")
    (def first-turn (providers/stream-turn target {:session-id session :messages [{:role :user :text "Say hello"}]}))
    (def seen @[])
    (def second-turn (providers/stream-turn target {:session-id session
                                                    :messages [{:role :user :text "Say hello"} (first-turn :message)
                                                               {:role :user :text "Now finish"}]}
                                            |(array/push seen $)))
    (ws/close-session session)
    (is= "Done" (get-in second-turn [:message :text]))
    (is= [{:type :text :delta "Done"}] (tuple/slice seen))
    (is= [3 nil "resp_1" nil] [(length bodies) (get-in bodies [0 :previous_response_id])
                               (get-in bodies [1 :previous_response_id]) (get-in bodies [2 :previous_response_id])])
    (is= 1 ((ws/counts session) :stale-continuation-retries))))

(deftest a-failed-handshake-falls-back-to-sse-and-pins-the-session
  (def [server seen base] (fx/sse-server (fx/data-lines (map json/encode-string (response-events "resp_1" "msg_1" "hello")))))
  (defer (:close server)
    (def target (target-for base "codex-ws-fallback"))
    (def session "session-fallback")
    (def turns (seq [_ :range [0 2]] (get-in (providers/stream-turn target {:session-id session :messages [{:role :user :text "x"}]})
                                             [:message :text])))
    (is= @["hello" "hello"] turns)
    # The first turn tried the websocket once; the second went straight to SSE.
    (is= @["GET" "POST" "POST"] (map |($ :method) seen))
    (is= [true {:websocket-failures 1 :sse-fallbacks 2}] [(ws/demoted? session) (ws/counts session)])))

(deftest a-transport-failure-after-output-is-the-turns-error-and-pins-the-session
  # The server streams the first text and then drops the connection.
  (def server (wss/serve (fn [peer _]
                           ((peer :recv))
                           (each e (slice (response-events "resp_1" "msg_1" "Hel") 0 3)
                             ((peer :send) (json/encode-string e))))))
  (defer (:close server)
    (def target (target-for (string "http://127.0.0.1:" (wss/port-of server)) "codex-ws-midstream"))
    (def session "session-midstream")
    (def seen @[])
    (def [ok err] (protect (providers/stream-turn target {:session-id session :messages [{:role :user :text "x"}]}
                                                  |(array/push seen $))))
    (ws/close-session session)
    (is= [false true @[{:type :text :delta "Hel"}] true]
         [ok (string/has-prefix? "provider: the Codex websocket failed:" (string err)) seen (ws/demoted? session)])))

(report)
