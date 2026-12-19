# Shared protocol registry. A protocol implements one wire dialect; a provider cell
# names an endpoint, a credential reference and the narrowest overrides it needs.
# Janet never holds secrets: requests carry a credential reference and the auth
# header shape, and the native transport injects the secret.

(def auth-fields [[:header string? true] [:prefix string? true]])
(defn- auth? [x] (contract-decode auth-fields x) true)

(def protocol-fields
  [[:request function? true]       # (fn [model-request] {:path :body :headers?})
   [:decode function? true]        # (fn [state payload sse-event-name] [events])
   [:auth auth? true]
   [:models-path string? false]    # GET path for model discovery
   [:parse-models function? false] # (fn [payload] [{:id :name?}])
   # (fn [id request source-message] id): tool-call ids as this dialect accepts them,
   # applied only to messages from another source (replay-messages, agent/model.janet).
   [:normalize-id function? false]])

# Model metadata a provider cell declares per model id. Protocols read it from the
# request's :model-info; a model without an entry gets {} and each protocol's
# conservative default.
(defn- thinking-levels? [x]
  (and (dictionary? x)
       (all |(has-value? thinking-ladder $) (keys x))
       (all |(or (string? $) (= false $)) (values x))))

(def model-fields
  [[:reasoning boolean? false]          # the model thinks
   [:context |(and (int? $) (pos? $)) false]      # context window, tokens
   [:max-output |(and (int? $) (pos? $)) false]   # largest output, tokens
   # the user configured :max-output (models.json maxTokens): requested whole, not capped
   [:max-tokens-explicit boolean? false]
   # $ per million tokens: [input output cache-read cache-write]
   [:cost |(and (indexed? $) (= 4 (length $)) (all |(and (number? $) (>= $ 0)) $)) false]
   [:adaptive-thinking boolean? false]  # Anthropic: thinks by effort, not by budget
   [:always-thinking boolean? false]    # Anthropic: thinks every turn, rejects sampling
   [:developer-role boolean? false]     # Chat: false when the model refuses that role
   # Rust's thinkingLevelMap: thinking level -> the value a protocol sends for it, false
   # where the model does not support the level (Rust null). Without a value a level is
   # sent under its own name; :xhigh and :max are supported only when mapped. :off is
   # what a Responses model asked not to think gets ("none" when absent, nothing when false).
   [:thinking-levels thinking-levels? false]
   # Chat thinking dialect (Rust ThinkingFormat), detected from the provider when absent.
   [:thinking-format |(has-value? [:openai :openrouter :deepseek :zai :qwen :qwen-chat-template] $) false]
   [:reasoning-content boolean? false]   # Chat: assistant turns must carry reasoning_content
   [:reasoning-effort boolean? false]])  # Chat: false when the model takes no effort (Rust supportsReasoningEffort)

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
   [:shape function? false]])      # (fn [http-request model-request] http-request)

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

# The value a model's :thinking-levels names for level, or nil.
(defn thinking-value [info level]
  (def value (get-in info [:thinking-levels level]))
  (when (string? value) value))

# Rust get_supported_thinking_levels and clamp_thinking_level: a model without a thinking
# surface supports only :off; otherwise every level its map does not set to false, :xhigh
# and :max only when mapped. A requested level becomes the nearest supported one, higher
# first; nil stands for :off. A model outside the catalog thinks when asked to.
(defn- supported-levels [info]
  (def levels (or (info :thinking-levels) {}))
  (if (or (get info :reasoning true) (some string? (values levels)))
    (filter |(let [v (levels $)] (if (nil? v) (not (has-value? [:xhigh :max] $)) (string? v)))
            thinking-ladder)
    [:off]))

(defn clamp-thinking [info level]
  (when level
    (def supported (supported-levels info))
    (def at (index-of level thinking-ladder))
    (def found (or (find |(has-value? supported $) (array/slice thinking-ladder at))
                   (find |(has-value? supported $) (reverse (array/slice thinking-ladder 0 at)))))
    (unless (= :off found) found)))

# Rust's request default (REQUEST_MAX_TOKENS_CAP): the catalog max output, capped; a
# configured one (:max-tokens-explicit) is sent whole.
(def- default-output-cap 32000)

# Cost in $ of an assistant message's usage (Rust calculate_cost) from its model's
# per-million prices, adjusted by what the provider reported (the message's :pricing):
#   :cache-write-5m :cache-write-1h  Anthropic cache writes by retention: a Claude model at
#       Anthropic's standard prices (cache write = 1.25 x input) pays 2 x input for 1-hour
#       writes (Rust get_anthropic_cache_write_cost)
#   :cost  the provider's own price (OpenRouter's usage.cost, Chat): it replaces the
#       estimate, apportioned like it, or by tokens for a model without prices
#   :service-tier  OpenAI's flex (0.5 x) and priority (2 x, gpt-5.5 2.5 x) tiers, applied on
#       Responses and on OpenAI's own Chat endpoint (gateways price tiers themselves)
# A model without prices and no reported cost has no cost.
(def- anthropic-write-5m 1.25)
(def- anthropic-write-1h 2)

