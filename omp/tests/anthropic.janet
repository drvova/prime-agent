(def registry (new-provider-registry))
(define-protocol registry :anthropic-messages anthropic-messages)
(define-provider registry {:id :anthropic :protocol :anthropic-messages
  :endpoint "https://api.anthropic.com" :credential "ANTHROPIC_API_KEY"
  :models (catalog-models :anthropic)})

(def request
  {:model "claude-sonnet-4-5" :system "be brief" :temperature 0.5
   :tools [{:name "lookup" :description "Find"
            :parameters {:type "object" :properties {:q {:type "string"}} :required ["q"]}}]
   :messages [{:role :user :content [{:type :text :text "hi"} {:type :text :text "  "}]}
              {:role :assistant :content [{:type :thinking :text "hmm" :signature "sig"}
                                          {:type :thinking :text "unsigned"}
                                          {:type :thinking :text "" :signature "opaque" :redacted true}
                                          {:type :text :text "calling"}
                                          {:type :tool-call :id "toolu_1" :name "lookup"
                                           :arguments {:q "x"}}
                                          {:type :tool-call :id "toolu_2" :name "lookup"
                                           :arguments {}}]}
              {:role :tool-result :id "toolu_1" :name "lookup"
               :content [{:type :text :text "a"} {:type :text :text "b"}]}
              {:role :tool-result :id "toolu_2" :name "lookup" :error true
               :content [{:type :image :mime "image/png" :data "AAAA"}]}]})
(def http (provider-request registry :anthropic request))
(assert (= "POST" (http :method)))
(assert (= "https://api.anthropic.com/v1/messages" (http :url)))
(assert (= "ANTHROPIC_API_KEY" (http :credential)))
(assert (deep= {:header "x-api-key" :prefix ""} (http :auth)))
(assert (= "2023-06-01" (get-in http [:headers "anthropic-version"])))
# Rust asks for interleaved thinking on every model without adaptive thinking.
(assert (= "interleaved-thinking-2025-05-14" (get-in http [:headers "anthropic-beta"])))
(assert (= "true" (get-in http [:headers "anthropic-dangerous-direct-browser-access"])))
# Blank text and unsigned thinking are dropped; consecutive tool results share one user
# message. Cache breakpoints as OMP places them: the last tool, the system block, the
# newest message and the one before it (its last block that is not thinking). A
# budget-thinking model asked for nothing has thinking disabled and keeps its temperature.
(assert (= (string `{"max_tokens":32000,"messages":[{"content":"hi","role":"user"},`
  `{"content":[{"signature":"sig","thinking":"hmm","type":"thinking"},{"data":"opaque","type":"redacted_thinking"},`
  `{"text":"calling","type":"text"},{"id":"toolu_1","input":{"q":"x"},"name":"lookup","type":"tool_use"},`
  `{"cache_control":{"type":"ephemeral"},"id":"toolu_2","input":{},"name":"lookup","type":"tool_use"}],"role":"assistant"},`
  `{"content":[{"content":"a\nb","is_error":false,"tool_use_id":"toolu_1","type":"tool_result"},`
  `{"cache_control":{"type":"ephemeral"},"content":[{"text":"(see attached image)","type":"text"},`
  `{"source":{"data":"AAAA","media_type":"image/png","type":"base64"},"type":"image"}],"is_error":true,`
  `"tool_use_id":"toolu_2","type":"tool_result"}],"role":"user"}],"model":"claude-sonnet-4-5","stream":true,`
  `"system":[{"cache_control":{"type":"ephemeral"},"text":"be brief","type":"text"}],"temperature":0.5,`
  `"thinking":{"type":"disabled"},"tools":[{"cache_control":{"type":"ephemeral"},"description":"Find","eager_input_streaming":true,"input_schema":{"properties":{"q":{"type":"string"}},`
  `"required":["q"],"type":"object"},"name":"lookup"}]}`)
  (http :body)) (http :body))

# Reasoning: a thinking budget on older models, adaptive effort on newer ones.
(defn body-for [input]
  (def h (provider-request registry :anthropic input))
  [(json-decode (h :body)) (h :headers)])
