(def registry (new-provider-registry))
(define-protocol registry :openai-responses openai-responses)
(define-provider registry {:id :openai :protocol :openai-responses
  :endpoint "https://api.openai.com/v1" :credential "OPENAI_API_KEY"})

# Request construction covers every message role and block kind, including reasoning replay.
(def reasoning-signature
  `{"encrypted_content":"enc==","id":"rs_1","summary":[{"text":"hmm","type":"summary_text"}],"type":"reasoning"}`)
(def request
  {:model "gpt-test" :system "be brief" :max-tokens 64 :reasoning :low
   :tools [{:name "lookup" :description "Find" :parameters {:type "object"}}]
   :messages [{:role :user :content [{:type :text :text "hi"}]}
              {:role :user :content [{:type :text :text "see"}
                                     {:type :image :mime "image/png" :data "AAAA"}]}
              {:role :assistant :content [{:type :thinking :text "hmm" :signature reasoning-signature}
                                          {:type :thinking :text "foreign" :signature "opaque"}
                                          {:type :text :text "calling"}
                                          {:type :tool-call :id "call_1" :name "lookup"
                                           :arguments {:q "x"}}
                                          {:type :tool-call :id "call_2" :name "shot" :arguments {}}]}
              {:role :tool-result :id "call_1" :name "lookup"
               :content [{:type :text :text "found"}]}
              {:role :tool-result :id "call_2" :name "shot"
               :content [{:type :image :mime "image/png" :data "BBBB"}]}]})
(def http (provider-request registry :openai request))
(assert (= "POST" (http :method)))
(assert (= "https://api.openai.com/v1/responses" (http :url)))
(assert (= "OPENAI_API_KEY" (http :credential)))
# The system prompt is the first input item (developer role when reasoning); text
# replays as a completed message item named after its history index without an id.
(assert (= (string `{"include":["reasoning.encrypted_content"],"input":[`
  `{"content":"be brief","role":"developer"},`
  `{"content":[{"text":"hi","type":"input_text"}],"role":"user"},`
  `{"content":[{"text":"see","type":"input_text"},{"detail":"auto","image_url":"data:image/png;base64,AAAA","type":"input_image"}],"role":"user"},`
  reasoning-signature ","
  `{"content":[{"annotations":[],"text":"calling","type":"output_text"}],"id":"msg_2","role":"assistant","status":"completed","type":"message"},`
  `{"arguments":"{\"q\":\"x\"}","call_id":"call_1","name":"lookup","type":"function_call"},`
  `{"arguments":"{}","call_id":"call_2","name":"shot","type":"function_call"},`
  `{"call_id":"call_1","output":"found","type":"function_call_output"},`
  `{"call_id":"call_2","output":[{"detail":"auto","image_url":"data:image/png;base64,BBBB","type":"input_image"}],"type":"function_call_output"}],`
  `"max_output_tokens":64,"model":"gpt-test",`
  `"reasoning":{"effort":"low","summary":"auto"},"store":false,"stream":true,`
  `"tools":[{"description":"Find","name":"lookup","parameters":{"type":"object"},"strict":false,"type":"function"}]}`)
  (http :body)) (http :body))
(assert (= `{"input":[],"model":"m","store":false,"stream":true}`
           ((provider-request registry :openai {:model "m" :messages []}) :body)))

# Realistic stream: reasoning summary in two parts, text, split function-call arguments.
(def fixture (read-fixture "openai-responses-tool-call.sse"))
(var reference nil)
(each step [1 7 (length fixture)]
  (def stream (provider-stream registry :openai))
  (feed-all stream fixture step)
  (def message (stream-finish stream))
  (if reference (assert (deep= reference message)) (set reference message)))
(assert (= 3 (length (reference :content))))
(def [thinking text call] (reference :content))
(assert (= :thinking (thinking :type)))
(assert (= "**Checking weather**\n\nThe user asks about Paris.\n\nI should call the tool." (thinking :text)))
(def replay (json-decode (thinking :signature)))
(assert (= "rs_0a1b" (replay :id)))
(assert (= "gAAAAABo_opaque==" (replay :encrypted_content)))
(assert (= "Let me check the weather — ☀?" (text :text)))
# The call id carries the item id, "call|item", as Rust records it.
(assert (= "call_Wx9|fc_0e5f" (call :id)))
(assert (= "get_weather" (call :name)))
(assert (deep= @{:city "Paris" :unit "c"} (call :arguments)))
(assert (= :tool-use (reference :stop)))
(assert (= "resp_0a1b2c" (reference :id)))
(assert (= "gpt-5-mini-2025-08-07" (reference :response-model)))
(assert (deep= {:input 176 :output 310 :cache-read 1024 :cache-write 0 :reasoning 256 :total 1510}
               (reference :usage)))

# A streamed reasoning item replays verbatim on the next request.
(def next-body (json-decode ((provider-request registry :openai
  {:model "m" :messages [{:role :assistant :content (reference :content)}]}) :body)))
