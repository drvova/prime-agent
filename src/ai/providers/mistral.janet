# Mistral (`mistral-conversations`, pa-ai providers/mistral): chat
# completions at `<base>/v1/chat/completions`, with Mistral's own message
# rules (nine-character alphanumeric tool call ids, thinking as content
# parts, a tool result always named and never empty), its reasoning switch
# (`prompt_mode: "reasoning"`, or `reasoning_effort` on the models that take
# it), the `x-affinity` session header and its error wording.

(import ../turn :as turn)
(import ../../std/json :as json)

(def default-base-url "https://api.mistral.ai")
(def- id-length 9)
(def- max-error-body 4000)

# ------------------------------------------------------------------
# Tool call ids

(defn short-hash
  ```The TS reference's `shortHash` (cyrb53-style, two 32-bit lanes in base
  36): stable short ids derived from longer ones.```
  [input]
  (def mask (int/u64 0xffffffff))
  (defn mul [a b] (band (* a (int/u64 b)) mask))
  (var h1 (int/u64 0xdeadbeef))
  (var h2 (int/u64 0x41c6ce57))
  # UTF-16 code units, as JavaScript reads the string.
  (def units @[])
  (each cp (let [m (peg/match ~(any (+ (/ (capture (* (range "\xC0\xDF") 1)) ,|[$ 2])
                                           (/ (capture (* (range "\xE0\xEF") 2)) ,|[$ 3])
                                           (/ (capture (* (range "\xF0\xF7") 3)) ,|[$ 4])
                                           (/ (capture 1) ,|[$ 1])))
                                 input)]
                 (map (fn [[s n]]
                        (case n
                          1 (s 0)
                          2 (+ (blshift (band (s 0) 0x1f) 6) (band (s 1) 0x3f))
                          3 (+ (blshift (band (s 0) 0x0f) 12) (blshift (band (s 1) 0x3f) 6) (band (s 2) 0x3f))
                          (+ (blshift (band (s 0) 0x07) 18) (blshift (band (s 1) 0x3f) 12)
                             (blshift (band (s 2) 0x3f) 6) (band (s 3) 0x3f))))
                      m))
    (if (> cp 0xffff)
      (let [v (- cp 0x10000)] (array/push units (+ 0xd800 (brshift v 10)) (+ 0xdc00 (band v 0x3ff))))
      (array/push units cp)))
  (each ch units
    (set h1 (mul (bxor h1 (int/u64 ch)) 2654435761))
    (set h2 (mul (bxor h2 (int/u64 ch)) 1597334677)))
  (def a (bxor (mul (bxor h1 (brushift h1 16)) 2246822507) (mul (bxor h2 (brushift h2 13)) 3266489909)))
  (def b (bxor (mul (bxor h2 (brushift h2 16)) 2246822507) (mul (bxor a (brushift a 13)) 3266489909)))
  (defn radix36 [v]
    (def digits "0123456789abcdefghijklmnopqrstuvwxyz")
    (var x (int/to-number v))
    (def out @"")
    (forever
      (buffer/push-byte out (digits (% x 36)))
      (set x (math/floor (/ x 36)))
      (when (zero? x) (break)))
    (string/reverse out))
  (string (radix36 b) (radix36 a)))

(defn derive-call-id
  ```A Mistral tool call id (nine alphanumerics) for `id`: an id already of
  that shape is kept; otherwise a hash of its alphanumerics (of `id` itself
  when it has none), salted by `attempt` after a collision.```
  [id attempt]
  (def normalized (string/join (map string/from-bytes (filter |(or (and (>= $ 48) (<= $ 57)) (and (>= $ 65) (<= $ 90))
                                                                 (and (>= $ 97) (<= $ 122)))
                                                            id))))
  (if (and (zero? attempt) (= id-length (length normalized)))
    normalized
    (let [seed-base (if (empty? normalized) id normalized)
          seed (if (zero? attempt) seed-base (string seed-base ":" attempt))]
      (string/slice (short-hash seed) 0 (min id-length (length (short-hash seed)))))))

(defn- id-normalizer []
  # One id map per request: the same id always maps to the same Mistral
  # id, and two ids never share one.
  (def forward @{})
  (def owners @{})
  (fn [id]
    (or (forward id)
        (do
          (var attempt 0)
          (var candidate (derive-call-id id 0))
          (while (let [owner (owners candidate)] (and owner (not= owner id)))
            (++ attempt)
            (set candidate (derive-call-id id attempt)))
          (put forward id candidate)
          (put owners candidate id)
          candidate))))

