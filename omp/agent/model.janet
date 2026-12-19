# Shared model vocabulary: one request contract, one normalized event stream,
# one accumulator, one usage shape and one error classification for every protocol.
# Protocols translate wire formats to and from this vocabulary and nothing else.

(defn- blocks-of [& kinds]
  (def contracts (struct ;kinds))
  (fn [blocks]
    (assert (indexed? blocks) "content must be a list of blocks")
    (each block blocks
      (assert (dictionary? block) "content block must be an object")
      (def fields (get contracts (get block :type)))
      (assert fields (string "unsupported content block " (get block :type)))
      (contract-decode fields block))
    true))

(def text-block [[:type keyword? true] [:text string? true] [:signature string? false]])
(def image-block [[:type keyword? true] [:mime string? true] [:data string? true]])
(def thinking-block [[:type keyword? true] [:text string? true]
                     [:signature string? false] [:redacted boolean? false]])
(def tool-call-block [[:type keyword? true] [:id string? true] [:name string? true]
                      [:arguments dictionary? true] [:signature string? false]])

(def message-contracts
  {:user [[:role keyword? true] [:content (blocks-of :text text-block :image image-block) true]]
   :assistant [[:role keyword? true]
               [:content (blocks-of :text text-block :thinking thinking-block
                                    :tool-call tool-call-block) true]]
   :tool-result [[:role keyword? true] [:id string? true] [:name string? true]
                 [:content (blocks-of :text text-block :image image-block) true]
                 [:error boolean? false] [:useless boolean? false]]})

(defn- message-list? [messages]
  (assert (indexed? messages) "messages must be a list")
  (each message messages
    (assert (dictionary? message) "message must be an object")
    (def fields (get message-contracts (get message :role)))
    (assert fields (string "unsupported message role " (get message :role)))
    (contract-decode fields message))
  true)

(def tool-fields [[:name string? true] [:description string? true]
                  [:parameters dictionary? true]])

(defn- tool-list? [tools]
  (assert (indexed? tools) "tools must be a list")
  (each tool tools (contract-decode tool-fields tool))
  true)

(def thinking-levels [:off :minimal :low :medium :high :xhigh :max])

(def request-fields
  [[:model string? true] [:system string? false] [:messages message-list? true]
   [:tools tool-list? false] [:max-tokens |(and (int? $) (pos? $)) false] [:temperature number? false]
   [:reasoning |(has-value? thinking-levels $) false]
   # The conversation's id (OMP's sessionId): prompt-cache and session routing where a
   # protocol sends one (Codex).
   [:session-id string? false]
   # :none offers the tools but forbids calling one (OMP's handoff request).
   [:tool-choice |(= :none $) false]
   # The provider's hosted web search (Anthropic's server tool, OpenAI's Responses tool)
   # for this request only, as OMP's web_search runs it (agent/web-search.janet):
   # {:allowed-domains [host] :blocked-domains [host] :external-web-access false?}.
   [:hosted-search dictionary? false]
   # Claude Code's request attribution (agent/loop.janet agent-request; read by the
   # Anthropic OAuth shaping): {:prompts n :turns n :prompt-ms ms :previous-message-id id}.
   [:turn dictionary? false]])

(defn model-request [input] (contract-decode request-fields input))

# Thinking levels as OMP names them (agent-core ThinkingLevel). A request's :reasoning is
# one of them: absent asks nothing of the model; :off turns thinking off explicitly (OMP's
# disableReasoning) where the provider needs that said.
(def effort-levels [:minimal :low :medium :high :xhigh :max])

# A model's catalog thinking ladder (OMP ThinkingConfig, generated into model metadata):
#   {:mode :effort|:budget|:google-level|:anthropic-adaptive|:anthropic-budget-effort
#    :efforts [levels] :effort-map {level wire} :budgets {level tokens} :requires-effort
#    :default-level :supports-display :suppress-when-off :routing {level|:off wire-id}}
(defn model-efforts [info]
  (if (get info :reasoning) (get-in info [:thinking :efforts] []) []))

(defn minimum-effort [info] (first (model-efforts info)))

