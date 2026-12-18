# Anthropic Messages dialect (POST /v1/messages, streaming).
# Paths carry the /v1 version: provider cells name the bare host, e.g. "https://api.anthropic.com".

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
(def- omp-budgets {:minimal 1024 :low 4096 :medium 8192 :high 16384 :xhigh 32768 :max 32768})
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
    (let [budget (get omp-budgets level 0)]
      (when on
        (put body :max_tokens (min (+ (body :max_tokens) budget) (or model-max math/inf))))
      (put body :thinking (merge {:type "adaptive"} display))
      (when-let [e (and (not tag-only) (effort))] (put body :output_config {:effort e})))
    (let [wanted (get omp-budgets level 1024)
          budget (if (and model-max (< model-max (+ wanted output-buffer))) (- model-max output-buffer) wanted)
          total (min (+ (body :max_tokens) budget) (or model-max math/inf))]
      (if (< budget (omp-budgets :minimal))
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
  (cache-messages messages (- max-breakpoints (if (request :system) 1 0) (if (request :tools) 1 0)))
  (def reasoning (if (= :off (request :reasoning)) nil (request :reasoning)))
  # The budget folds into max_tokens, capped by the model's max output (Rust
  # adjust_max_tokens_for_thinking); a known non-reasoning model never thinks.
  (cond
    (= false (info :reasoning)) nil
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
          (array/push out {:type :usage :usage (partial-usage (message :usage))})))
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
          (array/push out {:type :usage :usage (partial-usage (event :usage))})))
      "message_stop"
      (let [[reason message] (or (state :stop) [:stop])]
        (array/push out {:type :stop :reason reason :message message}))))
  out)

(defn anthropic-models [payload]
  (map |{:id ($ :id) :name ($ :display_name)} (payload :data)))

# An Anthropic OAuth login (Claude Pro/Max) is sent as Claude Code sends it (OMP
# anthropic-headers.ts buildAnthropicHeaders' OAuth branch, buildClaudeCodeBetas,
# claude-code-fingerprint.ts): the token as a bearer (the provider cell's :auth), Claude
# Code's beta list, user agent, x-app and Stainless headers, ?beta=true, and Claude Code's
# identity as the first system block. A provider cell's :shape (agent/omp-providers.janet
# applies it when the host bound an oauth row: (native/omp-credentials) :kind "oauth").
(def claude-code-version "2.1.336")
(def claude-code-identity "You are Claude Code, Anthropic's official CLI for Claude.")
(def- stainless-headers
  {"x-stainless-arch" "x64" "x-stainless-lang" "js" "x-stainless-os" "Linux"
   "x-stainless-package-version" "0.128.0" "x-stainless-retry-count" "0"
   "x-stainless-runtime" "node" "x-stainless-runtime-version" "v26.12.1"
   "x-stainless-timeout" "600"})

(defn anthropic-oauth-shape [http request]
  (def body (http :body))
  (def headers (http :headers))
  (def thinking (let [t (get-in body [:thinking :type])] (and t (not= t "disabled"))))
  (def betas @["claude-code-20250219" "oauth-2025-04-20" "interleaved-thinking-2025-05-14"
               "context-management-2025-06-27" "prompt-caching-scope-2026-01-05"
               "tool-provenance-2026-10-26" "thinking-token-count-2026-05-13"])
  (when thinking (array/push betas "effort-2025-11-24"))
  (array/push betas "cache-diagnosis-2026-04-07" "fallback-credit-2026-06-01")
  (each b (string/split "," (or (headers "anthropic-beta") ""))
    (def b (string/trim b))
    (unless (or (empty? b) (index-of b betas)) (array/push betas b)))
  (merge-into headers stainless-headers
              {"anthropic-beta" (string/join betas ",") "accept" "application/json"
               "user-agent" (string "claude-cli/" claude-code-version " (external, cli)")
               "x-app" "cli" "anthropic-dangerous-direct-browser-access" "true"})
  (put http :url (string (http :url) (if (string/find "?" (http :url)) "&" "?") "beta=true"))
  (put body :system [{:type "text" :text claude-code-identity} ;(or (body :system) [])])
  http)

# The models list pages at 20 by default; one page of 1000 covers the catalog.
(def anthropic-messages
  {:request anthropic-request :decode anthropic-decode
   :auth {:header "x-api-key" :prefix ""}
   :models-path "/v1/models?limit=1000" :parse-models anthropic-models})
