(def registry (new-provider-registry))
(define-protocol registry :gemini gemini)
(define-provider registry {:id :google :protocol :gemini
  :endpoint "https://generativelanguage.googleapis.com/v1beta" :credential "GEMINI_API_KEY"})

# Request construction covers every message role and block kind.
(def messages
  [{:role :user :content [{:type :text :text "hi"}]}
   {:role :user :content [{:type :text :text "see"} {:type :image :mime "image/png" :data "AAAA"}]}
   {:role :assistant :content [{:type :thinking :text "hmm" :signature "c2lnQQ=="}
                               {:type :thinking :text "unsigned"}
                               {:type :thinking :text "bad sig" :signature "not base64!"}
                               {:type :thinking :text " "}
                               {:type :text :text "calling"}
                               {:type :text :text "  "}
                               {:type :tool-call :id "c1" :name "lookup" :arguments {:q "x"}}
                               {:type :tool-call :id "c2" :name "lookup" :arguments {}}]}
   {:role :tool-result :id "c1" :name "lookup"
    :content [{:type :text :text "found"} {:type :text :text "more"}]}
   {:role :tool-result :id "c2" :name "lookup" :error true
    :content [{:type :image :mime "image/png" :data "BBBB"}]}
   {:role :user :content [{:type :text :text "thanks"}]}])
(def http (provider-request registry :google
  {:model "gemini-3-pro-preview" :system "be brief" :max-tokens 64 :temperature 0.5
   :reasoning :medium :messages messages
   :tools [{:name "lookup" :description "Find"
            :parameters {:type "object" :properties {:q {:type "string"}}}}]}))
(assert (= "POST" (http :method)))
(assert (= "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-pro-preview:streamGenerateContent?alt=sse"
           (http :url)))
(assert (= "GEMINI_API_KEY" (http :credential)))
(assert (deep= {:header "x-goog-api-key" :prefix ""} (http :auth)))
(assert (not (string/find "key=" (http :url))))
(def contents (string `{"contents":[{"parts":[{"text":"hi"}],"role":"user"},`
  `{"parts":[{"text":"see"},{"inlineData":{"data":"AAAA","mimeType":"image/png"}}],"role":"user"},`
  `{"parts":[{"text":"hmm","thought":true,"thoughtSignature":"c2lnQQ=="},{"text":"unsigned","thought":true},`
  `{"text":"bad sig","thought":true},{"text":"calling"},{"functionCall":{"args":{"q":"x"},"name":"lookup"}},`
  `{"functionCall":{"args":{},"name":"lookup"}}],"role":"model"},`
  `{"parts":[{"functionResponse":{"name":"lookup","response":{"output":"found\nmore"}}},`))
(assert (= (string contents
  `{"functionResponse":{"name":"lookup","parts":[{"inlineData":{"data":"BBBB","mimeType":"image/png"}}],"response":{"error":"(see attached image)"}}}],"role":"user"},`
  `{"parts":[{"text":"thanks"}],"role":"user"}],`
  `"generationConfig":{"maxOutputTokens":64,"temperature":0.5,"thinkingConfig":{"includeThoughts":true,"thinkingLevel":"HIGH"}},`
  `"systemInstruction":{"parts":[{"text":"be brief"}]},`
  `"tools":[{"functionDeclarations":[{"description":"Find","name":"lookup","parametersJsonSchema":{"properties":{"q":{"type":"string"}},"type":"object"}}]}]}`)
  (http :body)) (http :body))

# Gemini 2.x takes a thinking budget and gets tool-result images in a separate user turn.
(def legacy (provider-request registry :google
  {:model "gemini-2.5-flash" :reasoning :high :messages messages}))
(assert (= "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse"
           (legacy :url)))
(assert (= (string contents
  `{"functionResponse":{"name":"lookup","response":{"error":"(see attached image)"}}}],"role":"user"},`
  `{"parts":[{"text":"Tool result image:"},{"inlineData":{"data":"BBBB","mimeType":"image/png"}}],"role":"user"},`
  `{"parts":[{"text":"thanks"}],"role":"user"}],`
  `"generationConfig":{"thinkingConfig":{"includeThoughts":true,"thinkingBudget":24576}}}`)
  (legacy :body)) (legacy :body))

(defn thinking-config [model reasoning]
  (def body (json-decode ((provider-request registry :google
    {:model model :reasoning reasoning :messages [{:role :user :content [{:type :text :text "x"}]}]}) :body)))
  (get-in body [:generationConfig :thinkingConfig]))
(assert (deep= @{:includeThoughts true :thinkingBudget 32768} (thinking-config "gemini-2.5-pro" :high)))
(assert (deep= @{:includeThoughts true :thinkingBudget 2048} (thinking-config "gemini-2.5-flash-lite" :low)))
(assert (deep= @{:includeThoughts true :thinkingBudget -1} (thinking-config "gemini-2.0-flash" :low)))
(assert (deep= @{:includeThoughts true :thinkingLevel "LOW"} (thinking-config "gemini-3-pro-preview" :low)))
(assert (deep= @{:includeThoughts true :thinkingLevel "MEDIUM"} (thinking-config "gemini-3-flash-preview" :medium)))
(assert (deep= @{:includeThoughts true :thinkingLevel "MINIMAL"} (thinking-config "gemma-4-27b-it" :low)))
(assert (deep= @{:includeThoughts true :thinkingLevel "HIGH"} (thinking-config "gemini-flash-latest" :high)))
(assert (nil? (thinking-config "gemini-2.5-flash" nil)))

(defn run [name step]
  (def stream (provider-stream registry :google))
  (feed-all stream (read-fixture name) step)
  (stream-finish stream))

