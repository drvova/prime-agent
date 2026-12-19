(def registry (new-provider-registry))
(define-protocol registry :openai-chat openai-chat)
(define-provider registry {:id :openai :protocol :openai-chat
  :endpoint "https://api.openai.com/v1" :credential "OPENAI_API_KEY"})

# Request construction covers every message role and block kind.
(def request
  {:model "gpt-test" :system "be brief" :max-tokens 64 :reasoning :low
   :tools [{:name "lookup" :description "Find" :parameters {:type "object"}}]
   :messages [{:role :user :content [{:type :text :text "hi"}]}
              {:role :user :content [{:type :text :text "see"}
                                     {:type :image :mime "image/png" :data "AAAA"}]}
              {:role :assistant :content [{:type :thinking :text "hmm"}
                                          {:type :text :text "calling"}
                                          {:type :tool-call :id "call_1" :name "lookup"
                                           :arguments {:q "x"}}]}
              {:role :tool-result :id "call_1" :name "lookup"
               :content [{:type :text :text "found"}]}]})
(def http (provider-request registry :openai request))
(assert (= "POST" (http :method)))
(assert (= "https://api.openai.com/v1/chat/completions" (http :url)))
(assert (= "OPENAI_API_KEY" (http :credential)))
(assert (= (string `{"max_completion_tokens":64,"messages":[`
  `{"content":"be brief","role":"system"},{"content":"hi","role":"user"},`
  `{"content":[{"text":"see","type":"text"},{"image_url":{"url":"data:image/png;base64,AAAA"},"type":"image_url"}],"role":"user"},`
  `{"content":"calling","role":"assistant","tool_calls":[{"function":{"arguments":"{\"q\":\"x\"}","name":"lookup"},"id":"call_1","type":"function"}]},`
  `{"content":"found","role":"tool","tool_call_id":"call_1"}],`
  `"model":"gpt-test","reasoning_effort":"low","store":false,"stream":true,"stream_options":{"include_usage":true},`
  `"tools":[{"function":{"description":"Find","name":"lookup","parameters":{"type":"object"},"strict":false},"type":"function"}]}`)
  (http :body)) (http :body))

# Recorded stream from the Rust test suite, fed at several chunk sizes.
(def fixture (read-fixture "openai-chat-reasoning.sse"))
(var reference nil)
(each step [1 7 64 (length fixture)]
  (def stream (provider-stream registry :openai))
  (feed-all stream fixture step)
  (def message (stream-finish stream))
  (if reference (assert (deep= reference message)) (set reference message)))
(def thinking (get-in reference [:content 0]))
(def details (get-in reference [:content 1]))
(def text (get-in reference [:content 2]))
(assert (= 3 (length (reference :content))))
# reasoning_details survive as a redacted block carrying the Rust signature envelope.
(assert (details :redacted))
(def envelope (json-decode (details :signature)))
(assert (= "openai-completions.reasoning_details.v1" (envelope :type)))
(assert (= "reasoning.text" (get-in envelope [:details 0 :type])))
(assert (= :thinking (thinking :type)))
(assert (string/has-prefix? "The user wants a short sentence" (thinking :text)))
(assert (= :text (text :type)))
(assert (string/has-suffix? "equals 56." (text :text)))
(assert (= :stop (reference :stop)))
(assert (= "a3bcc3f51fab8d7e-HEL" (reference :id)))
(assert (= "z-ai/glm-5.3-flash" (reference :response-model)))
(assert (deep= {:input 43 :output 44 :cache-read 0 :cache-write 0 :reasoning 25 :total 87}
               (reference :usage)))

# Streamed tool calls: arguments split across chunks, id and name sent once.
(defn chunk [delta &opt finish]
  (string "data: " (json-encode {:id "c1" :model "m" :choices [{:index 0 :delta delta
                                                              :finish_reason finish}]}) "\n\n"))
(def tool-stream (provider-stream registry :openai))
(feed-all tool-stream (string
  (chunk {:content "Let me check."})
  (chunk {:tool_calls [{:index 0 :id "call_a" :type "function"
                        :function {:name "lookup" :arguments "{\"q\":"}}]})
  (chunk {:tool_calls [{:index 0 :function {:arguments "\"x\"}"}}
                       {:index 1 :id "call_b" :function {:name "other" :arguments ""}}]})
  (chunk {} "tool_calls")
  "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":5,"
  "\"prompt_tokens_details\":{\"cached_tokens\":30,\"cache_write_tokens\":10}}}\n\n"
  "data: [DONE]\n\n"))