# The level a model serves for a requested one (OMP clampThinkingLevelForModel, with
# normalizeMandatoryReasoningOptions for :off): a model without a catalog ladder keeps the
# request; a non-reasoning one thinks not at all (nil); an unserved level follows the
# ladder's effort map to a served tier, else climbs down to the nearest lower tier, else
# the lowest. :off stays :off unless the endpoint makes thinking mandatory.
(defn clamp-thinking [info level]
  (def thinking (get info :thinking))
  (cond
    (nil? level) nil
    (nil? thinking) level
    (not (get info :reasoning)) nil
    (= level :off) (if (and (thinking :requires-effort) (not (thinking :suppress-when-off)))
                     (or (minimum-effort info) :off)
                     :off)
    (let [levels (model-efforts info)
          aliased (get-in thinking [:effort-map level])]
      (cond
        (has-value? levels level) level
        (and aliased (has-value? levels aliased)
             (= aliased (get-in thinking [:effort-map aliased] aliased))) aliased
        (let [wanted (index-of level effort-levels)
              lower (filter |(<= (index-of $ effort-levels) wanted) levels)]
          (or (last lower) (first levels)))))))

(defn data-url [block] (string "data:" (block :mime) ";base64," (block :data)))

(defn text-content "A text content block." [text] {:type :text :text text})

(defn nonempty [x] (when (and (string? x) (not= "" x)) x))

# Unicode scalar values of a UTF-8 string; a malformed byte counts as U+FFFD.
(defn code-points [s]
  (def out @[])
  (var i 0)
  (while (< i (length s))
    (def b (s i))
    (def [n init] (cond (< b 0x80) [1 b] (= 0xC0 (band b 0xE0)) [2 (band b 0x1F)]
                        (= 0xE0 (band b 0xF0)) [3 (band b 0x0F)] (= 0xF0 (band b 0xF8)) [4 (band b 0x07)]
                        [0 0]))
    (var cp init)
    (var ok (and (pos? n) (<= (+ i n) (length s))))
    (when ok
      (for k 1 n
        (def c (s (+ i k)))
        (if (= 0x80 (band c 0xC0)) (set cp (bor (blshift cp 6) (band c 0x3F))) (set ok false))))
    (array/push out (if ok cp 0xFFFD))
    (+= i (if ok n 1)))
  out)

# Rust's short_hash (pa-ai utils_inner/hash.rs, itself the TS shortHash): two 32-bit
# multiplicative hashes over the UTF-16 code units, printed base 36, h2 then h1.
(def- u32 (int/u64 0xffffffff))
(defn- mul32 [a b] (band (* a (int/u64 b)) u32))
(defn- base36 [v]
  (def digits "0123456789abcdefghijklmnopqrstuvwxyz")
  (var n v)
  (def out @"")
  (forever
    (buffer/push-byte out (digits (int/to-number (% n (int/u64 36)))))
    (set n (/ n (int/u64 36)))
    (when (zero? (int/to-number n)) (break)))
  (string/reverse out))

(defn short-hash [s]
  (var h1 (int/u64 0xdeadbeef))
  (var h2 (int/u64 0x41c6ce57))
  (each cp (code-points s)
    (each unit (if (< cp 0x10000) [cp]
                 [(+ 0xD800 (brshift (- cp 0x10000) 10)) (+ 0xDC00 (band (- cp 0x10000) 0x3FF))])
      (set h1 (mul32 (bxor h1 (int/u64 unit)) 2654435761))
      (set h2 (mul32 (bxor h2 (int/u64 unit)) 1597334677))))
  (set h1 (bxor (mul32 (bxor h1 (brushift h1 16)) 2246822507)
                (mul32 (bxor h2 (brushift h2 13)) 3266489909)))
  (set h2 (bxor (mul32 (bxor h2 (brushift h2 16)) 2246822507)
                (mul32 (bxor h1 (brushift h1 13)) 3266489909)))
  (string (base36 h2) (base36 h1)))