(def hello [{:role :user :content [{:type :text :text "hi"}]}])
(def [budget budget-headers]
  (body-for {:model "claude-sonnet-4-5" :reasoning :high :max-tokens 4096 :temperature 0.2
             :messages hello}))
(assert (deep= @{:type "enabled" :budget_tokens 16384 :display "summarized"} (budget :thinking)))
(assert (= (+ 4096 16384) (budget :max_tokens)))
(assert (nil? (budget :temperature)))
(assert (nil? (budget :system)))
(assert (= "interleaved-thinking-2025-05-14" (budget-headers "anthropic-beta")))
(assert (deep= @[@{:role "user" :content @[@{:type "text" :text "hi" :cache_control @{:type "ephemeral"}}]}]
               (budget :messages)))
(def [adaptive adaptive-headers]
  (body-for {:model "claude-opus-4-6" :reasoning :medium :messages hello}))
# OMP: display only where the ladder says the model accepts it; the effort's budget is
# added to the output cap as headroom.
(assert (deep= @{:type "adaptive"} (adaptive :thinking)))
(assert (deep= @{:effort "medium"} (adaptive :output_config)))
(assert (= (+ 32000 8192) (adaptive :max_tokens)))
(assert (nil? (adaptive-headers "anthropic-beta")))
(def [always-on] (body-for {:model "claude-opus-5-5" :temperature 0.2 :messages hello}))
(assert (nil? (always-on :temperature)))
# An adaptive-only model asked not to think: no thinking block, the lowest effort.
(assert (nil? (always-on :thinking)))
(assert (deep= @{:effort "low"} (always-on :output_config)))
# The catalog's max output caps the default and the folded thinking budget (Rust
# adjust_max_tokens_for_thinking); a budget that would fill it leaves room to answer.
(define-models registry :anthropic {"claude-small" {:reasoning true :max-output 10000}})
(def [small] (body-for {:model "claude-small" :reasoning :high :messages hello}))
(assert (= 10000 (small :max_tokens)))
(assert (= 8976 (get-in small [:thinking :budget_tokens])))
(def [small-plain] (body-for {:model "claude-small" :messages hello}))
(assert (= 10000 (small-plain :max_tokens)))
# Models outside the catalog keep the defaults: 32k, thinking only when asked, the
# interleaved-thinking beta, and the budget added without a cap.
(def [unknown unknown-headers]
  (body-for {:model "claude-new" :reasoning :low :temperature 0.2 :messages hello}))
(assert (= (+ 32000 2048) (unknown :max_tokens)))
(assert (= "interleaved-thinking-2025-05-14" (unknown-headers "anthropic-beta")))
(def [unknown-plain] (body-for {:model "claude-new" :temperature 0.2 :messages hello}))
(assert (nil? (unknown-plain :thinking)))
(assert (= 0.2 (unknown-plain :temperature)))
# Without a system prompt the last tool carries the tools breakpoint.
(def [bare] (body-for {:model "claude-haiku-4-5" :messages hello
                       :tools [{:name "a" :description "A" :parameters {:type "object"}}
                               {:name "b" :description "B" :parameters {:type "object"}}]}))
(assert (nil? (get-in bare [:tools 0 :cache_control])))
(assert (deep= @{:type "ephemeral"} (get-in bare [:tools 1 :cache_control])))
(assert (deep= @{:type "object" :properties @{} :required @[]} (get-in bare [:tools 0 :input_schema])))
# An assistant-final history: the newest message (the assistant's) and the one before it.
(def [prefill] (body-for {:model "claude-haiku-4-5"
                          :messages [;hello {:role :assistant :content [{:type :text :text "ok"}]}]}))
(assert (deep= @{:type "ephemeral"} (get-in prefill [:messages 1 :content 0 :cache_control])))
(assert (deep= @{:type "ephemeral"} (get-in prefill [:messages 0 :content 0 :cache_control])))
# At most 4 breakpoints: tool, system and two messages; a checkpoint every 15 user turns
# takes a message slot only when the head leaves one.
(def long-history (seq [i :range [0 32]]
                    (if (even? i) {:role :user :content [{:type :text :text (string "u" i)}]}
                      {:role :assistant :content [{:type :text :text (string "a" i)}]})))
