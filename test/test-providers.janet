(use ./harness)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/anthropic :as anthropic)
(import ../src/ai/providers/openai-chat :as openai-chat)
(import ../src/ai/providers/openai-responses :as responses)
(import ../src/ai/models :as models)
(import ../src/ai/turn :as turn)
(import ../src/agent :as agent)
(import ../src/std/http :as http)
(import ../src/std/sse :as sse)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-providers-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(defn sse-events
  "The events of recorded SSE text, in order, as a next-event function (the parsers' fixture input)."
  [text]
  (def feed (sse/parser))
  (def events (array/concat (feed text) (feed nil)))
  (var i 0)
  (fn [] (when (< i (length events)) (++ i) (events (dec i)))))

(defn sse-server
  "A local server answering every POST with this SSE text; records requests."
  [text]
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0
                          (fn [req] (array/push seen req)
                            {:status 200 :headers {"Content-Type" "text/event-stream"} :body text})))
  [server seen (string "http://127.0.0.1:" (in (net/localname server) 1))])

(defn data-lines "SSE text of bare data lines." [lines]
  (string/join (map |(string "data: " $ "\n\n") lines)))

(defn claude [&opt fields]
  (merge {:id "claude-test" :provider :anthropic :api "anthropic-messages" :context 128000
          :max-output 8192 :input-price 0 :output-price 0 :reasoning false :input ["text"]}
         (or fields {})))

# ------------------------------------------------------------------
# Anthropic: recorded streams (pa-ai providers/anthropic/stream_tests.rs)

(def thinking-and-tool-stream
  (string/join
    [`event: message_start
data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":1,"output_tokens":2}}}`
     `event: content_block_start
data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}`
     `event: content_block_delta
data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"think"}}`
     `event: content_block_delta
data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}`
     `event: content_block_stop
data: {"type":"content_block_stop","index":0}`
     `event: content_block_start
data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t1","name":"eval","input":{}}}`
     `event: content_block_delta
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"code\":\"(+ 1 2)\"}"}}`
     `event: content_block_stop
data: {"type":"content_block_stop","index":1}`
     `event: message_delta
data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}`
     `event: message_stop
data: {"type":"message_stop"}`
     ""]
    "\n\n"))

(deftest anthropic-thinking-signature-and-tool-call-replay
  (def events @[])
  (def r (anthropic/parse-stream (sse-events thinking-and-tool-stream) (claude) nil |(array/push events $)))
  (is= {:message {:role :assistant :text "" :calls [{:id "t1" :code "(+ 1 2)"}]
                  :thinking [{:text "think" :signature "sig"}]
                  :model "claude-test" :api "anthropic-messages"}
        :usage {:input 1 :output 5 :cache-read 0 :cache-write 0} :stop :tool-use
        :cost {:input 0 :output 0 :cache-read 0 :cache-write 0 :total 0}}
       r)
  (is= @[{:type :thinking :delta "think"} {:type :call :id "t1" :code "(+ 1 2)"}] events))

(deftest anthropic-message-start-usage-bills-input-and-cache-tokens
  (def stream
    (string/join
      [`event: message_start
data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":2000,"output_tokens":1,"cache_read_input_tokens":4000,"cache_creation_input_tokens":3000,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":3000}}}}`
       `event: content_block_start
data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`
       `event: content_block_delta
data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}`
       `event: content_block_stop
data: {"type":"content_block_stop","index":0}`
       `event: message_delta
data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1000}}`
       `event: message_stop
data: {"type":"message_stop"}`
       ""]
      "\n\n"))
  (def model (claude {:input-price 4 :output-price 20 :cache-read-price 0.4 :cache-write-price 5}))
  (def r (anthropic/parse-stream (sse-events stream) model {:type "ephemeral"} (fn [_])))
  (is= {:input 2000 :output 1000 :cache-read 4000 :cache-write 3000} (r :usage))
  # Every cache write here is a one-hour write: twice the input rate.
  (def expected {:input (* 4e-6 2000) :output (* 20e-6 1000) :cache-read (* 0.4e-6 4000) :cache-write (* 8e-6 3000)})
  (eachp [k v] expected (is (< (math/abs (- v (get-in r [:cost k]))) 1e-12) (string k)))
  (is (< (math/abs (- (+ ;(values expected)) (get-in r [:cost :total]))) 1e-12)))

