# Fixture protocol operates on decoded objects, not real network requests.
(def registry (new-provider-registry))
(define-protocol registry :chat
  {:request (fn [model messages] @{:model model :messages messages})
   :event (fn [payload] {:kind :text :text (payload :delta)})})
(define-provider registry {:id :one :protocol :chat
  :endpoint "https://one.invalid" :credential "ONE_KEY"})
(define-provider registry {:id :two :protocol :chat
  :endpoint "https://two.invalid" :credential "TWO_KEY"
  :shape (fn [request] (put request :routing "fast") request)})
(def messages [{:role :user :content "hello"}])
(def one (provider-request registry :one "m" messages))
(def two (provider-request registry :two "m" messages))
(assert (= "ONE_KEY" (one :credential)))
(assert (= messages ((one :request) :messages)))
(assert (nil? (get (one :request) :routing)))
(assert (= "fast" ((two :request) :routing)))
(assert (= (provider-event registry :one {:delta "hi"})
           (provider-event registry :two {:delta "hi"})))
(defn fails? [f] (try (do (f) false) ([err] true)))
(assert (fails? (fn [] (define-provider registry {:id :bad :protocol :missing
  :endpoint "https://bad.invalid" :credential "BAD_KEY"}))))
(assert (fails? (fn [] (define-provider registry {:id :one :protocol :chat
  :endpoint "https://bad.invalid" :credential "BAD_KEY"}))))
(assert (fails? (fn [] (contract-decode provider-fields {:id :bad}))))
(assert (fails? (fn [] (contract-decode protocol-fields
  {:request identity :event identity :extra true}))))
(assert (= 2 (length (registry :providers))))
(print "Shared provider contract fixtures passed")
