# The Gemini and Vertex AI providers (pa-ai google.rs, google_vertex.rs,
# google_shared.rs and google_stream.rs tests).
(use ./harness)
(import ./provider_fixtures :as fx)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/google :as google)
(import ../src/ai/models :as models)
(import ../src/std/json :as json)

(defn gemini [id &opt fields]
  (merge {:id id :provider :google :api "google-generative-ai"
          :base-url "https://generativelanguage.googleapis.com/v1beta" :reasoning true :input ["text"]
          :context 1048576 :max-output 65536 :input-price 0 :output-price 0}
         (or fields {})))

(def level-map {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max :null})

(defn configs [model levels]
  (map |(google/thinking-config model {:thinking $}) levels))

(deftest thinking-budgets-per-model
  (is= [32768 128 2048 -1 4000]
       [(google/thinking-budget "gemini-2.5-pro" :high) (google/thinking-budget "gemini-2.5-flash" :minimal)
        (google/thinking-budget "gemini-2.5-flash-lite" :low) (google/thinking-budget "other-model" :high)
        (google/thinking-budget "gemini-2.5-pro" :medium {:medium 4000})]))

(deftest level-mapped-models-use-distinct-thinking-levels-not-budgets
  (each id ["gemini-4-argon" "gemini-flash-latest"]
    (is= @[{:thinkingLevel "LOW"}
           {:includeThoughts true :thinkingLevel "LOW"}
           {:includeThoughts true :thinkingLevel "LOW"}
           {:includeThoughts true :thinkingLevel "MEDIUM"}
           {:includeThoughts true :thinkingLevel "HIGH"}]
         (configs (gemini id {:thinking-levels level-map}) [:off :minimal :low :medium :high]))))

(deftest gemini-2-5-keeps-thinking-budgets-even-with-a-level-map
  (is= @[{:includeThoughts true :thinkingBudget 2048} {:includeThoughts true :thinkingBudget 8192}
         {:includeThoughts true :thinkingBudget 32768}]
       (configs (gemini "gemini-2.5-pro" {:thinking-levels (merge level-map {:minimal "low"})}) [:low :medium :high]))
  (is= @[{:thinkingBudget 0} {:includeThoughts true :thinkingBudget 2048}
         {:includeThoughts true :thinkingBudget 8192} {:includeThoughts true :thinkingBudget 24576}]
       (configs (gemini "gemini-2.5-flash") [:off :low :medium :high])))

(deftest gemma-4-and-mapless-gemini-4-ride-thinking-levels
  (is= @[{:thinkingLevel "MINIMAL"} {:includeThoughts true :thinkingLevel "MINIMAL"}
         {:includeThoughts true :thinkingLevel "HIGH"}]
       (configs (gemini "gemma-4-26b-a4b-it" {:api "google-vertex" :provider :google-vertex}) [:off :low :high]))
  (is= @[{:thinkingLevel "LOW"} {:includeThoughts true :thinkingLevel "LOW"}
         {:includeThoughts true :thinkingLevel "LOW"} {:includeThoughts true :thinkingLevel "MEDIUM"}
         {:includeThoughts true :thinkingLevel "HIGH"}]
       (configs (gemini "gemini-4-argon" {:api "google-vertex" :provider :google-vertex})
                [:off :minimal :low :medium :high]))
  (is= @[{:includeThoughts true :thinkingLevel "LOW"} {:includeThoughts true :thinkingLevel "HIGH"}]
       (configs (gemini "gemini-3-pro-preview") [:minimal :medium])))

(deftest the-system-prompt-is-sent-as-content-parts
  (is= {:parts [{:text "You are terse."}]}
       ((google/build-params (gemini "gemini-4-argon") {:system "You are terse." :messages []}) :systemInstruction)))