(deftest anthropic-blended-cache-write-price
  # pa-ai cache_pricing.rs blended_cache_write_cost: 1000 five-minute + 3000 one-hour tokens at $10.
  (is (< (math/abs (- 18.125 (anthropic/cache-write-price (claude {:input-price 10 :cache-write-price 12.5})
                                                           {:type "ephemeral"}
                                                           {:ephemeral_5m_input_tokens 1000
                                                            :ephemeral_1h_input_tokens 3000})))
         1e-9)))

(deftest anthropic-stream-errors
  (throws (anthropic/parse-stream (sse-events "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n")
                                  (claude) nil (fn [_]))
          "overloaded_error")
  (throws (anthropic/parse-stream (sse-events (data-lines [`{"type":"message_start","message":{"usage":{}}}`]))
                                  (claude) nil (fn [_]))
          "ended before message_stop")
  (throws (anthropic/parse-stream (sse-events (data-lines [`{"type":"message_delta","delta":{"stop_reason":"refusal"}}`
                                                           `{"type":"message_stop"}`]))
                                  (claude) nil (fn [_]))
          "refusal")
  (throws (anthropic/parse-stream (sse-events (data-lines [`{"type":"message_delta","delta":{"stop_reason":"weird"}}`]))
                                  (claude) nil (fn [_]))
          "unhandled stop reason: weird"))

(deftest anthropic-redacted-thinking-keeps-its-data
  (def r (anthropic/parse-stream
           (sse-events (data-lines [`{"type":"content_block_start","index":0,"content_block":{"type":"redacted_thinking","data":"opaque"}}`
                                    `{"type":"content_block_stop","index":0}`]))
           (claude) nil (fn [_])))
  (is= [{:text "[Reasoning redacted]" :signature "opaque" :redacted true}] (get-in r [:message :thinking])))

# ------------------------------------------------------------------
# Anthropic: request building (params.rs, convert.rs, mod.rs tests)

(def static-layers "# Core harness\n\nUsage rules\n\nGuidelines")
(def session-tail "\n\nPre-installed packages: none.\n\ncwd: /tmp/é")

(defn count-markers [v]
  (cond
    (dictionary? v) (+ (if (v :cache_control) 1 0) (sum (map count-markers (values v))))
    (indexed? v) (sum (map count-markers v))
    0))

(defn cache-request [last-user &named oauth thinking prefix no-system]
  (def model (claude {:id "claude-sonnet-4-5" :reasoning true :input ["text" "image"] :max-output 64000}))
  (anthropic/build-params model
                          {:system (unless no-system (string static-layers session-tail))
                           :system-prefix-len prefix :thinking (when thinking :low)
                           :messages [{:role :user :text "first"} last-user]}
                          oauth (anthropic/cache-control model {} :short)))

(deftest anthropic-static-prefix-is-its-own-cached-system-block
  (def p (cache-request {:role :user :text "go"} :prefix (length static-layers)))
  (is= [{:type "text" :text static-layers :cache_control {:type "ephemeral"}}
        {:type "text" :text session-tail :cache_control {:type "ephemeral"}}]
       (p :system))
  (is= (string static-layers session-tail) (string/join (map |($ :text) (p :system)))))

(deftest anthropic-unusable-boundary-keeps-one-system-block
  (def prompt (string static-layers session-tail))
  (each prefix [nil 0 (length prompt) (dec (length prompt))]
    (is= [{:type "text" :text prompt :cache_control {:type "ephemeral"}}]
         ((cache-request {:role :user :text "go"} :prefix prefix) :system))))

