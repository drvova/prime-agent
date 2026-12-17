# Every standard provider cell builds a transport-ready request through its shared protocol.
(def registry (standard-registry))
(assert (= 4 (length (registry :protocols))))
(def request {:model "m-1" :max-tokens 32 :system "s"
              :messages [{:role :user :content [{:type :text :text "hi"}]}]})
(def paths {:openai-chat "/chat/completions" :openai-responses "/responses"
            :anthropic-messages "/v1/messages" :gemini "/models/m-1:streamGenerateContent?alt=sse"})
(each cell provider-cells
  (def http (provider-request registry (cell :id) request))
  (assert (= (string (cell :endpoint) (paths (cell :protocol))) (http :url)) (string (cell :id)))
  (assert (= (cell :credential) (http :credential)))
  (def body (json-decode (http :body)))
  (assert (or (= "m-1" (body :model)) (= :gemini (cell :protocol))))
  (def models (provider-models-request registry (cell :id)))
  (assert (string/has-prefix? (cell :endpoint) (models :url))))

# Providers sharing a dialect share the protocol's functions, not copies.
(def chat-cells (filter |(= :openai-chat ($ :protocol)) provider-cells))
(assert (> (length chat-cells) 5))
(assert (= ((get-in registry [:protocols :openai-chat]) :decode) (openai-chat :decode)))

(def body-of |(json-decode ((provider-request registry $ request) :body)))
(assert (= 32 ((body-of :prime-inference) :max_tokens)))
(assert (nil? ((body-of :prime-inference) :max_completion_tokens)))
(assert (= 32 ((body-of :groq) :max_completion_tokens)))
# Store and strict follow Rust's per-provider compatibility.
(def tool-request (merge request {:tools [{:name "t" :description "d" :parameters {:type "object"}}]}))
(def tool-body-of |(json-decode ((provider-request registry $ tool-request) :body)))
(assert (= false ((tool-body-of :groq) :store)))
(assert (= false (get-in (tool-body-of :groq) [:tools 0 :function :strict])))
(each id [:deepseek :cerebras :xai :moonshotai :prime-inference]
  (assert (nil? ((tool-body-of id) :store)) (string id)))
(assert (= false (get-in (tool-body-of :deepseek) [:tools 0 :function :strict])))
(each id [:moonshotai :prime-inference]
  (assert (nil? (get-in (tool-body-of id) [:tools 0 :function :strict])) (string id)))
(assert (= "Prime" (((provider-request registry :openrouter request) :headers) "x-title")))
(assert (nil? ((provider-request registry :ollama request) :credential)))
(assert (= "x-api-key" (((provider-request registry :minimax request) :auth) :header)))
# Native credential bindings are maintained separately from cells by design;
# every standard cell must be bound so the two never drift apart silently.
(each cell provider-cells
  (when (cell :credential)
    (assert (native/credential-bound? (cell :credential) (cell :endpoint))
            (string "credential not natively bound: " (cell :id)))))
(print "Standard provider cell fixtures passed")
