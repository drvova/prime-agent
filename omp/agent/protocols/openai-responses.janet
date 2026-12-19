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
  (when supported
    (when (flags :include-encrypted-reasoning) (put body :include ["reasoning.encrypted_content"]))
    (cond
      (= level :off)
      (cond
        (= mode :openrouter-enabled-false) (put body :reasoning {:enabled false})
        omit nil
        (= mode :none-effort) (put body :reasoning {:effort "none"})
        (and (= mode :lowest-effort) (minimum-effort info))
        (put body :reasoning {:effort (openai-wire-effort info flags (minimum-effort info))}))
      (or (nil? requested) omit)
      (when (and requested (flags :supports-reasoning-summary) (flags :reasoning-summary-default))
        (put body :reasoning {:summary (string (flags :reasoning-summary-default))}))
      (put body :reasoning
           (merge {:effort (openai-wire-effort info flags requested)}
                  (if (flags :supports-reasoning-summary)
                    {:summary (string (or (flags :reasoning-summary-default) "auto"))} {}))))))

# --- The Codex dialect: ChatGPT's Codex backend (provider openai-codex, :options {:codex
# true}), as OMP sends a turn over SSE (ai/src/providers/openai-codex-responses.ts
# buildCodexRequestBody, createCodexRequestMetadata, createCodexHeaders;
# openai-codex/request-transformer.ts transformRequestBody without Responses Lite):
# POST <base>/codex/responses; the system prompt as a leading developer message tagged
# model.base_instructions (no `instructions`); store false; no output cap or sampling
# params; replayed items without ids; encrypted reasoning always included; the session
# id as prompt_cache_key and session-id; OMP's client identity (originator omp, the Codex
# client version, user agent) and per-session thread/window/turn metadata as headers and
# client_metadata; the token's ChatGPT account and its workspace's data residency
# (createCodexHeaders: getCodexAccountId, getCodexResidency) from the identity claims the
# host reads from the token (credential-info :claims; Janet never sees the token).
(def codex-client-version
  "The Codex client version presented (OMP CODEX_CLIENT_VERSION; PI_AI_CODEX_CLIENT_VERSION
  replaces it)."
  "0.172.0")

(defn uuid-v4 []
  (def b (os/cryptorand 16))
  (put b 6 (bor 0x40 (band (b 6) 0x0f)))
  (put b 8 (bor 0x80 (band (b 8) 0x3f)))
  (def h (string/join (map |(string/format "%02x" $) b)))
  (string (string/slice h 0 8) "-" (string/slice h 8 12) "-" (string/slice h 12 16) "-"
          (string/slice h 16 20) "-" (string/slice h 20 32)))

(def- uuid-peg (peg/compile ~(* (repeat 8 :h) "-" (repeat 4 :h) "-" (repeat 4 :h) "-" (repeat 4 :h) "-" (repeat 12 :h) -1)))

# RFC 4122 name-based (SHA-1) UUID, as Bun.randomUUIDv5: namespace "dns", "url", "oid",
# "x500" or a UUID.
(def- uuid-namespaces
  {"dns" "6ba7b810-9dad-11d1-80b4-00c04fd430c8" "url" "6ba7b811-9dad-11d1-80b4-00c04fd430c8"
   "oid" "6ba7b812-9dad-11d1-80b4-00c04fd430c8" "x500" "6ba7b814-9dad-11d1-80b4-00c04fd430c8"})
(defn uuid-v5 [namespace name]
  (def ns (get uuid-namespaces namespace namespace))
  (assert (peg/match uuid-peg ns) "uuid-v5: namespace is not a UUID")
  (def hex (string/replace-all "-" "" ns))
  (def ns-bytes (string/from-bytes ;(seq [i :range [0 32 2]] (scan-number (string/slice hex i (+ i 2)) 16))))
  (def h (buffer (string/slice (native/digest :sha1 (string ns-bytes name)) 0 32)))
  (defn nibble [i f] (put h i ((string/format "%x" (f (scan-number (string/slice h i (+ i 1)) 16))) 0)))
  (nibble 12 (fn [_] 5))
  (nibble 16 |(bor 8 (band $ 3)))
  (string (string/slice h 0 8) "-" (string/slice h 8 12) "-" (string/slice h 12 16) "-"
          (string/slice h 16 20) "-" (string/slice h 20 32)))