# JavaScript's text.slice(start, end) over code points (the indices OpenAI annotates).
(defn code-point-slice [text start end]
  (var i 0) (var at 0) (var from nil) (var to nil)
  (while (and (< at (length text)) (nil? to))
    (when (= i start) (set from at))
    (when (= i end) (set to at))
    (++ at)
    (while (and (< at (length text)) (= 0x80 (band (text at) 0xC0))) (++ at))
    (++ i))
  (when (and (nil? to) (= i end)) (set to at))
  (when (and from to) (string/slice text from to)))

# The first n characters of a UTF-8 string.
(defn take-chars [s n]
  (var seen 0)
  (var end (length s))
  (for i 0 (length s)
    (when (not= 0x80 (band (s i) 0xC0))
      (when (= seen n) (set end i) (break))
      (++ seen)))
  (string/slice s 0 end))

# Tool-call ids as strict providers accept them (Rust normalize_tool_call_id): every
# character but ASCII letters, digits, "_" and "-" becomes "_", at most limit characters.
(defn sanitize-id [id limit]
  (def out @"")
  (each cp (take limit (code-points id))
    (buffer/push-byte out (if (or (<= 48 cp 57) (<= 65 cp 90) (<= 97 cp 122) (= cp 95) (= cp 45)) cp 95)))
  (string out))

(defn text-of [blocks]
  (string/join (seq [b :in blocks :when (= :text (b :type))] (b :text))))

# Usage counts are disjoint: input excludes cached tokens and output includes reasoning.
(defn usage [&named input output cache-read cache-write reasoning]
  (def u @{:input (or input 0) :output (or output 0) :cache-read (or cache-read 0)
           :cache-write (or cache-write 0) :reasoning (or reasoning 0)})
  (put u :total (+ (u :input) (u :output) (u :cache-read) (u :cache-write))))

# Normalized stream events emitted by protocol decoders:
#   {:type :meta :id s :model s}
#   {:type :text :delta s :block k?}
#   {:type :thinking :delta s :signature s? :redacted bool? :block k?}
#   {:type :tool-call :block k? :id s? :name s? :delta s? :signature s?}
#   {:type :usage :usage partial-usage}      fields present overwrite earlier values
#   {:type :stop :reason :stop|:length|:tool-use|:error :message s?}
#   {:type :error :message s}
#   {:type :hosted :block k? :item dict? :delta s?}   a hosted (server) tool's block: its
#     provider item, and the raw JSON of its input as it streams (finished as :input)
#   {:type :text ... :citation dict}          a citation the provider attached to the text
# :block is the protocol's own key for a content block. Without it, text and
# thinking deltas extend the newest block of the same type and tool calls open a new one.

(defn new-accumulator []
  @{:content @[] :blocks @{} :arguments @{} :usage (usage) :stop nil :message nil})

(defn- open-block [acc kind key]
  (def known (and (not (nil? key)) (get (acc :blocks) key)))
  (def newest (last (acc :content)))
  (cond
    known known
    (and (nil? key) (not= kind :tool-call) newest (= kind (newest :type))) newest
    (let [block (case kind
                  :text @{:type :text :text ""}
                  :thinking @{:type :thinking :text ""}
                  :tool-call @{:type :tool-call :id "" :name "" :arguments @{}}
                  :hosted @{:type :hosted :item @{}})]
      (array/push (acc :content) block)
      (unless (nil? key) (put (acc :blocks) key block))
      block)))

