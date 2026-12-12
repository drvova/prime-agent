# Background endpoint discovery (pa-ai responses_websocket discovery.rs
# tests, openai_responses_transport's demotion and hanging-probe tests).
(use ./harness)
(import ./provider_fixtures :as fx)
(import ./ws_server :as wss)
(import ../src/types :as types)
(import ../src/agent :as agent)
(import ../src/engine/turn :as turn)
(import ../src/ai/providers :as providers)
(import ../src/ai/responses-websocket :as ws)
(import ../src/ai/endpoint-discovery :as discovery)
(import ../src/ai/models :as models)
(import ../src/std/json :as json)
(import ../src/runtime/runtime :as runtime)

(def online {"PI_OFFLINE" "0"})

(deftest route-answers-classify-by-status-and-error-shape
  (def openai-validation `{"error":{"message":"Missing required parameter: 'model'.","type":"invalid_request_error","param":"model","code":"missing_required_parameter"}}`)
  (def fastapi-validation `{"detail":[{"loc":["body","model"],"msg":"Field required"}]}`)
  (is= [:supported :supported :unsupported :unsupported :inconclusive :inconclusive :inconclusive :inconclusive]
       [(discovery/classify-route-answer 400 openai-validation)
        (discovery/classify-route-answer 422 fastapi-validation)
        (discovery/classify-route-answer 404 `{"error":"Not Found"}`)
        (discovery/classify-route-answer 405 "")
        (discovery/classify-route-answer 400 "Bad Request")
        (discovery/classify-route-answer 401 openai-validation)
        (discovery/classify-route-answer 429 openai-validation)
        (discovery/classify-route-answer 500 "")]))

(deftest the-websocket-probe-sends-only-a-non-generating-warmup
  (def frames @[])
  (def server (wss/serve (fn [peer _]
                           (while (def frame ((peer :recv)))
                             (when (= 8 (frame :opcode)) (break))
                             (array/push frames (json/decode (frame :data)))
                             ((peer :send) `{"type":"response.created","response":{"id":"resp_warm"}}`)))))
  (defer (:close server)
    (def base (string "http://127.0.0.1:" (wss/port-of server) "/v1"))
    (discovery/discover-endpoint {:base-url base :model-id "gpt-warm" :wire :responses :headers {}} online)
    (is= [@[{:type "response.create" :model "gpt-warm" :input [] :store false :generate false}] true]
         [frames (get (ws/learned-endpoint base) :websocket)])
    (is= {:probes 1 :found-responses 0 :found-websocket 1 :upgrades 0 :demotions 0} (discovery/take-counts))))

(deftest a-discovered-route-moves-only-plain-chat-completions-models
  (def base "https://route-found.example/v1")
  (ws/record-learned base {:responses-http true})
  (def plain {:id "m" :provider :groq :api "openai-completions" :base-url base})
  (def quirky (merge plain {:compat {:maxTokensField "max_tokens"}}))
  (is= ["openai-responses" "openai-completions" "openai-completions"]
       [((discovery/upgrade-wire plain base) :api) ((discovery/upgrade-wire quirky base) :api)
        ((discovery/upgrade-wire (merge plain {:provider :xai}) base) :api)])
  (is= 1 ((discovery/take-counts) :upgrades)))

(deftest a-session-decides-its-wire-once
  # pa-core registry: a session's model is resolved once, so a demotion
  # after its first request does not move it back mid-session.
  (def base "https://wire-once.example/v1")
  (models/set-live [{:id "wire-once" :provider :groq :api "openai-completions" :base-url base
                     :context 1000 :max-output 100 :input-price 0 :output-price 0}])
  (defer (models/set-live [])
    (ws/record-learned base {:responses-http true})
    (def s (agent/open-session {:scope (types/make-scope :cwd "/tmp" :env {"GROQ_API_KEY" "gsk-test"})
                                :model "groq/wire-once"}))
    (defer (agent/close-session s)
      (def first-api (get-in (turn/session-target s) [:model :api]))
      (ws/record-learned base {:responses-http false})
      (is= ["openai-responses" "openai-responses"] [first-api (get-in (turn/session-target s) [:model :api])])))
  (discovery/take-counts))

