# OpenAI Chat Completions dialect, shared by every compatible provider cell.

(defn- chat-user-content [blocks]
  (if (all |(= :text ($ :type)) blocks)
    (text-of blocks)
    (map |(if (= :text ($ :type))
            {:type "text" :text ($ :text)}
            {:type "image_url" :image_url {:url (data-url $)}})
         blocks)))

# Structured reasoning (OpenRouter reasoning_details, including encrypted entries)
# travels in a redacted thinking block whose signature is this envelope, as in Rust.
(def- details-type "openai-completions.reasoning_details.v1")

(defn- replay-details [message]
  (seq [b :in (message :content)
        :when (= :thinking (b :type))
        :let [env (try (json-decode (or (b :signature) "")) ([_] nil))]
        :when (and (dictionary? env) (= details-type (env :type)) (indexed? (env :details)))
        d :in (env :details)]
    d))

# Chat thinking dialects and replay rules, as Rust detects them (openai_completions
# detect_compat): DeepSeek must see reasoning_content on assistant turns; xAI, Z.ai and
# Moonshot take no reasoning effort; model metadata (:thinking-format,
# :reasoning-content, :reasoning-effort) overrides the detection.
(defn- chat-compat [request]
  (def provider (string (or (request :provider) "")))
  (def endpoint (or (request :endpoint) ""))
  (def info (or (request :model-info) {}))
  (defn at [id host] (or (= provider id) (truthy? (string/find host endpoint))))
  (def deepseek (at "deepseek" "deepseek.com"))
  (def zai (at "zai" "api.z.ai"))
  {:provider provider :reasoning (info :reasoning)
   :thinking-format (or (info :thinking-format)
                        (cond deepseek :deepseek zai :zai (at "openrouter" "openrouter.ai") :openrouter :openai))
   :reasoning-effort (get info :reasoning-effort
                          (not (or (at "xai" "api.x.ai") zai (at "moonshotai" "api.moonshot."))))
   :reasoning-content (get info :reasoning-content deepseek)})

# Tool-call ids from another source, as Rust normalizes them for Chat: a Responses
# "call|item" id keeps its call part, sanitized, at most 40 characters; OpenAI takes at
# most 40 characters.
(defn- chat-normalize-id [id request _]
  (cond
    (string/find "|" id) (sanitize-id (first (string/split "|" id)) 40)
    (= :openai (request :provider)) (take-chars id 40)
    id))

# Thinking replays under the field it streamed in (its :signature, as in Rust), or
# reasoning_content where the provider requires it; other thinking is not replayed.
(def- reasoning-fields ["reasoning_content" "reasoning" "reasoning_text"])

(defn- replay-reasoning [out message compat]
  (def blocks (seq [b :in (message :content)
                    :when (and (= :thinking (b :type)) (not= "" (string/trim (b :text)))
                               (not (b :redacted)))]
                b))
  (def field (if (compat :reasoning-content) "reasoning_content"
               (find |(= $ (get (first blocks) :signature)) reasoning-fields)))
  (when (and field (not (empty? blocks)))
    (put out field (string/join (map |($ :text) blocks) "\n")))
  (when (and (compat :reasoning-content) (compat :reasoning) (nil? (out "reasoning_content")))
    (put out "reasoning_content" "")))

(defn- chat-message [message compat]
  (case (message :role)
    :user {:role "user" :content (chat-user-content (message :content))}
    :assistant
    (let [calls (seq [b :in (message :content) :when (= :tool-call (b :type))]
                  {:id (b :id) :type "function"
                   :function {:name (b :name) :arguments (json-encode (b :arguments))}})
          out @{:role "assistant" :content (text-of (message :content))}]
      (when (not (empty? calls)) (put out :tool_calls calls))
      (def details (replay-details message))
      (unless (empty? details) (put out :reasoning_details details))
      (replay-reasoning out message compat)
      out)
    :tool-result {:role "tool" :tool_call_id (message :id)
                  :content (text-of (message :content))}))

(defn- chat-request [request]
  (def messages @[])
  # Reasoning models take the system prompt in the developer role unless they refuse it.
  (def info (or (request :model-info) {}))
  (when (request :system)
    (array/push messages {:role (if (and (info :reasoning) (not= false (info :developer-role)))
                                  "developer" "system")
                          :content (request :system)}))
  (def compat (chat-compat request))
  (each m (request :messages) (array/push messages (chat-message m compat)))
  (def body @{:model (request :model) :messages messages :stream true
              :stream_options {:include_usage true} :store false})
  (when (request :tools)
    (put body :tools (map |{:type "function"
                            :function {:name ($ :name) :description ($ :description)
                                       :parameters ($ :parameters) :strict false}}
                          (request :tools))))
  # Some proxies require the tools field once the history holds tool calls (Rust
  # has_tool_history): an empty list when there are no tools.
  (when (and (empty? (or (body :tools) []))
             (some |(or (= :tool-result ($ :role))
                        (some |(= :tool-call ($ :type)) ($ :content)))
                   (request :messages)))
    (put body :tools @[]))
  (when (request :max-tokens) (put body :max_completion_tokens (request :max-tokens)))
  (when (request :temperature) (put body :temperature (request :temperature)))
  # Thinking parameters per dialect (Rust build_params), for models that think. Without a
  # requested effort nothing asks for thinking: the toggles send false, OpenAI and
  # OpenRouter leave the model's default. An effort is sent as the model's :thinking-levels
  # value for it, else under its name.
  (def thinks (get info :reasoning (truthy? (request :reasoning))))
  (def effort (when-let [level (request :reasoning)] (or (thinking-value info level) (string level))))
  (when thinks
    (case (compat :thinking-format)
      :zai (put body :enable_thinking (truthy? effort))
      :qwen (put body :enable_thinking (truthy? effort))
      :qwen-chat-template (put body :chat_template_kwargs {:enable_thinking (truthy? effort)
                                                           :preserve_thinking true})
      :deepseek (do (put body :thinking {:type (if effort "enabled" "disabled")})
                  (when effort (put body :reasoning_effort effort)))
      :openrouter (when effort
                    (put body :reasoning (if (compat :reasoning-effort) {:effort effort} {:enabled true})))
      (when (and effort (compat :reasoning-effort)) (put body :reasoning_effort effort))))
  {:path "/chat/completions" :body body})

