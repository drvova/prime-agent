# The Azure OpenAI Responses provider (pa-ai azure_openai_responses.rs tests).
(use ./harness)
(import ./provider_fixtures :as fx)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/azure-responses :as azure)
(import ../src/ai/providers/openai-responses :as responses)
(import ../src/ai/models :as models)
(import ../src/std/json :as json)

(def model {:id "gpt-5.6-terra" :provider :azure-openai-responses :api "azure-openai-responses"
            :base-url "" :context 128000 :max-output 16384 :input-price 0 :output-price 0
            :reasoning false :input ["text"]})

(defn url-for [base resource version]
  (azure/responses-url model {:azure-base-url base :azure-resource-name resource :azure-api-version version} {}))

(deftest v1-requests-post-to-the-responses-route
  (def expected "https://res.openai.azure.com/openai/v1/responses?api-version=v1")
  (is= [expected expected expected expected expected]
       [(url-for "https://res.openai.azure.com" nil "v1")
        (url-for "https://res.openai.azure.com/openai/" nil "v1")
        (url-for "https://res.openai.azure.com/openai/v1" nil "v1")
        (url-for nil "res" "v1")
        # An empty version falls back to v1.
        (url-for nil "res" "")]))

(deftest non-v1-versions-keep-the-api-version-query
  (is= ["https://res.openai.azure.com/openai/v1/responses?api-version=preview"
        "https://gateway.example.com/openai/responses?api-version=2025-04-01-preview"]
       [(url-for "https://res.openai.azure.com" nil "preview")
        (url-for "https://gateway.example.com/openai" nil "2025-04-01-preview")]))

(deftest the-endpoint-comes-from-the-scope-or-fails-naming-the-variables
  (is= "https://env-res.openai.azure.com/openai/v1/responses?api-version=2025-01-01"
       (azure/responses-url model {} {"AZURE_OPENAI_RESOURCE_NAME" "env-res" "AZURE_OPENAI_API_VERSION" "2025-01-01"}))
  (throws (azure/responses-url model {} {}) "Set AZURE_OPENAI_BASE_URL or AZURE_OPENAI_RESOURCE_NAME"))

(deftest a-map-addressable-model-sends-the-reasoning-effort-without-the-flag
  (def m (merge model {:id "gpt-5.3-chat-latest" :thinking-levels {:off :null :xhigh "xhigh"}}))
  (is= {:reasoning {:effort "xhigh" :summary "auto"} :include ["reasoning.encrypted_content"]}
       (responses/reasoning-params m {:thinking :xhigh})))

(deftest pins-store-false-and-gates-the-prompt-cache-key-on-cache-retention
  (def gpt4o (merge model {:id "gpt-4o-mini"}))
  (def keep (responses/build-params gpt4o {:session-id "session-1" :messages []} "deploy"))
  (def none (responses/build-params gpt4o {:session-id "session-1" :cache-retention :none :messages []} "deploy"))
  (is= [false "session-1" "deploy" false nil] [(keep :store) (keep :prompt_cache_key) (keep :model)
                                               (none :store) (none :prompt_cache_key)]))

(deftest the-deployment-comes-from-the-request-the-map-or-the-model
  (def env {"AZURE_OPENAI_DEPLOYMENT_NAME_MAP" " gpt-5.6-terra = terra-prod , other=x,broken"})
  (is= ["explicit" "terra-prod" "gpt-5.6-terra"]
       [(azure/deployment-name model {:azure-deployment-name "explicit"} env)
        (azure/deployment-name model {} env)
        (azure/deployment-name model {} {})]))

(deftest an-azure-turn-end-to-end-over-http
  (def [server seen base]
    (fx/sse-server (fx/data-lines [`{"type":"response.output_item.added","output_index":0,"item":{"id":"msg_1","type":"message"}}`
                                   `{"type":"response.output_text.delta","output_index":0,"delta":"hi"}`
                                   `{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":2,"output_tokens":1}}}`])))
  (defer (:close server)
    (def scope (types/make-scope :cwd "/tmp" :env {"AZURE_OPENAI_API_KEY" "az-key" "AZURE_OPENAI_BASE_URL" base
                                                  "AZURE_OPENAI_DEPLOYMENT_NAME_MAP" "gpt-4=gpt4-deploy"}))
    (def r (providers/stream-turn (models/target scope "gpt-4") {:messages [{:role :user :text "x"}]}))
    (is= ["hi" :stop] [(get-in r [:message :text]) (r :stop)])
    (def req (first seen))
    (is= ["/responses?api-version=v1" "az-key" nil "gpt4-deploy"]
         [(req :target) (get-in req [:headers "api-key"]) (get-in req [:headers "authorization"])
          ((json/decode (req :body)) :model)])))

(report)
