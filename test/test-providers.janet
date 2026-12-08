(use ./harness)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/anthropic :as anthropic)
(import ../src/ai/providers/openai-chat :as openai-chat)
(import ../src/ai/models :as models)
(import ../src/ai/turn :as turn)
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
# OpenAI Chat Completions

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
# Keys

(deftest keys-come-from-the-session-scope
  (throws (models/target (types/make-scope :cwd tmp) "claude-opus-5-5") "needs ANTHROPIC_OAUTH_TOKEN or ANTHROPIC_API_KEY")
  (def scope (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEYS" " a, b ,a,"}))
  (is= @["a" "b"] (models/env-key-pool scope :anthropic))
  (is= "a" ((models/target scope "claude-opus-5-5") :key))
  (is= "tok" (models/env-key (types/make-scope :cwd tmp :env {"ANTHROPIC_OAUTH_TOKEN" "tok" "ANTHROPIC_API_KEY" "k"}) :anthropic)))

(report)
