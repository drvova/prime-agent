# The Responses websocket transport and its connection-anchored
# continuation, on Codex and on the OpenAI Responses provider (pa-ai
# openai_codex_responses websocket and mod tests, responses_websocket's
# plan and capability, openai_responses_transport).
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

# ------------------------------------------------------------------
# The OpenAI Responses provider's websocket mode

(deftest the-transport-plan-follows-the-setting-the-session-and-the-endpoint
  # pa-ai responses_websocket plan.rs plan_transport.
  (defn plan [transport &named wire has-session demoted capability]
    (ws/plan nil transport :wire (if (nil? wire) true wire) :has-session has-session :demoted demoted :capability capability))
  (is= [{:sse :no-websocket-wire} {:sse :requested} {:sse :demoted} {:websocket true :probe true}
        {:websocket true :probe false} {:sse :one-shot} {:sse :unsupported} {:websocket true :probe false}
        {:websocket true :probe true}]
       [(plan :auto :wire false :has-session true)
        (plan :sse :has-session true :capability true)
        (plan :websocket :has-session true :demoted true)
        (plan :websocket)
        (plan :websocket-cached :capability true)
        (plan :auto :capability true)
        (plan :auto :has-session true :capability false)
        (plan :auto :has-session true :capability true)
        (plan :auto :has-session true)])
  (is= @[true true nil] (map ws/capability ["https://api.openai.com/v1/" "https://api.x.ai/v1" "https://gateway.example/v1"])))

(def openai-model {:id "gpt-5.5" :provider :openai :api "openai-responses" :context 400000 :max-output 128000
                   :input-price 1 :output-price 10 :reasoning true :input ["text"]})

(defn openai-target [base id]
  (models/register (merge openai-model {:id id :base-url (string base "/v1")}))
  (models/target (types/make-scope :cwd "/tmp" :env {"OPENAI_API_KEY" "sk-test"}) id))

(deftest an-openai-follow-up-probes-the-endpoint-then-rides-its-connection-as-a-delta
  (def [server bodies base] (scripted-server [[(response-events "resp_1" "msg_1" "Hello")
                                                (response-events "resp_2" "msg_2" "Done")]]))
  (defer (:close server)
    (def target (openai-target base "gpt-ws-delta"))
    (def session "openai-session-delta")
    (def first-turn (providers/stream-turn target {:session-id session :messages [{:role :user :text "Say hello"}]}))
    (def second-turn (providers/stream-turn target {:session-id session
                                                    :messages [{:role :user :text "Say hello"} (first-turn :message)
                                                               {:role :user :text "Now finish"}]}))
    (ws/close-session session)
    (is= ["Hello" "Done"] [(get-in first-turn [:message :text]) (get-in second-turn [:message :text])])
    # The body is the HTTP one without `stream`; the follow-up sends only its new input.
    (is= [nil nil "resp_1" [{:role "user" :content [{:type "input_text" :text "Now finish"}]}]]
         [(get-in bodies [0 :stream]) (get-in bodies [0 :previous_response_id])
          (get-in bodies [1 :previous_response_id]) (get-in bodies [1 :input])])
    # The first request probed the unknown endpoint and learned it serves the mode.
    (is= [true {:websocket-requests 2 :connections-created 1 :connections-reused 1 :full-context-requests 1
                :delta-requests 1 :probes 1 :auto-websocket 2}]
         [(ws/capability (string base "/v1")) (ws/take-counts session)])))

(deftest an-openai-dropped-continuation-is-resent-whole-on-the-same-connection
  # The Responses API keeps a connection open after an error event.
  (def bodies @[])
  (var connections 0)
  (def server (wss/serve (fn [peer _]
                           (++ connections)
                           (each events [(response-events "resp_1" "msg_1" "Hello") [stale-error]
                                         (response-events "resp_2" "msg_2" "Done")]
                             (array/push bodies (json/decode (((peer :recv)) :data)))
                             (each e events ((peer :send) (json/encode-string e))))
                           ((peer :recv)))))
  (defer (:close server)
    (def target (openai-target (string "http://127.0.0.1:" (wss/port-of server)) "gpt-ws-stale"))
    (def session "openai-session-stale")
    (def first-turn (providers/stream-turn target {:session-id session :messages [{:role :user :text "Say hello"}]}))
    (def second-turn (providers/stream-turn target {:session-id session
                                                    :messages [{:role :user :text "Say hello"} (first-turn :message)
                                                               {:role :user :text "Now finish"}]}))
    (ws/close-session session)
    (is= ["Done" @[nil "resp_1" nil] 1 {:connections-created 1 :connections-reused 2 :stale-continuation-retries 1}]
         [(get-in second-turn [:message :text]) (map |($ :previous_response_id) bodies) connections
          (table/to-struct (tabseq [k :in [:connections-created :connections-reused :stale-continuation-retries]]
                             k ((ws/counts session) k)))])
    (ws/take-counts session)))

