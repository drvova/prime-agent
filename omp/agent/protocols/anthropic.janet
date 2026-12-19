# Anthropic Messages dialect (POST /v1/messages, streaming).
# Paths carry the /v1 version: providers name the bare host, e.g. "https://api.anthropic.com".

# Output budget for models outside the catalog (provider-request sets the catalog's).
(def- default-max-tokens 32000)
# Rust's budgets for models outside the catalog; :minimal, :xhigh and :max as OMP's.
(def- thinking-budget {:minimal 1024 :low 2048 :medium 8192 :high 16384 :xhigh 32768 :max 32768})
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
    # Ids as Rust normalizes them for Anthropic: [A-Za-z0-9_-], at most 64 characters.
    :tool-call {:type "tool_use" :id (sanitize-id (block :id) 64) :name (block :name) :input (block :arguments)}))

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
        (array/push results {:type "tool_result" :tool_use_id (sanitize-id (m :id) 64)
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

# Prompt caching as OMP places it (anthropic.ts applyHeadCaching, applyPromptCaching):
# the stable head (the last tool and the system block), then the newest message, a
# checkpoint every 15 conversational user turns before it, then the second newest; at
# most 4 breakpoints. A message's breakpoint goes on its last block that is not thinking.
(def- max-breakpoints 4)
(def- decimation 15)

(defn- cache-message [messages i]
  (def m (messages i))
  (def content (m :content))
  (if (string? content)
    (do (put messages i (merge m {:content [(with-cache {:type "text" :text content})]})) true)
    (when-let [j (find-index |(not (index-of ($ :type) ["thinking" "redacted_thinking"])) (reverse content))]
      (def k (- (length content) 1 j))
      (unless ((content k) :cache_control)
        (put messages i (merge m {:content [;(slice content 0 k) (with-cache (content k)) ;(slice content (inc k))]}))
        true))))

(defn- conversational-user? [m]
  (and (= "user" (m :role))
       (or (string? (m :content)) (some |(not= "tool_result" ($ :type)) (m :content)))))

(defn- cache-messages [messages budget]
  (var applied 0)
  (defn decorate [i]
    (when (and (< applied budget) (cache-message messages i)) (++ applied)))
  (def n (length messages))
  (def turns (count conversational-user? messages))
  (unless (zero? n) (decorate (dec n)))
  (when (>= turns decimation)
    (var since (% turns decimation))
    (loop [i :down-to [(dec n) 0] :while (< applied budget)
           :when (conversational-user? (messages i))]
      (if (pos? since) (-- since)
        (do (set since (dec decimation)) (decorate i)))))
  (when (> n 1) (decorate (- n 2))))

# OMP's Anthropic thinking (stream.ts ANTHROPIC_THINKING, anthropic.ts
# planAnthropicThinking) for a catalog model's ladder; :reasoning is already clamped.
(def- anthropic-thinking-budgets {:minimal 1024 :low 4096 :medium 8192 :high 16384 :xhigh 32768 :max 32768})
(def- output-buffer 4000)

(defn- catalog-thinking [body request info flags]
  (def thinking (info :thinking))
  (def level (request :reasoning))
  (def adaptive (and (= :anthropic-adaptive (thinking :mode)) (not (flags :disable-adaptive-thinking))))
  (def tag-only (and adaptive (thinking :effort-map) (not (empty? (thinking :efforts)))
                     (all |(= :adaptive (get-in thinking [:effort-map $])) (thinking :efforts))))
  (def on (and level (not= level :off)))
  (def display (if adaptive
                 (if (thinking :supports-display) {:display "summarized"} {})
                 (if (= false (thinking :supports-display)) {} {:display "summarized"})))
  (defn effort []
    (when on
      (def mapped (get-in thinking [:effort-map level] level))
      (cond (= mapped :minimal) "low" (= mapped :adaptive) nil (string mapped))))
  (def model-max (info :max-output))
  (cond
    (and (not on) (flags :disabled-thinking))
    (case (flags :disabled-thinking)
      :between-tools (put body :thinking {:type "between_tools"})
      :omit nil
      :adaptive (put body :thinking (merge {:type "adaptive"} (if (thinking :supports-display) {:display "summarized"} {})))
      (put body :thinking {:type "disabled"}))
    (and (not on) (not (flags :requires-thinking-enabled)))
    (cond
      (flags :supports-between-tools-thinking) (put body :thinking {:type "between_tools"})
      (and adaptive (not tag-only)) (put body :output_config {:effort "low"})
      (put body :thinking {:type "disabled"}))
    adaptive
    (let [budget (get anthropic-thinking-budgets level 0)]
      (when on
        (put body :max_tokens (min (+ (body :max_tokens) budget) (or model-max math/inf))))
      (put body :thinking (merge {:type "adaptive"} display))
      (when-let [e (and (not tag-only) (effort))] (put body :output_config {:effort e})))
    (let [wanted (get anthropic-thinking-budgets level 1024)
          budget (if (and model-max (< model-max (+ wanted output-buffer))) (- model-max output-buffer) wanted)
          total (min (+ (body :max_tokens) budget) (or model-max math/inf))]
      (if (< budget (anthropic-thinking-budgets :minimal))
        (put body :thinking {:type "disabled"})
        (do
          (put body :max_tokens total)
          (put body :thinking (merge {:type "enabled" :budget_tokens budget} display))
          (when (= :anthropic-budget-effort (thinking :mode))
            (when-let [e (effort)] (put body :output_config {:effort e}))))))))

# Model metadata (:model-info): adaptive models take an effort instead of a thinking
# budget; always-thinking models also reject sampling params and a disabled thinking.
# A catalog model (:thinking, :compat) follows OMP's rules instead (catalog-thinking).
(defn- anthropic-request [request]
  (def model (request :model))
  (def info (or (request :model-info) {}))
  (def flags (or (request :compat) {}))
  (def catalog (and (info :thinking) true))
  (def adaptive (if catalog
                  (and (= :anthropic-adaptive (get-in info [:thinking :mode]))
                       (not (flags :disable-adaptive-thinking)))
                  (info :adaptive-thinking)))
  (def messages (anthropic-messages-of (request :messages)))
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
    (def tools (map |(merge @{:name ($ :name) :description ($ :description)
                              :input_schema {:type "object"
                                             :properties (get-in $ [:parameters :properties] {})
                                             :required (get-in $ [:parameters :required] [])}}
                            (if (= false (flags :supports-eager-tool-input-streaming)) {} {:eager_input_streaming true}))
                    (request :tools)))
    (put tools (dec (length tools)) (with-cache (last tools)))
    (put body :tools tools)
    # :tool-choice :none offers the tools without letting the model call one (OMP's handoff).
    (when (= :none (request :tool-choice)) (put body :tool_choice {:type "none"})))
  # Hosted web search: Anthropic's server tool (OMP web/search/providers/anthropic.ts),
  # site: hosts as allowed_domains, else -site: hosts as blocked_domains.
  (when-let [search (request :hosted-search)]
    (put body :tools [;(or (body :tools) [])
                      (merge {:type "web_search_20250305" :name "web_search"}
                             (if (empty? (or (search :allowed-domains) [])) {} {:allowed_domains (search :allowed-domains)})
                             (if (empty? (or (search :blocked-domains) [])) {} {:blocked_domains (search :blocked-domains)}))]))
  (cache-messages messages (- max-breakpoints (if (request :system) 1 0) (if (request :tools) 1 0)))
  (def reasoning (if (= :off (request :reasoning)) nil (request :reasoning)))
  # The budget folds into max_tokens, capped by the model's max output (Rust
  # adjust_max_tokens_for_thinking); a known non-reasoning model never thinks.
  (cond
    (= false (info :reasoning)) nil
    # A hosted search asks nothing of thinking (OMP's search body has no thinking field).
    (and (request :hosted-search) (nil? (request :reasoning))) nil
    catalog (catalog-thinking body request info flags)
    (and reasoning adaptive)
    (do (put body :thinking {:type "adaptive" :display "summarized"})
      (put body :output_config {:effort (if (= reasoning :minimal) "low" (string reasoning))}))
    reasoning
    (let [wanted (thinking-budget reasoning)
          total (min (+ (body :max_tokens) wanted) (or (info :max-output) math/inf))
          budget (if (<= total wanted) (max min-thinking (- total min-thinking)) wanted)]
      (put body :thinking {:type "enabled" :budget_tokens budget :display "summarized"})
      (put body :max_tokens total))
    (and (info :reasoning) (not (info :always-thinking)))
    (put body :thinking {:type "disabled"}))
  (def thinking-type (get-in body [:thinking :type]))
  (when (and (request :temperature)
             (if catalog
               (and (not= false (flags :supports-sampling-params))
                    (or (nil? thinking-type) (= "disabled" thinking-type)))
               (and (not reasoning) (not (info :always-thinking)))))
    (put body :temperature (request :temperature)))
  {:path "/v1/messages" :body body :headers headers})

(def- usage-fields
  {:input_tokens :input :output_tokens :output
   :cache_read_input_tokens :cache-read :cache_creation_input_tokens :cache-write})

(defn- partial-usage [raw]
  (tabseq [[wire field] :pairs usage-fields :when (number? (raw wire))] field (raw wire)))

(def- anthropic-stop
  {"end_turn" [:stop] "stop_sequence" [:stop] "pause_turn" [:stop] "max_tokens" [:length]
   "tool_use" [:tool-use] "refusal" [:error "Provider stop_reason: refusal"]
   "sensitive" [:error "Provider stop_reason: sensitive"]})

# A tool name as sent under Claude Code's OAuth shaping ((state :tool-prefix), set by
# anthropic-oauth-shape), without its prefix (OMP stripClaudeToolPrefix).
(defn- tool-name [state name]
  (def prefix (state :tool-prefix))
  (if (and prefix (string? name) (string/has-prefix? (string/ascii-lower prefix) (string/ascii-lower name)))
    (string/slice name (length prefix))
    name))

# The stop reason arrives on message_delta but only counts once message_stop confirms it.
# Hosted (server) tool blocks, server_tool_use and web_search_tool_result, become :hosted
# events (their input JSON streams like a tool call's); text citations ride on :text.
(defn- anthropic-decode [state event name]
  (def out @[])
  (def k (event :index))
  (def start (or (event :content_block) {}))
  (def delta (or (event :delta) {}))
  (def hosted (or (state :hosted) ((put state :hosted @{}) :hosted)))
  (if (or (= name "error") (= (event :type) "error"))
    (array/push out {:type :error :message (error-message-of (json-encode event))})
    (case (event :type)
      "message_start"
      (let [message (or (event :message) {})]
        (array/push out {:type :meta :id (message :id) :model (message :model)})
        (when (dictionary? (message :usage))
          (array/push out {:type :usage :usage (partial-usage (message :usage))})))
      "content_block_start"
      (case (start :type)
        "tool_use" (array/push out {:type :tool-call :block k :id (start :id) :name (tool-name state (start :name))})
        "server_tool_use" (do (put hosted k true)
                            (array/push out {:type :hosted :block k
                                             :item {:type "server_tool_use" :id (start :id) :name (tool-name state (start :name))}}))
        "web_search_tool_result" (do (put hosted k true) (array/push out {:type :hosted :block k :item start}))
        "redacted_thinking" (array/push out {:type :thinking :delta "" :signature (start :data)
                                             :redacted true :block k}))
      "content_block_delta"
      (case (delta :type)
        "text_delta" (array/push out {:type :text :delta (delta :text) :block k})
        "thinking_delta" (array/push out {:type :thinking :delta (delta :thinking) :block k})
        "signature_delta" (array/push out {:type :thinking :delta "" :signature (delta :signature)
                                           :block k})
        "citations_delta" (array/push out {:type :text :delta "" :block k :citation (delta :citation)})
        "input_json_delta" (array/push out {:type (if (hosted k) :hosted :tool-call) :block k :delta (delta :partial_json)}))
      "message_delta"
      (do
        (when-let [reason (delta :stop_reason)]
          (put state :stop (get anthropic-stop reason
                                [:error (string "Unhandled stop reason: " reason)]))
          # A hosted search's refusal keeps the classifier's verdict for its answer.
          (when (and (= reason "refusal") (not (empty? hosted)))
            (def details (or (delta :stop_details) (event :stop_details) {}))
            (array/push out {:type :hosted :block :refusal
                             :item {:type "refusal" :category (details :category) :explanation (details :explanation)}})))
        (when (dictionary? (event :usage))
          (array/push out {:type :usage :usage (partial-usage (event :usage))})))
      "message_stop"
      (let [[reason message] (or (state :stop) [:stop])]
        (array/push out {:type :stop :reason reason :message message}))))
  out)

(defn anthropic-models [payload]
  (map |{:id ($ :id) :name ($ :display_name)} (payload :data)))

# An Anthropic OAuth login (Claude Pro/Max) is sent as Claude Code sends it (OMP
# anthropic-headers.ts buildAnthropicHeaders' OAuth branch and buildClaudeCodeBetas,
# claude-code-fingerprint.ts, claude-code-turn.ts, anthropic.ts buildAnthropicSystemBlocks,
# encodeAnthropicToolName, getCacheControl): the token as a bearer (the provider's
# :auth), Claude Code's beta profile (an agent-loop request: tools or thinking; else a side
# query), user agent, x-app and Stainless headers, the session id and per-request
# attribution headers, ?beta=true; the billing block (cc_version fingerprint, the cch
# attestation patched into the encoded body, attest-cch; the request's attribution fields)
# and Claude Code's identity as the first system blocks; custom tool names prefixed "_"
# (stripped from the answer's calls, anthropic-decode); 1-hour cache breakpoints where the
# model keeps them; metadata.user_id (claude-code-user-id: the login's account and OMP's
# install id); diagnostics on the first-party API. A provider's :shape
# (agent/custom-providers.janet applies it when the host bound an oauth row: credential-info
# :kind "oauth").
(def claude-code-version "2.1.336")
(defn- claude-code-version-now []
  (def pinned (try (os/getenv "PI_AI_CLAUDE_CODE_VERSION") ([_] nil)))
  (if (and pinned (not (empty? pinned))) pinned claude-code-version))
(def claude-code-identity "You are Claude Code, Anthropic's official CLI for Claude.")
(def- claude-billing-prefix "x-anthropic-billing-header:")
(def- claude-tool-prefix "_")
(def- builtin-tool-names {"web_search" true "code_execution" true "text_editor" true "computer" true})
(def- stainless-headers
  {"x-stainless-arch" "x64" "x-stainless-lang" "js" "x-stainless-os" "Linux"
   "x-stainless-package-version" "0.128.0" "x-stainless-retry-count" "0"
   "x-stainless-runtime" "node" "x-stainless-runtime-version" "v26.12.1"
   "x-stainless-timeout" "600"})

(defn- claude-tool-name [name]
  (if (builtin-tool-names (string/ascii-lower name)) name (string claude-tool-prefix name)))

(defn- claude-code-betas [agent thinking flags extended-ttl]
  (def thinking-turn (and agent thinking))
  (def betas @[])
  (when agent (array/push betas "claude-code-20250219"))
  (array/push betas "oauth-2025-04-20" "interleaved-thinking-2025-05-14")
  (unless (= false (flags :supports-context-management)) (array/push betas "context-management-2025-06-27"))
  (array/push betas "prompt-caching-scope-2026-01-05")
  (when (flags :supports-per-message-effort) (array/push betas "per-turn-control-2026-07-01"))
  (when (flags :supports-mid-conversation-tool-changes) (array/push betas "mid-conversation-tool-changes-2026-07-01"))
  (array/push betas "tool-provenance-2026-10-26" "thinking-token-count-2026-05-13")
  (when (flags :supports-turn-scoped-system) (array/push betas "mid-conversation-system-clear-at-2026-08-21"))
  (unless agent (array/push betas "claude-code-side-query-2026-09-29"))
  (when thinking-turn (array/push betas "effort-2025-11-24"))
  (unless agent (array/push betas "structured-outputs-2025-12-15"))
  (when (and thinking-turn (flags :supports-thinking-binding-controls)) (array/push betas "thinking-binding-controls-2026-08-01"))
  (when extended-ttl (array/push betas "extended-cache-ttl-2025-04-11"))
  (array/push betas "cache-diagnosis-2026-04-07")
  (when agent (array/push betas "fallback-credit-2026-06-01"))
  betas)

# The first conversational user text (extractClaudeCodeFirstWireUserMessageText).
(defn- first-user-text [messages]
  (var found nil)
  (each m messages
    (when (and (nil? found) (= :user (m :role)))
      (if-let [b (find |(and (= :text ($ :type)) (not (empty? (string/trim ($ :text))))) (m :content))]
        (set found (b :text))
        (when (some |(= :image ($ :type)) (m :content)) (set found "")))))
  (or found ""))

# Claude Code's tools-used header: the wire names of the tools the conversation called.
(defn- tools-used [messages]
  (def seen @{})
  (def entries @[])
  (var bytes 2)
  (var full false)
  (each m messages
    (when (= :assistant (m :role))
      (each b (m :content)
        (when (and (not full) (= :tool-call (b :type)))
          (def name (claude-tool-name (b :name)))
          (unless (or (seen name) (> (length name) 256))
            (def entry (json-encode {:name name}))
            (def size (+ (length entry) (if (empty? entries) 0 1)))
            (if (or (= 64 (length entries)) (> (+ bytes size) 7168))
              (set full true)
              (do (put seen name true) (array/push entries entry) (+= bytes size))))))))
  (string "[" (string/join entries ",") "]"))

(def- request-id-peg (peg/compile ~(* "req_" (between 1 36 (+ :w (set "_-"))) -1)))
(def- message-id-peg (peg/compile ~(* "msg_" (between 1 64 (+ :w "_")) -1)))

# A v4-shaped UUID derived from the prompt (promptUuid), the same for its whole tool loop.
(defn- prompt-uuid [session-id ms turn-index]
  (def h (native/digest :sha256 (string "claude-code-prompt\0" session-id "\0" (string/format "%d" ms) "\0" turn-index)))
  (def variant (string/format "%x" (bor 8 (band 3 (scan-number (string/slice h 16 17) 16)))))
  (string (string/slice h 0 8) "-" (string/slice h 8 12) "-4" (string/slice h 13 16) "-" variant
          (string/slice h 17 20) "-" (string/slice h 20 32)))

# The request's attribution (resolveClaudeCodeTurn) from its messages and (request :turn).
(defn- claude-code-turn [request agent]
  (def used (tools-used (request :messages)))
  (if (not agent)
    {:class "auxiliary" :tools-used used}
    (let [turn (or (request :turn) {})
          prompts (or (turn :prompts) (count |(= :user ($ :role)) (request :messages)))
          ms (turn :prompt-ms)
          prev-req (turn :previous-request-id)
          prev-msg (turn :previous-message-id)]
      {:class "main" :tools-used used
       :prompt-id (when (and ms (pos? prompts)) (prompt-uuid (or (request :session-id) "") ms prompts))
       :origin (when (pos? prompts) "human") :prompt-index (when (pos? prompts) prompts) :turn-index (when (pos? prompts) prompts)
       :previous-request-id (when (and prev-req (peg/match request-id-peg prev-req)) prev-req)
       :previous-message-id (when (and prev-msg (peg/match message-id-peg prev-msg)) prev-msg)})))

(defn- billing-header [messages turn version]
  (def text (first-user-text messages))
  (def k (string ;(map |(or (code-point-slice text $ (+ $ 1)) "0") [4 7 20])))
  (def suffix (string/slice (native/digest :sha256 (string "59cf53e54c78" k version)) 0 3))
  (string claude-billing-prefix " cc_version=" version "." suffix "; cc_entrypoint=cli; cch=00000;"
          (if (turn :previous-request-id) (string " cc_prev_req=" (turn :previous-request-id) ";") "")
          (if (turn :prompt-id) (string " cc_prompt_id=" (turn :prompt-id) ";") "")
          (if (turn :origin) (string " cc_turn_origin=" (turn :origin) ";") "")
          (if (turn :prompt-index) (string " cc_prompt_index=" (turn :prompt-index) "; cc_turn_index=" (turn :turn-index) ";") "")))

# Claude Code's metadata.user_id (OMP anthropic-identity.ts generateClaudeJsonUserId):
# {"device_id","account_uuid"?,"session_id"}, the device id derived from OMP's install id
# and the login's account (deriveClaudeDeviceId).
(defn- claude-code-user-id [account install session]
  (def device (native/digest :sha256 (if account
                                       (string "omp-claude-device-id-v2\0" install "\0" account)
                                       (string "omp-claude-device-id-v1:" install))))
  (string `{"device_id":` (json-encode device) (if account (string `,"account_uuid":` (json-encode account)) "")
          `,"session_id":` (json-encode session) "}"))

# Claude Code's billing attestation (OMP anthropic.ts patchCch): the `cch=00000`
# placeholder of the billing system block becomes the low 20 bits of XXH64 over the
# encoded body with the placeholder in place, as 5 hex digits. A body whose placeholder is
# not within 150 bytes of the billing header's opening goes unattested, as OMP's does.
(def- cch-seed "4d659218e32a3268")
(defn- attest-cch [body]
  (def from (when-let [at (string/find claude-billing-prefix body)] (+ at (length claude-billing-prefix))))
  (def at (when from (string/find "cch=00000" body from)))
  (if (and at (<= (- at from) 150))
    (string (string/slice body 0 (+ at 4)) (string/slice (native/digest :xxh64 body cch-seed) 11)
            (string/slice body (+ at 9)))
    body))

(defn- with-ttl [x]
  (if (dictionary? (get x :cache_control)) (merge x {:cache_control {:type "ephemeral" :ttl "1h"}}) x))

(defn anthropic-oauth-shape [http request]
  (def body (http :body))
  (def headers (http :headers))
  (def flags (or (request :compat) {}))
  (def thinking (and (request :reasoning) (not= :off (request :reasoning))))
  (def agent (or (not (empty? (or (request :tools) []))) thinking))
  (def version (claude-code-version-now))
  (def extended-ttl (truthy? (flags :supports-long-cache-retention)))
  (def betas (claude-code-betas agent thinking flags extended-ttl))
  (each b (string/split "," (or (headers "anthropic-beta") ""))
    (def b (string/trim b))
    (unless (or (empty? b) (index-of b betas)) (array/push betas b)))
  (def turn (claude-code-turn request agent))
  (merge-into headers stainless-headers
              {"anthropic-beta" (string/join betas ",") "accept" "application/json"
               "user-agent" (string "claude-cli/" version " (external, cli)")
               "x-app" "cli" "anthropic-dangerous-direct-browser-access" "true"
               "x-claude-1p-request-class" (if (= "main" (turn :class)) "main" "summary-extraction")
               "x-claude-code-request-class" (turn :class)
               "x-claude-code-sandy-plover" (turn :tools-used)
               "x-client-request-id" (uuid-v4)})
  (when (turn :prompt-id) (put headers "x-claude-code-prompt-id" (turn :prompt-id)))
  (when-let [id (request :session-id)] (put headers "x-claude-code-session-id" id))
  (put http :url (string (http :url) (if (string/find "?" (http :url)) "&" "?") "beta=true"))
  # The identity keeps a breakpoint only when it ends the system blocks (applyHeadCaching).
  (def system (or (body :system) []))
  (put body :system [{:type "text" :text (billing-header (request :messages) turn version)}
                     (if (empty? system) {:type "text" :text claude-code-identity :cache_control {:type "ephemeral"}}
                       {:type "text" :text claude-code-identity})
                     ;system])
  # Custom tools go under Claude Code's prefix, in the tool list and in replayed calls.
  (when-let [tools (body :tools)]
    (put body :tools (map |(if (and ($ :name) (nil? ($ :type))) (merge $ {:name (claude-tool-name ($ :name))}) $) tools)))
  (put body :messages
       (map (fn [m]
              (if (and (= "assistant" (m :role)) (indexed? (m :content)))
                (merge m {:content (map |(if (= "tool_use" ($ :type)) (merge $ {:name (claude-tool-name ($ :name))}) $) (m :content))})
                m))
            (body :messages)))
  (when extended-ttl
    (put body :system (map with-ttl (body :system)))
    (when (body :tools) (put body :tools (map with-ttl (body :tools))))
    (put body :messages (map (fn [m] (if (indexed? (m :content)) (merge m {:content (map with-ttl (m :content))}) m))
                             (body :messages))))
  (put body :metadata {:user_id (claude-code-user-id (get (credential-info (http :credential)) :account)
                                                     (installation-id) (or (request :session-id) (uuid-v4)))})
  (when (and (= "main" (turn :class))
             (peg/match ~(* "https://api.anthropic.com" (+ "/" -1)) (string/ascii-lower (http :url))))
    (put body :diagnostics {:previous_message_id (or (turn :previous-message-id) :null)}))
  (put http :encode |(attest-cch (json-encode $)))
  (put http :decode {:tool-prefix claude-tool-prefix})
  http)

# The models list pages at 20 by default; one page of 1000 covers the catalog.
(def anthropic-messages
  {:request anthropic-request :decode anthropic-decode
   :auth {:header "x-api-key" :prefix ""}
   :models-path "/v1/models?limit=1000" :parse-models anthropic-models})
