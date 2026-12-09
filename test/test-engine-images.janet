# Ported from pa-core session_engine/image_budget/tests.rs: the request's
# image budget.
(use ./harness)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/engine/image-budget :as image-budget)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-images-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(defn screenshot [n] {:role :tool :id (string "call-" n) :text "" :images [{:data (string "aW1hZ2Ug" n) :mime "image/png"}]})

(deftest the-request-keeps-the-newest-images-and-the-transcript-keeps-all
  (def history (map screenshot (range 5)))
  (def placeholder "[image omitted from this request: among the oldest past this model's budget of 3 images; it is still in the transcript]")
  (def omitted |(merge (screenshot $) {:images @[] :text placeholder}))
  (is= [@[(omitted 0) (omitted 1) (screenshot 2) (screenshot 3) (screenshot 4)] 2 (map screenshot (range 5))]
       [;(image-budget/view history "anthropic-messages" 3) history]))

(deftest each-provider-applies-its-own-image-count
  (defn sent [api] (count |(= $ :sent) (image-budget/plan (image-budget/limits api) (array/new-filled 25 1000))))
  (is= [25 19] [(sent "anthropic-messages") (sent "bedrock-converse-stream")]))

(deftest the-engine-sends-the-budgeted-view
  (def last-request @{:text "seen"})
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp) :images-max-in-context 1
                              :script @[last-request]}))
  (defer (agent/close-session s)
    (array/push (s :messages) (screenshot 0) (screenshot 1))
    (agent/run-turn s "what changed?")
    (is= [@[] [{:data "aW1hZ2Ug1" :mime "image/png"}] 2]
         [(get-in last-request [:seen 0 :images]) (get-in last-request [:seen 1 :images])
          (length (filter |(not (empty? (get $ :images []))) (s :messages)))])))
