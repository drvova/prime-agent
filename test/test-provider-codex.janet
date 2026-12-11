# The OpenAI Codex Responses provider (pa-ai openai_codex_responses tests).
(use ./harness)
(import ./provider_fixtures :as fx)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/openai-codex :as codex)
(import ../src/ai/models :as models)
(import ../src/ai/oauth :as oauth)
(import ../src/ai/turn :as turn)
(import ../src/std/json :as json)

(defn token-for [claims]
  (string "header." (oauth/base64url (json/encode-string claims)) ".signature"))

(def token (token-for {"https://api.openai.com/auth" {"chatgpt_account_id" "acct-123"}}))

(def model {:id "gpt-5.1-codex" :provider :openai-codex :api "openai-codex-responses"
            :base-url "https://chatgpt.com/backend-api" :context 272000 :max-output 128000
            :input-price 1 :output-price 10 :reasoning true :input ["text" "image"]})

(deftest resolves-codex-urls
  (is= @["https://chatgpt.com/backend-api/codex/responses" "https://example.com/codex/responses"
        "https://example.com/codex/responses" "https://example.com/codex/responses"]
       (map codex/resolve-url ["" "https://example.com" "https://example.com/codex/" "https://example.com/codex/responses"])))

(deftest extracts-the-account-id-from-the-jwt
  (is= "acct-123" (codex/account-id token))
  (throws (codex/account-id (token-for {})) "No account ID in token")
  (throws (codex/account-id "not-a-jwt") "Invalid token"))

(deftest builds-the-expected-headers
  (def h (codex/headers model {:session-id "sess-1"} "acct" "tok"))
  (is (string/has-prefix? "pi (" (h "User-Agent")))
  (is= @{"Authorization" "Bearer tok" "chatgpt-account-id" "acct" "originator" "pi"
         "OpenAI-Beta" "responses=experimental" "accept" "text/event-stream"
         "content-type" "application/json" "session_id" "sess-1" "x-client-request-id" "sess-1"}
       (put (merge h) "User-Agent" nil)))

(deftest caller-headers-override-model-headers
  (def h (codex/headers (merge model {:headers {"x-model" "a"}}) {:headers {"x-model" "b"}} "acct" "tok"))
  (is= "b" (h "x-model")))

(deftest codex-events-map-to-responses-events-or-errors
  # A flat error keeps its raw message; a nested usage limit reads friendly.
  (throws (codex/map-event {:type "error" :code "usage_limit_reached" :message "limit hit" :status_code 429})
          "provider: Codex error: limit hit")
  (throws (codex/map-event {:type "error" :error {:type "usage_limit_reached" :plan_type "plus"} :status_code 429})
          "You have hit your ChatGPT usage limit (plus plan).")
  (throws (codex/map-event {:type "response.failed" :response {:error {:code "server_error" :message "boom"}}})
          "provider: boom")
  (is= @[{:type "response.completed" :response {:status "completed"}}
        {:type "response.completed" :response {:status "completed"}}
        {:type "response.completed" :response {:status "completed"}}
        {:type "response.completed" :response {:status :null}}
        {:type "response.output_text.delta" :delta "x"}]
       (map |(let [m (codex/map-event $)] (struct ;(kvs m) :response (when (m :response) (table/to-struct (m :response)))))
            [{:type "response.done" :response {:status "completed"}}
             {:type "response.completed" :response {:status "completed"}}
             {:type "response.incomplete" :response {:status "completed"}}
             {:type "response.done" :response {:status "weird"}}
             {:type "response.output_text.delta" :delta "x"}])))

(deftest an-http-usage-limit-reads-friendly
  (is= "You have hit your ChatGPT usage limit (pro plan)."
       (codex/error-text 429 {} `{"error":{"code":"usage_limit_reached","plan_type":"pro"}}`))
  (is= "bad thing" (codex/error-text 400 {} `{"error":{"code":"invalid","message":"bad thing"}}`))
  (is= "Request failed" (codex/error-text 502 {} "")))

