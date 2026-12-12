# Ported from pa-core session_engine/image_budget/tests.rs: the request's
# image budget.
(use ./harness)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/engine/image-budget :as image-budget)
(import ../src/compaction :as compaction)
(import ../src/attach :as attach)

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

(deftest each-api-family-has-its-own-image-formula
  # The same 1000 x 1000 image costs what each provider's documentation says.
  (is= [1334 (+ 85 (* 170 4)) (* 258 4) image-budget/unsized-image-tokens]
       (tuple/slice (map |(image-budget/image-tokens $ 1000 1000)
            ["anthropic-messages" "openai-responses" "google-generative-ai" "openai-completions"]))))

(deftest an-image-adds-the-providers-tokens-to-the-estimate
  # A 1000 x 1000 PNG (its header is what sizes it): flat without a request,
  # by the provider's formula for one, its placeholder when the request leaves it out.
  (def png (attach/base64 (string "\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR\0\0\x03\xe8\0\0\x03\xe8\x08\x02\0\0\0")))
  (def messages [{:role :user :text "" :images [{:data png :mime "image/png"}]}])
  (is= [1200 1334 (math/ceil (/ (length "[image omitted from this request: among the oldest past this model's budget of 0 images; it is still in the transcript]") 4))]
       [(compaction/estimate-tokens messages)
        (compaction/estimate-tokens messages nil :request {:api "anthropic-messages"})
        (compaction/estimate-tokens messages nil :request {:api "anthropic-messages" :max-in-context 0})])
  # A JPEG's frame header past its first KiB (after 4 KiB of metadata) sizes it too.
  (def jpeg (attach/base64 (string "\xff\xd8\xff\xe1\x10\x02" (string/repeat "\0" 4096)
                                   "\xff\xc0\x00\x11\x08\x03\xe8\x03\xe8\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01\xff\xd9")))
  (is= 1334 (compaction/estimate-tokens [{:role :user :text "" :images [{:data jpeg :mime "image/jpeg"}]}] nil
                                        :request {:api "anthropic-messages"})))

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

(report)
