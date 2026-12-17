# OpenAI Chat Completions dialect, shared by every compatible provider cell.

(defn- data-url [block] (string "data:" (block :mime) ";base64," (block :data)))

(defn- chat-user-content [blocks]
  (if (all |(= :text ($ :type)) blocks)
    (text-of blocks)
    (map |(if (= :text ($ :type))
            {:type "text" :text ($ :text)}
            {:type "image_url" :image_url {:url (data-url $)}})
         blocks)))

(defn- chat-message [message]
  (case (message :role)
    :user {:role "user" :content (chat-user-content (message :content))}
    :assistant
    (let [calls (seq [b :in (message :content) :when (= :tool-call (b :type))]
                  {:id (b :id) :type "function"
                   :function {:name (b :name) :arguments (json-encode (b :arguments))}})
          out @{:role "assistant" :content (text-of (message :content))}]
      (when (not (empty? calls)) (put out :tool_calls calls))
      out)
    :tool-result {:role "tool" :tool_call_id (message :id)
                  :content (text-of (message :content))}))

(defn- chat-request [request]
  (def messages @[])
  (when (request :system) (array/push messages {:role "system" :content (request :system)}))
  (each m (request :messages) (array/push messages (chat-message m)))
  (def body @{:model (request :model) :messages messages :stream true
              :stream_options {:include_usage true}})
  (when (request :tools)
    (put body :tools (map |{:type "function"
                            :function {:name ($ :name) :description ($ :description)
                                       :parameters ($ :parameters)}}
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

(defn- nonempty [x] (and (string? x) (not= "" x) x))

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
          (array/push out {:type :thinking :delta thought}))
        (each call (or (delta :tool_calls) [])
          (array/push out {:type :tool-call :block [:tool (or (call :index) (call :id))]
                           :id (nonempty (call :id))
                           :name (get-in call [:function :name])
                           :delta (get-in call [:function :arguments])}))
        (when-let [reason (choice :finish_reason)]
          (def [stop message] (get chat-stop reason [:error (string "Unknown finish_reason: " reason)]))
          (array/push out {:type :stop :reason stop :message message})))))
  out)

(defn openai-models [payload]
  (map |{:id ($ :id)} (payload :data)))

(def openai-chat
  {:request chat-request :decode chat-decode
   :auth {:header "authorization" :prefix "Bearer "}
   :models-path "/models" :parse-models openai-models})
