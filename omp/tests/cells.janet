# Every standard provider cell builds a transport-ready request through its shared protocol.
(def registry (standard-registry))
(def provider-cells (provider-cells))
(assert (= 4 (length (registry :protocols))))
(def request {:model "m-1" :max-tokens 32 :system "s"
              :messages [{:role :user :content [{:type :text :text "hi"}]}]})
(def paths {:openai-chat "/chat/completions" :openai-responses "/responses"
            :anthropic-messages "/v1/messages" :gemini "/models/m-1:streamGenerateContent?alt=sse"})
(each cell provider-cells
  (def http (provider-request registry (cell :id) request))
  # A dialect (Codex) keeps its protocol's functions under its own path.
  (def path (if (get-in cell [:options :codex]) "/codex/responses" (paths (cell :protocol))))
  (assert (= (string (cell :endpoint) path) (http :url)) (string (cell :id)))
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
# OMP's compat flags (the provider's, for a model outside its catalog): max_tokens field,
# store and strict.
(assert (= 32 ((body-of :deepseek) :max_tokens)))
(assert (= 32 ((body-of :mistral) :max_tokens)))
(def tool-request (merge request {:tools [{:name "t" :description "d" :parameters {:type "object"}}]}))
(def tool-body-of |(json-decode ((provider-request registry $ tool-request) :body)))
(assert (= false ((tool-body-of :groq) :store)))
(assert (nil? (get-in (tool-body-of :groq) [:tools 0 :function :strict])))
(each id [:deepseek :cerebras :moonshot :mistral :prime-inference]
  (assert (nil? ((tool-body-of id) :store)) (string id)))
(assert (= false (get-in (tool-body-of :deepseek) [:tools 0 :function :strict])))
(each id [:moonshot :prime-inference]
  (assert (nil? (get-in (tool-body-of id) [:tools 0 :function :strict])) (string id)))
# Cerebras does not report usage in the stream.
(assert (nil? ((body-of :cerebras) :stream_options)))
(assert (deep= @{:include_usage true} ((body-of :groq) :stream_options)))
(assert (= "omp" (((provider-request registry :openrouter request) :headers) "x-title")))
(assert (nil? ((provider-request registry :ollama request) :credential)))
(assert (= "x-api-key" (((provider-request registry :minimax request) :auth) :header)))
# Native credential bindings are maintained separately from cells by design (OMP's
# catalog providers' are generated with the catalog, catalog_bindings.odin); every
# standard cell and lane must be bound so the two never drift apart silently.
(each cell provider-cells
  (when (cell :credential)
    (each name (or (cell :env) [(cell :credential)])
      (assert (native/credential-bound? name (cell :endpoint))
              (string "credential not natively bound: " (cell :id) " " name)))
    (each [_ info] (pairs (get-in registry [:models (cell :id)]))
      (when (info :endpoint)
        (assert (native/credential-bound? (cell :credential) (info :endpoint))
                (string "lane not natively bound: " (cell :id) " " (info :endpoint)))))))
(print "Standard provider cell fixtures passed")
