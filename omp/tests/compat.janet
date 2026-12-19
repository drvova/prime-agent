# Provider compatibility details against Rust outputs (tests/fixtures/parity):
#   ids.json      short_hash and the tool-call id / message id rules, from the Rust
#                 functions themselves (ids.rs)
#   compat.json   whole request bodies pa-ai sent (compat-harness.rs): Responses effort
#                 "none" and hashed message ids, Chat DeepSeek/Z.ai thinking formats and
#                 reasoning replay, foreign tool-call ids for Chat and Anthropic.
# The Rust messages reach the port through the session import's conversion.

(def host "http://127.0.0.1:1")
(def protocol-of {"openai-responses" :openai-responses "openai-completions" :openai-chat
                  "anthropic-messages" :anthropic-messages})

(defn registry-for [provider api base reasoning]
  (def r (new-provider-registry))
  (eachp [id protocol] protocols (define-protocol r id protocol))
  # Rust treats z.ai as a non-standard endpoint (no store, no developer role), which a
  # cell outside OMP's catalog declares as a shape (OMP's own cells say it by compat flags).
  (def shape (when (= provider "zai")
               (fn [http _]
                 (def body (http :body))
                 (put body :store nil)
                 (def system (first (body :messages)))
                 (when (= "developer" (get system :role))
                   (put (body :messages) 0 (merge system {:role "system"})))
                 http)))
  (define-provider r (merge {:id (keyword provider) :protocol (protocol-of api)
                             :endpoint (string host base) :credential "OMP_TEST_KEY"
                             :models {"m" {:reasoning reasoning}}}
                            (if shape {:shape shape} {})))
  r)

(defn body-of [provider api base reasoning messages &opt effort]
  (def r (registry-for provider api base reasoning))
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
  (def api (cond (string/has-prefix? "anthropic" (c :name)) "anthropic-messages"
                 (string/has-prefix? "responses" (c :name)) "openai-responses"
                 "openai-completions"))
  (def body (body-of (c :provider) api "/v1" (c :reasoning) messages (c :effort)))
  (def want (rust-body c))
  # Documented deviation: Anthropic message breakpoints follow OMP's placement
  # (tests/anthropic.janet), not Rust's; messages compare without them.
  (when (= api "anthropic-messages")
    (defn strip [ms] (map (fn [m] (if (indexed? (m :content))
                                    (merge m {:content (map |(tabseq [[k v] :pairs $ :when (not= k :cache_control)] k v)
                                                            (m :content))})
                                    m)) ms))
    (put want :messages (strip (want :messages)))
    (put body :messages (strip (body :messages))))
  (assert (deep= want body)
          (string/format "%s request differs from Rust:\nwant %j\ngot  %j" (c :name) want body)))

(print "Provider compatibility fixtures passed")