(deftest an-openai-request-carries-the-sessions-affinity-headers
  # pa-ai openai_responses `build_headers`: the handshake (and SSE) carry
  # `session_id` and `x-client-request-id` unless the cache retention is none.
  (def seen @[])
  (def server (wss/serve (fn [peer head]
                           (array/push seen head)
                           ((peer :recv))
                           (each e (response-events "resp_1" "msg_1" "Hi") ((peer :send) (json/encode-string e)))
                           ((peer :recv)))))
  (defer (:close server)
    (def target (openai-target (string "http://127.0.0.1:" (wss/port-of server)) "gpt-ws-headers"))
    (each [session retention] [["openai-session-headers" nil] ["openai-session-uncached" :none]]
      (providers/stream-turn target {:session-id session :cache-retention retention :transport :websocket
                                     :messages [{:role :user :text "x"}]})
      (ws/close-session session)
      (ws/take-counts session))
    (is= @[["openai-session-headers" "openai-session-headers"] [nil nil]]
         (map |[($ "session_id") ($ "x-client-request-id")] seen))))

(deftest a-probe-of-an-endpoint-without-the-mode-rides-sse-and-learns-it
  (def [server seen base] (fx/sse-server (fx/data-lines (map json/encode-string (response-events "resp_1" "msg_1" "hello")))))
  (defer (:close server)
    (def target (openai-target base "gpt-ws-probe"))
    (def session "openai-session-probe")
    (def turns (seq [_ :range [0 2]] (get-in (providers/stream-turn target {:session-id session :messages [{:role :user :text "x"}]})
                                             [:message :text])))
    (is= @["hello" "hello"] turns)
    # The probe's handshake once, then SSE; the session is not pinned, the endpoint is learned.
    (is= @["GET" "POST" "POST"] (map |($ :method) seen))
    (is= [false false {:probes 1 :probe-failures 1 :auto-websocket 1 :auto-sse-unsupported 1}]
         [(ws/demoted? session) (ws/capability (string base "/v1")) (ws/take-counts session)])
    # The verdict is kept in the capability file (written off the request's path).
    (def file (string (os/getenv "TMPDIR" "/tmp") "/pa-responses-transport-" (os/time) "-" (math/floor (* 1e6 (math/random))) ".json"))
    (ws/set-capability-path file)
    (defer (do (ws/set-capability-path nil) (when (os/stat file) (os/rm file)))
      (ws/record-learned (string base "/v1") {:websocket false})
      (while (not (os/stat file)) (ev/sleep 0.01))
      (def key (ws/endpoint-key base))
      (var stored nil)
      (while (nil? (get stored key)) (ev/sleep 0.01) (set stored (try (json/decode (slurp file) :string) ([_] nil))))
      (is= false (get-in stored [key "websocket"])))))

(deftest an-openai-failure-after-output-is-the-turns-error-and-two-in-a-row-pin-the-session
  (def server (wss/serve (fn [peer _]
                           ((peer :recv))
                           (each e (slice (response-events "resp_1" "msg_1" "Hel") 0 3)
                             ((peer :send) (json/encode-string e))))))
  (defer (:close server)
    (def target (openai-target (string "http://127.0.0.1:" (wss/port-of server)) "gpt-ws-midstream"))
    (def session "openai-session-midstream")
    (defn attempt []
      (def [ok err] (protect (providers/stream-turn target {:session-id session :transport :websocket
                                                           :messages [{:role :user :text "x"}]})))
      [ok (string/has-prefix? "provider: the OpenAI websocket failed:" (string err)) (ws/demoted? session)])
    (is= [[false true false] [false true true]] [(attempt) (attempt)])
    (ws/take-counts session)))

(report)
