# Anthropic Messages API: request building (prompt caching, thinking, images,
# the OAuth/Claude Code identity) and the SSE stream parser.
#
# Request options read from the turn request: :system :messages :max-tokens
# :thinking (:off :minimal :low :medium :high :xhigh :max) :thinking-budgets
# :cache-retention (:short :long :none) :system-prefix-len (bytes of the
# system prompt that are cache-stable) :temperature :headers :tool-choice.

(import ../turn :as turn)
(import ../../std/json :as json)

(def claude-code-version
  ```The Claude Code version an OAuth request claims; the API gates newer
  models on it, so it stays at or above the latest released Claude Code.```
  "2.1.281")

(def- fine-grained-tool-streaming-beta "fine-grained-tool-streaming-2025-05-14")
(def- interleaved-thinking-beta "interleaved-thinking-2025-05-14")
(def- claude-code-identity "You are Claude Code, Anthropic's official CLI for Claude.")

(defn- has-any? [id parts] (truthy? (some |(string/find $ id) parts)))

(defn always-on-thinking?
  "Models that think every turn and reject `thinking: disabled` and sampling params."
  [id]
  (has-any? id ["fable-5" "mythos-5" "mythos-preview" "opus-5-5" "opus-5.5"]))

(defn adaptive-thinking?
  "Models that take adaptive thinking with an effort instead of a token budget."
  [id]
  (has-any? id ["opus-4-6" "opus-4.6" "opus-5" "opus-4-7" "opus-4.7" "opus-4-8" "opus-4.8"
                "sonnet-4-6" "sonnet-4.6" "sonnet-5" "haiku-5" "fable-5" "mythos-5" "mythos-preview"]))

(defn oauth-token? "Whether a key is a Claude subscription (OAuth) token." [key]
  (truthy? (string/find "sk-ant-oat" (or key ""))))

(defn compat
  ```The model's Anthropic compat flags with their defaults: eager tool input
  streaming and long cache retention on; a thinking signature required on
  Claude models (non-signing compatible endpoints take unsigned thinking back).```
  [model]
  (def c (get model :compat {}))
  (def claude (or (= (model :provider) :anthropic) (string/find "claude" (string/ascii-lower (model :id)))))
  (defn flag [k dflt] (let [v (get c k)] (if (nil? v) dflt v)))
  {:eager-tool-input (flag :supportsEagerToolInputStreaming true)
   :long-cache (flag :supportsLongCacheRetention true)
   :requires-signature (flag :requiresThinkingSignature (truthy? claude))})

(defn cache-control
  ```The `cache_control` marker for a request, or nil when caching is off.
  Retention comes from the request (:short :long :none), else the scope's
  PI_CACHE_RETENTION=long, else short. Long is a one-hour TTL where the
  model supports it.```
  [model env retention]
  (def retention (or retention (if (= "long" (get env "PI_CACHE_RETENTION")) :long :short)))
  (unless (= retention :none)
    (if (and (= retention :long) ((compat model) :long-cache))
      {:type "ephemeral" :ttl "1h"}
      {:type "ephemeral"})))

(defn normalize-call-id "A tool call id as Anthropic accepts it." [id]
  (def out @"")
  (each b id
    (when (< (length out) 64)
      (buffer/push-byte out (if (or (and (>= b 48) (<= b 57)) (and (>= b 65) (<= b 90))
                                    (and (>= b 97) (<= b 122)) (= b 95) (= b 45))
                              b 95))))
  (string out))

(defn- blank? [s] (empty? (string/trim (or s ""))))

(defn- image-block [img]
  {:type "image" :source {:type "base64" :media_type (img :mime) :data (img :data)}})

(defn- tool-result-content [m]
  (def images (get m :images []))
  (if (empty? images)
    (m :text)
    (let [text (if (blank? (m :text)) [] [{:type "text" :text (m :text)}])]
      [;(if (empty? text) [{:type "text" :text "(see attached image)"}] text)
       ;(map image-block images)])))

(defn- thinking-blocks [m requires-signature]
  (def out @[])
  (each t (get m :thinking [])
    (def sig (get t :signature ""))
    (cond
      (t :redacted) (array/push out {:type "redacted_thinking" :data sig})
      (and (blank? (t :text)) (blank? sig)) nil
      # Unsigned thinking replays as thinking where the endpoint never signs;
      # Claude rejects it, so there it is dropped (never replayed as text).
      (blank? sig) (unless requires-signature (array/push out {:type "thinking" :thinking (t :text)}))
      (array/push out {:type "thinking" :thinking (t :text) :signature sig})))
  out)

