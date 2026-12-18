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
# detect_compat): DeepSeek must see reasoning_content on assistant turns; model metadata
# (:thinking-format, :reasoning-content) overrides the detection.
# A catalog model's OMP compat flags (the request's :compat) replace the detection.
(defn- chat-compat [request]
  (def provider (string (or (request :provider) "")))
  (def endpoint (or (request :endpoint) ""))
  (def info (or (request :model-info) {}))
  (def flags (request :compat))
  (def deepseek (or (= provider "deepseek") (truthy? (string/find "deepseek.com" endpoint))))
  (def zai (or (= provider "zai") (truthy? (string/find "api.z.ai" endpoint))))
  (if flags
    {:provider provider :reasoning (info :reasoning) :flags flags
     :replay-field (get flags :reasoning-content-field "reasoning_content")
     :reasoning-content (get flags :requires-reasoning-content-for-all-assistant-turns)
     :reasoning-content-for-calls (get flags :requires-reasoning-content-for-tool-calls)
     :mistral-ids (get flags :requires-mistral-tool-ids)
     :id-limit (get flags :uses-openai-tool-call-id-limit)}
    {:provider provider :reasoning (info :reasoning)
     :thinking-format (or (info :thinking-format) (cond deepseek :deepseek zai :zai :openai))
     :replay-field "reasoning_content"
     :reasoning-content (get info :reasoning-content deepseek)
     :id-limit (= provider "openai")}))

# Mistral takes exactly 9 ASCII letters and digits (OMP normalizeMistralToolId).
(defn- mistral-id [id]
  (def kept (string/join (seq [c :in id :when (or (<= 48 c 57) (<= 65 c 90) (<= 97 c 122))] (string/from-bytes c))))
  (if (< (length kept) 9) (string kept (string/slice "ABCDEFGHI" 0 (- 9 (length kept)))) (string/slice kept 0 9)))

# Tool-call ids as Rust normalizes them for Chat: a Responses "call|item" id keeps its
# call part, sanitized, at most 40 characters; OpenAI takes at most 40 characters.
(defn- chat-call-id [id compat]
  (cond
    (compat :mistral-ids) (mistral-id id)
    (string/find "|" id) (sanitize-id (first (string/split "|" id)) 40)
    (compat :id-limit) (take-chars id 40)
    id))

# Thinking replays under the field it streamed in (its :signature, as in Rust), or
# reasoning_content where the provider requires it; other thinking is not replayed.
(def- reasoning-fields ["reasoning_content" "reasoning" "reasoning_text"])

(defn- replay-reasoning [out message compat]
  (def blocks (seq [b :in (message :content)
                    :when (and (= :thinking (b :type)) (not= "" (string/trim (b :text)))
                               (not (b :redacted)))]
                b))
  (def required (or (compat :reasoning-content)
                    (and (compat :reasoning-content-for-calls) (out :tool_calls))))
  (def field (if required (compat :replay-field)
               (find |(= $ (get (first blocks) :signature)) reasoning-fields)))
  (when (and field (not (empty? blocks)))
    (put out field (string/join (map |($ :text) blocks) "\n")))
  (when (and required (compat :reasoning) (nil? (out (compat :replay-field))))
    (put out (compat :replay-field) "")))

(defn- chat-message [message compat]
  (case (message :role)
    :user {:role "user" :content (chat-user-content (message :content))}
    :assistant
    (let [calls (seq [b :in (message :content) :when (= :tool-call (b :type))]
                  {:id (chat-call-id (b :id) compat) :type "function"
                   :function {:name (b :name) :arguments (json-encode (b :arguments))}})
          out @{:role "assistant" :content (text-of (message :content))}]
      (when (not (empty? calls)) (put out :tool_calls calls))
      (def details (replay-details message))
      (unless (empty? details) (put out :reasoning_details details))
      (replay-reasoning out message compat)
      out)
    :tool-result (merge {:role "tool" :tool_call_id (chat-call-id (message :id) compat)
                         :content (text-of (message :content))}
                        (if (get-in compat [:flags :requires-tool-result-name]) {:name (message :name)} {}))))

