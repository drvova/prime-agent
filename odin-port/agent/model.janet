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
   # Provenance, as Rust records it on every assistant message: the provider cell, its
   # protocol and the requested model id. Messages recorded before it (or scripted) lack it.
   # :stop is how the turn ended (Rust's stopReason); replay drops :error and :aborted turns.
   :assistant [[:role keyword? true]
               [:content (blocks-of :text text-block :thinking thinking-block
                                    :tool-call tool-call-block) true]
               [:provider keyword? false] [:api keyword? false] [:model string? false]
               [:stop |(has-value? [:stop :length :tool-use :error :aborted] $) false]]
   :tool-result [[:role keyword? true] [:id string? true] [:name string? true]
                 [:content (blocks-of :text text-block :image image-block) true]
                 [:error boolean? false]]})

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

# Rust's thinking levels (ModelThinkingLevel), weakest to strongest. A request's :reasoning
# is one of them but :off (no :reasoning asks for no thinking); provider-request clamps it to
# what the model supports (agent/providers.janet clamp-thinking).
(def thinking-ladder [:off :minimal :low :medium :high :xhigh :max])

(def request-fields
  [[:model string? true] [:system string? false] [:messages message-list? true]
   [:tools tool-list? false] [:max-tokens |(and (int? $) (pos? $)) false] [:temperature number? false]
   [:reasoning |(and (not= :off $) (has-value? thinking-ladder $)) false]])

(defn model-request [input] (contract-decode request-fields input))

# Replay (Rust transform_messages), the one place a history becomes what a provider is
# sent; the history itself stays exact. A request names its target (:provider, :api,
# :model); an assistant message from another source replays without what only its source
# understands: thinking becomes plain text (redacted thinking and empty thinking are
# dropped), tool calls lose their signatures, and tool-call ids pass through the
# protocol's normalizer, (normalize id request message), with each result following its
# call. A message of the same provider, protocol and model replays untouched. A message
# without provenance (recorded before the port kept it) keeps its thinking and signatures
# as before, but its ids are still normalized: a no-op for the provider's own ids.
# Then the turns are repaired as Rust repairs them: tool calls without a name are dropped
# (a turn of nothing else is left out, still ending the calls before it), errored and
# aborted turns are left out, a result answers only a call of the assistant turn before
# it, and a call left unanswered gets a "No result provided" error result before the
# next turn or prompt.
(defn same-source? [message request]
  (and (= (message :provider) (request :provider)) (= (message :api) (request :api))
       (= (message :model) (request :model))))

(defn- replay-thinking [block foreign]
  (cond
    (not foreign) block
    (or (block :redacted) (= "" (string/trim (block :text)))) nil
    {:type :text :text (block :text)}))

(defn- replay-call [block foreign id]
  (def call (merge-into @{} block {:id id}))
  (when foreign (put call :signature nil))
  (table/to-struct call))

(defn- unnamed-call? [block]
  (and (= :tool-call (block :type)) (= "" (string/trim (block :name)))))

(defn- calls-of [m] (filter |(= :tool-call ($ :type)) (m :content)))

(defn replay-messages [request normalize-id]
  (def renamed @{})
  (defn rename [id message]
    (def new (if normalize-id (normalize-id id request message) id))
    (unless (= new id) (put renamed id new))
    new)
  (defn transform [m]
    (case (m :role)
      :assistant
      (let [same (same-source? m request)
            foreign (and (not same) (not (nil? (m :provider))))
            content (keep |(cond
                             (unnamed-call? $) nil
                             same $
                             (= :thinking ($ :type)) (replay-thinking $ foreign)
                             (= :tool-call ($ :type)) (replay-call $ foreign (rename ($ :id) m))
                             $)
                          (m :content))]
        (if (and (empty? content) (some unnamed-call? (m :content)))
          :dropped
          (merge m {:content (tuple/slice content)})))
      :tool-result (if-let [id (renamed (m :id))] (merge m {:id id}) m)
      m))
  (def out @[])
  (var pending [])
  (def answered @{})
  (defn settle []
    (each call pending
      (unless (answered (call :id))
        (array/push out {:role :tool-result :id (call :id) :name (call :name) :error true
                         :content [{:type :text :text "No result provided"}]})))
    (set pending [])
    (table/clear answered))
  (each m (map transform (request :messages))
    (cond
      (= :dropped m) (settle)
      (= :assistant (m :role))
      (do (settle)
        (unless (has-value? [:error :aborted] (m :stop))
          (unless (empty? (calls-of m)) (set pending (calls-of m)))
          (array/push out m)))
      (= :tool-result (m :role))
      (when (find |(= (m :id) ($ :id)) pending)
        (put answered (m :id) true)
        (array/push out m))
      (do (settle) (array/push out m))))
  (settle)
  out)