(defn accumulate [acc event]
  (def kind (event :type))
  (case kind
    :meta (do (put acc :id (or (acc :id) (event :id)))
            (put acc :model (or (acc :model) (event :model))))
    :text (let [block (open-block acc :text (event :block))]
            (put block :text (string (block :text) (event :delta)))
            (when (event :signature) (put block :signature (event :signature)))
            (when-let [c (event :citation)] (put block :citations [;(or (block :citations) []) c])))
    :hosted (let [block (open-block acc :hosted (event :block))]
              (when (event :item) (merge-into (block :item) (event :item)))
              (when (event :delta)
                (def args (or (get (acc :arguments) block) @""))
                (buffer/push-string args (event :delta))
                (put (acc :arguments) block args)))
    :thinking (let [block (open-block acc :thinking (event :block))]
                (put block :text (string (block :text) (or (event :delta) "")))
                (when (event :signature)
                  (put block :signature (string (or (block :signature) "") (event :signature))))
                (when (event :redacted) (put block :redacted true)))
    :tool-call (let [block (open-block acc :tool-call (event :block))]
                 (when (and (= "" (block :id)) (event :id)) (put block :id (event :id)))
                 (when (and (= "" (block :name)) (event :name)) (put block :name (event :name)))
                 (when (event :signature) (put block :signature (event :signature)))
                 (when (event :delta)
                   (def args (or (get (acc :arguments) block) @""))
                   (buffer/push-string args (event :delta))
                   (put (acc :arguments) block args)))
    :usage (let [u (merge (acc :usage) (event :usage))]
             (put acc :usage (usage :input (u :input) :output (u :output)
                                    :cache-read (u :cache-read) :cache-write (u :cache-write)
                                    :reasoning (u :reasoning))))
    :stop (unless (= :error (acc :stop))
            (put acc :stop (event :reason))
            (put acc :message (event :message)))
    :error (do (put acc :stop :error) (put acc :message (event :message)))
    (error (string "unknown stream event " kind)))
  acc)

(defn- finish-arguments [acc block]
  (def raw (string (or (get (acc :arguments) block) "")))
  (if (= "" (string/trim raw))
    @{}
    (let [parsed (try (json-decode raw) ([_] nil))]
      (if (dictionary? parsed) parsed
        (do (put acc :stop :error)
          (put acc :message (string "invalid arguments for tool call " (block :name)))
          @{})))))

# The completed assistant message. A stream without a stop reason was truncated.
(defn assistant-message [acc]
  (def content @[])
  (each block (acc :content)
    (def out (table/clone block))
    (when (= :tool-call (block :type)) (put out :arguments (finish-arguments acc block)))
    (when (and (= :hosted (block :type)) (get (acc :arguments) block))
      (def input (try (json-decode (string ((acc :arguments) block))) ([_] nil)))
      (put out :item (merge (block :item) (if (dictionary? input) {:input input} {}))))
    (unless (and (= :text (block :type)) (= "" (block :text)))
      (array/push content (table/to-struct out))))
  (var stop (acc :stop))
  (var message (acc :message))
  (when (nil? stop) (set stop :error) (set message "stream ended before a stop reason"))
  (when (and (= stop :stop) (some |(= :tool-call ($ :type)) content)) (set stop :tool-use))
  {:role :assistant :content (tuple/slice content) :usage (table/to-struct (acc :usage))
   :stop stop :error-message message :id (acc :id) :model (acc :model)})

# HTTP failures share one classification; protocols only differ in body shape,
# and every supported dialect nests its explanation under error.message.
#
# Context overflow is OMP's evidence set (packages/ai/src/error/flags.ts
# CONTEXT_OVERFLOW_EVIDENCE_PATTERNS, the generic "exceeds the limit of N" and the
# "4xx (no body)" patterns) over the lower-cased message; `.*` is "anywhere later",
# `\b` a non-word neighbour.
(def- overflow-peg
  (peg/compile
    ~{:s (set " \t\r\n")
      :w (range "az" "09" "__")
      :end-word (! :w)
      :tokens (* "token" (? "s") :end-word)
      :num (some :d)
      :main
      (+ "prompt is too long" "input is too long for requested model" "exceeds the context window"
         (* "input token count" (thru "exceeds the maximum"))
         (* "maximum prompt length is " :d) "reduce the length of the messages"
         (* "maximum context length is " :num " tokens") "exceeds the available context size"
         (* "prompt" (any :s) "(" (any :s) :num (some :s) "tokens" (any :s) ")" (any :s) "+" (any :s) "max" (some :s)
            "tokens" (any :s) "(" (any :s) :num (any :s) ")" (some :s) "exceeds" (some :s) "the" (some :s) "context"
            (any :s) "(" (any :s) :num (any :s) ")")
         (* "prompt" (any :s) "(" (any :s) :num (some :s) "tokens" (any :s) ")" (some :s) "leaves" (some :s) "no"
            (some :s) "room" (some :s) "to" (some :s) "answer" (some :s) "in" (some :s) "the" (some :s) "context"
            (any :s) "(" (any :s) :num (any :s) ")")
         (* "requested token" (thru (* "exceed" (thru (* "context " (+ "window" "length" "size"))))))
         (* "context " (+ "window" "length" "size") (thru (+ "exceeded" "overflow" "too small")))
         (* (+ "prompt" "input") (thru (* (+ "too long" "too large") (thru (+ "context" "n_ctx")))))
         (* "requested token" (thru (* (+ "exceed" "greater than") (thru (+ "n_ctx" "context")))))
         "greater than the context length" "context window exceeds limit" "exceeded model token limit"
         (* "context" (set "_ ") "length" (set "_ ") "exceeded") "too many tokens" "token limit exceeded"
         (* "request_too_large" (any (if-not (+ "\n" "token") 1)) :tokens)
         (* "token" (? "s") :end-word (any (if-not (+ "\n" "request_too_large") 1)) "request_too_large")
         "model_context_window_exceeded" "prompt filled the context window"
         (* "exceeds the limit of " :num) (* "chat history exceeds the " :num "-message limit")
         (* "4" (+ "00" "13") (any :s) (? "status code") (any :s) "(no body)"))}))