(deftest service-tier-multipliers-and-fallbacks
  (is= [2.5 2 0.5 1] [(codex/tier-multiplier "gpt-5.5-codex" "priority") (codex/tier-multiplier "gpt-5.4" "priority")
                      (codex/tier-multiplier "gpt-5.4" "flex") (codex/tier-multiplier "gpt-5.4" "default")])
  (is= ["flex" "priority" nil] [(codex/resolve-tier "default" "flex") (codex/resolve-tier nil "priority")
                                (codex/resolve-tier nil nil)]))

(deftest the-request-carries-instructions-tier-and-valid-ids
  (def body (codex/build-body model {:system "sys" :service-tier :priority :session-id "s1" :thinking :high
                                     :messages [{:role :user :text "hi"}
                                                {:role :assistant :text "" :calls [{:id "call_1|" :code "1"}]
                                                 :model "gpt-5.1-codex" :api "openai-codex-responses"}
                                                {:role :tool :id "call_1|" :text "1"}]}))
  (is= {:model "gpt-5.1-codex" :store false :stream true :instructions "sys"
        :input [{:role "user" :content [{:type "input_text" :text "hi"}]}
                # A call without an item id sends none rather than an empty one.
                {:type "function_call" :call_id "call_1" :name "eval" :arguments `{"code":"1"}`}
                {:type "function_call_output" :call_id "call_1" :output "1"}]
        :text {:verbosity "low"} :include ["reasoning.encrypted_content"] :prompt_cache_key "s1"
        :tool_choice "auto" :parallel_tool_calls true :service_tier "priority"
        :reasoning {:effort "high" :summary "auto"}}
       (table/to-struct (merge (put (merge body) :tools nil) {:input (tuple/slice (body :input))}))))

(def recorded-turn
  (fx/data-lines
    (map json/encode-string
         [{:type "response.created" :response {:id "resp_1"}}
          {:type "response.output_item.added" :output_index 0
           :item {:type "message" :id "msg_1" :role "assistant" :status "in_progress" :content []}}
          {:type "response.output_text.delta" :output_index 0 :content_index 0 :delta "hello"}
          {:type "response.output_item.done"
           :item {:type "message" :id "msg_1" :role "assistant" :status "completed" :content [{:type "output_text" :text "hello"}]}}
          {:type "response.done" :response {:id "resp_1" :status "completed" :service_tier "default"
                                            :usage {:input_tokens 5 :output_tokens 3 :total_tokens 8}}}])))

(deftest a-codex-turn-end-to-end-over-http
  (def [server seen base] (fx/sse-server recorded-turn))
  (defer (:close server)
    (models/register (merge model {:id "gpt-5.1-codex-test" :base-url base}))
    (def scope (types/make-scope :cwd "/tmp"))
    (def r (providers/stream-turn (models/target scope "gpt-5.1-codex-test" :key token)
                                  {:system "s" :service-tier "priority" :transport :sse :messages [{:role :user :text "x"}]}))
    (is= {:message {:role :assistant :text "hello" :calls [] :model "gpt-5.1-codex-test" :api "openai-codex-responses"
                    :text-id "msg_1"}
          :usage {:input 5 :output 3 :cache-read 0 :cache-write 0} :stop :stop
          # Billed at the requested priority tier: twice the standard price.
          :cost (let [c (turn/cost model {:input 5 :output 3})]
                  (struct ;(mapcat |[$ (* 2 (c $))] (keys c))))}
         r)
    (def req (first seen))
    (is= ["/codex/responses" "acct-123" "pi"]
         [(req :target) (get-in req [:headers "chatgpt-account-id"]) (get-in req [:headers "originator"])])))

(deftest a-codex-usage-limit-over-http-names-the-status-and-the-limit
  (def [server _ base] (fx/sse-server `{"error":{"code":"usage_limit_reached","plan_type":"pro"}}` 429
                                      {"Content-Type" "application/json"}))
  (defer (:close server)
    (models/register (merge model {:id "gpt-5.1-codex-limit" :base-url base}))
    (throws (providers/stream-turn (models/target (types/make-scope :cwd "/tmp") "gpt-5.1-codex-limit" :key token)
                                   {:transport :sse :messages [{:role :user :text "x"}]})
            "returned 429: You have hit your ChatGPT usage limit (pro plan).")))

(report)
