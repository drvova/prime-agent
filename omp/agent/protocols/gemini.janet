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

# Catalog compat (OMP google-shared.ts): Gemini 3 needs a signature on every function call
# it made, so an unsigned one carries the bypass sentinel; part ids where supported.
(def- skip-signature "skip_thought_signature_validator")

(defn- model-part [block flags first-call]
  (case (block :type)
    :text (unless (= "" (string/trim (block :text))) {:text (block :text)})
    :thinking (unless (and (= "" (string/trim (block :text))) (not (signature-of block)))
                (signed {:thought true :text (block :text)} block))
    :tool-call
    (let [call (merge {:name (block :name) :args (block :arguments)}
                      (if (flags :supports-function-part-id) {:id (block :id)} {}))
          part (signed {:functionCall call} block)]
      (if (and (nil? (part :thoughtSignature))
               (or (flags :requires-skip-thought-signature)
                   (and first-call (flags :requires-skip-thought-signature-on-first-function-call))))
        (merge part {:thoughtSignature skip-signature})
        part))))

# Gemini 2.x and earlier take thinkingBudget and cannot nest images in a function response.
(def- legacy-generation (peg/compile ~(* "gemini-" (set "12") (? (* "." (some :d))) (+ "-" -1))))
(defn- legacy? [model] (truthy? (peg/find legacy-generation (string/ascii-lower model))))

(defn- function-response [message images nested flags]
  (def text (string/join (seq [b :in (message :content) :when (= :text (b :type))] (b :text)) "\n"))
  (def value (cond (not= "" text) text (empty? images) "" "(see attached image)"))
  (def response @{:name (message :name)
                  :response (if (message :error) {:error value} {:output value})})
  (when (and nested (not (empty? images))) (put response :parts images))
  (when (flags :supports-function-part-id) (put response :id (message :id)))
  {:functionResponse response})

# Tool results share one user turn, as Gemini expects all responses to a call batch together.
# Older generations get tool-result images in a following user turn instead (a catalog
# model says which by :multimodal-function-response).
(defn- gemini-contents [model messages flags]
  (def nested (get flags :multimodal-function-response (not (legacy? model))))
  (def contents @[])
  (each message messages
    (case (message :role)
      :user (unless (empty? (message :content))
              (array/push contents {:role "user" :parts (map user-part (message :content))}))
      :assistant (let [calls (seq [b :in (message :content) :when (= :tool-call (b :type))] b)
                       parts (filter truthy? (map |(model-part $ flags (= $ (first calls))) (message :content)))]
                   (unless (empty? parts) (array/push contents {:role "model" :parts parts})))
      :tool-result
      (let [images (seq [b :in (message :content) :when (= :image (b :type))] (user-part b))
            part (function-response message images nested flags)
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
  [["2.5-pro" {:minimal 128 :low 2048 :medium 8192 :high 32768 :xhigh 32768 :max 32768}]
   ["2.5-flash-lite" {:minimal 512 :low 2048 :medium 8192 :high 24576 :xhigh 24576 :max 24576}]
   ["2.5-flash" {:minimal 128 :low 2048 :medium 8192 :high 24576 :xhigh 24576 :max 24576}]])

(def- level-tables
  [[pro-3 {:minimal "LOW" :low "LOW" :medium "HIGH" :high "HIGH" :xhigh "HIGH" :max "HIGH"}]
   [gemma-4 {:minimal "MINIMAL" :low "MINIMAL" :medium "HIGH" :high "HIGH" :xhigh "HIGH" :max "HIGH"}]
   [nil {:minimal "MINIMAL" :low "LOW" :medium "MEDIUM" :high "HIGH" :xhigh "HIGH" :max "HIGH"}]])

(defn- thinking-config [model effort]
  (def id (string/ascii-lower model))
  (if (legacy? model)
    (let [found (find |(string/find ($ 0) id) thinking-budgets)]
      {:includeThoughts true :thinkingBudget (if found (get-in found [1 effort]) -1)})
    (let [found (find |(or (nil? ($ 0)) (peg/find ($ 0) id)) level-tables)]
      {:includeThoughts true :thinkingLevel (get-in found [1 effort])})))

# OMP's Gemini thinking for a catalog ladder (stream.ts google-generative-ai): level
# mode sends thinkingLevel; budget mode the ladder's budget for the effort, else -1
# (dynamic), kept below the output cap. Off sends a zero budget (or MINIMAL) where the
# model may think unasked.
(def- google-budgets {:minimal 1024 :low 4096 :medium 8192 :high 16384 :xhigh 24575 :max 32768})
(def- min-output 1024)

(defn- google-level [effort]
  (case effort :minimal "MINIMAL" :low "LOW" :medium "MEDIUM" :high "HIGH" :max "HIGH" :xhigh "xhigh"))

(defn- catalog-thinking [config request info]
  (def thinking (info :thinking))
  (def level (request :reasoning))
  (def headroom (get-in thinking [:budgets level] (google-budgets level)))
  (defn cap [extra]
    (when-let [m (request :max-tokens)]
      (put config :maxOutputTokens (min (+ m extra) (or (info :max-output) math/inf)))))
  (cond
    (or (nil? level) (= level :off) (not (info :reasoning)))
    (cond
      (and (= :budget (thinking :mode)) (or (not (thinking :requires-effort)) (thinking :suppress-when-off)))
      (put config :thinkingConfig {:thinkingBudget 0})
      (and (= :google-level (thinking :mode)) (thinking :suppress-when-off))
      (put config :thinkingConfig {:thinkingLevel "MINIMAL"}))
    (= :google-level (thinking :mode))
    (do (cap headroom)
      (put config :thinkingConfig {:includeThoughts true :thinkingLevel (google-level level)}))
    (let [wanted (get-in thinking [:budgets level] -1)]
      (cap (if (pos? wanted) wanted headroom))
      (def total (config :maxOutputTokens))
      (def budget (if (and (pos? wanted) total (<= total wanted)) (- total min-output) wanted))
      (if (and (pos? wanted) (<= budget 0))
        (put config :thinkingConfig {:thinkingBudget 0})
        (put config :thinkingConfig {:includeThoughts true :thinkingBudget budget})))))

(defn- gemini-request [request]
  (def info (or (request :model-info) {}))
  (def flags (or (request :compat) {}))
  (def body @{:contents (gemini-contents (request :model) (request :messages) flags)})
  (when (request :system) (put body :systemInstruction {:parts [{:text (request :system)}]}))
  (when (and (request :tools) (not (empty? (request :tools))))
    (put body :tools [{:functionDeclarations
                       (map |{:name ($ :name) :description ($ :description)
                              :parametersJsonSchema ($ :parameters)}
                            (request :tools))}])
    (when (= :none (request :tool-choice)) (put body :toolConfig {:functionCallingConfig {:mode "NONE"}})))
  (def config @{})
  (when (request :max-tokens) (put config :maxOutputTokens (request :max-tokens)))
  (when (request :temperature) (put config :temperature (request :temperature)))
  (cond
    (info :thinking) (catalog-thinking config request info)
    (and (request :reasoning) (not= :off (request :reasoning)))
    (put config :thinkingConfig (thinking-config (request :model) (request :reasoning))))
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