(defn convert-messages
  ```The Messages API `messages` for a conversation. Consecutive tool results
  share one user message; with `cache` the last user message carries the
  conversation's cache marker.```
  [messages model cache]
  (def out @[])
  (def requires-signature ((compat model) :requires-signature))
  (each m (turn/transform-messages messages model)
    (case (m :role)
      :user
      (let [images (get m :images [])]
        (if (empty? images)
          (unless (blank? (m :text)) (array/push out {:role "user" :content (m :text)}))
          (array/push out {:role "user"
                           :content [;(if (blank? (m :text)) [] [{:type "text" :text (m :text)}])
                                     ;(map image-block images)]})))
      :assistant
      (let [blocks [;(thinking-blocks m requires-signature)
                    ;(if (blank? (m :text)) [] [{:type "text" :text (m :text)}])
                    ;(map |{:type "tool_use" :id (normalize-call-id ($ :id)) :name "eval"
                           :input {:code ($ :code)}}
                          (get m :calls []))]]
        (unless (empty? blocks) (array/push out {:role "assistant" :content blocks})))
      :tool
      (let [block {:type "tool_result" :tool_use_id (normalize-call-id (m :id))
                   :content (tool-result-content m) :is_error (truthy? (m :error))}
            prev (last out)]
        (if (and prev (= (prev :role) "user") (= "tool_result" (get-in prev [:content 0 :type])))
          (put out (dec (length out)) {:role "user" :content [;(prev :content) block]})
          (array/push out {:role "user" :content [block]})))))
  (when-let [lst (last out)]
    (when (and cache (= (lst :role) "user"))
      (def content (lst :content))
      (put out (dec (length out))
           {:role "user"
            :content (if (string? content)
                       [{:type "text" :text content :cache_control cache}]
                       [;(slice content 0 -2) (merge (last content) {:cache_control cache})])})))
  out)

(def- default-budgets {:minimal 1024 :low 2048 :medium 8192 :high 16384})

(defn budget-max-tokens
  ```[max-tokens thinking-budget] for budget-based thinking at `level`: the
  budget is added to the output budget, within the model's limit. Raises
  when no 1024-token budget fits with room for the reply.```
  [base model-max level &opt budgets]
  (def budgets (merge default-budgets (or budgets {})))
  (def level (case level :xhigh :high :max :high level))
  (var budget (max 1024 (get budgets level 1024)))
  (def max-tokens (min (+ base budget) model-max))
  (when (<= max-tokens 1024)
    (error "provider: budget-based thinking requires at least 1024 thinking tokens plus room for the response"))
  (when (<= max-tokens budget) (set budget (max 1024 (- max-tokens 1024))))
  [max-tokens budget])

