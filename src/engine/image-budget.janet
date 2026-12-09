# The request's image budget (pa-core session_engine/image_budget, the
# limits of pa-ai image_limits): a long session collects screenshots and
# attached images, and a provider takes only so many in one request. The
# request view keeps the newest images the request can carry and stands a
# one-line placeholder in for each older one, and for one larger than the
# provider's per-image limit. The `images.maxInContext` setting lowers the
# count further. Like the context edits, this changes the request view only:
# the stored transcript keeps every image.
#
# Prompt cache: the view is a function of the history, and the oldest images
# go in steps of a tenth of the limit, so the cache breaks at the oldest kept
# image once per step's worth of new images rather than on every one.

(def- mb 1000000)
(def- mib (* 1024 1024))

(def- anthropic {:max-images 100 :max-image-bytes (* 5 mb) :max-request-image-bytes (* 24 mib)})
(def- openai-compatible {:max-images 20 :max-image-bytes (* 5 mb) :max-request-image-bytes (* 16 mib)})

(def- by-api
  {"anthropic-messages" anthropic
   "bedrock-converse-stream" {:max-images 20 :max-image-bytes 3750000 :max-request-image-bytes (* 20 3750000)}
   "openai-responses" {:max-images 500 :max-image-bytes (* 20 mb) :max-request-image-bytes (* 40 mib)}
   "azure-openai-responses" {:max-images 500 :max-image-bytes (* 20 mb) :max-request-image-bytes (* 40 mib)}
   "openai-codex-responses" {:max-images 500 :max-image-bytes (* 20 mb) :max-request-image-bytes (* 40 mib)}
   "google-generative-ai" {:max-images 3000 :max-image-bytes (* 7 mb) :max-request-image-bytes (* 16 mib)}
   "google-vertex" {:max-images 3000 :max-image-bytes (* 7 mb) :max-request-image-bytes (* 16 mib)}
   "mistral-conversations" {:max-images 8 :max-image-bytes (* 10 mb) :max-request-image-bytes (* 8 10 mb)}})

(defn limits
  "The image limits of a request over `api`, the count lowered to `max-in-context` when given."
  [api &opt max-in-context]
  (def l (get by-api api openai-compatible))
  (if max-in-context (merge l {:max-images (min (l :max-images) max-in-context)}) l))

(defn plan
  "The fate of each image (:sent, :older or :too-large), oldest first, by the length of its base64 data."
  [l sizes]
  (def fates (map |(if (> $ (l :max-image-bytes)) :too-large :sent) sizes))
  (def fitting (count |(= $ :sent) fates))
  (def step (max 1 (div (l :max-images) 10)))
  (var evict (* step (math/ceil (/ (max 0 (- fitting (l :max-images))) step))))
  (for i 0 (length fates)
    (when (zero? evict) (break))
    (when (= (fates i) :sent) (put fates i :older) (-- evict)))
  (var carried 0)
  (loop [i :down-to [(dec (length fates)) 0]]
    (when (= (fates i) :sent)
      (+= carried (sizes i))
      (when (> carried (l :max-request-image-bytes)) (put fates i :older))))
  fates)

(defn- placeholder [l fate]
  (if (= fate :older)
    (string "[image omitted from this request: among the oldest past this model's budget of "
            (l :max-images) " images; it is still in the transcript]")
    "[image omitted from this request: larger than this model takes; it is still in the transcript]"))

(defn view
  ```The request view of `messages` for a request over `api`: each image the
  request does not carry leaves its message, its placeholder joining the
  message's text. Returns [view evicted].```
  [messages api &opt max-in-context]
  (def l (limits api max-in-context))
  (def sizes (seq [m :in messages img :in (get m :images [])] (length (get img :data ""))))
  (def fates (plan l sizes))
  (if (all |(= $ :sent) fates)
    [messages 0]
    (do
      (var at 0)
      [(map (fn [m]
              (def images (get m :images []))
              (if (empty? images)
                m
                (let [kept @[] notes @[]]
                  (each img images
                    (def fate (fates at))
                    (++ at)
                    (if (= fate :sent) (array/push kept img) (array/push notes (placeholder l fate))))
                  (if (empty? notes)
                    m
                    (merge m {:images kept
                              :text (string/join [;(if (empty? (get m :text "")) [] [(m :text)]) ;notes] "\n")})))))
            messages)
       (count |(not= $ :sent) fates)])))
