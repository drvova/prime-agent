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
# :signature: a bare id, or Rust's {"v":1,"id":..,"phase":..}); an id over 64 bytes is
# hashed and a missing one is msg_<history index>, as in Rust (openai_responses_shared.rs).
(defn- text-signature [signature]
  (def parsed (when (string/has-prefix? "{" (or signature ""))
                (try (json-decode signature) ([_] nil))))
  (if (and (dictionary? parsed) (= 1 (parsed :v)) (string? (parsed :id)))
    {:id (parsed :id) :phase (find |(= $ (parsed :phase)) ["commentary" "final_answer"])}
    {:id signature}))

(defn- message-item [block index]
  (def {:id id :phase phase} (text-signature (block :signature)))
  (def item @{:type "message" :role "assistant" :status "completed"
              :id (cond (nonempty id) (if (> (length id) 64) (string "msg_" (short-hash id)) id)
                        (string "msg_" index))
              :content [{:type "output_text" :text (block :text) :annotations []}]})
  (when phase (put item :phase phase))
  item)

# Tool-call ids as Rust normalizes them for Responses: "call|item" keeps both parts
# (the item id prefixed fc_) only for providers that issue such ids; elsewhere the
# whole id is one sanitized call id. Applied to calls and results alike.
(def- item-id-providers ["openai" "openai-codex" "opencode" "azure-openai-responses"])

(defn- id-part [part]
  (string/trimr (sanitize-id part 64) "_"))

(defn- responses-call-id [id provider]
  (def [call item] (string/split "|" id 0 2))
  (if (and item (has-value? item-id-providers provider))
    (let [item (id-part item)]
      (string (id-part call) "|" (if (string/has-prefix? "fc_" item) item (id-part (string "fc_" item)))))
    (id-part id)))

(defn- function-call [block provider]
  (def [call-id item-id] (string/split "|" (responses-call-id (block :id) provider) 0 2))
  (def item @{:type "function_call" :call_id call-id :name (block :name)
              :arguments (json-encode (block :arguments))})
  (when (and item-id (not= "" item-id)) (put item :id item-id))
  item)

(defn- assistant-items [message index provider]
  (seq [b :in (message :content)
        :let [item (case (b :type)
                     :thinking (and (b :signature) (reasoning-item (b :signature)))
                     :text (and (not= "" (b :text)) (message-item b index))
                     :tool-call (function-call b provider))]
        :when item]
    item))

(defn- tool-output [message]
  (def blocks (message :content))
  (if (some |(= :image ($ :type)) blocks) (input-parts blocks) (text-of blocks)))

# OMP's reasoning policy for Responses (openai-shared.ts applyResponsesCompatPolicy) over
# a catalog model's compat flags; :reasoning is clamped to the ladder, :off disables.
(defn- catalog-reasoning [body info flags level]
  (def supported (truthy? (info :reasoning)))
  (def requested (and level (not= level :off) level))
  (def mode (flags :reasoning-disable-mode))
  (def omit (or (flags :omit-reasoning-effort) (not (flags :supports-reasoning-effort))))
  (defn wire [l] (string (or (get-in flags [:reasoning-effort-map l]) (get-in info [:thinking :effort-map l]) l)))
  (when supported
    (when (flags :include-encrypted-reasoning) (put body :include ["reasoning.encrypted_content"]))
    (cond
      (= level :off)
      (cond
        (= mode :openrouter-enabled-false) (put body :reasoning {:enabled false})
        omit nil
        (= mode :none-effort) (put body :reasoning {:effort "none"})
        (and (= mode :lowest-effort) (minimum-effort info))
        (put body :reasoning {:effort (wire (minimum-effort info))}))
      (or (nil? requested) omit)
      (when (and requested (flags :supports-reasoning-summary) (flags :reasoning-summary-default))
        (put body :reasoning {:summary (string (flags :reasoning-summary-default))}))
      (put body :reasoning
           (merge {:effort (wire requested)}
                  (if (flags :supports-reasoning-summary)
                    {:summary (string (or (flags :reasoning-summary-default) "auto"))} {}))))))

(defn- responses-request [request]
  (def input @[])
  # Reasoning models take the system prompt in the developer role; a model missing
  # from the catalog counts as reasoning when the request asks for reasoning.
  (def info (or (request :model-info) {}))
  (def flags (request :compat))
  (def reasons (get info :reasoning (truthy? (request :reasoning))))
  (when (request :system)
    (array/push input {:role (if (and reasons (if flags (flags :supports-developer-role) true))
                               "developer" "system")
                       :content (request :system)}))
  (def provider (string (or (request :provider) "")))
  (eachp [index m] (request :messages)
    (case (m :role)
      :user (array/push input {:role "user" :content (input-parts (m :content))})
      :assistant (array/concat input (assistant-items m index provider))
      :tool-result (array/push input {:type "function_call_output"
                                      :call_id (first (string/split "|" (responses-call-id (m :id) provider)))
                                      :output (tool-output m)})))
  (def body @{:model (request :model) :input input :stream true :store false})
  (when (request :tools)
    (put body :tools (map |{:type "function" :name ($ :name) :description ($ :description)
                            :parameters ($ :parameters) :strict false}
                          (request :tools))))
  (when (request :max-tokens) (put body :max_output_tokens (request :max-tokens)))
  (when (and (request :temperature) (not (and flags (= false (flags :supports-sampling-params)))))
    (put body :temperature (request :temperature)))
  (def level (request :reasoning))
  (cond
    flags (catalog-reasoning body info flags level)
    # Without a requested effort a reasoning model is asked not to think, as Rust does
    # (thinking off): its :thinking-off value, "none" by default; false sends nothing.
    (and level (not= level :off))
    (do (put body :reasoning {:effort level :summary "auto"})
      (put body :include ["reasoning.encrypted_content"]))
    (and reasons (not= provider "github-copilot") (not= false (get-in request [:model-info :thinking-off])))
    (put body :reasoning {:effort (get-in request [:model-info :thinking-off] "none")}))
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

# A streamed call's id carries its item id, "call|item", as Rust records it, so the
# function_call replays under the same item.
(defn- call-item-id [item] (string (or (item :call_id) "") "|" (or (item :id) "")))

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
      (emit :tool-call (or (item :arguments) "") {:id (call-item-id item) :name (item :name)}))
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
        "function_call" (emit :tool-call rest {:id (call-item-id item) :name (item :name)})))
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
