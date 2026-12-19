# Shared protocol registry. A protocol implements one wire dialect; a provider
# names an endpoint, a credential reference and the narrowest overrides it needs.
# Janet never holds secrets: requests carry a credential reference and the auth
# header shape, and the native transport injects the secret.

(def auth-fields [[:header string? true] [:prefix string? true]])

(defn credential-info
  "What the host knows of credential name, never its secret (native/credential-info,
  credentials.odin): {:available :origins :header? :bound? (with url) :source? :kind? ...}.
  nil for an unknown name, and in an isolated worker (its natives refuse)."
  [name &opt url]
  (when (string? name) (try (native/credential-info name url) ([_] nil))))
(defn- auth? [x] (contract-decode auth-fields x) true)

(def protocol-fields
  [[:request function? true]       # (fn [model-request] {:path :body :headers?})
   [:decode function? true]        # (fn [state payload sse-event-name] [events])
   [:auth auth? true]
   [:models-path string? false]    # GET path for model discovery
   [:parse-models function? false]]) # (fn [payload] [{:id :name?}])

# Model ids reach URL paths (Gemini) and bodies: catalog-style ids only, so a
# model-chosen name cannot steer an authenticated request to another path.
(def- model-id-peg
  (peg/compile ~(* (range "az" "AZ" "09") (any (+ (range "az" "AZ" "09") (set "._:/@+-"))) -1)))

(defn model-id? [x]
  (and (string? x) (<= (length x) 200) (not (string/find ".." x)) (truthy? (peg/match model-id-peg x))))

# OMP's compat flags the protocols implement (a closed vocabulary; OMP's names in kebab
# case, catalog/src/types.ts OpenAICompat, AnthropicCompat, GoogleCompat):
#   Chat: :max-tokens-field :supports-developer-role :supports-store
#     :supports-usage-in-streaming :supports-strict-mode :thinking-format
#     :reasoning-disable-mode :reasoning-effort-map :supports-reasoning-effort
#     :omit-reasoning-effort :supports-reasoning-params :reasoning-content-field
#     :requires-reasoning-content-for-tool-calls :requires-reasoning-content-for-all-assistant-turns
#     :requires-tool-result-name :requires-mistral-tool-ids :uses-openai-tool-call-id-limit
#     :supports-sampling-params :zai-preserved-thinking :thinking-keep
#     :qwen-template-reasoning-effort :qwen-preserve-thinking :cache-control-format
#     :requires-assistant-after-tool-result
#   Responses: :supports-developer-role :reasoning-effort-map :reasoning-disable-mode
#     :supports-reasoning-effort :omit-reasoning-effort :include-encrypted-reasoning
#     :supports-reasoning-summary :store-responses :supports-sampling-params :reasoning-summary-default
#   Anthropic: :disable-adaptive-thinking :requires-thinking-enabled
#     :supports-eager-tool-input-streaming :supports-sampling-params
#     :supports-between-tools-thinking :disabled-thinking
#     OAuth (Claude Code's beta profile and cache TTL): :supports-context-management
#     :supports-per-message-effort :supports-mid-conversation-tool-changes
#     :supports-turn-scoped-system :supports-thinking-binding-controls :supports-long-cache-retention
#   Gemini: :supports-function-part-id :multimodal-function-response
#     :requires-skip-thought-signature :requires-skip-thought-signature-on-first-function-call
# A model's :compat, else its provider's, reaches the protocol as the request's :compat.

# Model metadata a provider declares per model id. Protocols read it from the
# request's :model-info; a model without an entry gets {} and each protocol's
# conservative default.
(def model-fields
  [[:reasoning boolean? false]          # the model thinks
   [:context |(and (int? $) (pos? $)) false]      # context window, tokens
   [:max-output |(and (int? $) (pos? $)) false]   # largest output, tokens
   # $ per million tokens: [input output cache-read cache-write]
   [:cost |(and (indexed? $) (= 4 (length $)) (all |(and (number? $) (>= $ 0)) $)) false]
   [:adaptive-thinking boolean? false]  # Anthropic: thinks by effort, not by budget
   [:always-thinking boolean? false]    # Anthropic: thinks every turn, rejects sampling
   [:developer-role boolean? false]     # Chat: false when the model refuses that role
   # Reasoning models asked not to think (Rust's thinking level off): the effort sent,
   # "none" when absent; false sends none (Responses, e.g. gpt-5).
   [:thinking-off |(or (string? $) (= false $)) false]
   # Chat thinking dialect (Rust ThinkingFormat), detected from the provider when absent.
   [:thinking-format |(has-value? [:openai :deepseek :zai] $) false]
   [:reasoning-content boolean? false]  # Chat: assistant turns must carry reasoning_content
   # From OMP's catalog (agent/catalog.janet):
   [:name string? false]
   [:input |(and (indexed? $) (all keyword? $)) false]   # [:text :image]
   [:thinking dictionary? false]        # thinking ladder (agent/model.janet model-efforts)
   [:compat dictionary? false]          # compat flags (the vocabulary above)
   [:protocol keyword? false]           # a model served on another lane of its provider
   [:endpoint string? false]
   [:wire-id model-id? false]           # the id sent when it differs from the catalog id
   # Hosted web search (agent/web-search.janet): the grounding ("anthropic", "openai")
   # and the cheaper model of the same provider OMP swaps in for it.
   [:web-search string? false]
   [:web-search-model string? false]])

(defn- models? [x]
  (assert (dictionary? x) "models must map model ids to metadata")
  (eachp [id info] x
    (assert (string? id) "model ids are strings")
    (contract-decode model-fields info))
  true)

