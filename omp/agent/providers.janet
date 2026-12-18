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
   [:parse-models function? false]]) # (fn [payload] [{:id :name?}])

# Model metadata a provider cell declares per model id. Protocols read it from the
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
   [:reasoning-content boolean? false]]) # Chat: assistant turns must carry reasoning_content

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

# Rust's request default (REQUEST_MAX_TOKENS_CAP): the catalog max output, capped.
(def- default-output-cap 32000)

# Cost of a usage in $ from the model's per-million prices (Rust calculate_cost).
(defn usage-cost [info u]
  (when-let [[input output read write] (get info :cost)]
    (defn part [price tokens] (* (/ price 1e6) tokens))
    (def cost @{:input (part input (u :input)) :output (part output (u :output))
                :cache-read (part read (u :cache-read)) :cache-write (part write (u :cache-write))})
    (put cost :total (+ (cost :input) (cost :output) (cost :cache-read) (cost :cache-write)))))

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
# model-chosen name cannot steer an authenticated request to another path.
(def- model-id-peg
  (peg/compile ~(* (range "az" "AZ" "09") (any (+ (range "az" "AZ" "09") (set "._:/@+-"))) -1)))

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
  (put request :endpoint (cell :endpoint))
  (when (and (nil? (request :max-tokens)) (info :max-output))
    (put request :max-tokens (min (info :max-output) default-output-cap)))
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