(deftest signed-parts-survive-replay-without-merging
  (def model (gemini "gemini-3-pro-preview"))
  (def chunks [{:text "First." :thoughtSignature "c2lnQQ=="}
               {:thought true :text "Plan." :thoughtSignature "c2lnRA=="}
               {:thought true :text "More."}
               {:thought true :text "Signed." :thoughtSignature "c2lnRQ=="}
               {:functionCall {:name "eval" :args {:code "(+ 1 2)"}} :thoughtSignature "c2lnQg=="}])
  (def r (google/parse-stream
           (fx/sse-events (fx/data-lines (map |(json/encode-string {:candidates [{:content {:parts [$]}}]}) chunks)))
           model (fn [_])))
  (def call-id (get-in r [:message :calls 0 :id]))
  (is= [{:role "model"
         :parts [{:thought true :thoughtSignature "c2lnRA==" :text "Plan."}
                 {:thought true :text "More."}
                 {:thought true :thoughtSignature "c2lnRQ==" :text "Signed."}
                 {:text "First." :thoughtSignature "c2lnQQ=="}
                 {:functionCall {:name "eval" :args {:code "(+ 1 2)"}} :thoughtSignature "c2lnQg=="}]}
        # A call no result answered gets the failed synthetic one, as transform_messages adds it.
        {:role "user" :parts [{:functionResponse {:name "eval" :response {:error "No result provided"}}}]}]
       (google/convert-messages [(r :message)] model))
  # Another model gets the thinking as text and no signature.
  (is= [{:role "model" :parts [{:text "Plan.\n\nMore.\n\nSigned.\n\nFirst."}
                               {:functionCall {:name "eval" :args {:code "(+ 1 2)"}}}]}
        {:role "user" :parts [{:functionResponse {:name "eval" :response {:error "No result provided"}}}]}]
       (google/convert-messages [(r :message)] (gemini "gemini-2.5-pro")))
  (is (string/has-prefix? "eval_" call-id)))

(deftest tool-results-group-and-carry-their-images
  (def model (gemini "gemini-3-pro-preview" {:input ["text" "image"]}))
  (def img {:data "AAAA" :mime "image/png"})
  (is= [{:role "user" :parts [{:functionResponse {:name "eval" :response {:output "one"}}}
                              {:functionResponse {:name "eval" :response {:error "(see attached image)"}
                                                  :parts @[{:inlineData {:mimeType "image/png" :data "AAAA"}}]}}]}]
       (google/convert-messages [{:role :tool :id "a" :text "one"} {:role :tool :id "b" :text "" :error true :images [img]}]
                                model))
  # Before Gemini 3 an image follows the response as its own user turn.
  (is= [{:role "user" :parts [{:functionResponse {:name "eval" :response {:output "(see attached image)"}}}]}
        {:role "user" :parts [{:text "Tool result image:"} {:inlineData {:mimeType "image/png" :data "AAAA"}}]}]
       (google/convert-messages [{:role :tool :id "a" :text "" :images [img]}] (merge model {:id "gemini-2.5-pro"}))))

(deftest claude-on-vertex-gets-sanitized-call-ids
  (is= [{:role "model" :parts [{:functionCall {:name "eval" :args {:code "1"} :id "call_1_item_2"}}]}
        {:role "user" :parts [{:functionResponse {:id "call_1_item_2" :name "eval" :response {:error "No result provided"}}}]}]
       (google/convert-messages [{:role :assistant :text "" :calls [{:id "call_1|item/2" :code "1"}]}]
                                (gemini "claude-sonnet-4" {:provider :google-vertex :api "google-vertex"}))))

(deftest stop-reasons-map-or-raise
  (defn finish [reason]
    (google/parse-stream (fx/sse-events (fx/data-lines [(json/encode-string {:candidates [{:finishReason reason}]})]))
                         (gemini "gemini-2.5-pro") (fn [_])))
  (is= [:stop :length] [((finish "STOP") :stop) ((finish "MAX_TOKENS") :stop)])
  (throws (finish "SAFETY") "the model stopped: SAFETY")
  (throws (finish "NEW_THING") "Unhandled stop reason: NEW_THING"))