(def- efforts {:minimal "low" :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"})

(defn- char-boundary? [s i]
  (and (> i 0) (< i (length s)) (not= 0x80 (band (s i) 0xC0))))

(defn build-params
  "The request body for one turn."
  [model request oauth cache]
  (def id (model :id))
  (def level (let [l (request :thinking)] (unless (= l :off) l)))
  (def base-max (or (request :max-tokens) (min (model :max-output) 32000)))
  (def adaptive (adaptive-thinking? id))
  (def [max-tokens budget]
    (if (and level (model :reasoning) (not adaptive))
      (budget-max-tokens base-max (model :max-output) level (request :thinking-budgets))
      [base-max nil]))
  (def system @[])
  (when oauth (array/push system @{:type "text" :text claude-code-identity}))
  (if-let [prompt (request :system)]
    (let [split (request :system-prefix-len)
          segments (if (and split (char-boundary? prompt split))
                     [(string/slice prompt 0 split) (string/slice prompt split)]
                     [prompt])]
      (each seg segments
        (array/push system (if cache @{:type "text" :text seg :cache_control cache}
                             @{:type "text" :text seg}))))
    (when (and cache (not (empty? system))) (put (first system) :cache_control cache)))
  # Tools render before the system prompt, so a system marker covers them; the
  # last tool takes the marker only when no system block follows it.
  (def tool @{:name "eval" :description turn/eval-tool-doc
              :input_schema {:type "object" :properties (turn/eval-schema :properties)
                             :required (turn/eval-schema :required)}})
  (when ((compat model) :eager-tool-input) (put tool :eager_input_streaming true))
  (when (and cache (empty? system)) (put tool :cache_control cache))
  (def params @{:model id :max_tokens max-tokens :stream true
                :messages (convert-messages (request :messages) model cache)
                :tools [(table/to-struct tool)]})
  (unless (empty? system) (put params :system (tuple/slice (map table/to-struct system))))
  (when-let [t (request :temperature)]
    (unless (or level (always-on-thinking? id)) (put params :temperature t)))
  (when (model :reasoning)
    (cond
      (and level adaptive)
      (do (put params :thinking {:type "adaptive" :display "summarized"})
        (put params :output_config {:effort (efforts level)}))
      level (put params :thinking {:type "enabled" :budget_tokens budget :display "summarized"})
      (not (always-on-thinking? id)) (put params :thinking {:type "disabled"})))
  (when-let [c (request :tool-choice)] (put params :tool_choice c))
  (table/to-struct params))

(defn request-headers
  ```The request headers: API version, betas, the Claude Code identity for an
  OAuth token, gateway variants, then the model's and the request's own
  headers, the key (x-api-key, or a bearer token), and OpenCode's routing
  identity beneath them all.```
  [model key request]
  (def oauth (oauth-token? key))
  (def betas @[])
  (unless ((compat model) :eager-tool-input) (array/push betas fine-grained-tool-streaming-beta))
  (when (and (get request :interleaved-thinking true) (not (adaptive-thinking? (model :id))))
    (array/push betas interleaved-thinking-beta))
  (def provider (model :provider))
  (def h @{"anthropic-version" "2023-06-01" "accept" "application/json"
           "anthropic-dangerous-direct-browser-access" "true"})
  (cond
    (and oauth (not (index-of provider [:cloudflare-ai-gateway :github-copilot])))
    (do (put h "anthropic-beta" (string/join ["claude-code-20250219" "oauth-2025-04-20" ;betas] ","))
      (put h "user-agent" (string "claude-cli/" claude-code-version))
      (put h "x-app" "cli"))
    (not (empty? betas)) (put h "anthropic-beta" (string/join betas ",")))
  (when (= provider :cloudflare-ai-gateway) (put h "cf-aig-authorization" (string "Bearer " key)))
  (merge-into h (get model :headers {}) (get request :headers {}))
  (if (or oauth (index-of provider [:cloudflare-ai-gateway :github-copilot]))
    (put h "Authorization" (string "Bearer " key))
    (put h "x-api-key" key))
  (table/to-struct (turn/opencode-headers model (request :session-id) h)))

(def- stop-reasons {"end_turn" :stop "pause_turn" :stop "stop_sequence" :stop
                    "max_tokens" :length "tool_use" :tool-use "refusal" :error "sensitive" :error})

(def- message-events {"message_start" true "message_delta" true "message_stop" true
                      "content_block_start" true "content_block_delta" true "content_block_stop" true
                      "message" true})

(defn cache-write-price
  ```The cache write price ($/M) a usage pays on standard Anthropic pricing:
  1.25x input for five-minute writes, 2x for one-hour writes, blended by the
  `cache_creation` split when the provider reports it. nil when the model's
  catalog price is not the standard 1.25x (another provider's pricing).```
  [model cache creation]
  (def input (get model :input-price 0))
  (def claude (or (= (model :provider) :anthropic) (string/has-prefix? "claude-" (model :id))
                  (string/has-prefix? "anthropic/" (model :id))))
  (when (and cache claude (< (math/abs (- (get model :cache-write-price 0) (* 1.25 input))) 1e-9))
    (def five (get creation :ephemeral_5m_input_tokens 0))
    (def hour (get creation :ephemeral_1h_input_tokens 0))
    (if (pos? (+ five hour))
      (/ (* input (+ (* five 1.25) (* hour 2))) (+ five hour))
      (* input (if (= (cache :ttl) "1h") 2 1.25)))))

(defn parse-stream
  ```Read one Anthropic SSE stream (`next-event` returns SSE events, nil at
  the end) into a turn result, calling `on-event` with stream events.
  Raises on an `error` event, a stream cut before `message_stop`, or a
  refusal.```
  [next-event model cache on-event]
  (def text @"")
  (def thinking @[])
  (def blocks @{})
  (def calls @[])
  (def usage (turn/new-usage))
  (var write-price (cache-write-price model cache nil))
  (var stop nil)
  (var raw-stop nil)
  (var started false)
  (var ended false)
  (defn take-usage [u]
    (each [k field] [[:input :input_tokens] [:output :output_tokens]
                     [:cache-read :cache_read_input_tokens] [:cache-write :cache_creation_input_tokens]]
      (when-let [n (turn/present (get u field))] (put usage k n)))
    (when-let [c (turn/present (get u :cache_creation))]
      (when-let [p (cache-write-price model cache c)] (set write-price p))))
  (while (def ev (next-event))
    (when (= (ev :event) "error")
      (def d (try (json/decode (ev :data)) ([_] {})))
      (errorf "provider: Anthropic stream error (%s): %s" (get-in d [:error :type] "unknown")
              (get-in d [:error :message] (ev :data))))
    (when (and (message-events (ev :event)) (not= (ev :data) ""))
      (def d (json/decode (ev :data)))
      (case (d :type)
        "message_start" (do (set started true) (take-usage (get-in d [:message :usage] {}))
                          # The prompt this request measured, reported before the reply
                          # streams: the live context estimate grows from it (engine/wire).
                          (when (pos? (+ (usage :input) (usage :cache-read) (usage :cache-write)))
                            (on-event {:type :prompt-usage :input (usage :input) :cache-read (usage :cache-read)
                                       :cache-write (usage :cache-write)})))
        "content_block_start"
        (let [b (d :content_block)]
          (put blocks (d :index)
               (case (b :type)
                 "thinking" (let [t @{:text @"" :signature @""}] (array/push thinking t) @{:kind :thinking :t t})
                 "redacted_thinking" (let [t @{:text "[Reasoning redacted]" :signature (get b :data "") :redacted true}]
                                       (array/push thinking t) @{:kind :redacted})
                 "tool_use" @{:kind :call :id (b :id) :json @""}
                 @{:kind (keyword (b :type))})))
        "content_block_delta"
        (let [delta (d :delta) b (get blocks (d :index) {})]
          (case (delta :type)
            "text_delta" (do (buffer/push text (delta :text)) (on-event {:type :text :delta (delta :text)}))
            "thinking_delta" (when (= (b :kind) :thinking)
                               (buffer/push (get-in b [:t :text]) (delta :thinking))
                               (on-event {:type :thinking :delta (delta :thinking)}))
            "signature_delta" (when (= (b :kind) :thinking) (buffer/push (get-in b [:t :signature]) (delta :signature)))
            "input_json_delta" (when (= (b :kind) :call) (buffer/push (b :json) (delta :partial_json)))
            nil))
        "content_block_stop"
        (let [b (get blocks (d :index) {})]
          (when (= (b :kind) :call)
            (def input (if (empty? (b :json)) {} (json/decode (b :json))))
            (def call {:id (b :id) :code (get input :code "")})
            (array/push calls call)
            (on-event {:type :call :id (call :id) :code (call :code)})))
        "message_delta"
        (do (when-let [r (turn/present (get-in d [:delta :stop_reason]))]
              (set raw-stop r)
              (set stop (or (stop-reasons r) (errorf "provider: unhandled stop reason: %s" r))))
          (take-usage (get d :usage {})))
        "message_stop" (set ended true)
        nil)))
  (when (and started (not ended))
    (error "provider: Anthropic stream ended before message_stop (unexpected end of stream)"))
  (when (= stop :error) (errorf "provider: the model stopped the response: %s" raw-stop))
  (def u (table/to-struct usage))
  (def msg @{:role :assistant :text (string text) :calls (tuple/slice calls)
             :model (model :id) :api (model :api)})
  (unless (empty? thinking)
    (put msg :thinking (tuple/slice (map |(table/to-struct (merge $ {:text (string ($ :text))
                                                                     :signature (string ($ :signature))}))
                                         thinking))))
  {:message (table/to-struct msg) :usage u :stop (or stop :stop)
   :cost (turn/cost model u write-price)})

(defn stream-turn
  "Run one turn against the Messages API."
  [target request on-event]
  (def model (target :model))
  (def key (target :key))
  (def cache (cache-control model (target :env) (request :cache-retention)))
  (turn/stream target "/v1/messages" (request-headers model key request)
               (build-params model request (oauth-token? key) cache) request on-event
               |(parse-stream $0 model cache $1)))
