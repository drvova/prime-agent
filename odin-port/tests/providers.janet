# Registry fixtures use a toy protocol; real dialects have their own fixture files.
(def registry (new-provider-registry))
(define-protocol registry :toy
  {:request (fn [req] {:path "/toy" :body @{:model (req :model) :n (length (req :messages))}})
   :decode (fn [state payload _] [{:type :text :delta (payload :d)}])
   :auth {:header "authorization" :prefix "Bearer "}})
(define-provider registry {:id :one :protocol :toy
  :endpoint "https://one.invalid/v1" :credential "ONE_KEY"})
(define-provider registry {:id :two :protocol :toy
  :endpoint "https://two.invalid" :credential "TWO_KEY"
  :auth {:header "api-key" :prefix ""} :headers {"x-route" "fast"}
  :shape (fn [http req] (put (http :body) :routing "fast") http)})
(def req {:model "m" :messages [{:role :user :content [{:type :text :text "hello"}]}]})
(def one (provider-request registry :one req))
(def two (provider-request registry :two req))
(assert (= "https://one.invalid/v1/toy" (one :url)))
(assert (= "ONE_KEY" (one :credential)))
(assert (= "authorization" ((one :auth) :header)))
(assert (= "api-key" ((two :auth) :header)))
(assert (= "fast" ((two :headers) "x-route")))
(assert (= "text/event-stream" ((one :headers) "accept")))
(assert (= `{"model":"m","n":1}` (one :body)))
(assert (= `{"model":"m","n":1,"routing":"fast"}` (two :body)))
# Secrets never enter request construction: only the reference is carried.
(assert (not (string/find "ONE_KEY" (one :body))))
(def s (provider-stream registry :two))
(assert (= "hi" ((first (stream-feed s "data: {\"d\":\"hi\"}\n\n")) :delta)))
(assert (fails? |(provider-request registry :one {:model "m" :messages [{:role :robot}]})))
(assert (fails? |(provider-request registry :one {:model "m" :messages [] :extra 1})))
(assert (fails? |(provider-request registry :missing req)))
(assert (fails? |(provider-models-request registry :one)))
(assert (fails? |(define-provider registry {:id :bad :protocol :missing
  :endpoint "https://bad.invalid" :credential "BAD_KEY"})))
(assert (fails? |(define-provider registry {:id :one :protocol :toy
  :endpoint "https://bad.invalid"})))
(assert (fails? |(define-protocol registry :half {:request identity :decode identity
  :auth {:header "a" :prefix ""} :models-path "/models"})))
(assert (fails? |(define-protocol registry :extra {:request identity :decode identity
  :auth {:header "a" :prefix ""} :extra true})))
(assert (= 2 (length (registry :providers))))
# Model ids are catalog-style: a model-chosen name cannot rewrite the request path.
(each bad ["../../admin#" "m?x=1" "a b" "/abs" "" "m#frag" "a/../b"]
  (assert (fails? |(provider-request registry :one (merge req {:model bad}))) bad))
(each good ["gpt-5" "anthropic/claude-opus-4.5" "llama3.1:8b" "models/gemini-2.5-pro" "x@y+z"]
  (provider-request registry :one (merge req {:model good})))
(print "Shared provider registry fixtures passed")