(deftest vertex-urls-come-from-the-base-or-the-project
  (def m (gemini "gemini-2.5-pro" {:provider :google-vertex :api "google-vertex"
                                   :base-url "https://{location}-aiplatform.googleapis.com"}))
  (is= ["https://aiplatform.googleapis.com/v1/projects/p1/locations/us-east5/publishers/google/models/gemini-2.5-pro:streamGenerateContent?alt=sse"
        "https://proxy.example/v2/models/gemini-2.5-pro:streamGenerateContent?alt=sse"
        "https://proxy.example/v1/models/gemini-2.5-pro:streamGenerateContent?alt=sse"]
       [(google/vertex-url m {"GOOGLE_CLOUD_PROJECT" "p1" "GOOGLE_CLOUD_LOCATION" "us-east5"})
        (google/vertex-url (merge m {:base-url "https://proxy.example/v2"}) {})
        (google/vertex-url (merge m {:base-url "https://proxy.example/"}) {})])
  (throws (google/vertex-url m {}) "requires a project ID"))

(def recorded-turn
  (fx/data-lines
    (map json/encode-string
         [{:responseId "r1" :candidates [{:content {:parts [{:thought true :text "thinking"}]}}]}
          {:candidates [{:content {:parts [{:text "Hello"}]}}]}
          {:candidates [{:content {:parts [{:functionCall {:id "fc1" :name "eval" :args {:code "(+ 1 2)"}}}]}
                         :finishReason "STOP"}]
           :usageMetadata {:promptTokenCount 10 :cachedContentTokenCount 4 :candidatesTokenCount 3
                           :thoughtsTokenCount 2 :totalTokenCount 15}}])))

(deftest a-gemini-turn-end-to-end-over-http
  (def [server seen base] (fx/sse-server recorded-turn))
  (defer (:close server)
    (models/register (gemini "gemini-test" {:base-url base}))
    (def events @[])
    (def r (providers/stream-turn (models/target (types/make-scope :cwd "/tmp" :env {"GEMINI_API_KEY" "g-key"}) "gemini-test")
                                  {:system "s" :thinking :high :messages [{:role :user :text "x"}]}
                                  |(array/push events $)))
    (is= {:message {:role :assistant :text "Hello" :calls [{:id "fc1" :code "(+ 1 2)"}] :thinking [{:text "thinking"}]
                    :model "gemini-test" :api "google-generative-ai"}
          :usage {:input 6 :output 5 :cache-read 4 :cache-write 0} :stop :tool-use
          :cost {:input 0 :output 0 :cache-read 0 :cache-write 0 :total 0}}
         r)
    (is= @[{:type :thinking :delta "thinking"} {:type :text :delta "Hello"} {:type :call :id "fc1" :code "(+ 1 2)"}] events)
    (def req (first seen))
    (is= ["/models/gemini-test:streamGenerateContent?alt=sse" "g-key"]
         [(req :target) (get-in req [:headers "x-goog-api-key"])])))

(deftest a-vertex-turn-without-a-key-sends-the-access-token
  (def [server seen base] (fx/sse-server (fx/data-lines [`{"candidates":[{"content":{"parts":[{"text":"ok"}]},"finishReason":"STOP"}]}`])))
  (defer (:close server)
    (models/register (gemini "gemini-vertex-test" {:provider :google-vertex :api "google-vertex" :base-url (string base "/v1")}))
    (def scope (types/make-scope :cwd "/tmp" :env {"GOOGLE_OAUTH_ACCESS_TOKEN" "ya29.token"}))
    (def r (providers/stream-turn (models/target scope "gemini-vertex-test") {:messages [{:role :user :text "x"}]}))
    (is= "ok" (get-in r [:message :text]))
    (is= ["/v1/models/gemini-vertex-test:streamGenerateContent?alt=sse" "Bearer ya29.token"]
         [((first seen) :target) (get-in (first seen) [:headers "authorization"])])))

(report)
