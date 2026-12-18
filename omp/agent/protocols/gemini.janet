# Google Gemini generateContent dialect (streamGenerateContent with alt=sse).

# Gemini rejects thought signatures that are not base64 (TYPE_BYTES).
(def- base64-peg (peg/compile ~(* (some (+ :w (set "+/="))) -1)))
(defn- signature-of [block]
  (def s (block :signature))
  (and (string? s) (zero? (% (length s) 4)) (peg/match base64-peg s) s))

(defn- signed [part block]
  (if-let [s (signature-of block)] (merge part {:thoughtSignature s}) part))

(defn- user-part [block]
  (if (= :text (block :type))
    {:text (block :text)}
    {:inlineData {:mimeType (block :mime) :data (block :data)}}))

(defn- model-part [block]
  (case (block :type)
    :text (unless (= "" (string/trim (block :text))) {:text (block :text)})
    :thinking (unless (and (= "" (string/trim (block :text))) (not (signature-of block)))
                (signed {:thought true :text (block :text)} block))
    :tool-call (signed {:functionCall {:name (block :name) :args (block :arguments)}} block)))

# Gemini 2.x and earlier take thinkingBudget and cannot nest images in a function response.
(def- legacy-generation (peg/compile ~(* "gemini-" (set "12") (? (* "." (some :d))) (+ "-" -1))))
(defn- legacy? [model] (truthy? (peg/find legacy-generation (string/ascii-lower model))))

(defn- function-response [message images nested]
  (def text (string/join (seq [b :in (message :content) :when (= :text (b :type))] (b :text)) "\n"))
  (def value (cond (not= "" text) text (empty? images) "" "(see attached image)"))
  (def response @{:name (message :name)
                  :response (if (message :error) {:error value} {:output value})})
  (when (and nested (not (empty? images))) (put response :parts images))
  {:functionResponse response})

# Tool results share one user turn, as Gemini expects all responses to a call batch together.
# Older generations get tool-result images in a following user turn instead.
(defn- gemini-contents [model messages]
  (def nested (not (legacy? model)))
  (def contents @[])
  (each message messages
    (case (message :role)
      :user (unless (empty? (message :content))
              (array/push contents {:role "user" :parts (map user-part (message :content))}))
      :assistant (let [parts (filter truthy? (map model-part (message :content)))]
                   (unless (empty? parts) (array/push contents {:role "model" :parts parts})))
      :tool-result
      (let [images (seq [b :in (message :content) :when (= :image (b :type))] (user-part b))
            part (function-response message images nested)
            previous (last contents)]
        (if (and previous (= "user" (previous :role))
                 (some |($ :functionResponse) (previous :parts)))
          (array/push (previous :parts) part)
          (array/push contents {:role "user" :parts @[part]}))
        (unless (or nested (empty? images))
          (array/push contents {:role "user" :parts [{:text "Tool result image:"} ;images]})))))
  contents)

(def- pro-3 (peg/compile ~(* "gemini-3" (? (* "." (some :d))) "-pro")))
(def- gemma-4 (peg/compile ~(+ "gemma-4" "gemma4")))

(def- thinking-budgets
  [["2.5-pro" {:low 2048 :medium 8192 :high 32768}]
   ["2.5-flash-lite" {:low 2048 :medium 8192 :high 24576}]
   ["2.5-flash" {:low 2048 :medium 8192 :high 24576}]])

(def- thinking-levels
  [[pro-3 {:low "LOW" :medium "HIGH" :high "HIGH"}]
   [gemma-4 {:low "MINIMAL" :medium "HIGH" :high "HIGH"}]
   [nil {:low "LOW" :medium "MEDIUM" :high "HIGH"}]])

(defn- thinking-config [model effort]
  (def id (string/ascii-lower model))
  (if (legacy? model)
    (let [found (find |(string/find ($ 0) id) thinking-budgets)]
      {:includeThoughts true :thinkingBudget (if found (get-in found [1 effort]) -1)})
    (let [found (find |(or (nil? ($ 0)) (peg/find ($ 0) id)) thinking-levels)]
      {:includeThoughts true :thinkingLevel (get-in found [1 effort])})))