# OMP's install id (utils dirs.ts getInstallId): <config base>/install-id, created once.
(var- install-id nil)
(defn installation-id []
  (unless install-id
    (def path (try (string ((data-dirs) :base-root) "/install-id") ([_] nil)))
    (def existing (when path (try (string/trim (slurp path)) ([_] nil))))
    (set install-id
         (if (and existing (peg/match uuid-peg existing))
           existing
           (let [fresh (uuid-v4)]
             (when path
               (try (do (os/mkdir ((data-dirs) :base-root))
                      (when existing (os/rm path))
                      (with [f (os/open path :wcx 8r600)] (:write f fresh)))
                    ([_] nil)))
             fresh))))
  install-id)

(defn- codex-version []
  (def pinned (try (os/getenv "PI_AI_CODEX_CLIENT_VERSION") ([_] nil)))
  (if (and pinned (not (empty? pinned))) pinned codex-client-version))

# Per conversation (OMP's metadata session state, process lifetime): thread and window ids,
# and the turn a request belongs to. A turn starts with each request that does not only
# carry tool results after the model's last reply (isCodexWithinTurnContinuation).
(def- codex-sessions @{})

(defn- continuation? [messages]
  (def last-other (find |(not= :tool-result ($ :role)) (reverse messages)))
  (= :assistant (get last-other :role)))

(defn- codex-session [session-id messages]
  (def state (or (and session-id (codex-sessions session-id))
                 (let [s @{:id (or session-id (uuid-v4)) :thread (uuid-v4) :window (uuid-v4)}]
                   (when session-id (put codex-sessions session-id s))
                   s)))
  (when (or (nil? (state :turn)) (not (continuation? messages)))
    (put state :turn (uuid-v4))
    (put state :started (math/floor (* 1000 (os/clock :realtime)))))
  state)

