# Model catalog: metadata reaches protocols as :model-info, limits shape max tokens,
# prices give each usage a cost (Rust calculate_cost) and turns sum it.
(def registry (standard-registry))

# Every catalog provider is a standard cell and every entry satisfies the contract.
(eachp [id models] model-catalog
  (assert (get-in registry [:providers id]) (string "catalog names unknown provider " id))
  (eachp [model info] models (contract-decode model-fields info)))

(defn body-for [id input]
  (json-decode ((provider-request registry id input) :body)))
(def hello [{:role :user :content [{:type :text :text "hi"}]}])

# Responses: reasoning models take the developer role whether or not this request
# reasons; the catalog's max output, capped at 32k, is the default output budget.
(def gpt5 (body-for :openai {:model "gpt-5" :system "s" :messages hello}))
(assert (= "developer" (get-in gpt5 [:input 0 :role])))
(assert (= 32000 (gpt5 :max_output_tokens)))
(def gpt4o (body-for :openai {:model "gpt-4o" :system "s" :reasoning :low :messages hello}))
(assert (= "system" (get-in gpt4o [:input 0 :role])) "a known non-reasoning model")
(assert (= 16384 (gpt4o :max_output_tokens)))
(def explicit (body-for :openai {:model "gpt-4o" :max-tokens 99 :messages hello}))
(assert (= 99 (explicit :max_output_tokens)) "an explicit budget passes through")
# Unknown models keep the request-driven defaults.
(def unknown (body-for :openai {:model "gpt-new" :system "s" :messages hello}))
(assert (= "system" (get-in unknown [:input 0 :role])))
(assert (nil? (unknown :max_output_tokens)))
(def unknown-reasoning (body-for :openai {:model "gpt-new" :system "s" :reasoning :low :messages hello}))
(assert (= "developer" (get-in unknown-reasoning [:input 0 :role])))

# Chat: developer role for reasoning models on standard endpoints only.
(assert (= "developer" (get-in (body-for :openrouter {:model "openai/gpt-5.5" :system "s" :messages hello})
                               [:messages 0 :role])))
(assert (= "system" (get-in (body-for :openrouter {:model "x/unknown" :system "s" :messages hello})
                            [:messages 0 :role])))
(assert (= "system" (get-in (body-for :together {:model "zai-org/GLM-5.3" :system "s" :messages hello})
                            [:messages 0 :role])) "the model refuses the developer role")
(def deepseek (body-for :deepseek {:model "deepseek-v4-flash" :system "s" :messages hello}))
(assert (= "system" (get-in deepseek [:messages 0 :role])) "a non-standard endpoint")
(assert (nil? (deepseek :store)))
(assert (= 32000 (deepseek :max_completion_tokens)))
(assert (= 32000 ((body-for :prime-inference {:model "openai/gpt-5.5" :messages hello}) :max_tokens)))

# Gemini: the catalog limit becomes maxOutputTokens.
(assert (= 32000 (get-in (body-for :google {:model "gemini-2.5-pro" :messages hello})
                         [:generationConfig :maxOutputTokens])))

# Cost mirrors Rust's calculate_cost test.
(def cost (usage-cost {:cost [10 50 1 12.5]}
                      {:usage (usage :input 1000000 :output 100000 :cache-read 10000 :cache-write 20000)}))
(defn near [a b] (< (math/abs (- a b)) 1e-9))
(assert (near 10 (cost :input)))
(assert (near 5 (cost :output)))
(assert (near 0.01 (cost :cache-read)))
(assert (near 0.25 (cost :cache-write)))
(assert (near 15.26 (cost :total)))
(assert (nil? (usage-cost {} {:usage (usage :input 5)})) "no prices, no cost")
(assert (nil? (usage-cost nil {:usage (usage :input 5)})))

# Calls price the usage they report; unknown models report none.
(def fixture (read-fixture "openai-chat-reasoning.sse"))
(defn replay [http on-chunk] (on-chunk 200 fixture) {:status 200})
(define-models registry :openrouter {"priced" {:cost [1 2 0.5 0]}})
(def priced (provider-call registry :openrouter {:model "priced" :messages hello} :transport replay))
(assert (near (+ (* 43 1e-6) (* 44 2e-6)) (get-in priced [:usage :cost :total])))
(assert (= 43 (get-in priced [:usage :input])))
(def unpriced (provider-call registry :openrouter {:model "nope" :messages hello} :transport replay))
(assert (nil? (get-in unpriced [:usage :cost])))

# Extensions are validated; models of unknown providers are refused.
(assert (fails? |(define-models registry :openrouter {"bad" {:cost [1 2]}})))
(assert (fails? |(define-models registry :openrouter {"bad" {:speed 3}})))
(assert (fails? |(define-models registry :nowhere {"m" {}})))

# A turn sums its steps' costs.
(def replies
  [{:role :assistant :stop :tool-use :usage (merge (usage :input 10) {:cost @{:input 1 :output 0 :cache-read 0 :cache-write 0 :total 1}})
    :content [{:type :tool-call :id "c" :name "nothing" :arguments {}}]}
   {:role :assistant :stop :stop :usage (merge (usage :input 5) {:cost @{:input 0.5 :output 0 :cache-read 0 :cache-write 0 :total 0.5}})
    :content [{:type :text :text "done"}]}])
(var step -1)
(def agent @{:context (new-context) :model "m" :budget 4 :tools @{}
             :call (fn [_ _] (replies (++ step)))})
(def outcome (agent-turn agent "go"))
(assert (= :complete (outcome :status)))
(assert (= 15 (get-in outcome [:usage :input])))
(assert (near 1.5 (get-in outcome [:usage :cost :total])))
(assert (near 1.5 (get-in outcome [:usage :cost :input])))

(print "Model catalog fixtures passed")
