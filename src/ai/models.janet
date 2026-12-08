# The model catalog and how a session reaches a model's provider.
#
# A catalog entry is data; prices are dollars per million tokens. A session
# resolves its provider's endpoint and key from its own scope's environment
# (ANTHROPIC_API_KEY, OPENAI_API_KEY, ...), never the process's.

(import ../types :as types)
(import ../std/json :as json)
(import ../std/http :as http)

(json/defschema model-spec
  {:id :string :provider [:enum :anthropic :openai :faux] :context :integer
   :max-output :integer :input-price :number :output-price :number})

(def catalog
  "Built-in models. Settings can add more with `register`."
  @[(model-spec! {:id "claude-opus-5-5" :provider :anthropic :context 200000 :max-output 32000
                  :input-price 15 :output-price 75})
    (model-spec! {:id "claude-sonnet-5-5" :provider :anthropic :context 200000 :max-output 64000
                  :input-price 3 :output-price 15})
    (model-spec! {:id "claude-haiku-5-5" :provider :anthropic :context 200000 :max-output 8192
                  :input-price 1 :output-price 5})
    (model-spec! {:id "gpt-4.1" :provider :openai :context 1000000 :max-output 32768
                  :input-price 2 :output-price 8})
    (model-spec! {:id "faux" :provider :faux :context 100000 :max-output 4096
                  :input-price 0 :output-price 0})])

(defn register
  "Add a model to the catalog (validated)."
  [entry]
  (array/push catalog (model-spec! entry))
  entry)

(defn find-model
  "A catalog entry by id; raises naming the id when unknown."
  [id]
  (or (find |(= ($ :id) id) catalog) (errorf "models: unknown model %s" id)))

(def- provider-env
  {:anthropic {:key "ANTHROPIC_API_KEY" :base "ANTHROPIC_BASE_URL" :default-base "https://api.anthropic.com"}
   :openai {:key "OPENAI_API_KEY" :base "OPENAI_BASE_URL" :default-base "https://api.openai.com"}})

(defn target
  ```How a scope reaches `model-id`: {:model entry :base url :key key :env env}.
  The :faux provider needs no key.```
  [scope model-id]
  (def m (find-model model-id))
  (def pe (provider-env (m :provider)))
  (if pe
    (let [key (types/scope-getenv scope (pe :key))]
      (unless key (errorf "models: %s needs %s in the session environment" model-id (pe :key)))
      {:model m :key key :env (scope :env)
       :base (types/scope-getenv scope (pe :base) (pe :default-base))})
    {:model m :env (scope :env)}))

(defn cost
  "Dollar cost of a usage record {:input n :output n} on a model."
  [m usage]
  (/ (+ (* (get usage :input 0) (m :input-price)) (* (get usage :output 0) (m :output-price))) 1e6))

(defn refresh
  ```Fetch a catalog (a JSON array of model entries) from `url` and add or
  update its models. Returns how many it holds. Runs off every user-facing
  path: callers start it on a background fiber.```
  [url &opt env]
  (def r (http/request "GET" url {:timeout 15 :proxy (http/proxy-for env (http/parse-url url))}))
  (unless (= 200 (r :status)) (errorf "models: %s answered %d" url (r :status)))
  (def entries (map |(model-spec! (merge $ {:provider (keyword (get $ :provider ""))}))
                    (json/decode (r :body))))
  (each e entries
    (if-let [i (find-index |(= ($ :id) (e :id)) catalog)]
      (put catalog i e)
      (array/push catalog e)))
  (length entries))