# OMP's reasoning policy for Chat (openai-shared.ts resolveOpenAICompatPolicy and
# applyChatCompletionsCompatPolicy) over a catalog model's compat flags. The request's
# :reasoning is already clamped to the model's ladder; :off is the caller's disable.
(defn openai-wire-effort "A reasoning level as the model's wire effort (Chat and Responses)." [info flags level]
  (string (or (get-in flags [:reasoning-effort-map level]) (get-in info [:thinking :effort-map level]) level)))

(def- implicit-disable [:zai-thinking-disabled :qwen-enable-thinking-false :qwen-template-false
                        :chat-template-thinking-false])

(defn- kwargs [body & pairs]
  (put body :chat_template_kwargs (merge (or (body :chat_template_kwargs) {}) (struct ;pairs))))

(defn- encode-disabled [body mode]
  (put body :reasoning_effort nil)
  (case mode
    :none-effort (put body :reasoning_effort "none")
    :zai-thinking-disabled (put body :thinking {:type "disabled"})
    :qwen-enable-thinking-false (put body :enable_thinking false)
    :qwen-template-false (kwargs body :enable_thinking false)
    :chat-template-thinking-false (kwargs body :thinking false :enable_thinking false)
    :openrouter-enabled-false (put body :reasoning {:enabled false})
    :cline-enabled-false (put body :reasoning {:enabled false})
    :venice-disable-thinking (put body :venice_parameters {:disable_thinking true})
    (put body :reasoning nil)))

(defn- catalog-reasoning [body request info flags]
  (def level (request :reasoning))
  (def supported (truthy? (info :reasoning)))
  (def caller-off (= level :off))
  (def requested (and level (not caller-off) level))
  (def mode (flags :reasoning-disable-mode))
  (def omit (or (flags :omit-reasoning-effort) (not (flags :supports-reasoning-effort))))
  (var wire (when (and requested supported) (openai-wire-effort info flags requested)))
  (def none-off (and wire (= mode :zai-thinking-disabled) (= wire "none")))
  (def enabled (and wire (not none-off)))
  (def disabled (or (and supported caller-off) none-off
                    (and supported (nil? level) (has-value? implicit-disable mode))))
  (when (and disabled (flags :supports-reasoning-effort) (not omit))
    (cond
      (= mode :none-effort) (set wire "none")
      (and caller-off (= mode :lowest-effort) (minimum-effort info))
      (set wire (openai-wire-effort info flags (minimum-effort info)))))
  (when (flags :qwen-preserve-thinking)
    (when (= :qwen (flags :thinking-format)) (put body :preserve_thinking true))
    (kwargs body :preserve_thinking true))
  (cond
    (or (and (not supported) (not disabled)) (= false (get flags :supports-reasoning-params true))) nil
    enabled
    (case mode
      :zai-thinking-disabled
      (if (= :kimi (flags :thinking-format))
        (put body :thinking (merge {:type "enabled" :effort wire}
                                   (if (flags :thinking-keep) {:keep (flags :thinking-keep)} {})))
        (do
          (put body :thinking (merge {:type "enabled"}
                                     (if (flags :thinking-keep) {:keep (flags :thinking-keep)} {})
                                     (if (and (= :zai (flags :thinking-format)) (flags :zai-preserved-thinking))
                                       {:clear_thinking false} {})))
          (when (flags :supports-reasoning-effort) (put body :reasoning_effort wire))))
      :qwen-enable-thinking-false
      (do (put body :enable_thinking true)
        (when (flags :qwen-template-reasoning-effort)
          (put body :reasoning_effort wire)
          (kwargs body :reasoning_effort wire)))
      :qwen-template-false
      (if (flags :qwen-template-reasoning-effort)
        (kwargs body :enable_thinking true :reasoning_effort wire)
        (kwargs body :enable_thinking true))
      :chat-template-thinking-false
      (if omit (kwargs body :thinking true :enable_thinking true)
        (kwargs body :thinking true :enable_thinking true :reasoning_effort wire))
      :openrouter-enabled-false (put body :reasoning {:effort wire})
      (unless omit (put body :reasoning_effort wire)))
    (not disabled) nil
    (and caller-off (has-value? [:lowest-effort :none-effort] mode) wire)
    (put body :reasoning_effort wire)
    (encode-disabled body mode)))