# Some compatible providers report cached_tokens as previous hits plus current writes.
(defn chat-usage [raw]
  (def details (or (raw :prompt_tokens_details) {}))
  (def write (or (details :cache_write_tokens) 0))
  (def reported (or (details :cached_tokens) (raw :prompt_cache_hit_tokens) 0))
  (def read (if (> write 0) (max 0 (- reported write)) reported))
  (usage :input (max 0 (- (or (raw :prompt_tokens) 0) read write))
         :output (or (raw :completion_tokens) 0) :cache-read read :cache-write write
         :reasoning (get-in raw [:completion_tokens_details :reasoning_tokens] 0)))

# The spend a provider reports in usage (OpenRouter's shape, which gateways forward), as
# Rust reads it: cost is what was charged to credits, so a BYOK request adds the upstream
# provider's bill; a missing or zero cost keeps the catalog estimate.
(defn- reported-cost [raw]
  (def positive |(and (number? $) (pos? $) $))
  (def credits (positive (raw :cost)))
  (if (= true (raw :is_byok))
    (when-let [upstream (positive (get-in raw [:cost_details :upstream_inference_cost]))]
      (+ upstream (or credits 0)))
    credits))

(def- chat-stop
  {"stop" [:stop] "end" [:stop] "length" [:length] "tool_calls" [:tool-use]
   "function_call" [:tool-use]
   "content_filter" [:error "Provider finish_reason: content_filter"]})

# Details merge by index: text and summary fragments concatenate, other keys replace.
# The first detail opens the redacted block so it keeps its place among the blocks.
(defn- merge-detail [state out detail]
  (def details (or (state :details) ((put state :details @{}) :details)))
  (def index (or (detail :index) (state :next-detail) 0))
  (put state :next-detail (max (or (state :next-detail) 0) (inc index)))
  (def merged (or (details index) ((put details index @{}) index)))
  (eachp [k v] detail
    (if (and (index-of k [:text :summary]) (string? v) (string? (merged k)))
      (put merged k (string (merged k) v))
      (put merged k v)))
  (unless (state :details-open)
    (put state :details-open true)
    (array/push out {:type :thinking :block [:details] :redacted true :delta ""})))

(defn- chat-decode [state chunk _]
  (def out @[])
  (if (chunk :error)
    (array/push out {:type :error :message (error-message-of (json-encode chunk))})
    (do
      (unless (state :meta)
        (put state :meta true)
        (array/push out {:type :meta :id (chunk :id) :model (chunk :model)}))
      (def choice (get (chunk :choices) 0))
      (def raw-usage (or (chunk :usage) (and choice (choice :usage))))
      (when (dictionary? raw-usage)
        (array/push out {:type :usage :usage (chat-usage raw-usage)})
        (when-let [cost (reported-cost raw-usage)]
          (array/push out {:type :pricing :pricing {:cost cost}})))
      (when (string? (chunk :service_tier))
        (array/push out {:type :pricing :pricing {:service-tier (chunk :service_tier)}}))
      (when choice
        (def delta (or (choice :delta) {}))
        (when-let [text (nonempty (delta :content))]
          (array/push out {:type :text :delta text}))
        # The first non-empty reasoning field; the block is signed with its name once,
        # so a replay sends it back under the same field (Rust ensure_thinking_block).
        (when-let [field (find |(nonempty (delta (keyword $))) reasoning-fields)]
          (array/push out (merge {:type :thinking :block [:reasoning] :delta (delta (keyword field))}
                                 (if (state :reasoning-field) {}
                                   (do (put state :reasoning-field field) {:signature field})))))
        (each detail (or (delta :reasoning_details) [])
          (when (dictionary? detail) (merge-detail state out detail)))
        (each call (or (delta :tool_calls) [])
          (array/push out {:type :tool-call :block [:tool (or (call :index) (call :id))]
                           :id (nonempty (call :id))
                           :name (get-in call [:function :name])
                           :delta (get-in call [:function :arguments])}))
        (when-let [reason (choice :finish_reason)]
          (when-let [details (and (not (state :details-sent)) (state :details))]
            (put state :details-sent true)
            (array/push out {:type :thinking :block [:details] :redacted true
                             :signature (json-encode {:type details-type
                                                      :details (map |(details $) (sort (keys details)))})}))
          (def [stop message] (get chat-stop reason [:error (string "Unknown finish_reason: " reason)]))
          (array/push out {:type :stop :reason stop :message message})))))
  out)

(defn openai-models [payload]
  (map |{:id ($ :id)} (payload :data)))

(def openai-chat
  {:request chat-request :decode chat-decode :normalize-id chat-normalize-id
   :auth {:header "authorization" :prefix "Bearer "}
   :models-path "/models" :parse-models openai-models})