# OMP isOverflowText: a 400 whose body could not be read is the gateway's size cap; a
# 429/402 is a throughput or quota decision even when worded like an overflow.
(defn overflow-text? [text &opt status]
  (def lower (string/ascii-lower (or text "")))
  (cond
    (and (= status 400) (string/find "read body failed" lower)) true
    (has-value? [429 402] status) false
    (truthy? (peg/find overflow-peg lower))))

(defn error-message-of [body]
  (def parsed (try (json-decode body) ([_] nil)))
  (def payload (if (indexed? parsed) (first parsed) parsed))
  (def err (and (dictionary? payload) (payload :error)))
  (cond
    (and (dictionary? err) (string? (err :message))) (err :message)
    (string? err) err
    (and (dictionary? payload) (string? (payload :message))) (payload :message)
    (string/slice body 0 (min 2000 (length body)))))

# An HTTP refusal. Its kind is read from the error's type and the provider's own words
# (:provider-message), as OMP reads the whole body; its :message, what a user is shown,
# leads with the status and the type, since the words alone can be as bare as a
# gateway's "Error".
(defn classify-error [status body]
  (def words (error-message-of body))
  (def parsed (try (json-decode body) ([_] nil)))
  (def err (get (if (indexed? parsed) (first parsed) parsed) :error))
  (def type (and (dictionary? err) (string? (err :type)) (err :type)))
  (def said (string/join (filter nonempty [type words]) " "))
  (def lower (string/ascii-lower said))
  (def kind
    (cond
      (overflow-text? said status) :context-overflow
      # A bare 413 is dual-flagged in OMP (overflow and payload rejection).
      (and (= status 413) (empty? (string/trim said))) :context-overflow
      (= status 413) :payload-too-large
      (or (= status 401) (= status 403)) :auth
      (and (= status 429) (or (string/find "quota" lower) (string/find "billing" lower))) :quota
      (= status 429) :rate-limit
      (or (= status 408) (= status 529) (>= status 500)) :server
      :invalid-request))
  (def shown (string/trim words))
  {:status status :kind kind :provider-message words
   :message (string/join (filter nonempty [(unless (string/has-prefix? (string status) shown) (string status))
                                           (and type (string type ":")) shown]) " ")
   :retryable (has-value? [:rate-limit :server] kind)})

# One streaming pipeline for every protocol: bytes -> SSE -> JSON -> decode -> accumulate.
(defn new-stream [decode &opt limit]
  @{:decode decode :sse (new-sse (or limit (* 16 1024 1024))) :state @{}
    :acc (new-accumulator)})

(defn stream-feed [stream chunk]
  (def out @[])
  (each sse (sse-feed (stream :sse) chunk)
    (unless (= "[DONE]" (sse :data))
      (each event ((stream :decode) (stream :state) (json-decode (sse :data)) (sse :event))
        (accumulate (stream :acc) event)
        (array/push out event))))
  out)

(defn stream-finish [stream] (assistant-message (stream :acc)))