# Every fixture decodes identically at any chunk size.
(each name ["gemini-thinking-tool.sse" "gemini-length.sse" "gemini-safety.sse" "gemini-error.sse"]
  (def whole (run name nil))
  (each step [1 7] (assert (deep= whole (run name step)) name)))

# Thinking, text and two whole function calls; tool calls turn STOP into tool-use.
(def turn (run "gemini-thinking-tool.sse" nil))
(assert (= "tEhfabCdLqyOz7IPx7mF0Ag" (turn :id)))
(assert (= "gemini-3-pro-preview" (turn :response-model)))
(assert (= :tool-use (turn :stop)))
(assert (= 4 (length (turn :content))))
(def [thought text read-call list-call] (turn :content))
(assert (= :thinking (thought :type)))
(assert (= "**Locating the file**\n\nThe user wants the config. I should read `config.toml` first."
           (thought :text)))
(assert (= "Let me read the config — één moment." (text :text)))
(assert (deep= {:type :tool-call :id "read_file_tEhfabCdLqyOz7IPx7mF0Ag_1" :name "read_file"
                :signature "CiQBjz1rX0tWm8Y+9kq2/Lr7ZfQxw=="
                :arguments @{:path "config.toml" :limit 200}} read-call))
(assert (= "list_dir_tEhfabCdLqyOz7IPx7mF0Ag_2" (list-call :id)))
(assert (deep= @{:path "."} (list-call :arguments)))
# Input excludes cached tokens; output includes thoughts.
(assert (deep= {:input 186 :output 185 :cache-read 1024 :cache-write 0 :reasoning 144 :total 1395}
               (turn :usage)))

# The function-call signature travels on the tool-call event and block for replay.
(def events (feed-all (provider-stream registry :google) (read-fixture "gemini-thinking-tool.sse")))
(def calls (filter |(= :tool-call ($ :type)) events))
(assert (= "CiQBjz1rX0tWm8Y+9kq2/Lr7ZfQxw==" ((first calls) :signature)))
(assert (nil? ((last calls) :signature)))
(assert (= "{\"limit\":200,\"path\":\"config.toml\"}" ((first calls) :delta)))

# A signed part opens its own block and nothing merges into it; MAX_TOKENS is :length.
(def cut (run "gemini-length.sse" nil))
(assert (= :length (cut :stop)))
(assert (deep= [{:type :thinking :text "Thinking about lengths." :signature "c2lnQQ=="}
                {:type :thinking :text " More thought."}
                {:type :thinking :text "Signed again." :signature "c2lnQg=="}
                {:type :text :text "The answer is cut"}]
               (cut :content)))
(assert (deep= {:input 12 :output 63 :cache-read 0 :cache-write 0 :reasoning 60 :total 75} (cut :usage)))

# Safety blocks, unknown finish reasons, blocked prompts and in-band errors.
(def blocked (run "gemini-safety.sse" nil))
(assert (= :error (blocked :stop)))
(assert (= "Provider finishReason: SAFETY" (blocked :error-message)))
(assert (= "Sure, here is" (get-in blocked [:content 0 :text])))
(def died (run "gemini-error.sse" nil))
(assert (= :error (died :stop)))
(assert (= "The model is overloaded. Please try again later." (died :error-message)))
(assert (= "Partial" (get-in died [:content 0 :text])))
(defn chunk [payload] (string "data: " (json-encode payload) "\n\n"))
(def novel (provider-stream registry :google))
(feed-all novel (chunk {:candidates [{:content {:parts [{:text "x"}]} :finishReason "NEW_THING"}]}))
(assert (= "Unhandled stop reason: NEW_THING" ((stream-finish novel) :error-message)))
(def refused (provider-stream registry :google))
(feed-all refused (chunk {:promptFeedback {:blockReason "PROHIBITED_CONTENT"}}))
(assert (= "Prompt blocked: PROHIBITED_CONTENT" ((stream-finish refused) :error-message)))
(def truncated (provider-stream registry :google))
(feed-all truncated (chunk {:candidates [{:content {:parts [{:text "partial"}]}}]}))
(assert (= :error ((stream-finish truncated) :stop)))
(def own-id (provider-stream registry :google))
(feed-all own-id (chunk {:candidates [{:content {:parts [{:functionCall {:id "fc_9" :name "f"}}]}
                                       :finishReason "STOP"}]}))
(def own-call (get-in (stream-finish own-id) [:content 0]))
(assert (= "fc_9" (own-call :id)))
(assert (deep= @{} (own-call :arguments)))
(assert (fails? |(feed-all (provider-stream registry :google) "data: {not json}\n\n")))

# Model discovery keeps only generateContent models and strips the models/ prefix.
(def models-http (provider-models-request registry :google))
(assert (= "GET" (models-http :method)))
(assert (= "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000" (models-http :url)))
(assert (nil? (models-http :body)))
(assert (deep= @[{:id "gemini-2.5-pro" :name "Gemini 2.5 Pro"} {:id "gemini-3-flash-preview" :name "Gemini 3 Flash"}]
  (provider-models registry :google (string
    `{"models":[{"name":"models/gemini-2.5-pro","displayName":"Gemini 2.5 Pro","supportedGenerationMethods":["generateContent","countTokens"]},`
    `{"name":"models/text-embedding-004","displayName":"Embedding","supportedGenerationMethods":["embedContent"]},`
    `{"name":"models/gemini-3-flash-preview","displayName":"Gemini 3 Flash","supportedGenerationMethods":["generateContent"]}],`
    `"nextPageToken":"abc"}`))))
(print "Gemini protocol fixtures passed")