(def [long] (body-for {:model "claude-haiku-4-5" :messages long-history}))
(def marked (seq [[i m] :pairs (long :messages) :when (get-in m [:content 0 :cache_control])] i))
(assert (deep= @[28 30 31] (sort marked)) (string/format "%j" marked))
(def [long-head] (body-for {:model "claude-haiku-4-5" :system "s" :messages long-history
                            :tools [{:name "a" :description "A" :parameters {:type "object"}}]}))
(assert (= 2 (count |(get-in $ [:content 0 :cache_control]) (long-head :messages))))

# Thinking, redacted thinking, text and a split tool call, at several chunk sizes.
(def fixture (read-fixture "anthropic-thinking-tool.sse"))
(var reference nil)
(each step [1 7 64 (length fixture)]
  (def stream (provider-stream registry :anthropic))
  (feed-all stream fixture step)
  (def message (stream-finish stream))
  (if reference (assert (deep= reference message)) (set reference message)))
(assert (= "msg_01XFDUDYJgAACzvnptvVoYEL" (reference :id)))
(assert (= "claude-sonnet-4-5-20250929" (reference :model)))
(assert (= :tool-use (reference :stop)))
(assert (nil? (reference :error-message)))
(assert (= 4 (length (reference :content))))
(def [thought redacted text call] (reference :content))
(assert (deep= {:type :thinking :text "The user wants the weather. I should call get_weather."
                :signature "EqQBCgIYAhIM1gbcDa9GJwZA2b3hGgxBdjrkzLoky3dl1pkiMOYds"} thought))
(assert (deep= {:type :thinking :text "" :redacted true
                :signature "EmwKAhgBEgy3va3pzix/LafPsn4aDFIT2Xlxh0L5L8rLVyIwxtE3rAFBa8cr3qpP"} redacted))
(assert (deep= {:type :text :text "Let me check the weather."} text))
(assert (= "toolu_01T1x1fJ34qAmk2tNTrN7Up6" (call :id)))
(assert (= "get_weather" (call :name)))
(assert (deep= @{:location "San Francisco, CA" :unit "fahrenheit"} (call :arguments)))
# Prompt counts from message_start survive message_delta's output-only usage.
(assert (deep= {:input 2000 :output 1000 :cache-read 4000 :cache-write 3000 :reasoning 0 :total 10000}
               (reference :usage)))

# The decoded message replays as the same wire blocks, redacted thinking included.
(def [replay] (body-for {:model "claude-sonnet-4-5"
                         :messages [;hello {:role :assistant :content (reference :content)}]}))
(assert (deep= @[@{:type "thinking" :thinking "The user wants the weather. I should call get_weather."
                   :signature "EqQBCgIYAhIM1gbcDa9GJwZA2b3hGgxBdjrkzLoky3dl1pkiMOYds"}
                 @{:type "redacted_thinking"
                   :data "EmwKAhgBEgy3va3pzix/LafPsn4aDFIT2Xlxh0L5L8rLVyIwxtE3rAFBa8cr3qpP"}
                 @{:type "text" :text "Let me check the weather."}
                 @{:type "tool_use" :id "toolu_01T1x1fJ34qAmk2tNTrN7Up6" :name "get_weather"
                   :input @{:location "San Francisco, CA" :unit "fahrenheit"}
                   :cache_control @{:type "ephemeral"}}]
               (get-in replay [:messages 1 :content])))

# max_tokens is a successful :length stop.
(def length-stream (provider-stream registry :anthropic))
(feed-all length-stream (read-fixture "anthropic-length.sse"))
(def cut (stream-finish length-stream))
(assert (= :length (cut :stop)))
(assert (= "Once upon a" (get-in cut [:content 0 :text])))
(assert (deep= {:input 12 :output 4 :cache-read 0 :cache-write 0 :reasoning 0 :total 16} (cut :usage)))

