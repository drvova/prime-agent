# Anthropic Messages dialect (POST /v1/messages, streaming).
# Paths carry the /v1 version: provider cells name the bare host, e.g. "https://api.anthropic.com".

# Output budget for models outside the catalog (provider-request sets the catalog's).
(def- default-max-tokens 32000)
# Rust adjust_max_tokens_for_thinking: xhigh and max think as much as high.
(def- thinking-budget {:minimal 1024 :low 2048 :medium 8192 :high 16384 :xhigh 16384 :max 16384})
(def- min-thinking 1024)
(def- ephemeral {:type "ephemeral"})

(defn- image-block [block]
  {:type "image" :source {:type "base64" :media_type (block :mime) :data (block :data)}})

(defn- user-block [block]
  (case (block :type)
    :text (unless (empty? (string/trim (block :text))) {:type "text" :text (block :text)})
    :image (image-block block)))

(defn- assistant-block [block]
  (def signature (or (block :signature) ""))
  (case (block :type)
    :text (unless (empty? (string/trim (block :text))) {:type "text" :text (block :text)})
    # Claude rejects unsigned thinking, so it is dropped rather than replayed.
    :thinking (cond
                (block :redacted) {:type "redacted_thinking" :data signature}
                (not (empty? (string/trim signature)))
                {:type "thinking" :thinking (block :text) :signature signature})
    :tool-call {:type "tool_use" :id (block :id) :name (block :name) :input (block :arguments)}))

# Tool-call ids from another source, as Rust normalizes them for Anthropic:
# [A-Za-z0-9_-], at most 64 characters.
(defn- anthropic-normalize-id [id _ _] (sanitize-id id 64))

(defn- tool-result-content [blocks]
  (if (all |(= :text ($ :type)) blocks)
    (string/join (map |($ :text) blocks) "\n")
    (let [out (map |(if (= :text ($ :type)) {:type "text" :text ($ :text)} (image-block $)) blocks)]
      (if (some |(= :text ($ :type)) blocks) out
        [{:type "text" :text "(see attached image)"} ;out]))))

# Consecutive tool results share one user message.
(defn- anthropic-messages-of [messages]
  (def out @[])
  (var results nil)
  (each m messages
    (if (= :tool-result (m :role))
      (do
        (unless results
          (set results @[])
          (array/push out {:role "user" :content results}))
        (array/push results {:type "tool_result" :tool_use_id (m :id)
                             :content (tool-result-content (m :content))
                             :is_error (truthy? (m :error))}))
      (let [user (= :user (m :role))
            content (keep (if user user-block assistant-block) (m :content))]
        (set results nil)
        # A lone text block travels as a plain string, as Rust sends text-only prompts.
        (unless (empty? content)
          (array/push out {:role (if user "user" "assistant")
                           :content (if (and user (one? (length content))
                                             (= "text" ((first content) :type)))
                                      ((first content) :text)
                                      content)})))))
  out)

(defn- with-cache [x] (merge x {:cache_control ephemeral}))

# An adaptive model's effort (Rust map_thinking_level_to_effort): the model's
# :thinking-levels value when it names one, else the level (minimal is low).
(defn- adaptive-effort [info level]
  (def mapped (thinking-value info level))
  (cond
    mapped (if (has-value? ["low" "medium" "xhigh" "max"] mapped) mapped "high")
    (= :minimal level) "low"
    (string level)))

