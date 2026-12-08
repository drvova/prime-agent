# The provider-independent shape of one model turn, shared by every provider.
#
# A conversation is a list of messages:
#   {:role :user :text "..." :images [{:data base64 :mime "image/png"}]}
#   {:role :assistant :text "..." :calls [{:id "..." :code "..."}]
#    :thinking [{:text s :signature s :redacted bool}] :model id :api api}
#   {:role :tool :id "..." :text "..." :images [...] :error bool}
# (:images, :thinking, :model, :api and :error are optional.) The model has
# one tool, `eval`, whose input is Janet code for the kernel. A provider's
# turn emits events ({:type :text :delta s}, {:type :thinking :delta s},
# {:type :call :id :code}) and returns
#   {:message assistant-message :usage usage :stop stop}
# where usage is {:input :output :cache-read :cache-write} (token counts)
# and stop is :stop, :length or :tool-use.

(import ../std/http :as http)
(import ../std/json :as json)

(def eval-tool-doc
  "Run Janet code in this session's persistent kernel. Definitions persist between calls; the result is the last form's value plus anything printed.")

(def eval-schema
  "The JSON Schema of the eval tool's input."
  {:type "object" :properties {:code {:type "string" :description "Janet code to evaluate"}}
   :required ["code"]})

(defn new-usage "A usage record with every count at zero." []
  @{:input 0 :output 0 :cache-read 0 :cache-write 0})

(defn present
  "`v` unless it is nil or JSON null."
  [v]
  (unless (= v :null) v))

(defn post-stream
  ```POST `body` as JSON to the target's base URL plus `path`, asking for an
  event stream. Returns the open response; a non-200 answer raises
  "provider: <url> returned <status>: <body>" (the retry rule reads the status).
  A caller header with the same name (any case) replaces a default.```
  [target path headers body]
  (def url (string (string/trimr (target :base) "/") path))
  (def merged @{})
  (each hs [{"Content-Type" "application/json" "Accept" "text/event-stream"} headers]
    (eachp [k v] hs
      (each old (keys merged) (when (= (string/ascii-lower old) (string/ascii-lower k)) (put merged old nil)))
      (when v (put merged k v))))
  (def res (http/open "POST" url {:headers merged
                                  :body (json/encode-string body)
                                  :proxy (http/proxy-for (target :env) (http/parse-url url))}))
  (unless (= (res :status) 200)
    (def text (http/read-all (res :next-chunk) (* 1024 1024)))
    ((res :close))
    (errorf "provider: %s returned %d: %s" url (res :status) text))
  res)

(defn same-model?
  "Whether an assistant message was written by `model` (same id and API)."
  [m model]
  (and (= (m :model) (model :id)) (= (m :api) (model :api))))

(defn vision?
  "Whether a model takes image input."
  [model]
  (truthy? (index-of "image" (get model :input ["text"]))))

(def- user-image-placeholder "(image omitted: model does not support images)")
(def- tool-image-placeholder "(tool image omitted: model does not support images)")

(defn transform-messages
  ```The conversation as `model` may read it: images go to a placeholder text
  for a model without image input, and another model's thinking becomes
  text (its signature means nothing here; redacted thinking is dropped).```
  [messages model]
  (def vision (vision? model))
  (map (fn [m]
         (case (m :role)
           :assistant
           (if (or (same-model? m model) (empty? (get m :thinking [])))
             m
             (let [visible (filter |(and (not ($ :redacted)) (not (empty? (string/trim (get $ :text "")))))
                                   (m :thinking))
                   text (string/join [;(map |($ :text) visible) ;(if (empty? (get m :text "")) [] [(m :text)])] "\n\n")]
               (merge m {:thinking [] :text text})))
           (if (and (not vision) (not (empty? (get m :images []))))
             (merge m {:images []
                       :text (string (get m :text "") (if (empty? (get m :text "")) "" "\n")
                                     (if (= (m :role) :tool) tool-image-placeholder user-image-placeholder))})
             m)))
       messages))

(defn cost
  ```Dollar cost of a usage record on a model: prices are dollars per million
  tokens. `cache-write-price` overrides the model's cache write price (the
  Anthropic provider's blended five-minute and one-hour rate).```
  [model usage &opt cache-write-price]
  (def parts {:input (* (get model :input-price 0) (get usage :input 0))
              :output (* (get model :output-price 0) (get usage :output 0))
              :cache-read (* (get model :cache-read-price 0) (get usage :cache-read 0))
              :cache-write (* (or cache-write-price (get model :cache-write-price 0)) (get usage :cache-write 0))})
  (def scaled (struct ;(mapcat |[$ (/ (parts $) 1e6)] (keys parts))))
  (table/to-struct (merge scaled {:total (+ ;(values scaled))})))