# ------------------------------------------------------------------
# The request

(defn- tool-result-text [text has-images supports-images is-error]
  (def prefix (if is-error "[tool error] " ""))
  (def trimmed (string/trim text))
  (cond
    (not (empty? trimmed))
    (string prefix trimmed (if (and has-images (not supports-images)) "\n[tool image omitted: model does not support images]" ""))
    has-images (string prefix (if supports-images "(see attached image)" "(image omitted: model does not support images)"))
    (string prefix "(no tool output)")))

(defn convert-messages
  "Mistral's chat messages for a system prompt and a conversation."
  [system messages model]
  (def vision (turn/vision? model))
  (def normalize (id-normalizer))
  (def out @[])
  (when system (array/push out {:role "system" :content system}))
  (defn image-url [img] {:type "image_url" :image_url (string "data:" (img :mime) ";base64," (img :data))})
  # Images are judged here, not by the shared transform, so a tool result
  # can say its image was left out.
  (each m messages
    (case (m :role)
      :user
      (if (empty? (get m :images []))
        (array/push out {:role "user" :content (get m :text "")})
        (let [content [;(if (empty? (get m :text "")) [] [{:type "text" :text (m :text)}])
                       ;(if vision (map image-url (m :images)) [])]]
          (array/push out (if (empty? content)
                            {:role "user" :content "(image omitted: model does not support images)"}
                            {:role "user" :content content}))))
      :assistant
      (let [m (first (turn/transform-messages [m] model))
            content [;(map |{:type "thinking" :thinking [{:type "text" :text ($ :text)}]}
                           (filter |(not (empty? (string/trim (get $ :text "")))) (get m :thinking [])))
                     ;(if (empty? (string/trim (get m :text ""))) [] [{:type "text" :text (m :text)}])]
            calls (map |{:id (normalize ($ :id)) :type "function" :index 0
                         :function {:name "eval" :arguments (json/encode-string {:code ($ :code)})}}
                       (get m :calls []))]
        (unless (and (empty? content) (empty? calls))
          (array/push out (struct :role "assistant"
                                  :content (unless (empty? content) content)
                                  :tool_calls (unless (empty? calls) calls)))))
      :tool
      (let [images (get m :images [])]
        (array/push out {:role "tool" :tool_call_id (normalize (m :id)) :name "eval"
                         :content [{:type "text" :text (tool-result-text (get m :text "") (not (empty? images)) vision (m :error))}
                                   ;(if vision (map image-url images) [])]}))))
  (tuple/slice out))

(defn- reasoning-effort-model? [id]
  (index-of id ["mistral-small-2603" "mistral-small-latest" "mistral-medium-3.5"]))

(defn build-params
  ```The request body for one turn. A reasoning model asked to think gets
  `reasoning_effort` (the models that take it: "none" where its map says so,
  else "high") or `prompt_mode: "reasoning"`.```
  [model request]
  (def level (turn/clamp-thinking model (request :thinking)))
  (def thinking (and (model :reasoning) (not= level :off)))
  (table/to-struct
    (merge @{:model (model :id) :stream true
             :messages (convert-messages (request :system) (request :messages) model)
             :tools [{:type "function"
                      :function {:name "eval" :description turn/eval-tool-doc :parameters turn/eval-schema :strict false}}]}
           (if-let [t (request :temperature)] {:temperature t} {})
           (if-let [n (request :max-tokens)] {:max_tokens n} {})
           (cond
             (not thinking) {}
             (reasoning-effort-model? (model :id))
             {:reasoning_effort (if (= "none" (get-in model [:thinking-levels level])) "none" "high")}
             {:prompt_mode "reasoning"}))))