(deftest anthropic-every-request-shape-stays-within-four-breakpoints
  (each tail [{:role :user :text "go"}
              {:role :user :text "" :images [{:data "aGk=" :mime "image/png"}]}
              {:role :user :text "look" :images [{:data "aGk=" :mime "image/png"}]}]
    (each oauth [false true]
      (each thinking [false true]
        (each prefix [nil (length static-layers)]
          (def p (cache-request tail :oauth oauth :thinking thinking :prefix prefix))
          (is= [(if prefix 3 2) 0] [(count-markers p) (count-markers (p :tools))])))))
  # With no system prompt the tool keeps the marker; an OAuth identity block takes it instead.
  (is= 1 (count-markers ((cache-request {:role :user :text "go"} :no-system true) :tools)))
  (def o (cache-request {:role :user :text "go"} :no-system true :oauth true))
  (is= [1 0] [(count-markers (o :system)) (count-markers (o :tools))]))

(defn thinking-params [id]
  (def p (anthropic/build-params (claude {:id id :reasoning true :max-output 64000})
                                 {:messages [{:role :user :text "Hi"}] :thinking :medium
                                  :thinking-budgets {:medium 2048}}
                                 false nil))
  [(p :thinking) (p :output_config)])

(deftest anthropic-haiku-5-requests-adaptive-thinking
  (each id ["claude-haiku-5-5" "claude-haiku-5.5"]
    (is= [{:type "adaptive" :display "summarized"} {:effort "medium"}] (thinking-params id))))

(deftest anthropic-haiku-4-5-keeps-budget-thinking
  (is= [{:type "enabled" :budget_tokens 2048 :display "summarized"} nil] (thinking-params "claude-haiku-4-5")))

(deftest anthropic-thinking-off-and-always-on-models
  (def off (anthropic/build-params (claude {:reasoning true}) {:messages [] :temperature 0.5} false nil))
  (is= [{:type "disabled"} 0.5] [(off :thinking) (off :temperature)])
  (def on (anthropic/build-params (claude {:id "claude-opus-5-5" :reasoning true}) {:messages [] :temperature 0.5} false nil))
  (is= [nil nil] [(on :thinking) (on :temperature)])
  (is (anthropic/always-on-thinking? "anthropic/claude-opus-5.5"))
  (is (not (anthropic/always-on-thinking? "claude-sonnet-5"))))

(deftest anthropic-budget-thinking-folds-into-the-output-budget
  (is= [48384 16384] (anthropic/budget-max-tokens 32000 64000 :xhigh))
  (is= [4096 3072] (anthropic/budget-max-tokens 4096 4096 :medium))
  (throws (anthropic/budget-max-tokens 1000 1024 :low) "at least 1024 thinking tokens"))

(defn assistant-turn [model thinking]
  (find |(= ($ :role) "assistant")
        (anthropic/convert-messages [{:role :user :text "rebuild"}
                                     {:role :assistant :text "Rebuilt." :calls [] :thinking thinking
                                      :model (model :id) :api "anthropic-messages"}
                                     {:role :user :text "again"}]
                                    model nil)))

(def unsigned [{:text "Let me do it fast." :signature ""} {:text "No signature field at all."}])

(deftest anthropic-unsigned-thinking-replays-on-a-non-signing-endpoint
  (is= {:role "assistant" :content [{:type "thinking" :thinking "Let me do it fast."}
                                    {:type "thinking" :thinking "No signature field at all."}
                                    {:type "text" :text "Rebuilt."}]}
       (assistant-turn (claude {:id "mimo-v2.6-pro" :provider :xiaomi}) unsigned)))

(deftest anthropic-unsigned-thinking-is-dropped-where-a-signature-is-required
  (each model [(claude {:id "claude-sonnet-5"})
               (claude {:id "mimo-v2.6-pro" :provider :xiaomi :compat {:requiresThinkingSignature true}})]
    (is= {:role "assistant" :content [{:type "text" :text "Rebuilt."}]} (assistant-turn model unsigned))))