(defn- gemini-request [request]
  (def body @{:contents (gemini-contents (request :model) (request :messages))})
  (when (request :system) (put body :systemInstruction {:parts [{:text (request :system)}]}))
  (when (and (request :tools) (not (empty? (request :tools))))
    (put body :tools [{:functionDeclarations
                       (map |{:name ($ :name) :description ($ :description)
                              :parametersJsonSchema ($ :parameters)}
                            (request :tools))}]))
  (def config @{})
  (when (request :max-tokens) (put config :maxOutputTokens (request :max-tokens)))
  (when (request :temperature) (put config :temperature (request :temperature)))
  (when (request :reasoning) (put config :thinkingConfig (thinking-config (request :model) (request :reasoning))))
  (unless (empty? config) (put body :generationConfig config))
  {:path (string "/models/" (request :model) ":streamGenerateContent?alt=sse") :body body})

(defn gemini-usage [raw]
  (def cached (or (raw :cachedContentTokenCount) 0))
  (def thoughts (or (raw :thoughtsTokenCount) 0))
  (usage :input (max 0 (- (or (raw :promptTokenCount) 0) cached))
         :output (+ (or (raw :candidatesTokenCount) 0) thoughts)
         :cache-read cached :reasoning thoughts))

(def- gemini-stop {"STOP" :stop "MAX_TOKENS" :length})
(def- gemini-blocked
  ["BLOCKLIST" "PROHIBITED_CONTENT" "SPII" "SAFETY" "IMAGE_SAFETY" "IMAGE_PROHIBITED_CONTENT"
   "IMAGE_RECITATION" "IMAGE_OTHER" "RECITATION" "FINISH_REASON_UNSPECIFIED" "OTHER"
   "LANGUAGE" "MALFORMED_FUNCTION_CALL" "UNEXPECTED_TOOL_CALL" "NO_IMAGE"])

(defn- stop-event [state reason]
  (def stop (gemini-stop reason))
  (cond
    (and stop (state :tools)) {:type :stop :reason :tool-use}
    stop {:type :stop :reason stop}
    (has-value? gemini-blocked reason)
    {:type :stop :reason :error :message (string "Provider finishReason: " reason)}
    {:type :stop :reason :error :message (string "Unhandled stop reason: " reason)}))

# A signed part keeps its own block so each signature stays with the part it signs.
(defn- text-event [state part]
  (def kind (if (= true (part :thought)) :thinking :text))
  (def signature (nonempty (part :thoughtSignature)))
  (unless (and (not signature) (= kind (state :kind)) (not (state :signed)))
    (put state :blocks (+ 1 (or (state :blocks) 0))))
  (put state :kind kind)
  (put state :signed (truthy? signature))
  (def event @{:type kind :delta (part :text) :block [kind (state :blocks)]})
  (when (and signature (= kind :thinking)) (put event :signature signature))
  event)

# Function calls arrive whole and without ids; ids are unique per response.
(defn- call-event [state chunk part]
  (def call (part :functionCall))
  (put state :tools (+ 1 (or (state :tools) 0)))
  (put state :kind nil)
  @{:type :tool-call :block [:tool (state :tools)]
    :id (or (nonempty (call :id))
            (string (call :name) "_" (or (chunk :responseId) "call") "_" (state :tools)))
    :name (call :name) :delta (json-encode (or (call :args) {}))
    :signature (nonempty (part :thoughtSignature))})

(defn- gemini-decode [state chunk _]
  (def out @[])
  (if (chunk :error)
    (array/push out {:type :error :message (error-message-of (json-encode chunk))})
    (do
      (unless (state :meta)
        (put state :meta true)
        (array/push out {:type :meta :id (chunk :responseId) :model (chunk :modelVersion)}))
      (def candidate (get (chunk :candidates) 0))
      (when candidate
        (each part (or (get-in candidate [:content :parts]) [])
          (when (string? (part :text)) (array/push out (text-event state part)))
          (when (part :functionCall) (array/push out (call-event state chunk part)))))
      (when-let [raw (chunk :usageMetadata)]
        (array/push out {:type :usage :usage (gemini-usage raw)}))
      (when-let [reason (and candidate (candidate :finishReason))]
        (array/push out (stop-event state reason)))
      (when-let [blocked (get-in chunk [:promptFeedback :blockReason])]
        (array/push out {:type :stop :reason :error :message (string "Prompt blocked: " blocked)}))))
  out)

(defn gemini-models [payload]
  (seq [m :in (or (payload :models) [])
        :when (has-value? (or (m :supportedGenerationMethods) []) "generateContent")]
    (def name (m :name))
    {:id (if (string/has-prefix? "models/" name) (string/slice name 7) name)
     :name (m :displayName)}))

(def gemini
  {:request gemini-request :decode gemini-decode
   :auth {:header "x-goog-api-key" :prefix ""}
   :models-path "/models?pageSize=1000" :parse-models gemini-models})
