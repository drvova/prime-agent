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

(defn- chat-message [message]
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
  (each m (request :messages) (array/push messages (chat-message m)))
  (def body @{:model (request :model) :messages messages :stream true
              :stream_options {:include_usage true} :store false})
  (when (request :tools)
    (put body :tools (map |{:type "function"
                            :function {:name ($ :name) :description ($ :description)
                                       :parameters ($ :parameters) :strict false}}
                          (request :tools))))
  (when (request :max-tokens) (put body :max_completion_tokens (request :max-tokens)))
  (when (request :temperature) (put body :temperature (request :temperature)))
  (when (request :reasoning) (put body :reasoning_effort (request :reasoning)))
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
        (when-let [thought (some |(nonempty (delta $))
                                 [:reasoning_content :reasoning :reasoning_text])]
          (array/push out {:type :thinking :block [:reasoning] :delta thought}))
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