(deftest anthropic-signed-thinking-replays-and-other-models-thinking-becomes-text
  (each t ["Plan." ""]
    (is= {:role "assistant" :content [{:type "thinking" :thinking t :signature "sig"} {:type "text" :text "Rebuilt."}]}
         (assistant-turn (claude {:id "claude-sonnet-5"}) [{:text t :signature "sig"}])))
  (def other (find |(= ($ :role) "assistant")
                   (anthropic/convert-messages [{:role :user :text "x"}
                                                {:role :assistant :text "Done." :thinking [{:text "Plan." :signature "s"}]
                                                 :model "gpt-4.1" :api "openai-completions"}]
                                               (claude) nil)))
  (is= {:role "assistant" :content [{:type "text" :text "Plan.\n\nDone."}]} other))

(deftest anthropic-images-tool-results-and-ids
  (def msgs (anthropic/convert-messages
              [{:role :user :text "see" :images [{:data "aGk=" :mime "image/png"}]}
               {:role :assistant :text "" :calls [{:id "call.1/x" :code "(shot)"}]}
               {:role :tool :id "call.1/x" :text "" :images [{:data "aGk=" :mime "image/png"}]}
               {:role :tool :id "b" :text "boom" :error true}]
              (claude {:input ["text" "image"]}) nil))
  (is= [{:role "user" :content [{:type "text" :text "see"}
                                {:type "image" :source {:type "base64" :media_type "image/png" :data "aGk="}}]}
        {:role "assistant" :content [{:type "tool_use" :id "call_1_x" :name "eval" :input {:code "(shot)"}}]}
        {:role "user" :content [{:type "tool_result" :tool_use_id "call_1_x" :is_error false
                                 :content [{:type "text" :text "(see attached image)"}
                                           {:type "image" :source {:type "base64" :media_type "image/png" :data "aGk="}}]}
                                {:type "tool_result" :tool_use_id "b" :content "boom" :is_error true}]}]
       (tuple/slice msgs))
  # A model without image input gets a placeholder instead.
  (is= {:role "user" :content "see\n(image omitted: model does not support images)"}
       (first (anthropic/convert-messages [{:role :user :text "see" :images [{:data "aGk=" :mime "image/png"}]}]
                                          (claude) nil))))

(deftest a-call-no-result-answered-gets-a-failed-synthetic-one
  # A cell the loop guard cut leaves its sibling unanswered, and a copy taken
  # while a cell runs ends with its call: both still pair every tool_use.
  (is= [{:role "user" :content "hi"}
        {:role "assistant" :content [{:type "tool_use" :id "a" :name "eval" :input {:code "(x)"}}
                                     {:type "tool_use" :id "b" :name "eval" :input {:code "(y)"}}]}
        {:role "user" :content [{:type "tool_result" :tool_use_id "a" :content "1" :is_error false}
                                {:type "tool_result" :tool_use_id "b" :content turn/no-result-text :is_error true}]}
        {:role "user" :content "again"}
        {:role "assistant" :content [{:type "tool_use" :id "c" :name "eval" :input {:code "(better)"}}]}
        {:role "user" :content [{:type "tool_result" :tool_use_id "c" :content turn/no-result-text :is_error true}]}]
       (tuple/slice
         (anthropic/convert-messages [{:role :user :text "hi"}
                                      {:role :assistant :text "" :calls [{:id "a" :code "(x)"} {:id "b" :code "(y)"}]}
                                      {:role :tool :id "a" :text "1"}
                                      {:role :user :text "again"}
                                      {:role :assistant :text "" :calls [{:id "c" :code "(better)"}]}]
                                     (claude) nil))))

(deftest anthropic-oauth-requests-claim-the-claude-code-identity
  (def h (anthropic/request-headers (claude {:id "claude-opus-5-5"}) "sk-ant-oat-test" {}))
  (is (string/has-prefix? "claude-cli/" (h "user-agent")))
  (is= "cli" (h "x-app"))
  (is (string/find "claude-code-20250219" (h "anthropic-beta")))
  (is= "Bearer sk-ant-oat-test" (h "Authorization"))
  (is (nil? (h "x-api-key")))
  (def k (anthropic/request-headers (claude {:id "claude-opus-5-5"}) "sk-ant-api-test" {}))
  (is= ["sk-ant-api-test" nil "2023-06-01"] [(k "x-api-key") (k "Authorization") (k "anthropic-version")]))

