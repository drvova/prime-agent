# Provider compatibility details against Rust outputs (tests/fixtures/parity):
#   ids.json      short_hash and the tool-call id / message id rules, from the Rust
#                 functions themselves (ids.rs)
#   compat.json   whole request bodies pa-ai sent (compat-harness.rs): Responses effort
#                 "none" and hashed message ids, Chat DeepSeek/Z.ai/OpenRouter/Qwen thinking
#                 formats and reasoning replay, xAI without an effort, foreign tool-call ids
#                 for Chat and Anthropic, and cross-provider replay by message provenance
#                 (foreign thinking as text, hashed foreign Responses item ids, item ids
#                 omitted for another model, signatures kept only for the same model),
#                 and interrupted turns for each protocol (errored and aborted turns and
#                 unnamed calls left out, unanswered calls given an error result).
# The Rust messages reach the port through the session import's conversion, which keeps
# them as Rust stored them; replay-messages repairs them as Rust's transform does.

(def host "http://127.0.0.1:1")
(def protocol-of {"openai-responses" :openai-responses "openai-completions" :openai-chat
                  "anthropic-messages" :anthropic-messages "google-generative-ai" :gemini})

(defn registry-for [provider api base reasoning &opt thinking-format]
  (def r (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol r id protocol))
  # Rust treats z.ai and xAI as non-standard endpoints (no store, no developer role): the
  # port's cells declare that as a shape.
  (def standard (standard-registry))
  (def shape (case provider
               "zai" (get-in standard [:providers :deepseek :shape])
               "xai" (get-in standard [:providers :xai :shape])))
  (define-provider r (merge {:id (keyword provider) :protocol (protocol-of api)
                             :endpoint (string host base) :credential "PRIME_TEST_KEY"
                             :models {"m" (merge {:reasoning reasoning}
                                                 (if thinking-format {:thinking-format (keyword thinking-format)} {}))}}
                            (if shape {:shape shape} {})))
  r)

(defn body-of [provider api base reasoning messages &opt effort thinking-format]
  (def r (registry-for provider api base reasoning thinking-format))
  (json-decode ((provider-request r (keyword provider)
                                  (merge {:model "m" :system "be exact" :max-tokens 1000 :messages messages}
                                         (if effort {:reasoning (keyword effort)} {})))
                :body)))

# --- ids.json: the Rust functions' own outputs.
(def call-messages
  (fn [id] [{:role :user :content [{:type :text :text "x"}]}
            {:role :assistant :content [{:type :tool-call :id id :name "add" :arguments {}}]}
            {:role :tool-result :id id :name "add" :content [{:type :text :text "5"}]}]))

(each row (json-decode (read-fixture "parity/ids.json"))
  (def input (row :input))
  (assert (= (row :short_hash) (short-hash input)) (string/format "short-hash %j" input))
  # Responses: "call|item" splits into call_id and the item id.
  (each [provider want] [["openai" (row :responses_openai)] ["deepseek" (row :responses_other)]]
    (def body (body-of provider "openai-responses" "/v1" false (call-messages input)))
    (def call (get-in body [:input 2]))
    (def [want-call want-item] (string/split "|" want 0 2))
    (assert (= want-call (call :call_id)) (string/format "responses %s call id of %j: %j" provider input call))
    (assert (= (if (nonempty want-item) want-item nil) (call :id)) (string/format "responses %s item id of %j" provider input))
    (assert (= want-call (get-in body [:input 3 :call_id])) (string/format "responses %s result id of %j" provider input)))
  (each [provider want] [["openai" (row :chat_openai)] ["deepseek" (row :chat_other)]]
    (def body (body-of provider "openai-completions" "" false (call-messages input)))
    (assert (= want (get-in body [:messages 2 :tool_calls 0 :id])) (string/format "chat %s id of %j" provider input))
    (assert (= want (get-in body [:messages 3 :tool_call_id])) (string/format "chat %s result id of %j" provider input)))
  (def body (body-of "anthropic" "anthropic-messages" "" false (call-messages input)))
  (assert (= (row :anthropic) (get-in body [:messages 1 :content 0 :id])) (string/format "anthropic id of %j" input))
  (assert (= (row :anthropic) (get-in body [:messages 2 :content 0 :tool_use_id])) (string/format "anthropic result id of %j" input))
  # A Responses message id: the text signature, hashed past 64 bytes, else msg_<index>.
  (def texts [;(seq [i :range [0 7]] {:role :user :content [{:type :text :text "x"}]})
              {:role :assistant :content [{:type :text :text "t" :signature input}]}])
  (def body (body-of "openai" "openai-responses" "/v1" false texts))
  (assert (= (row :message_id) (get-in body [:input 8 :id])) (string/format "message id of %j" input)))

# --- compat.json: whole request bodies.
# Documented deviation: an assistant turn without text carries content "" in Janet where
# Rust sends null.
(defn- rust-body [c]
  (def body (c :body))
  (each m (or (body :messages) [])
    (when (and (= "assistant" (m :role)) (nil? (m :content))) (put m :content "")))
  body)

(each c (json-decode (read-fixture "parity/compat.json"))
  (def [messages gaps] (rust-messages (c :messages)))
  (assert (empty? gaps) (string/format "%s: import gaps %j" (c :name) gaps))
  (def body (body-of (c :provider) (c :api) "/v1" (c :reasoning) messages (c :effort) (c :thinkingFormat)))
  (def want (rust-body c))
  (assert (deep= want body)
          (string/format "%s request differs from Rust:\nwant %j\ngot  %j" (c :name) want body)))

(print "Provider compatibility fixtures passed")
