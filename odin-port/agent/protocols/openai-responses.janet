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

# Tool-call ids from another source, as Rust normalizes them for Responses: "call|item"
# keeps both parts (the item id prefixed fc_) only for providers that issue such ids, and
# an item id from another provider or protocol is replaced by a hash of it; elsewhere the
# whole id is one sanitized call id.
(def- item-id-providers ["openai" "openai-codex" "opencode" "azure-openai-responses"])

(defn- id-part [part]
  (string/trimr (sanitize-id part 64) "_"))

(defn- responses-normalize-id [id request source]
  (def [call item] (string/split "|" id 0 2))
  (if (and item (has-value? item-id-providers (string (request :provider))))
    (let [foreign (or (not= (source :provider) (request :provider)) (not= (source :api) (request :api)))
          item (if (and foreign (source :provider))
                 (take-chars (string "fc_" (short-hash item)) 64)
                 (id-part item))]
      (string (id-part call) "|" (if (string/has-prefix? "fc_" item) item (id-part (string "fc_" item)))))
    (id-part id)))

# A call's item id is the part after "|". A message from another model of the same
# provider and protocol replays its calls without fc_ item ids, which the provider would
# pair with reasoning items it no longer has (Rust is_different_model).
(defn- function-call [block other-model]
  (def [call-id item-id] (string/split "|" (block :id) 0 2))
  (def item @{:type "function_call" :call_id call-id :name (block :name)
              :arguments (json-encode (block :arguments))})
  (when (and item-id (not= "" item-id) (not (and other-model (string/has-prefix? "fc_" item-id))))
    (put item :id item-id))
  item)

# xAI rejects the status of a replayed reasoning item.
(defn- reasoning-replay [signature provider]
  (when-let [item (reasoning-item signature)]
    (when (= provider "xai") (put item :status nil))
    item))

(defn- assistant-items [message index request]
  (def provider (string (request :provider)))
  (def other-model (and (message :provider) (= (message :provider) (request :provider))
                        (= (message :api) (request :api)) (not= (message :model) (request :model))))
  (seq [b :in (message :content)
        :let [item (case (b :type)
                     :thinking (and (b :signature) (reasoning-replay (b :signature) provider))
                     :text (and (not= "" (b :text)) (message-item b index))
                     :tool-call (function-call b other-model))]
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
  (def provider (string (or (request :provider) "")))
  (eachp [index m] (request :messages)
    (case (m :role)
      :user (array/push input {:role "user" :content (input-parts (m :content))})
      :assistant (array/concat input (assistant-items m index request))
      :tool-result (array/push input {:type "function_call_output"
                                      :call_id (first (string/split "|" (m :id)))
                                      :output (tool-output m)})))
  (def body @{:model (request :model) :input input :stream true :store false})
  (when (request :tools)
    (put body :tools (map |{:type "function" :name ($ :name) :description ($ :description)
                            :parameters ($ :parameters) :strict false}
                          (request :tools))))
  (when (request :max-tokens) (put body :max_output_tokens (request :max-tokens)))
  (when (request :temperature) (put body :temperature (request :temperature)))
  # The effort is the model's :thinking-levels value for the level, else its name. Without
  # a requested effort a reasoning model is asked not to think, as Rust does (thinking off):
  # its :off value, "none" by default; an :off of false sends nothing.
  (def info (or (request :model-info) {}))
  (def effort (request :reasoning))
  (cond
    effort
    (do (put body :reasoning {:effort (or (thinking-value info effort) (string effort)) :summary "auto"})
      (put body :include ["reasoning.encrypted_content"]))
    (and reasons (not= provider "github-copilot") (not= false (get-in info [:thinking-levels :off])))
    (put body :reasoning {:effort (or (thinking-value info :off) "none")}))
  # xAI returns encrypted reasoning only when asked, whatever the effort.
  (when (and reasons (= provider "xai")) (put body :include ["reasoning.encrypted_content"]))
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
  (when (string? (response :service_tier))
    (array/push out {:type :pricing :pricing {:service-tier (response :service_tier)}}))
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
  {:request responses-request :decode responses-decode :normalize-id responses-normalize-id
   :auth {:header "authorization" :prefix "Bearer "}
   :models-path "/models" :parse-models openai-models})