(deftest anthropic-turn-end-to-end-over-http
  (def [server seen base] (sse-server thinking-and-tool-stream))
  (defer (:close server)
    (def scope (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEY" "k" "ANTHROPIC_BASE_URL" base}))
    (def r (providers/stream-turn (models/target scope "claude-sonnet-5-5")
                                  {:system "sys" :messages [{:role :user :text "hi"}
                                                            {:role :assistant :text "" :calls [{:id "a" :code "1"}]}
                                                            {:role :tool :id "a" :text "1"}]
                                   :headers {"content-type" "application/vnd.anthropic+json"}}))
    (is= [{:id "t1" :code "(+ 1 2)"}] (get-in r [:message :calls]))
    (def req (first seen))
    (is= "k" (get-in req [:headers "x-api-key"]))
    # A caller's content type replaces the default; the wire carries one.
    (is= "application/vnd.anthropic+json" (get-in req [:headers "content-type"]))
    (def body (json/decode (req :body)))
    (is= "/v1/messages" (req :target))
    (is= {:type "tool_result" :tool_use_id "a" :content "1" :is_error false
          :cache_control {:type "ephemeral"}}
         (get-in body [:messages 2 :content 0]))))

# ------------------------------------------------------------------
# Stall watch

(defn paced-server
  ```A raw local server that answers a request with an SSE head, then writes
  each of `frames` after its delay in seconds, then closes. Returns
  [server base-url].```
  [frames]
  (def server (net/server "127.0.0.1" 0
                          (fn [conn]
                            (defer (:close conn)
                              (:read conn 65536)
                              (:write conn "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
                              # A client that cut the stream resets the connection; that ends the answer.
                              (protect (each [delay frame] frames
                                         (ev/sleep delay)
                                         (:write conn frame)))))))
  [server (string "http://127.0.0.1:" (in (net/localname server) 1))])

(defn stall-turn [frames]
  (def [server base] (paced-server frames))
  (defer (:close server)
    (def scope (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEY" "k" "ANTHROPIC_BASE_URL" base}))
    (protect (providers/stream-turn (models/target scope "claude-sonnet-5-5")
                                    {:system "s" :messages [{:role :user :text "hi"}] :stall-timeout 0.4}))))

(def- start-frames
  [[0 "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}\n\n"]
   [0 "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n"]])

(deftest a-stream-that-keeps-emitting-is-not-cut
  # A second of deltas, each well inside the 0.4 s timeout.
  (def delta (string "event: content_block_delta\ndata: "
                     (json/encode-string {:type "content_block_delta" :index 0 :delta {:type "text_delta" :text "a"}})
                     "\n\n"))
  (def [ok r] (stall-turn [;start-frames ;(seq [_ :range [0 4]] [0.25 delta])
                           [0 "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"]]))
  (is= [true "aaaa"] [ok (get-in r [:message :text])]))

(deftest a-stream-that-only-pings-is-cut-and-retried
  # Pings carry no content, so they are not progress.
  (def [ok err] (stall-turn [;start-frames ;(seq [_ :range [0 6]] [0.1 "event: ping\ndata: {\"type\":\"ping\"}\n\n"])]))
  (is= [false "provider: the stream timed out: it sent nothing for 0.4 s and was cut"] [ok (string err)])
  (is (agent/retryable? err) "the retry rule re-issues a cut stream"))

# ------------------------------------------------------------------
# OpenAI Chat Completions

(deftest an-errored-assistant-turn-is-never-replayed
  # pa-ai drops_errored_assistant_turns: every request (a side question's
  # copy of the conversation too) leaves a failed call's error row out.
  (is= @[{:role "system" :content "s"} {:role "user" :content "hi"} {:role "user" :content "again"}]
       (openai-chat/convert-messages "s" [{:role :user :text "hi"}
                                          {:role :assistant :text "" :calls [] :error "provider: boom"}
                                          {:role :user :text "again"}]
                                     (models/find-model "gpt-4.1"))))

(deftest openai-chat-stream-is-parsed
  (def [server seen base]
    (sse-server (data-lines [`{"choices":[{"delta":{"reasoning_content":"hmm"}}]}`
                             `{"choices":[{"delta":{"content":"ok "}}]}`
                             `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"eval","arguments":"{\"co"}}]}}]}`
                             `{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"de\":\"(* 2 3)\"}"}}]},"finish_reason":"tool_calls"}]}`
                             `{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3,"prompt_tokens_details":{"cached_tokens":2}}}`
                             "[DONE]"])))
  (defer (:close server)
    (def scope (types/make-scope :cwd tmp :env {"OPENAI_API_KEY" "k" "OPENAI_BASE_URL" base}))
    (def r (providers/stream-turn (models/target scope "gpt-4.1") {:system "s" :messages [{:role :user :text "x"}]}))
    (is= {:role :assistant :text "ok " :calls [{:id "c1" :code "(* 2 3)"}] :thinking [{:text "hmm"}]
          :model "gpt-4.1" :api "openai-completions"}
         (r :message))
    (is= [{:input 3 :output 3 :cache-read 2 :cache-write 0} :tool-use] [(r :usage) (r :stop)])
    (is= "/chat/completions" ((first seen) :target))))

(deftest openai-chat-done-ends-the-stream-and-a-drop-is-retried
  # (pa-ai openai_completions/stream.rs: the [DONE] marker ends the stream;
  # an end without it or a finish reason is the retryable stream drop.)
  (def gpt (models/find-model "gpt-4.1"))
  (def r (openai-chat/parse-stream (sse-events (data-lines [`{"choices":[{"delta":{"content":"hi"}}]}` "[DONE]" "{not json"]))
                                   gpt (fn [_])))
  (is= ["hi" :stop] [((r :message) :text) (r :stop)])
  (def [ok err] (protect (openai-chat/parse-stream (sse-events (data-lines [`{"choices":[{"delta":{"content":"cut"}}]}`]))
                                                   gpt (fn [_]))))
  (is (not ok))
  (is (agent/retryable? err) "a dropped stream is re-issued"))

(deftest openai-chat-images-become-content-parts
  (is= [{:role "system" :content "s"}
        {:role "user" :content [{:type "text" :text "look"}
                                {:type "image_url" :image_url {:url "data:image/png;base64,aGk="}}]}]
       (tuple/slice (openai-chat/convert-messages "s" [{:role :user :text "look" :images [{:data "aGk=" :mime "image/png"}]}]
                                                  (models/find-model "gpt-4.1")))))

(deftest a-provider-error-names-the-status
  (def server (http/serve "127.0.0.1" 0 (fn [_] {:status 401 :body "bad key"})))
  (defer (:close server)
    (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
    (def scope (types/make-scope :cwd tmp :env {"OPENAI_API_KEY" "k" "OPENAI_BASE_URL" base}))
    (throws (providers/stream-turn (models/target scope "gpt-4.1") {:system "s" :messages []})
            "returned 401: bad key")))

# ------------------------------------------------------------------
# OpenAI Responses (pa-ai providers/openai_responses_stream.rs tests)

(def gpt5 {:id "gpt-5" :provider :openai :api "openai-responses" :context 10000 :max-output 100
           :input-price 0 :output-price 0 :reasoning true :input ["text"]})

(deftest responses-completed-reasoning-is-preserved-for-replay
  (def reasoning {:id "rs_test" :type "reasoning" :status "completed"
                  :summary [{:type "summary_text" :text "A reasoning summary."}]
                  :encrypted_content "opaque-reasoning"})
  (def r (responses/parse-stream
           (sse-events (data-lines [`{"type":"response.output_item.added","output_index":0,"item":{"id":"rs_test","type":"reasoning","summary":[]}}`
                                    `{"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":0,"delta":"A reasoning summary."}`
                                    (json/encode-string {:type "response.output_item.done" :output_index 0 :item reasoning})]))
           gpt5 (fn [_])))
  (is= "A reasoning summary." (get-in r [:message :thinking 0 :text]))
  (is= @[reasoning] (responses/convert-messages nil [(r :message)] gpt5)))

(deftest responses-function-call-done-keeps-accumulated-arguments
  (def events @[])
  (def r (responses/parse-stream
           (sse-events (data-lines [`{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_test","type":"function_call","call_id":"call_test","name":"eval","arguments":""}}`
                                    `{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"code\":\"(+ 1"}`
                                    `{"type":"response.function_call_arguments.delta","output_index":0,"delta":" 2)\"}"}`
                                    `{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_test","type":"function_call","call_id":"call_test","name":"eval","arguments":""}}`
                                    `{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":10,"output_tokens":4,"input_tokens_details":{"cached_tokens":6}}}}`]))
           gpt5 |(array/push events $)))
  (is= {:message {:role :assistant :text "" :calls [{:id "call_test|fc_test" :code "(+ 1 2)"}]
                  :model "gpt-5" :api "openai-responses"}
        :usage {:input 4 :output 4 :cache-read 6 :cache-write 0} :stop :tool-use
        :cost {:input 0 :output 0 :cache-read 0 :cache-write 0 :total 0}}
       r)
  (is= @[{:type :call :id "call_test|fc_test" :code "(+ 1 2)"}] events))

(deftest responses-failures-raise
  (throws (responses/parse-stream (sse-events (data-lines [`{"type":"response.failed","response":{"error":{"code":"server_error","message":"boom"}}}`]))
                                  gpt5 (fn [_]))
          "server_error: boom")
  (throws (responses/parse-stream (sse-events (data-lines [`{"type":"error","code":"rate_limit_exceeded","message":"slow down"}`]))
                                  gpt5 (fn [_]))
          "rate_limit_exceeded")
  (is= :length ((responses/parse-stream (sse-events (data-lines [`{"type":"response.incomplete","response":{"status":"incomplete"}}`]))
                                        gpt5 (fn [_])) :stop)))

(deftest responses-request-shape
  (def p (responses/build-params gpt5 {:system "sys" :thinking :high :session-id "s1" :max-tokens 50
                                       :messages [{:role :user :text "hi"}
                                                  {:role :assistant :text "ok" :calls [{:id "c1|fc_1" :code "1"}]
                                                   :model "gpt-5" :api "openai-responses"}
                                                  {:role :tool :id "c1|fc_1" :text "1"}]}))
  (is= [{:role "developer" :content "sys"}
        {:role "user" :content [{:type "input_text" :text "hi"}]}
        {:type "message" :role "assistant" :status "completed" :id "msg_0"
         :content [{:type "output_text" :text "ok" :annotations []}]}
        {:type "function_call" :id "fc_1" :call_id "c1" :name "eval" :arguments `{"code":"1"}`}
        {:type "function_call_output" :call_id "c1" :output "1"}]
       (tuple/slice (p :input)))
  (is= [{:effort "high" :summary "auto"} ["reasoning.encrypted_content"] false "s1" 50]
       [(p :reasoning) (p :include) (p :store) (p :prompt_cache_key) (p :max_output_tokens)])
  (is= {:effort "none"} ((responses/build-params gpt5 {:messages []}) :reasoning)))

(deftest responses-turn-end-to-end-over-http
  (def [server seen base]
    (sse-server (data-lines [`{"type":"response.output_item.added","output_index":0,"item":{"id":"msg_1","type":"message"}}`
                             `{"type":"response.output_text.delta","output_index":0,"delta":"hello"}`
                             `{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":3,"output_tokens":1}}}`])))
  (defer (:close server)
    (models/register (merge gpt5 {:id "gpt-5-test" :base-url base}))
    (def scope (types/make-scope :cwd tmp :env {"OPENAI_API_KEY" "k" "OPENAI_BASE_URL" base}))
    (def r (providers/stream-turn (models/target scope "gpt-5-test") {:system "s" :messages [{:role :user :text "x"}]}))
    (is= ["hello" :stop] [(get-in r [:message :text]) (r :stop)])
    (is= "/responses" ((first seen) :target))
    (is= "Bearer k" (get-in (first seen) [:headers "authorization"]))))

(deftest a-replayed-message-id-past-64-characters-is-its-short-hash
  # pa-ai openai_responses_shared: `msg_` + short_hash of the item id.
  (def id (string "msg_" (string/repeat "x" 70)))
  (def input (responses/convert-messages nil [{:role :assistant :text "ok" :calls [] :text-id id :model "gpt-5" :api "openai-responses"}]
                                         gpt5 false))
  (is= "msg_1f43gnm1wcb1pr" ((first input) :id)))

(deftest a-long-cache-retention-asks-the-responses-api-for-a-day
  # pa-ai openai_responses get_prompt_cache_retention: long (the request's,
  # else PI_CACHE_RETENTION) on a model whose compat allows it.
  (def stream (data-lines [`{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":3,"output_tokens":1}}}`]))
  (def [server seen base] (sse-server stream))
  (defer (:close server)
    (def m (merge gpt5 {:base-url base}))
    (defn sent [model request env]
      (providers/stream-turn {:model model :base base :key "k" :env env}
                             (merge {:system "s" :messages [{:role :user :text "x"}]} request))
      ((json/decode ((last seen) :body)) :prompt_cache_retention))
    (is= ["24h" "24h" nil nil]
         [(sent m {:cache-retention :long} {})
          (sent m {} {"PI_CACHE_RETENTION" "long"})
          (sent m {} {})
          (sent (merge m {:compat {:supportsLongCacheRetention false}}) {:cache-retention :long} {})])))

# ------------------------------------------------------------------
# The fallback catalog (models_generated.rs)

(deftest the-fallback-catalog-reaches-every-provider
  (def m (models/find-model "openrouter/~anthropic/claude-fable-latest"))
  (is= [:openrouter "openai-completions" "https://openrouter.ai/api/v1"] [(m :provider) (m :api) (m :base-url)])
  # A provider's own entry by "<provider>/<id>"; a bare id finds the first.
  (def pm (models/find-model "prime-inference/anthropic/claude-fable-5"))
  (is= [:prime-inference "max_tokens" "low" :null]
       [(pm :provider) (get-in pm [:compat :maxTokensField]) (get-in pm [:thinking-levels :low])
        (get-in pm [:thinking-levels :minimal])])
  (def scope (types/make-scope :cwd tmp :env {"PRIME_API_KEY" "pk"}))
  (def t (models/target scope "anthropic/claude-fable-5"))
  (is= ["pk" "openai-completions"] [(t :key) (get-in t [:model :api])])
  (is (string/has-prefix? "https://" (t :base)))
  (throws (models/target (types/make-scope :cwd tmp) "anthropic/claude-fable-5") "needs PRIME_API_KEY")
  # Cost bills cache reads and writes at their own prices.
  (is= 0.000018 (models/cost (models/find-model "claude-opus-5-5")
                             {:input 0 :output 0 :cache-read 2 :cache-write 0.8})))

# ------------------------------------------------------------------
# Keys

(deftest keys-come-from-the-session-scope
  (throws (models/target (types/make-scope :cwd tmp) "claude-opus-5-5") "needs ANTHROPIC_OAUTH_TOKEN or ANTHROPIC_API_KEY")
  (def scope (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEYS" " a, b ,a,"}))
  (is= @["a" "b"] (models/env-key-pool scope :anthropic))
  (is= "a" ((models/target scope "claude-opus-5-5") :key))
  (is= "tok" (models/env-key (types/make-scope :cwd tmp :env {"ANTHROPIC_OAUTH_TOKEN" "tok" "ANTHROPIC_API_KEY" "k"}) :anthropic)))

(report)