# Default short cache retention: one breakpoint on the system prompt (or the last
# tool without one) and one on the last user message.
# Model metadata (:model-info): adaptive models take an effort instead of a thinking
# budget; always-thinking models also reject sampling params and a disabled thinking.
(defn- anthropic-request [request]
  (def model (request :model))
  (def info (or (request :model-info) {}))
  (def adaptive (info :adaptive-thinking))
  (def messages (anthropic-messages-of (request :messages)))
  (def tail (last messages))
  (when (= "user" (get tail :role))
    (def content (tail :content))
    (if (string? content)
      (put messages (dec (length messages))
           {:role "user" :content [(with-cache {:type "text" :text content})]})
      (put content (dec (length content)) (with-cache (last content)))))
  (def body @{:model model :messages messages :stream true
              :max_tokens (or (request :max-tokens) default-max-tokens)})
  (def headers @{"anthropic-version" "2023-06-01" "accept" "application/json"
                 "anthropic-dangerous-direct-browser-access" "true"})
  # Rust always asks for interleaved thinking on models without adaptive thinking.
  (unless adaptive
    (put headers "anthropic-beta" "interleaved-thinking-2025-05-14"))
  (when (request :system)
    (put body :system [(with-cache {:type "text" :text (request :system)})]))
  (when (request :tools)
    (def tools (map |@{:name ($ :name) :description ($ :description) :eager_input_streaming true
                       :input_schema {:type "object"
                                      :properties (get-in $ [:parameters :properties] {})
                                      :required (get-in $ [:parameters :required] [])}}
                    (request :tools)))
    (unless (request :system) (put tools (dec (length tools)) (with-cache (last tools))))
    (put body :tools tools))
  (def reasoning (request :reasoning))
  # The budget folds into max_tokens, capped by the model's max output (Rust
  # adjust_max_tokens_for_thinking); a known non-reasoning model never thinks.
  (cond
    (= false (info :reasoning)) nil
    (and reasoning adaptive)
    (do (put body :thinking {:type "adaptive" :display "summarized"})
      (put body :output_config {:effort (adaptive-effort info reasoning)}))
    reasoning
    (let [wanted (thinking-budget reasoning)
          total (min (+ (body :max_tokens) wanted) (or (info :max-output) math/inf))
          budget (if (<= total wanted) (max min-thinking (- total min-thinking)) wanted)]
      (put body :thinking {:type "enabled" :budget_tokens budget :display "summarized"})
      (put body :max_tokens total))
    (and (info :reasoning) (not (info :always-thinking)))
    (put body :thinking {:type "disabled"}))
  (when (and (request :temperature) (not reasoning) (not (info :always-thinking)))
    (put body :temperature (request :temperature)))
  {:path "/v1/messages" :body body :headers headers})

(def- usage-fields
  {:input_tokens :input :output_tokens :output
   :cache_read_input_tokens :cache-read :cache_creation_input_tokens :cache-write})

(defn- partial-usage [raw]
  (tabseq [[wire field] :pairs usage-fields :when (number? (raw wire))] field (raw wire)))

# Cache writes by retention, which Anthropic prices differently (usage-cost).
(defn- usage-events [raw]
  (def creation (raw :cache_creation))
  [{:type :usage :usage (partial-usage raw)}
   ;(if (dictionary? creation)
      [{:type :pricing :pricing {:cache-write-5m (or (creation :ephemeral_5m_input_tokens) 0)
                                 :cache-write-1h (or (creation :ephemeral_1h_input_tokens) 0)}}]
      [])])

(def- anthropic-stop
  {"end_turn" [:stop] "stop_sequence" [:stop] "pause_turn" [:stop] "max_tokens" [:length]
   "tool_use" [:tool-use] "refusal" [:error "Provider stop_reason: refusal"]
   "sensitive" [:error "Provider stop_reason: sensitive"]})

# The stop reason arrives on message_delta but only counts once message_stop confirms it.
(defn- anthropic-decode [state event name]
  (def out @[])
  (def k (event :index))
  (def start (or (event :content_block) {}))
  (def delta (or (event :delta) {}))
  (if (or (= name "error") (= (event :type) "error"))
    (array/push out {:type :error :message (error-message-of (json-encode event))})
    (case (event :type)
      "message_start"
      (let [message (or (event :message) {})]
        (array/push out {:type :meta :id (message :id) :model (message :model)})
        (when (dictionary? (message :usage))
          (array/concat out (usage-events (message :usage)))))
      "content_block_start"
      (case (start :type)
        "tool_use" (array/push out {:type :tool-call :block k :id (start :id) :name (start :name)})
        "redacted_thinking" (array/push out {:type :thinking :delta "" :signature (start :data)
                                             :redacted true :block k}))
      "content_block_delta"
      (case (delta :type)
        "text_delta" (array/push out {:type :text :delta (delta :text) :block k})
        "thinking_delta" (array/push out {:type :thinking :delta (delta :thinking) :block k})
        "signature_delta" (array/push out {:type :thinking :delta "" :signature (delta :signature)
                                           :block k})
        "input_json_delta" (array/push out {:type :tool-call :block k :delta (delta :partial_json)}))
      "message_delta"
      (do
        (when-let [reason (delta :stop_reason)]
          (put state :stop (get anthropic-stop reason
                                [:error (string "Unhandled stop reason: " reason)])))
        (when (dictionary? (event :usage))
          (array/concat out (usage-events (event :usage)))))
      "message_stop"
      (let [[reason message] (or (state :stop) [:stop])]
        (array/push out {:type :stop :reason reason :message message}))))
  out)

(defn anthropic-models [payload]
  (map |{:id ($ :id) :name ($ :display_name)} (payload :data)))

# The models list pages at 20 by default; one page of 1000 covers the catalog.
(def anthropic-messages
  {:request anthropic-request :decode anthropic-decode :normalize-id anthropic-normalize-id
   :auth {:header "x-api-key" :prefix ""}
   :models-path "/v1/models?limit=1000" :parse-models anthropic-models})