(defn- anthropic-write-price [input write message pricing]
  (def model (string/ascii-lower (or (message :model) "")))
  (def five (get pricing :cache-write-5m 0))
  (def hour (get pricing :cache-write-1h 0))
  (def expected (* input anthropic-write-5m))
  (if (and (= :anthropic-messages (message :api)) (pos? (+ five hour))
           (or (= :anthropic (message :provider)) (string/has-prefix? "anthropic/" model)
               (string/has-prefix? "claude-" model))
           (<= (math/abs (- write expected)) (* 2.220446049250313e-16 (max 1 write expected))))
    (/ (* input (+ (* five anthropic-write-5m) (* hour anthropic-write-1h))) (+ five hour))
    write))

(defn- tier-multiplier [message tier]
  (cond
    (not (or (= :openai-responses (message :api))
             (and (= :openai-chat (message :api)) (= :openai (message :provider))))) 1
    (= tier "flex") 0.5
    (= tier "priority") (if (= "gpt-5.5" (message :model)) 2.5 2)
    1))

(def- cost-parts [:input :output :cache-read :cache-write])

(defn usage-cost [info message]
  (def u (message :usage))
  (def pricing (or (message :pricing) {}))
  (def reported (pricing :cost))
  (when (or (get info :cost) reported)
    (def [input output read write] (or (get info :cost) [0 0 0 0]))
    (defn part [price tokens] (* (/ price 1e6) tokens))
    (def cost @{:input (part input (u :input)) :output (part output (u :output))
                :cache-read (part read (u :cache-read))
                :cache-write (part (anthropic-write-price input write message pricing) (u :cache-write))})
    (def estimate (sum (map cost cost-parts)))
    (when reported
      (def tokens (sum (map u cost-parts)))
      (each k cost-parts
        (put cost k (cond (pos? estimate) (* (cost k) (/ reported estimate))
                          (pos? tokens) (/ (* reported (u k)) tokens)
                          (cost k)))))
    (def tier (tier-multiplier message (pricing :service-tier)))
    (each k cost-parts (put cost k (* tier (cost k))))
    (put cost :total (if (and reported (= 1 tier)) reported (sum (map cost cost-parts))))))

(defn- provider-cell [registry id]
  (def cell (get (registry :providers) id))
  (assert cell (string "unknown provider " id))
  [cell (get (registry :protocols) (cell :protocol))])

(defn- http-request [cell protocol method path body]
  (def headers @{"accept" (if body "text/event-stream" "application/json")})
  (when body (put headers "content-type" "application/json"))
  (merge-into headers (or (cell :headers) {}))
  @{:method method :url (string (cell :endpoint) path) :headers headers
    :credential (cell :credential) :auth (or (cell :auth) (protocol :auth))
    :body body})

# Transport-ready streaming request for a validated model request.
# Model ids reach URL paths (Gemini) and bodies: catalog-style ids only, so a
# model-chosen name cannot steer an authenticated request to another path. A leading "~"
# names OpenRouter's latest-version aliases (~anthropic/claude-fable-latest).
(def- model-id-peg
  (peg/compile ~(* (? "~") (range "az" "AZ" "09") (any (+ (range "az" "AZ" "09") (set "._:/@+-"))) -1)))

(defn model-id? [x]
  (and (string? x) (<= (length x) 200) (not (string/find ".." x)) (truthy? (peg/match model-id-peg x))))

(defn provider-request [registry id input]
  (assert (model-id? (get input :model)) "invalid model id")
  (def [cell protocol] (provider-cell registry id))
  (def request (model-request input))
  (def info (or (provider-model registry id (request :model)) {}))
  (put request :model-info info)
  # Protocols adapt to the provider as Rust's compat detection does (by id or endpoint).
  (put request :provider id)
  (put request :api (cell :protocol))
  (put request :endpoint (cell :endpoint))
  (put request :messages (replay-messages request (protocol :normalize-id)))
  (put request :reasoning (clamp-thinking info (request :reasoning)))
  (when (and (nil? (request :max-tokens)) (info :max-output))
    (put request :max-tokens (if (info :max-tokens-explicit) (info :max-output) (min (info :max-output) default-output-cap))))
  (def wire ((protocol :request) request))
  (def http (http-request cell protocol "POST" (wire :path) (wire :body)))
  (merge-into (http :headers) (or (wire :headers) {}))
  (def shaped (if (cell :shape) ((cell :shape) http request) http))
  (put shaped :body (json-encode (shaped :body))))

(defn provider-stream [registry id]
  (def [_ protocol] (provider-cell registry id))
  (new-stream (protocol :decode)))

(defn provider-models-request [registry id]
  (def [cell protocol] (provider-cell registry id))
  (assert (protocol :models-path) "protocol has no model discovery")
  (http-request cell protocol "GET" (protocol :models-path) nil))

(defn provider-models [registry id body]
  (def [_ protocol] (provider-cell registry id))
  ((protocol :parse-models) (json-decode body)))
