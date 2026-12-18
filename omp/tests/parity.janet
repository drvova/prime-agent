# Parity with the Rust implementation (pa_ai::stream_simple). The fixtures under
# tests/fixtures/parity were recorded from Rust: the request each dialect sends for one
# canonical conversation, and the message it decodes from one recorded stream.
# Deviations are listed explicitly below; anything else must match exactly.

(def registry (standard-registry))
(def cases
  [[:openai-chat "openai-chat" "openai-chat-reasoning.sse" "/v1"]
   [:openai-responses "openai-responses" "parity/openai-responses.sse" "/v1"]
   [:anthropic-messages "anthropic" "parity/anthropic.sse" ""]
   [:gemini "gemini" "parity/gemini.sse" "/v1beta"]])
(def host "http://127.0.0.1:1")
# Endpoints carry the same base path as the real providers, so whole paths compare.
(each [protocol name _ base] cases
  (define-provider registry {:id (keyword "parity-" name) :protocol protocol
                             :endpoint (string host base) :credential "OMP_TEST_KEY"}))

(def request
  {:model "m" :system "be exact" :max-tokens 1000
   :tools [{:name "add" :description "Add two integers"
            :parameters {:type "object" :properties {:a {:type "integer"} :b {:type "integer"}}
                         :required ["a" "b"] :additionalProperties false}}]
   :messages [{:role :user :content [{:type :text :text "add 2 and 3"}]}
              {:role :assistant :content [{:type :text :text "calling"}
                                          {:type :tool-call :id "call_1" :name "add"
                                           :arguments {:a 2 :b 3}}]}
              {:role :tool-result :id "call_1" :name "add" :content [{:type :text :text "5"}]}
              {:role :user :content [{:type :text :text "thanks"}]}]})

(def stop-names {"stop" :stop "length" :length "toolUse" :tool-use "error" :error})

# Documented deviations:
# - Rust wraps a Responses message id as {"v":1,"id":...}; Janet keeps the bare id.
# - Rust's Gemini totalTokens is the provider's totalTokenCount (absent here, so 0);
#   Janet always reports the sum, so totals are not compared.
# - Anthropic cache breakpoints follow OMP (the last tool, the system block, the newest
#   and second-newest message; at most 4), not Rust's; messages and tools compare without
#   them and OMP's placement is asserted separately.
(defn- without-cache [body]
  (defn strip [x]
    (cond
      (dictionary? x) (tabseq [[k v] :pairs x :when (not= k :cache_control)] k (strip v))
      (indexed? x) (map strip x)
      x))
  (merge body {:messages (strip (body :messages)) :tools (strip (body :tools))}))

# JSON signatures (reasoning envelopes) compare by value, not key order.
(defn- comparable [block]
  (def out (merge-into @{} block))
  (when (string/has-prefix? "{" (or (out :signature) ""))
    (put out :signature (json-decode (out :signature))))
  out)

(defn- rust-signature [block]
  (def raw (or (block :thinkingSignature) (block :textSignature)))
  (cond
    (and raw (string/has-prefix? `{"v":1` raw)) ((json-decode raw) :id)
    raw))

(defn- rust-block [block]
  (def out @{})
  (case (block :type)
    "text" (merge-into out {:type :text :text (block :text)})
    "thinking" (merge-into out {:type :thinking :text (block :thinking)})
    "toolCall" (merge-into out {:type :tool-call :id (block :id) :name (block :name)
                                :arguments (block :arguments)}))
  (when-let [s (rust-signature block)] (put out :signature s))
  (when (block :redacted) (put out :redacted true))
  out)

(defn- rust-message [m]
  (def u (m :usage))
  @{:content (map |(comparable (rust-block $)) (m :content)) :stop (stop-names (m :stopReason))
    :id (m :responseId) :model (m :responseModel)
    :usage @{:input (u :input) :output (u :output) :cache-read (u :cacheRead)
             :cache-write (u :cacheWrite)}})

(defn- janet-message [m]
  @{:content (map comparable (m :content)) :stop (m :stop) :id (m :id) :model (m :model)
    :usage (tabseq [k :in [:input :output :cache-read :cache-write]] k ((m :usage) k))})

(each [protocol name sse] cases
  (def id (keyword "parity-" name))
  (def expected (json-decode (read-fixture (string "parity/" name ".expected.json"))))
  # Request: body, path, auth and every header the provider sets match Rust.
  (def http (provider-request registry id request))
  (def body (json-decode (http :body)))
  (def rust-body (json-decode (read-fixture (string "parity/" name ".request.json"))))
  (if (= protocol :anthropic-messages)
    (do
      (assert (deep= (without-cache rust-body) (without-cache body)) (string name " request body differs from Rust"))
      (assert (get-in body [:tools (dec (length (body :tools))) :cache_control]) "OMP: the last tool is cached")
      (assert (get-in body [:system 0 :cache_control]) "OMP: the system block is cached")
      (def ms (body :messages))
      (each m [(last ms) (ms (- (length ms) 2))]
        (assert (some |(get $ :cache_control) (m :content)) "OMP: the newest two messages are cached")))
    (assert (deep= rust-body body) (string name " request body differs from Rust")))
  (assert (= (string host (expected :path)) (first (string/split "?" (http :url))))
          (string name " path"))
  (assert (deep= (struct ;(kvs (expected :auth))) (struct ;(kvs (http :auth)))) (string name " auth"))
  (eachp [header value] (expected :headers)
    # "*/*" is the Rust HTTP client's default accept, not a provider requirement.
    (unless (and (= header :accept) (= value "*/*"))
      (assert (= value (get (http :headers) (string header)))
              (string name " header " header))))
  # Decode: the recorded stream yields the message Rust decodes, at any chunking.
  (def text (read-fixture sse))
  (each step [1 13 (length text)]
    (def stream (provider-stream registry id))
    (feed-all stream text step)
    (def got (janet-message (stream-finish stream)))
    (def want (rust-message (expected :message)))
    (assert (deep= want got)
            (string/format "%s decode differs from Rust:\nwant %j\ngot  %j" name want got))))

(print "Rust parity fixtures passed")