(defn- codex-dialect [request body]
  (def session-id (request :session-id))
  # OMP's prompt-cache key: the session id (normalizeOpenAIPromptCacheKey keeps <= 64).
  (def cache-key (when (and session-id (<= (length session-id) 64)) session-id))
  (def state (codex-session cache-key (request :messages)))
  (def install (installation-id))
  # toAsciiJsonString of the turn metadata, in OMP's key order.
  (def turn-metadata
    (string "{" (string/join (seq [[k v] :in [["installation_id" install] ["session_id" (state :id)]
                                              ["thread_id" (state :thread)] ["turn_id" (state :turn)]
                                              ["window_id" (state :window)] ["request_kind" "turn"]
                                              ["turn_started_at_unix_ms" (state :started)]]]
                               (string (json-encode k) ":" (json-encode v))) ",") "}"))
  # Replayed items go without their ids (filterInput, store false).
  (def input (seq [item :in (body :input)]
               (if (get item :id) (put (merge item @{}) :id nil) item)))
  (when-let [text (request :system)]
    (unless (empty? text)
      (array/insert input 0
                    (merge {:type "message" :role "developer" :content [{:type "input_text" :text text}]
                            :internal_chat_message_metadata_passthrough {:content_item_kinds ["model.base_instructions"]}}
                           (if cache-key {:id (string "msg_" (uuid-v5 (uuid-v5 "oid" cache-key) text))} {})))))
  (put body :input input)
  (put body :store false)
  (put body :stream true)
  (when cache-key (put body :prompt_cache_key cache-key))
  (put body :include ["reasoning.encrypted_content"])
  (put body :max_output_tokens nil)
  (each k [:temperature :top_p] (put body k nil))
  # A requested effort carries the default summary (getReasoningConfig), "none" none.
  (def reasoning (body :reasoning))
  (when (and reasoning (reasoning :effort) (not= "none" (reasoning :effort)) (nil? (reasoning :summary))
             (get (request :compat) :supports-reasoning-summary))
    (put body :reasoning (merge reasoning {:summary "auto"})))
  (put body :client_metadata {"x-codex-installation-id" install "session_id" (state :id)
                              "thread_id" (state :thread) "x-codex-window-id" (state :window)
                              "turn_id" (state :turn) "x-codex-turn-metadata" turn-metadata})
  (def headers @{"originator" "omp" "version" (codex-version) "user-agent" (string "omp/" build-version)
                 "x-codex-routing-hint" (string "model=" (request :model))
                 "session-id" (state :id) "thread-id" (state :thread)
                 "x-codex-window-id" (state :window) "x-codex-turn-metadata" turn-metadata})
  (when cache-key (put headers "x-client-request-id" cache-key))
  # The token's identity: its account always; the first residency claim present decides,
  # unless the provider's configured headers name one (an unconstrained account: none).
  (def claims (or (get (credential-info (request :credential)) :claims) {}))
  (when-let [account (claims "chatgpt_account_id")]
    (unless (empty? account) (put headers "chatgpt-account-id" account)))
  (def residency (find |(not (empty? $)) (map |(string/trim (or (claims $) ""))
                                              ["chatgpt_data_residency" "chatgpt_compute_residency"])))
  (when (and residency (not= "no_constraint" (string/ascii-lower residency))
             (not (find |(= "x-openai-internal-codex-residency" (string/ascii-lower $))
                        (keys (or (request :configured-headers) {})))))
    (put headers "x-openai-internal-codex-residency" residency))
  # resolveCodexResponsesUrl: a base ending in /codex or /codex/responses is kept.
  (def base (string/trimr (or (request :endpoint) "") "/"))
  {:path (cond (string/has-suffix? "/codex/responses" base) ""
               (string/has-suffix? "/codex" base) "/responses"
               "/codex/responses")
   :body body :headers headers})

(defn- responses-request [request]
  (def input @[])
  # Reasoning models take the system prompt in the developer role; a model missing
  # from the catalog counts as reasoning when the request asks for reasoning.
  (def info (or (request :model-info) {}))
  (def flags (request :compat))
  (def codex (get-in request [:options :codex]))
  (def reasons (get info :reasoning (truthy? (request :reasoning))))
  (def search (request :hosted-search))
  (when (and (request :system) (not codex) (not search))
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
                          (request :tools)))
    (when (= :none (request :tool-choice)) (put body :tool_choice "none")))
  (when (request :max-tokens) (put body :max_output_tokens (request :max-tokens)))
  (when (and (request :temperature) (not (and flags (= false (flags :supports-sampling-params)))))
    (put body :temperature (request :temperature)))
  # Hosted web search (OMP web/search/providers/openai.ts): the web_search tool, required,
  # site: hosts as its allowed_domains, the consulted sources included, the system prompt
  # as instructions.
  (when search
    (put body :instructions (request :system))
    (put body :tools [;(or (body :tools) [])
                      (merge {:type "web_search"}
                             (if (= false (search :external-web-access)) {:external_web_access false} {})
                             (if (empty? (or (search :allowed-domains) [])) {}
                               {:filters {:allowed_domains (search :allowed-domains)}}))])
    (put body :tool_choice {:type "web_search"}))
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
  (when search (put body :include [;(or (body :include) []) "web_search_call.action.sources"]))
  (if codex (codex-dialect request body) {:path "/responses" :body body}))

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
        "message" (do (emit :text rest (when (item :id) {:signature (item :id)}))
                    # Cited sources of a hosted search's answer, with the text they cite.
                    (when (some |(some (fn [a] (= "url_citation" (get a :type))) (or (get $ :annotations) []))
                                (or (item :content) []))
                      (array/push out {:type :hosted :block [:annotations index] :item item})))
        "function_call" (emit :tool-call rest {:id (call-item-id item) :name (item :name)})
        "web_search_call" (array/push out {:type :hosted :block block :item item})))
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