(def openai-model {:id "gpt-route" :provider :openai :api "openai-responses" :context 400000 :max-output 128000
                   :input-price 1 :output-price 10 :input ["text"]})

(deftest discovery-targets-skip-declared-chat-completions-and-loopback-endpoints
  # pa-core registry tests: a registered Chat Completions model keeps its
  # API, so its route is never probed, and a loopback endpoint is never
  # probed in the background.
  (def bases ["https://chat.example/v1" "http://127.0.0.1:9/v1" "http://[::1]:9/v1" "https://responses.example/v1"])
  (models/register (merge openai-model {:id "remote-chat" :api "openai-completions" :base-url (bases 0)}))
  (models/register (merge openai-model {:id "local-responses" :base-url (bases 1)}))
  (models/register (merge openai-model {:id "local6-responses" :base-url (bases 2)}))
  (models/register (merge openai-model {:id "remote-responses" :base-url (bases 3)}))
  (is= @[{:base-url "https://responses.example/v1" :model-id "remote-responses" :wire :responses
          :headers @{"Authorization" "Bearer sk-test"}}]
       (filter |(index-of ($ :base-url) bases)
               (runtime/discovery-targets (types/make-scope :cwd "/tmp" :env {"OPENAI_API_KEY" "sk-test"})
                                          "/nonexistent/auth.json"))))

(deftest a-missing-learned-route-is-demoted-by-a-real-request
  (def [server _ base] (fx/sse-server `{"error":{"message":"Not Found"}}` 404 {"Content-Type" "application/json"}))
  (defer (:close server)
    (def url (string base "/v1"))
    (ws/record-learned url {:responses-http true :websocket false})
    (models/register (merge openai-model {:id "gpt-route-404" :base-url url}))
    (def target (models/target (types/make-scope :cwd "/tmp" :env {"OPENAI_API_KEY" "sk-test"}) "gpt-route-404"))
    (def [ok err] (protect (providers/stream-turn target {:messages [{:role :user :text "hi"}]})))
    (is= [false true false "openai-completions"]
         [ok (truthy? (string/find "returned 404" (string err))) (get (ws/learned-endpoint url) :responses-http)
          ((discovery/upgrade-wire {:id "c" :provider :groq :api "openai-completions"} url) :api)])
    (is= 1 ((discovery/take-counts) :demotions))))

(deftest a-hanging-probe-never-delays-a-request
  # A hang guard only, never a measure: the property is the probe's
  # connection still being held when the reply lands.
  (def accepted (ev/chan 1))
  (def held @{:open true})
  (def hanging (net/server "127.0.0.1" "0"
                           (fn [stream]
                             (ev/give accepted true)
                             (defer (put held :open false) (ev/read stream 4096) (ev/read stream 4096)))))
  (def [server _ base] (fx/sse-server (fx/data-lines [(json/encode-string {:type "response.output_text.delta" :delta "Hello"})
                                                     (json/encode-string {:type "response.completed"
                                                                          :response {:status "completed" :usage {:input_tokens 1 :output_tokens 1}}})])))
  (defer (do (:close server) (:close hanging))
    (discovery/discover-endpoints (fn [] [{:base-url (string "http://127.0.0.1:" (in (net/localname hanging) 1) "/v1")
                                           :model-id "m" :wire :chat-completions :headers {}}])
                                  online)
    (ev/with-deadline 60 (ev/take accepted))
    (models/register (merge openai-model {:id "gpt-route-fast" :base-url (string base "/v1")}))
    (def target (models/target (types/make-scope :cwd "/tmp" :env {"OPENAI_API_KEY" "sk-test"}) "gpt-route-fast"))
    (def reply (ev/with-deadline 60 (providers/stream-turn target {:messages [{:role :user :text "hi"}]})))
    (is= ["Hello" true] [(get-in reply [:message :text]) (held :open)])))

(report)
