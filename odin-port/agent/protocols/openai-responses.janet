# OpenAI Responses dialect (POST /responses). Reasoning items round-trip through the
# thinking block's :signature as the JSON-encoded item, so encrypted reasoning replays.

(defn- input-parts [blocks]
  (map |(if (= :text ($ :type))
          {:type "input_text" :text ($ :text)}
          {:type "input_image" :detail "auto" :image_url (data-url $)})
       blocks))

(defn- reasoning-item [signature]
  (def item (try (json-decode signature) ([_] nil)))
  (and (dictionary? item) (= "reasoning" (item :type)) item))

# Text replays as a completed message item under its original id (the text block's
# :signature), else msg_<history index> as Rust does. A tool call id "call|item"
# carries both the call id and the item id.
(defn- message-id [block index]
  (def id (block :signature))
  (if (and id (< 0 (length id) 65)) id (string "msg_" index)))

(defn- function-call [block]
  (def [call-id item-id] (string/split "|" (block :id) 0 2))
  (def item @{:type "function_call" :call_id call-id :name (block :name)
              :arguments (json-encode (block :arguments))})
  (when (and item-id (not= "" item-id)) (put item :id item-id))
  item)

(defn- assistant-items [message index]
  (seq [b :in (message :content)
        :let [item (case (b :type)
                     :thinking (and (b :signature) (reasoning-item (b :signature)))
                     :text (and (not= "" (b :text))
                                {:type "message" :role "assistant" :status "completed"
                                 :id (message-id b index)
                                 :content [{:type "output_text" :text (b :text)
                                            :annotations []}]})
                     :tool-call (function-call b))]
        :when item]
    item))

(defn- tool-output [message]
  (def blocks (message :content))
  (if (some |(= :image ($ :type)) blocks) (input-parts blocks) (text-of blocks)))

(defn- responses-request [request]
  (def input @[])
  # Reasoning models take the system prompt in the developer role; a model missing
  # from the catalog counts as reasoning when the request asks for reasoning.
  (def reasons (get (or (request :model-info) {}) :reasoning (truthy? (request :reasoning))))
  (when (request :system)
    (array/push input {:role (if reasons "developer" "system")
                       :content (request :system)}))
  (eachp [index m] (request :messages)
    (case (m :role)
      :user (array/push input {:role "user" :content (input-parts (m :content))})
      :assistant (array/concat input (assistant-items m index))
      :tool-result (array/push input {:type "function_call_output" :call_id (m :id)
                                      :output (tool-output m)})))
  (def body @{:model (request :model) :input input :stream true :store false})
  (when (request :tools)
    (put body :tools (map |{:type "function" :name ($ :name) :description ($ :description)
                            :parameters ($ :parameters) :strict false}
                          (request :tools))))
  (when (request :max-tokens) (put body :max_output_tokens (request :max-tokens)))
  (when (request :temperature) (put body :temperature (request :temperature)))
  (when (request :reasoning)
    (put body :reasoning {:effort (request :reasoning) :summary "auto"})
    (put body :include ["reasoning.encrypted_content"]))
  {:path "/responses" :body body})

# OpenAI counts cached tokens inside input_tokens; normalized input excludes them.
(defn- responses-usage [raw]
  (def cached (get-in raw [:input_tokens_details :cached_tokens] 0))
  (usage :input (max 0 (- (or (raw :input_tokens) 0) cached)) :cache-read cached
         :output (or (raw :output_tokens) 0)
         :reasoning (get-in raw [:output_tokens_details :reasoning_tokens] 0)))

(def- responses-stop
  {"completed" [:stop] "in_progress" [:stop] "queued" [:stop] "incomplete" [:length]})

(defn- failure-message [response]
  (def err (response :error))
  (def reason (get-in response [:incomplete_details :reason]))
  (cond
    err (string (or (err :code) "unknown") ": " (or (err :message) "no message"))
    reason (string "incomplete: " reason)
    "Unknown error (no error details in response)"))

# Final text of a finished output item; deltas already streamed are subtracted from it.
(defn- texts [parts key] (seq [p :in (or parts []) :when (p key)] (p key)))

(defn- item-text [item]
  (case (item :type)
    "reasoning" (string/join (if (empty? (texts (item :summary) :text))
                               (texts (item :content) :text)
                               (texts (item :summary) :text)) "\n\n")
    "message" (string/join (seq [p :in (or (item :content) [])]
                             (or (p :text) (p :refusal) "")))
    "function_call" (or (item :arguments) "")
    ""))

(defn- finish [out response status]
  (def s (or (response :status) status))
  (def [reason message] (get responses-stop s [:error (string "Response status: " s)]))
  (when (response :usage)
    (array/push out {:type :usage :usage (responses-usage (response :usage))}))
  (array/push out {:type :stop :reason reason :message message}))

(defn- responses-decode [state event _]
  (def out @[])
  # Events without an output_index belong to the item most recently added.
  (when (= "response.output_item.added" (event :type)) (put state :current (event :output_index)))
  (def index (if (nil? (event :output_index)) (state :current) (event :output_index)))
  (def block [:item index])
  (def seen (or (state :seen) ((put state :seen @{}) :seen)))
  (defn emit [kind delta &opt extra]
    (def d (or delta ""))
    (unless (nil? index) (put seen index (string (get seen index "") d)))
    (array/push out (merge {:type kind :block block :delta d} (or extra {}))))
  (def item (or (event :item) {}))
  (def response (or (event :response) {}))
  (case (event :type)
    "response.created"
    (array/push out {:type :meta :id (response :id) :model (response :model)})
    "response.output_item.added"
    (when (= "function_call" (item :type))
      (emit :tool-call (or (item :arguments) "") {:id (item :call_id) :name (item :name)}))
    "response.output_text.delta" (emit :text (event :delta))
    "response.refusal.delta" (emit :text (event :delta))
    "response.reasoning_summary_part.added"
    (when (pos? (or (event :summary_index) 0)) (emit :thinking "\n\n"))
    "response.reasoning_summary_text.delta" (emit :thinking (event :delta))
    "response.reasoning_text.delta" (emit :thinking (event :delta))
    "response.function_call_arguments.delta" (emit :tool-call (event :delta))
    "response.output_item.done"
    (let [final (item-text item)
          prior (get seen index "")
          rest (if (string/has-prefix? prior final) (string/slice final (length prior)) "")]
      (case (item :type)
        "reasoning" (emit :thinking rest {:signature (json-encode item)})
        "message" (emit :text rest (when (item :id) {:signature (item :id)}))
        "function_call" (emit :tool-call rest {:id (item :call_id) :name (item :name)})))
    "response.completed" (finish out response "completed")
    "response.incomplete" (finish out response "incomplete")
    "response.failed"
    (array/push out {:type :error :message (failure-message response)})
    "error"
    (array/push out {:type :error :message (string "Error Code " (or (event :code) "") ": "
                                                   (or (event :message) ""))}))
  out)

(def openai-responses
  {:request responses-request :decode responses-decode
   :auth {:header "authorization" :prefix "Bearer "}
   :models-path "/models" :parse-models openai-models})