(assert (deep= replay (get-in next-body [:input 0])))
(assert (= "function_call" (get-in next-body [:input 2 :type])))
(assert (= "call_Wx9" (get-in next-body [:input 2 :call_id])))
(assert (= "fc_0e5f" (get-in next-body [:input 2 :id])))

# Items finished without deltas still deliver their final content.
(defn event [kind & kvs]
  (string "data: " (json-encode (struct :type kind ;kvs)) "\n\n"))
(def quiet (provider-stream registry :openai))
(feed-all quiet (string
  (event "response.in_progress") (event "response.output_text.delta" :output_index 0)
  (event "response.output_item.done" :output_index 0
         :item {:type "message" :content [{:type "output_text" :text "whole"}]})
  (event "response.output_item.done" :output_index 1
         :item {:type "function_call" :call_id "call_q" :id "fc_q" :name "f" :arguments "{\"a\":1}"})
  (event "response.completed" :response {:status "completed"})))
(def quiet-message (stream-finish quiet))
(assert (= "whole" (get-in quiet-message [:content 0 :text])))
(assert (deep= @{:a 1} (get-in quiet-message [:content 1 :arguments])))
(assert (= "call_q|fc_q" (get-in quiet-message [:content 1 :id])))
(assert (= :tool-use (quiet-message :stop)))

# Terminal states: length, failure, in-band error, truncation.
(def partial (event "response.output_text.delta" :output_index 0 :delta "partial"))
(def long (provider-stream registry :openai))
(feed-all long (string partial (event "response.incomplete" :response
  {:status "incomplete" :incomplete_details {:reason "max_output_tokens"}
   :usage {:input_tokens 10 :output_tokens 64}})))
(def cut-long (stream-finish long))
(assert (= :length (cut-long :stop)))
(assert (= "partial" (get-in cut-long [:content 0 :text])))
(assert (= 64 (get-in cut-long [:usage :output])))
(def failed (provider-stream registry :openai))
(feed-all failed (string partial (event "response.failed" :response
  {:status "failed" :error {:code "server_error" :message "boom"}})))
(def died (stream-finish failed))
(assert (= :error (died :stop)))
(assert (= "server_error: boom" (died :error-message)))
(def failed-incomplete (provider-stream registry :openai))
(feed-all failed-incomplete (event "response.failed" :response {:incomplete_details {:reason "content_filter"}}))
(assert (= "incomplete: content_filter" ((stream-finish failed-incomplete) :error-message)))
(def in-band (provider-stream registry :openai))
(feed-all in-band (string partial "event: error\ndata: {\"type\":\"error\",\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}\n\n"
                          (event "response.completed" :response {:status "completed"})))
(def errored (stream-finish in-band))
(assert (= :error (errored :stop)))
(assert (= "Error Code rate_limit_exceeded: slow down" (errored :error-message)))
(def truncated (provider-stream registry :openai))
(feed-all truncated partial)
(assert (= :error ((stream-finish truncated) :stop)))
(def odd (provider-stream registry :openai))
(feed-all odd (event "response.completed" :response {:status "cancelled"}))
(assert (= "Response status: cancelled" ((stream-finish odd) :error-message)))
(assert (fails? |(feed-all (provider-stream registry :openai) "data: {not json}\n\n")))

# Model discovery shares the OpenAI /models endpoint.
(def models-http (provider-models-request registry :openai))
(assert (= "GET" (models-http :method)))
(assert (= "https://api.openai.com/v1/models" (models-http :url)))
(assert (deep= @[{:id "gpt-a"} {:id "gpt-b"}]
               (provider-models registry :openai `{"object":"list","data":[{"id":"gpt-a"},{"id":"gpt-b"}]}`)))
(print "OpenAI Responses protocol fixtures passed")

# A decoded message keeps its item id and replays under it; "call|item" splits in two.
(def id-stream (provider-stream registry :openai))
(stream-feed id-stream (string
  "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"msg_abc\"}}\n\n"
  "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hi\"}\n\n"
  "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"id\":\"msg_abc\",\"content\":[{\"type\":\"output_text\",\"text\":\"hi\"}]}}\n\n"))
(def id-message (stream-finish id-stream))
(assert (= 1 (length (id-message :content))))
(assert (= "msg_abc" (get-in id-message [:content 0 :signature])))
(def id-replay (json-decode ((provider-request registry :openai
  {:model "m" :messages [{:role :assistant
                          :content [;(id-message :content)
                                    {:type :tool-call :id "call_9|fc_9" :name "f" :arguments {}}]}]})
  :body)))
(assert (= "msg_abc" (get-in id-replay [:input 0 :id])))
(assert (deep= @{:type "function_call" :call_id "call_9" :id "fc_9" :name "f" :arguments "{}"}
               (get-in id-replay [:input 1])))
(print "Responses item id replay fixtures passed")