# OpenRouter-style Anthropic routes cache by cache_control on a text part (OMP
# maybeAddAnthropicCacheControl): the newest message with non-blank text, tool results
# included, so the cached prefix advances during a tool loop.
(defn- anthropic-cache-control [messages]
  (def mark {:cache_control {:type "ephemeral"}})
  (var done false)
  (loop [i :down-to [(dec (length messages)) 0] :until done
         :let [m (messages i) content (m :content)]
         :when (index-of (m :role) ["user" "assistant" "developer" "tool"])]
    (cond
      (string? content)
      (unless (= "" (string/trim content))
        (put messages i (merge m {:content [(merge {:type "text" :text content} mark)]}))
        (set done true))
      (indexed? content)
      (when-let [j (find-index |(and (= "text" ($ :type)) (not= "" (string/trim ($ :text))))
                               (reverse content))]
        (def k (- (length content) 1 j))
        (put messages i (merge m {:content [;(slice content 0 k) (merge (content k) mark)
                                            ;(slice content (inc k))]}))
        (set done true)))))

(defn- chat-request [request]
  (def messages @[])
  # Reasoning models take the system prompt in the developer role unless they refuse it.
  (def info (or (request :model-info) {}))
  (def flags (request :compat))
  (when (request :system)
    (array/push messages {:role (if (and (info :reasoning)
                                         (if flags (flags :supports-developer-role)
                                           (not= false (info :developer-role))))
                                  "developer" "system")
                          :content (request :system)}))
  (def compat (chat-compat request))
  (var previous nil)
  (each m (request :messages)
    # Endpoints that refuse a user turn right after tool results (Mistral) get OMP's bridge.
    (when (and flags (flags :requires-assistant-after-tool-result)
               (= :tool-result previous) (= :user (m :role)))
      (array/push messages {:role "assistant" :content "I have processed the tool results."}))
    (set previous (m :role))
    (array/push messages (chat-message m compat)))
  (def body @{:model (request :model) :messages messages :stream true})
  (unless (and flags (= false (flags :supports-usage-in-streaming)))
    (put body :stream_options {:include_usage true}))
  (when (or (nil? flags) (flags :supports-store)) (put body :store false))
  (def strict (if (and flags (= false (flags :supports-strict-mode))) {} {:strict false}))
  (when (request :tools)
    (put body :tools (map |{:type "function"
                            :function (merge {:name ($ :name) :description ($ :description)
                                              :parameters ($ :parameters)} strict)}
                          (request :tools)))
    (when (= :none (request :tool-choice)) (put body :tool_choice "none")))
  # Some proxies require the tools field once the history holds tool calls (Rust
  # has_tool_history): an empty list when there are no tools.
  (when (and (empty? (or (body :tools) []))
             (some |(or (= :tool-result ($ :role))
                        (some |(= :tool-call ($ :type)) ($ :content)))
                   (request :messages)))
    (put body :tools @[]))
  (when (request :max-tokens)
    (put body (if (and flags (= "max_tokens" (flags :max-tokens-field))) :max_tokens :max_completion_tokens)
         (request :max-tokens)))
  (when (and (request :temperature) (not (and flags (= false (flags :supports-sampling-params)))))
    (put body :temperature (request :temperature)))
  (if flags
    (catalog-reasoning body request info flags)
    (let [effort (if (= :off (request :reasoning)) nil (request :reasoning))
          thinks (get info :reasoning (truthy? effort))]
      (case (compat :thinking-format)
        :zai (when thinks (put body :enable_thinking (truthy? effort)))
        :deepseek (when thinks
                    (put body :thinking {:type (if effort "enabled" "disabled")})
                    (when effort (put body :reasoning_effort effort)))
        (when effort (put body :reasoning_effort effort)))))
  (when (= :anthropic (get flags :cache-control-format)) (anthropic-cache-control messages))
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
        (array/push out {:type :usage :usage (chat-usage raw-usage)}))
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
  {:request chat-request :decode chat-decode
   :auth {:header "authorization" :prefix "Bearer "}
   :models-path "/models" :parse-models openai-models})