(defn error-text
  ```Mistral's error wording after the status: the body, cut at 4000
  characters; an empty body reads as the SDK's own message.```
  [status headers body]
  (def trimmed (string/trim body))
  (if (empty? trimmed)
    (let [content-type (some (fn [[k v]] (when (= (string/ascii-lower k) "content-type") v)) (pairs headers))
          ct (or content-type `""`)]
      (string "Mistral API error (" status "): API error occurred: Status " status
              (if (= ct "application/json") "" (string " Content-Type " (if (string/find " " ct) (string `"` ct `"`) ct)))
              ". Body: \"\""))
    (string "Mistral API error (" status "): "
            (if (> (length trimmed) max-error-body)
              (string (string/slice trimmed 0 max-error-body) "... [truncated " (- (length trimmed) max-error-body) " chars]")
              trimmed))))

# ------------------------------------------------------------------
# The stream

(def- stop-reasons {"length" :length "model_length" :length "tool_calls" :tool-use "error" :error})

(defn parse-stream
  ```Read a Mistral chat completions stream into a turn result. Tool calls
  are keyed by their index; a call that never got a name is dropped. An
  `error` finish raises.```
  [next-event model on-event]
  (def text @"")
  (def thinking @"")
  (def slots @{})
  (def order @[])
  (def usage (turn/new-usage))
  (var stop :stop)
  (while (def ev (next-event))
    (def data (string/trim (ev :data)))
    (unless (or (empty? data) (= data "[DONE]"))
      (def chunk (json/decode data))
      (when-let [u (turn/present (chunk :usage))]
        (when (dictionary? u)
          (put usage :input (get u :prompt_tokens 0))
          (put usage :output (get u :completion_tokens 0))))
      (when-let [choice (first (or (turn/present (chunk :choices)) []))]
        (when-let [r (turn/present (choice :finish_reason))] (set stop (get stop-reasons r :stop)))
        (def delta (or (turn/present (choice :delta)) {}))
        (def content (turn/present (delta :content)))
        (each item (cond (string? content) [content] (indexed? content) content [])
          (cond
            (string? item) (do (buffer/push text item) (on-event {:type :text :delta item}))
            (= (get item :type) "thinking")
            (let [t (string/join (keep |(turn/present ($ :text)) (or (turn/present (item :thinking)) [])))]
              (unless (empty? t) (buffer/push thinking t) (on-event {:type :thinking :delta t})))
            (= (get item :type) "text")
            (let [t (or (turn/present (item :text)) "")] (buffer/push text t) (on-event {:type :text :delta t}))))
        (each tc (or (turn/present (delta :tool_calls)) [])
          (def index (max 0 (or (turn/present (tc :index)) 0)))
          (def slot (or (slots index)
                        (let [s @{:id (derive-call-id (string "toolcall:" index) 0) :name nil :args @""}]
                          (put slots index s)
                          (array/push order index)
                          s)))
          (when-let [id (turn/present (tc :id))] (unless (or (empty? id) (= id "null")) (put slot :id id)))
          (when-let [name (turn/present (get-in tc [:function :name]))] (unless (empty? name) (put slot :name name)))
          (def args (turn/present (get-in tc [:function :arguments])))
          (buffer/push (slot :args) (cond (nil? args) "" (string? args) args (json/encode-string args)))))))
  (def calls (seq [i :in order
                   :let [s (slots i)]
                   :when (s :name)]
               (def input (try (json/decode (string (s :args))) ([_] {})))
               {:id (s :id) :code (get (if (dictionary? input) input {}) :code "")}))
  (each c calls (on-event {:type :call :id (c :id) :code (c :code)}))
  (when (= stop :error) (error "provider: Mistral stopped the response with an error"))
  (when (and (not (empty? calls)) (= stop :stop)) (set stop :tool-use))
  (def u (table/to-struct usage))
  {:message (struct :role :assistant :text (string text) :calls (tuple/slice calls)
                    :model (model :id) :api (model :api)
                    :thinking (unless (empty? thinking) [{:text (string thinking)}]))
   :usage u :stop stop :cost (turn/cost model u)})

(defn stream-turn
  "Run one turn against Mistral."
  [target request on-event]
  (def model (target :model))
  (def base (let [b (string/trim (get model :base-url ""))] (if (empty? b) default-base-url (string/trimr b "/"))))
  (turn/stream (merge target {:base base}) "/v1/chat/completions"
               (turn/merge-headers {"Authorization" (string "Bearer " (target :key))} (get model :headers {})
                                   (if-let [s (request :session-id)] {"x-affinity" s} {})
                                   (get request :headers {}))
               (build-params model request) request on-event
               |(parse-stream $0 model $1)
               :error-text error-text))
