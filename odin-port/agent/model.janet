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

(def request-fields
  [[:model string? true] [:system string? false] [:messages message-list? true]
   [:tools tool-list? false] [:max-tokens |(and (int? $) (pos? $)) false] [:temperature number? false]
   [:reasoning |(has-value? [:low :medium :high] $) false]])

(defn model-request [input] (contract-decode request-fields input))

(defn data-url [block] (string "data:" (block :mime) ";base64," (block :data)))

(defn nonempty [x] (when (and (string? x) (not= "" x)) x))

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
   :stop stop :error-message message :id (acc :id) :model (acc :model)})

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