(def provider-fields
  [[:id keyword? true] [:protocol keyword? true] [:endpoint string? true]
   [:credential string? false]     # credential reference resolved natively
   [:auth auth? false] [:headers dictionary? false]
   [:models models? false]         # model id -> metadata (model-fields)
   [:compat dictionary? false]     # compat flags of models without their own
   [:env |(and (indexed? $) (all string? $)) false] # catalog: its key variables, in order
   [:default string? false]        # catalog: the provider's default model
   # Protocol options: the provider speaks a dialect of its protocol (Responses {:codex true}).
   [:options dictionary? false]
   # (fn [http-request model-request] http-request); the shaped request may name its body's
   # encoder, :encode (fn [body] bytes), json-encode by default.
   [:shape function? false]])

(defn new-provider-registry [] @{:protocols @{} :providers @{} :models @{}})

(defn define-protocol [registry id declaration]
  (assert (keyword? id))
  (def protocols (registry :protocols))
  (assert (nil? (get protocols id)) "duplicate protocol")
  (def protocol (contract-decode protocol-fields declaration))
  (assert (= (nil? (protocol :models-path)) (nil? (protocol :parse-models)))
          "model discovery needs both :models-path and :parse-models")
  (put protocols id protocol)
  id)

(defn define-provider [registry declaration]
  (def cell (contract-decode provider-fields declaration))
  (def id (cell :id))
  (assert (get (registry :protocols) (cell :protocol)) "unknown protocol")
  (assert (nil? (get (registry :providers) id)) "duplicate provider")
  (put (registry :providers) id cell)
  (put (registry :models) id @{})
  (merge-into ((registry :models) id) (or (cell :models) {}))
  id)

# Adds or replaces model metadata of a defined provider.
(defn define-models [registry id models]
  (assert (get (registry :providers) id) (string "unknown provider " id))
  (models? models)
  (merge-into ((registry :models) id) models)
  id)

(defn provider-model [registry id model] (get-in registry [:models id model]))

# Rust's request default (REQUEST_MAX_TOKENS_CAP): the catalog max output, capped.
(def- default-output-cap 32000)

# Cost of a usage in $ from the model's per-million prices (Rust calculate_cost).
(defn usage-cost [info u]
  (when-let [[input output read write] (get info :cost)]
    (defn part [price tokens] (* (/ price 1e6) tokens))
    (def cost @{:input (part input (u :input)) :output (part output (u :output))
                :cache-read (part read (u :cache-read)) :cache-write (part write (u :cache-write))})
    (put cost :total (+ (cost :input) (cost :output) (cost :cache-read) (cost :cache-write)))))

(defn- provider-and-protocol [registry id]
  (def cell (get (registry :providers) id))
  (assert cell (string "unknown provider " id))
  [cell (get (registry :protocols) (cell :protocol))])

(defn- http-request [cell protocol method path body &opt endpoint]
  (def headers @{"accept" (if body "text/event-stream" "application/json")})
  (when body (put headers "content-type" "application/json"))
  (merge-into headers (or (cell :headers) {}))
  @{:method method :url (string (or endpoint (cell :endpoint)) path) :headers headers
    :credential (cell :credential) :auth (or (cell :auth) (protocol :auth))
    :body body})

# The id sent for a model at a thinking level (OMP resolveWireModelId): a catalog
# effort route (off = no thinking), else the model's wire id, else the id itself.
(defn- wire-model-id [info model level]
  (def routing (get-in info [:thinking :routing]))
  (or (and routing (get routing (if (and level (not= level :off)) level :off)))
      (info :wire-id) model))

# Transport-ready streaming request for a validated model request.
(defn provider-request [registry id input]
  (assert (model-id? (get input :model)) "invalid model id")
  (def [cell base-protocol] (provider-and-protocol registry id))
  (def request (model-request input))
  (def info (or (provider-model registry id (request :model)) {}))
  # A model on another lane of its provider (OMP rows of one provider on several apis).
  (def protocol (if (info :protocol) (get-in registry [:protocols (info :protocol)]) base-protocol))
  (assert protocol (string "unknown protocol " (info :protocol)))
  (def endpoint (or (info :endpoint) (cell :endpoint)))
  (put request :model-info info)
  (put request :compat (or (info :compat) (cell :compat)))
  (put request :reasoning (clamp-thinking info (request :reasoning)))
  (put request :model (wire-model-id info (request :model) (request :reasoning)))
  # Protocols adapt to the provider as Rust's compat detection does (by id or endpoint).
  (put request :provider id)
  (put request :endpoint endpoint)
  (put request :options (cell :options))
  # The credential the request goes with (its facts: credential-info) and the provider's
  # configured headers, for a dialect that derives headers from them (Codex).
  (put request :credential (cell :credential))
  (put request :configured-headers (cell :headers))
  (when (and (nil? (request :max-tokens)) (info :max-output))
    (put request :max-tokens (min (info :max-output) default-output-cap)))
  (def wire ((protocol :request) request))
  (def http (http-request cell protocol "POST" (wire :path) (wire :body) endpoint))
  (merge-into (http :headers) (or (wire :headers) {}))
  (def shaped (if (cell :shape) ((cell :shape) http request) http))
  (def encode (or (shaped :encode) json-encode))
  (put shaped :encode nil)
  (put shaped :body (encode (shaped :body))))

(defn provider-stream [registry id]
  (def [_ protocol] (provider-and-protocol registry id))
  (new-stream (protocol :decode)))

(defn provider-models-request [registry id]
  (def [cell protocol] (provider-and-protocol registry id))
  (assert (protocol :models-path) "protocol has no model discovery")
  (http-request cell protocol "GET" (protocol :models-path) nil))

(defn provider-models [registry id body]
  (def [_ protocol] (provider-and-protocol registry id))
  ((protocol :parse-models) (json-decode body)))