(defn data-url [block] (string "data:" (block :mime) ";base64," (block :data)))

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
#   {:type :pricing :pricing partial}         what the provider reports about price (the
#       :pricing of providers.janet usage-cost); fields present overwrite earlier values
#   {:type :stop :reason :stop|:length|:tool-use|:error :message s?}
#   {:type :error :message s}
# :block is the protocol's own key for a content block. Without it, text and
# thinking deltas extend the newest block of the same type and tool calls open a new one.

(defn new-accumulator []
  @{:content @[] :blocks @{} :arguments @{} :usage (usage) :pricing @{} :stop nil :message nil})

(defn- open-block [acc kind key]
  (def known (and (not (nil? key)) (get (acc :blocks) key)))
  (def newest (last (acc :content)))
  (cond
    known known
    (and (nil? key) (not= kind :tool-call) newest (= kind (newest :type))) newest
    (let [block (case kind
                  :text @{:type :text :text ""}
                  :thinking @{:type :thinking :text ""}
                  :tool-call @{:type :tool-call :id "" :name "" :arguments @{}})]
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
            (when (event :signature) (put block :signature (event :signature))))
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
    :pricing (put acc :pricing (merge (acc :pricing) (event :pricing)))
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
    (unless (and (= :text (block :type)) (= "" (block :text)))
      (array/push content (table/to-struct out))))
  (var stop (acc :stop))
  (var message (acc :message))
  (when (nil? stop) (set stop :error) (set message "stream ended before a stop reason"))
  (when (and (= stop :stop) (some |(= :tool-call ($ :type)) content)) (set stop :tool-use))
  {:role :assistant :content (tuple/slice content) :usage (table/to-struct (acc :usage))
   :pricing (table/to-struct (acc :pricing)) :stop stop :error-message message
   :id (acc :id) :response-model (acc :model)})

# HTTP failures share one classification; protocols only differ in body shape,
# and every supported dialect nests its explanation under error.message.
(def- overflow-peg
  (peg/compile
    ~(+ "prompt is too long" "request_too_large" "exceeds the context window"
        (* "input token count" (thru "exceeds the maximum"))
        (* "maximum prompt length is " :d) "reduce the length of the messages"
        (* "maximum context length is " :d) "exceeds the model's maximum context length"
        "exceeds the available context size" "greater than the context length"
        "context window exceeds limit" "model_context_window_exceeded"
        (* "context" (set "_ ") "length" (set "_ ") "exceeded")
        "too many tokens" "token limit exceeded" "payload too large"
        (* "request" (set "_ ") (+ "body" "entity") (set "_ ") (? "is ") "too" (set "_ ") "large"))))

(defn error-message-of [body]
  (def parsed (try (json-decode body) ([_] nil)))
  (def payload (if (indexed? parsed) (first parsed) parsed))
  (def err (and (dictionary? payload) (payload :error)))
  (cond
    (and (dictionary? err) (string? (err :message))) (err :message)
    (string? err) err
    (and (dictionary? payload) (string? (payload :message))) (payload :message)
    (string/slice body 0 (min 2000 (length body)))))

(defn classify-error [status body]
  (def message (error-message-of body))
  (def lower (string/ascii-lower message))
  (def kind
    (cond
      (peg/find overflow-peg lower) :context-overflow
      (= status 413) :context-overflow
      (or (= status 401) (= status 403)) :auth
      (and (= status 429) (or (string/find "quota" lower) (string/find "billing" lower))) :quota
      (= status 429) :rate-limit
      (or (= status 408) (= status 529) (>= status 500)) :server
      :invalid-request))
  {:status status :kind kind :message message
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