# An in-band error event fails the turn and keeps the partial text.
(def error-stream (provider-stream registry :anthropic))
(def error-events (feed-all error-stream (read-fixture "anthropic-error.sse") 7))
(assert (deep= {:type :error :message "Overloaded"} (last error-events)))
(def failed (stream-finish error-stream))
(assert (= :error (failed :stop)))
(assert (= "Overloaded" (failed :error-message)))
(assert (= "Partial" (get-in failed [:content 0 :text])))

# Stop reasons: refusal and unknown reasons fail; a stream cut before message_stop is truncated.
(defn sse [name payload] (string "event: " name "\ndata: " (json-encode payload) "\n\n"))
(defn finish-with [reason &opt stop]
  (def s (provider-stream registry :anthropic))
  (feed-all s (string (sse "message_start" {:type "message_start" :message {:id "m" :model "c"}})
                      (sse "message_delta" {:type "message_delta" :delta {:stop_reason reason}})
                      (if (= stop false) "" (sse "message_stop" {:type "message_stop"}))))
  (stream-finish s))
(assert (= :stop ((finish-with "end_turn") :stop)))
(assert (= :stop ((finish-with "stop_sequence") :stop)))
(assert (= :stop ((finish-with "pause_turn") :stop)))
(assert (= :error ((finish-with "refusal") :stop)))
(assert (= "Provider stop_reason: refusal" ((finish-with "refusal") :error-message)))
(assert (= "Unhandled stop reason: mystery" ((finish-with "mystery") :error-message)))
(def truncated (finish-with "end_turn" false))
(assert (= :error (truncated :stop)))
(assert (= "stream ended before a stop reason" (truncated :error-message)))
(assert (fails? |(feed-all (provider-stream registry :anthropic) "event: ping\ndata: {not json}\n\n")))

# HTTP error bodies share the common classification.
(def overloaded (classify-error 529 `{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"},"request_id":"req_1"}`))
(assert (= :server (overloaded :kind)))
(assert (overloaded :retryable))
(assert (= "529 overloaded_error: Overloaded" (overloaded :message)))
# A gateway's refusal can be one bare word: the status and the type say what happened.
(assert (deep= {:status 429 :kind :rate-limit :provider-message "Error" :message "429 rate_limit_error: Error" :retryable true}
              (classify-error 429 `{"type":"error","error":{"type":"rate_limit_error","message":"Error"}}`)))
# The type counts toward the kind (a spent quota is not retried); a status already said is not repeated.
(assert (= :quota ((classify-error 429 `{"error":{"type":"insufficient_quota","message":"Error"}}`) :kind)))
(assert (= "429 Too Many Requests" ((classify-error 429 "429 Too Many Requests") :message)))
(def too-long (classify-error 400 `{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 208310 tokens > 200000 maximum"}}`))
(assert (= :context-overflow (too-long :kind)))
(assert (not (too-long :retryable)))
(assert (= :rate-limit ((classify-error 429 `{"type":"error","error":{"type":"rate_limit_error","message":"Number of request tokens has exceeded your per-minute rate limit"}}`) :kind)))
(assert (= :auth ((classify-error 401 `{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}`) :kind)))
(assert (= :invalid-request ((classify-error 400 `{"type":"error","error":{"type":"invalid_request_error","message":"max_tokens: Field required"}}`) :kind)))

# Model discovery.
(def models-http (provider-models-request registry :anthropic))
(assert (= "GET" (models-http :method)))
(assert (= "https://api.anthropic.com/v1/models?limit=1000" (models-http :url)))
(assert (nil? (models-http :body)))
(assert (deep= @[{:id "claude-sonnet-4-5-20250929" :name "Claude Sonnet 4.5"} {:id "claude-x"}]
               (provider-models registry :anthropic (string
                 `{"data":[{"type":"model","id":"claude-sonnet-4-5-20250929","display_name":"Claude Sonnet 4.5",`
                 `"created_at":"2025-09-29T00:00:00Z"},{"type":"model","id":"claude-x"}],`
                 `"has_more":false,"first_id":"claude-sonnet-4-5-20250929","last_id":"claude-x"}`))))
(print "Anthropic Messages protocol fixtures passed")
