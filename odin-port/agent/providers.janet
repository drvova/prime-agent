# Shared protocol registry. Transport is injected; no network or secrets here.
(def protocol-fields [[:request function? true] [:event function? true]])
(def provider-fields [[:id keyword? true] [:protocol keyword? true]
                      [:endpoint string? true] [:credential string? true]
                      [:shape function? false]])
(defn new-provider-registry [] @{:protocols @{} :providers @{}})
(defn define-protocol [registry id declaration]
  (assert (keyword? id))
  (def protocols (registry :protocols))
  (assert (nil? (get protocols id)) "duplicate protocol")
  (put protocols id (contract-decode protocol-fields declaration))
  id)
(defn define-provider [registry declaration]
  (def cell (contract-decode provider-fields declaration))
  (def id (cell :id))
  (assert (get (registry :protocols) (cell :protocol)) "unknown protocol")
  (assert (nil? (get (registry :providers) id)) "duplicate provider")
  (put (registry :providers) id cell)
  id)
(defn provider-request [registry id model messages]
  (def cell (get (registry :providers) id))
  (assert cell "unknown provider")
  (def protocol (get (registry :protocols) (cell :protocol)))
  (def request ((protocol :request) model messages))
  (def shape (get cell :shape))
  {:endpoint (cell :endpoint) :credential (cell :credential)
   :request (if shape (shape request) request)})
(defn provider-event [registry id payload]
  (def cell (get (registry :providers) id))
  (assert cell "unknown provider")
  (def protocol (get (registry :protocols) (cell :protocol)))
  ((protocol :event) payload))
