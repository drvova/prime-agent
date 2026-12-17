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

(def provider-fields
  [[:id keyword? true] [:protocol keyword? true] [:endpoint string? true]
   [:credential string? false]     # credential reference resolved natively
   [:auth auth? false] [:headers dictionary? false]
   [:shape function? false]])      # (fn [http-request model-request] http-request)

(defn new-provider-registry [] @{:protocols @{} :providers @{}})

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
  id)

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
(defn provider-request [registry id input]
  (def [cell protocol] (provider-cell registry id))
  (def request (model-request input))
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