(def tool-message (stream-finish tool-stream))
(assert (= :tool-use (tool-message :stop)))
(assert (= 3 (length (tool-message :content))))
(def [_ call-a call-b] (tool-message :content))
(assert (= "call_a" (call-a :id)))
(assert (= "lookup" (call-a :name)))
(assert (deep= @{:q "x"} (call-a :arguments)))
(assert (= "call_b" (call-b :id)))
(assert (deep= @{} (call-b :arguments)))
(assert (deep= {:input 70 :output 5 :cache-read 20 :cache-write 10 :reasoning 0 :total 105}
               (tool-message :usage)))

# Details merge by index (text fragments concatenate) and replay on the next request,
# so encrypted reasoning bound to a tool call reaches the provider again.
(def detail-stream (provider-stream registry :openai))
(feed-all detail-stream (string
  (chunk {:reasoning_details [{:index 0 :type "reasoning.text" :text "a"}]})
  (chunk {:reasoning_details [{:index 0 :text "b"}
                              {:index 1 :type "reasoning.encrypted" :id "call_a" :data "x"}]})
  (chunk {:tool_calls [{:index 0 :id "call_a" :function {:name "lookup" :arguments "{}"}}]})
  (chunk {} "tool_calls")
  (chunk {} "tool_calls")))
(def detail-message (stream-finish detail-stream))
(def replayed (json-decode ((provider-request registry :openai
  {:model "m" :messages [{:role :user :content [{:type :text :text "q"}]}
                         {:role :assistant :content (detail-message :content)}]}) :body)))
(assert (deep= @[@{:index 0 :type "reasoning.text" :text "ab"}
                 @{:index 1 :type "reasoning.encrypted" :id "call_a" :data "x"}]
               (get-in replayed [:messages 1 :reasoning_details])))
(assert (= "call_a" (get-in replayed [:messages 1 :tool_calls 0 :id])))

# Truncated, filtered, malformed and in-band error streams.
(def truncated (provider-stream registry :openai))
(feed-all truncated (chunk {:content "partial"}))
(def cut (stream-finish truncated))
(assert (= :error (cut :stop)))
(assert (= "partial" (get-in cut [:content 0 :text])))
(def filtered (provider-stream registry :openai))
(feed-all filtered (chunk {} "content_filter"))
(assert (= "Provider finish_reason: content_filter" ((stream-finish filtered) :error-message)))
(def bad-args (provider-stream registry :openai))
(feed-all bad-args (string (chunk {:tool_calls [{:index 0 :id "x" :function {:name "f" :arguments "{"}}]})
                           (chunk {} "tool_calls")))
(assert (= :error ((stream-finish bad-args) :stop)))
(def in-band (provider-stream registry :openai))
(feed-all in-band (string (chunk {:content "a"}) "data: {\"error\":{\"message\":\"upstream died\"}}\n\n"
                          (chunk {} "stop")))
(def died (stream-finish in-band))
(assert (= :error (died :stop)))
(assert (= "upstream died" (died :error-message)))
(assert (fails? |(feed-all (provider-stream registry :openai) "data: {not json}\n\n")))

# Shared HTTP error classification.
(def overflow (classify-error 400 `{"error":{"message":"This model's maximum context length is 128000 tokens"}}`))
(assert (= :context-overflow (overflow :kind)))
(assert (not (overflow :retryable)))
(assert (= :rate-limit ((classify-error 429 `{"error":{"message":"slow down"}}`) :kind)))
(assert ((classify-error 429 `{"error":{"message":"slow down"}}`) :retryable))
(assert (= :quota ((classify-error 429 `{"error":{"message":"You exceeded your current quota"}}`) :kind)))
(assert (= :auth ((classify-error 401 `{"error":{"message":"bad key"}}`) :kind)))
(assert (= :server ((classify-error 503 "upstream connect error") :kind)))
(assert (= "upstream connect error" ((classify-error 503 "upstream connect error") :message)))
(assert (= :invalid-request ((classify-error 400 `{"error":{"message":"bad"}}`) :kind)))

# Model discovery.
(def models-http (provider-models-request registry :openai))
(assert (= "GET" (models-http :method)))
(assert (= "https://api.openai.com/v1/models" (models-http :url)))
(assert (nil? (models-http :body)))
(assert (deep= @[{:id "gpt-a"} {:id "gpt-b"}]
               (provider-models registry :openai `{"object":"list","data":[{"id":"gpt-a"},{"id":"gpt-b"}]}`)))
(print "OpenAI Chat Completions protocol fixtures passed")
