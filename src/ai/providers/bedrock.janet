# Amazon Bedrock Converse Stream (`bedrock-converse-stream`, pa-ai
# bedrock): `POST /model/{modelId}/converse-stream`, signed with SigV4 (or
# a bearer token), answered with the AWS event-stream's binary frames.
#
# Auth: a bearer token (the credential, else AWS_BEARER_TOKEN_BEDROCK)
# unless AWS_BEDROCK_SKIP_AUTH=1; else SigV4 with AWS_ACCESS_KEY_ID and
# AWS_SECRET_ACCESS_KEY (and AWS_SESSION_TOKEN), else the AWS_PROFILE (or
# default) section of the shared credentials file, else that profile's
# `credential_process` in the AWS config file; AWS_BEDROCK_SKIP_AUTH=1
# signs with dummy keys, for a local gateway. The region is AWS_REGION,
# AWS_DEFAULT_REGION, the model's standard endpoint's, or us-east-1; a
# model whose base URL is not a standard regional endpoint (a gateway,
# FIPS, GovCloud) is reached there.
#
# Claude models get prompt cache points (after the system prompt and on
# the last user turn) and their thinking: adaptive with an effort for the
# models that take it, else a budget.
#
# Not ported: HTTP/2 (the request rides HTTP/1.1, as the Rust release's
# does under AWS_BEDROCK_FORCE_HTTP1=1 or a proxy). The Rust release reads
# no container, instance or SSO credentials either.

(import ../turn :as turn)
(import ../oauth :as oauth)
(import ../../std/json :as json)
(import ../../std/http :as http)
(import ../../std/sha256 :as sha256)
(import ../../types :as types)
(import ../../shell :as shell)
(import ../quota :as quota)

# ------------------------------------------------------------------
# The event-stream framing (vnd.amazon.eventstream)

(def- crc-table
  (seq [i :range [0 256]]
    (var v (int/u64 i))
    (repeat 8 (set v (if (= 1 (int/to-number (band v 1))) (bxor (brushift v 1) (int/u64 0xEDB88320)) (brushift v 1))))
    v))

(defn crc32
  "The CRC-32 (IEEE) of `bytes`, as a number."
  [bytes]
  (var crc (int/u64 0xFFFFFFFF))
  (each b bytes
    (set crc (bxor (crc-table (int/to-number (band (bxor crc b) 0xFF))) (brushift crc 8))))
  (int/to-number (bxor crc (int/u64 0xFFFFFFFF))))

(defn- u32 [bytes at]
  (+ (* 16777216 (bytes at)) (* 65536 (bytes (+ at 1))) (* 256 (bytes (+ at 2))) (bytes (+ at 3))))
(defn- u16 [bytes at] (+ (* 256 (bytes at)) (bytes (+ at 1))))

(defn- parse-headers
  # name (u8 length + bytes), value type (u8), value; only strings are kept.
  # A header that overruns the section ends it.
  [bytes]
  (def out @{})
  (var at 0)
  (def n (length bytes))
  (while (<= (+ at 2) n)
    (def name-len (bytes at))
    (when (> (+ at 1 name-len) n) (break))
    (def name (string/slice bytes (+ at 1) (+ at 1 name-len)))
    (set at (+ at 1 name-len))
    (when (>= at n) (break))
    (def kind (bytes at))
    (++ at)
    (def width (case kind 0 0 1 0 2 1 3 2 4 4 5 8 8 8 9 16 nil))
    (cond
      width (set at (+ at width))
      (index-of kind [6 7])
      (do (when (> (+ at 2) n) (break))
        (def len (u16 bytes at))
        (when (> (+ at 2 len) n) (set at n) (break))
        (when (= kind 7) (put out name (string/slice bytes (+ at 2) (+ at 2 len))))
        (set at (+ at 2 len)))
      (break)))
  out)

(defn event-stream-decoder
  ```A decoder fed raw body chunks: (decode chunk) returns the complete
  messages so far, each {:event-type :exception-type :message-type
  :payload}. A frame whose prelude fails its CRC drops what is buffered; a
  frame whose message CRC fails, or whose headers overrun it, is skipped.```
  []
  (def buf @"")
  (fn [chunk]
    (buffer/push buf chunk)
    (def out @[])
    (while (>= (length buf) 16)
      (def total (u32 buf 0))
      (when (< total 16) (buffer/clear buf) (break))
      (when (< (length buf) total) (break))
      (def headers-len (u32 buf 4))
      (when (not= (crc32 (buffer/slice buf 0 8)) (u32 buf 8)) (buffer/clear buf) (break))
      (def frame (buffer/slice buf 0 total))
      (def rest (buffer/slice buf total))
      (buffer/clear buf)
      (buffer/push buf rest)
      (when (and (= (crc32 (buffer/slice frame 0 (- total 4))) (u32 frame (- total 4)))
                 (<= headers-len (- total 16)))
        (def headers (parse-headers (buffer/slice frame 12 (+ 12 headers-len))))
        (array/push out {:message-type (headers ":message-type") :event-type (headers ":event-type")
                         :exception-type (headers ":exception-type")
                         :payload (string (buffer/slice frame (+ 12 headers-len) (- total 4)))})))
    out))

(defn- events-of
  # The response's decoded messages one at a time (turn/stream's `events`).
  [next-chunk]
  (def decode (event-stream-decoder))
  (def pending @[])
  (fn []
    (while (and (empty? pending) (when-let [chunk (next-chunk)] (array/concat pending (decode chunk)) true)))
    (unless (empty? pending)
      (def m (first pending))
      (array/remove pending 0)
      m)))

# ------------------------------------------------------------------
# SigV4

(defn- hex [bytes] (string/join (map |(string/format "%02x" $) bytes)))

(defn- utc-parts [seconds]
  (def d (os/date seconds))
  (def date (string/format "%04d%02d%02d" (d :year) (inc (d :month)) (inc (d :month-day))))
  [(string/format "%sT%02d%02d%02dZ" date (d :hours) (d :minutes) (d :seconds)) date])

(defn- uri-encode
  # Every byte outside the unreserved set as %XX (`keep`: more bytes kept).
  [text keep]
  (def out @"")
  (each b text
    (if (or (<= 48 b 57) (<= 65 b 90) (<= 97 b 122) (index-of b (string/bytes (string "-_.~" keep))))
      (buffer/push-byte out b)
      (buffer/push out (string/format "%%%02X" b))))
  (string out))

(defn sigv4-headers
  ```The SigV4 headers of a request: {:x-amz-date :authorization
  :x-amz-security-token}. `params` is {:method :path :host :region
  :service :body :extra} (extra: [name value] pairs signed with it, their
  values trimmed with inner whitespace runs collapsed); `credentials`
  {:access-key-id :secret-access-key :session-token}; `seconds` the
  signing time. Every service but S3 encodes the escaped path again.```
  [params credentials seconds]
  (def [amz-date date-stamp] (utc-parts seconds))
  (def headers @[["content-type" "application/json"] ["host" (params :host)] ["x-amz-date" amz-date]])
  (each [k v] (get params :extra [])
    (array/push headers [(string/ascii-lower k) (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\t" " " v))) " ")]))
  (when-let [token (credentials :session-token)] (array/push headers ["x-amz-security-token" token]))
  (sort-by first headers)
  (def signed (string/join (map first headers) ";"))
  (def canonical (string (params :method) "\n" (uri-encode (params :path) "/") "\n\n"
                         (string/join (map |(string ($ 0) ":" ($ 1) "\n") headers)) "\n"
                         signed "\n" (sha256/digest (params :body))))
  (def scope (string date-stamp "/" (params :region) "/" (params :service) "/aws4_request"))
  (def to-sign (string "AWS4-HMAC-SHA256\n" amz-date "\n" scope "\n" (sha256/digest canonical)))
  (def key (reduce oauth/hmac-sha256 (string "AWS4" (credentials :secret-access-key))
                   [date-stamp (params :region) (params :service) "aws4_request"]))
  {:x-amz-date amz-date
   :authorization (string "AWS4-HMAC-SHA256 Credential=" (credentials :access-key-id) "/" scope
                          ", SignedHeaders=" signed ", Signature=" (hex (oauth/hmac-sha256 key to-sign)))
   :x-amz-security-token (credentials :session-token)})

# ------------------------------------------------------------------
# Credentials and the endpoint

(defn- env-of [env name] (let [v (get env name)] (unless (empty? (or v "")) v)))

(defn- ini-section
  # The key = value pairs of an INI file's section `name`.
  [text names]
  (def out @{})
  (var inside false)
  (each line (string/split "\n" text)
    (def l (string/trim line))
    (cond
      (and (string/has-prefix? "[" l) (string/has-suffix? "]" l))
      (set inside (truthy? (index-of (string/trim (string/slice l 1 -2)) names)))
      (and inside (string/find "=" l))
      (let [i (string/find "=" l)] (put out (string/trim (string/slice l 0 i)) (string/trim (string/slice l (inc i)))))))
  out)

(defn- read-file [path] (when path (try (slurp path) ([_] nil))))

(def- process-cache
  # A credential_process's credentials by profile and command (an edited
  # command never serves the old one's), with when they lapse (nil: never).
  @{})

(def refresh-margin-s "Process credentials this close to expiring are fetched again." 300)

(defn- process-credentials
  # The profile's `credential_process` in the AWS config file
  # (AWS_CONFIG_FILE or ~/.aws/config), run in the scope's environment: the
  # AWS version 1 JSON it prints, served from the cache while it stays valid
  # past the refresh margin (pa-ai bedrock/credential_process.rs). A failed
  # or malformed run gives no credentials; a cancelled request stops it.
  [env profile]
  (def home (env-of env "HOME"))
  (when-let [text (read-file (or (env-of env "AWS_CONFIG_FILE") (when home (string home "/.aws/config"))))
             command (get (ini-section text [(string "profile " profile) profile]) "credential_process")
             _ (not (empty? command))]
    (def key (string profile "\0" command))
    (def now (os/time))
    (def cached (process-cache key))
    (if (and cached (or (nil? (cached :expires)) (> (cached :expires) (+ now refresh-margin-s))))
      (cached :credentials)
      (let [r (shell/run (types/make-scope :cwd (or home "/") :env env) command :timeout 300)
            doc (when (zero? (r :exit)) (try (json/decode (r :stdout) :string) ([_] nil)))
            field |(let [v (get doc $)] (when (and (string? v) (not (empty? v))) v))]
        (when (and (dictionary? doc) (field "AccessKeyId") (field "SecretAccessKey"))
          (def credentials {:access-key-id (field "AccessKeyId") :secret-access-key (field "SecretAccessKey")
                            :session-token (field "SessionToken")})
          (def expires (when-let [t (field "Expiration")]
                         # An expiry that does not read is used once, never cached.
                         (if-let [ms (quota/parse-iso-ms t)] (math/floor (/ ms 1000)) now)))
          (put process-cache key {:credentials credentials :expires expires})
          credentials)))))

(defn credentials
  ```The AWS credentials a scope environment names: dummy keys under
  AWS_BEDROCK_SKIP_AUTH=1, the key variables, else the profile's section
  of the shared credentials file (AWS_SHARED_CREDENTIALS_FILE or
  ~/.aws/credentials), else the profile's `credential_process`; nil
  without any.```
  [env]
  (def profile (or (env-of env "AWS_PROFILE") "default"))
  (cond
    (= "1" (env-of env "AWS_BEDROCK_SKIP_AUTH"))
    {:access-key-id "dummy-access-key" :secret-access-key "dummy-secret-key"}
    (and (env-of env "AWS_ACCESS_KEY_ID") (env-of env "AWS_SECRET_ACCESS_KEY"))
    {:access-key-id (env-of env "AWS_ACCESS_KEY_ID") :secret-access-key (env-of env "AWS_SECRET_ACCESS_KEY")
     :session-token (env-of env "AWS_SESSION_TOKEN")}
    (let [text (read-file (or (env-of env "AWS_SHARED_CREDENTIALS_FILE")
                              (when-let [home (env-of env "HOME")] (string home "/.aws/credentials"))))
          section (when text (ini-section text [profile]))]
      (if (and section (section "aws_access_key_id") (section "aws_secret_access_key"))
        {:access-key-id (section "aws_access_key_id") :secret-access-key (section "aws_secret_access_key")
         :session-token (section "aws_session_token")}
        (process-credentials env profile)))))

(defn standard-endpoint-region
  "The region of a standard Bedrock runtime endpoint URL, or nil."
  [base]
  (def host (string/ascii-lower (get (http/parse-url base) :host "")))
  (when-let [m (peg/match ~(* "bedrock-runtime" (? "-fips") "." (<- (some (+ (range "az") (range "09") "-")))
                              ".amazonaws.com" (? ".cn") -1)
                          host)]
    (first m)))

(defn- profile-region [env]
  (when-let [profile (env-of env "AWS_PROFILE")
             text (read-file (or (env-of env "AWS_CONFIG_FILE")
                                 (when-let [home (env-of env "HOME")] (string home "/.aws/config"))))]
    ((ini-section text [(string "profile " profile) profile]) "region")))

(defn endpoint
  ```[url region] for a model: its base URL when that is not a standard
  regional endpoint, or is one and no region or profile is configured;
  else the configured region's standard endpoint.```
  [model env]
  (def configured (or (env-of env "AWS_REGION") (env-of env "AWS_DEFAULT_REGION")))
  (def base (string/trimr (get model :base-url "") "/"))
  (def standard (standard-endpoint-region base))
  (if (and (not (empty? base)) (or (nil? standard) (and (nil? configured) (nil? (env-of env "AWS_PROFILE")))))
    [base (or configured standard (profile-region env) "us-east-1")]
    (let [region (or configured (profile-region env) "us-east-1")]
      [(string "https://bedrock-runtime." region ".amazonaws.com") region])))

# ------------------------------------------------------------------
# The request

(defn- candidates [model]
  (mapcat |(let [l (string/ascii-lower $)] [l (peg/replace-all '(set " \t_.:") "-" l)])
          (filter identity [(model :id) (model :name)])))

(defn- any-candidate? [model needles]
  (truthy? (some (fn [c] (some |(string/find $ c) needles)) (candidates model))))

(defn claude? "Whether a Bedrock model is an Anthropic Claude model." [model] (any-candidate? model ["claude"]))

(defn adaptive-thinking?
  "Whether a Claude model on Bedrock thinks adaptively (an effort, not a budget)."
  [model]
  (any-candidate? model ["opus-4-6" "opus-4-7" "opus-4-8" "opus-5" "sonnet-4-6" "sonnet-5" "haiku-5"
                         "fable-5" "mythos-5" "mythos-preview"]))

(defn- claude-generation [c]
  (some (fn [family]
          (when-let [i (string/find (string "claude-" family "-") c)]
            (scan-number (or (first (peg/match '(<- (some (range "09"))) c (+ i 8 (length family)))) ""))))
        ["fable" "mythos" "opus" "sonnet" "haiku"]))

(defn prompt-caching?
  ```Whether a Bedrock model takes cache points: Claude 3.5 Haiku, 3.7 Sonnet,
  4 and later; any other model only under AWS_BEDROCK_FORCE_CACHE=1.```
  [model env]
  (if (claude? model)
    (truthy? (some (fn [c] (or (string/find "-4-" c) (string/find "claude-3-7-sonnet" c) (string/find "claude-3-5-haiku" c)
                               (>= (or (claude-generation c) 0) 5)))
                   (candidates model)))
    (= "1" (env-of env "AWS_BEDROCK_FORCE_CACHE"))))

(defn normalize-call-id
  "A call id as Bedrock takes it: [A-Za-z0-9_-], at most 64 characters."
  [id]
  (def clean (peg/replace-all '(if-not (+ (range "az" "AZ" "09") (set "_-")) 1) "_" id))
  (string/slice clean 0 (min 64 (length clean))))

(def- image-formats {"image/jpeg" "jpeg" "image/jpg" "jpeg" "image/png" "png" "image/gif" "gif" "image/webp" "webp"})

(defn- image-block [img]
  {:image {:format (or (image-formats (img :mime)) (errorf "provider: Unknown image type: %s" (img :mime)))
           :source {:bytes (img :data)}}})

(defn- cache-point [retention]
  {:cachePoint (if (= retention :long) {:type "default" :ttl "1h"} {:type "default"})})

(defn convert-messages
  ```The Converse `messages` for a conversation: consecutive user turns and
  tool results joined into one user message, a Claude model's signed
  thinking replayed as reasoning content, and a cache point on the last
  user message when the model takes them.```
  [messages model retention env]
  (def out @[])
  (defn push-user [content]
    (if (= "user" (get (last out) :role))
      (array/concat ((last out) :content) content)
      (array/push out @{:role "user" :content (array ;content)})))
  (each m (turn/transform-messages messages model)
    (case (m :role)
      :user (push-user [;(if (empty? (get m :text "")) [] [{:text (m :text)}]) ;(map image-block (get m :images []))])
      :tool (push-user [{:toolResult {:toolUseId (normalize-call-id (m :id))
                                       :content [{:text (get m :text "")} ;(map image-block (get m :images []))]
                                       :status (if (m :error) "error" "success")}}])
      :assistant
      (let [blocks @[]]
        (each t (get m :thinking [])
          (def sig (let [s (get t :signature "")] (unless (empty? (string/trim s)) s)))
          (cond
            (t :redacted) (when sig (array/push blocks {:reasoningContent {:redactedContent sig}}))
            (and (empty? (string/trim (get t :text ""))) (nil? sig)) nil
            (and (claude? model) (nil? sig)) (array/push blocks {:text (t :text)})
            (claude? model) (array/push blocks {:reasoningContent {:reasoningText {:text (t :text) :signature sig}}})
            (array/push blocks {:reasoningContent {:reasoningText {:text (t :text)}}})))
        (unless (empty? (string/trim (get m :text ""))) (array/push blocks {:text (m :text)}))
        (each c (get m :calls [])
          (array/push blocks {:toolUse {:toolUseId (normalize-call-id (c :id)) :name "eval" :input {:code (c :code)}}}))
        (unless (empty? blocks) (array/push out @{:role "assistant" :content blocks})))))
  (when (and (not= retention :none) (prompt-caching? model env) (= "user" (get (last out) :role)))
    (array/push ((last out) :content) (cache-point retention)))
  out)

(defn- system-blocks [system prefix-len model retention env]
  (when system
    (def caching (and (not= retention :none) (prompt-caching? model env)))
    (def split (when (and caching prefix-len (< 0 prefix-len (length system))) prefix-len))
    [;(if split [{:text (string/slice system 0 split)} (cache-point retention)] [])
     {:text (if split (string/slice system split) system)}
     ;(if caching [(cache-point retention)] [])]))

(def- default-budgets {:minimal 1024 :low 2048 :medium 8192 :high 16384 :xhigh 16384 :max 16384})

(defn- effort [model level]
  (def mapped (turn/thinking-name model level))
  (if (index-of mapped ["low" "medium" "high" "xhigh" "max"])
    mapped
    (case level :minimal "low" :low "low" :medium "medium" :xhigh "xhigh" :max "max" "high")))

(defn- thinking-fields [model request]
  (def level (when (and (model :reasoning) (request :thinking)) (turn/clamp-thinking model (request :thinking))))
  (cond
    (nil? level) nil
    (= level :off) (when (and (claude? model) (any-candidate? model ["haiku-5"])) {:thinking {:type "disabled"}})
    (not (claude? model)) nil
    (let [gov (let [id (string/ascii-lower (model :id))] (or (string/has-prefix? "us-gov." id) (string/has-prefix? "arn:aws-us-gov:" id)))
          display (unless gov {:display "summarized"})]
      (if (adaptive-thinking? model)
        {:thinking (table/to-struct (merge {:type "adaptive"} display)) :output_config {:effort (effort model level)}}
        {:thinking (table/to-struct (merge {:type "enabled" :budget_tokens (default-budgets level)} display))
         :anthropic_beta ["interleaved-thinking-2025-05-14"]}))))

(defn build-body
  "The Converse Stream request body for one turn."
  [model request env]
  (def retention (or (request :cache-retention) (if (= "long" (get env "PI_CACHE_RETENTION")) :long :short)))
  (def inference (merge (if-let [n (request :max-tokens)] {:maxTokens n} {})
                        (if-let [t (and (request :temperature)
                                        (not (any-candidate? model ["fable-5" "mythos-5" "mythos-preview" "opus-5-5" "opus-5.5"])))]
                          {:temperature t} {})))
  (table/to-struct
    (merge @{:modelId (model :id)
             :messages (convert-messages (request :messages) model retention env)
             :toolConfig {:tools [{:toolSpec {:name "eval" :description turn/eval-tool-doc
                                              :inputSchema {:json turn/eval-schema}}}]}}
           (if-let [s (system-blocks (request :system) (request :system-prefix-len) model retention env)] {:system s} {})
           (if (empty? inference) {} {:inferenceConfig inference})
           (if-let [f (thinking-fields model request)] {:additionalModelRequestFields f} {}))))

# ------------------------------------------------------------------
# The stream

(def- error-prefixes
  {"InternalServerException" "Internal server error" "ModelStreamErrorException" "Model stream error"
   "ValidationException" "Validation error" "ThrottlingException" "Throttling error"
   "ServiceUnavailableException" "Service unavailable"})

(defn exception-text
  "An AWS exception as its error text: the known names' readable prefix, then the message."
  [name message]
  (string (get error-prefixes name name) ": " message))

(defn error-text
  ```A failed answer's text: the exception's name (the body's code or
  __type, else the x-amzn-errortype header, else the status) and message.```
  [status headers body]
  (def parsed (try (json/decode body) ([_] nil)))
  (def p (if (dictionary? parsed) parsed {}))
  (def code (or (p :code) (p :Code) (p :__type) (p :errorType)))
  (def header (some |(when (= (string/ascii-lower $) "x-amzn-errortype") (headers $)) (keys (or headers {}))))
  (exception-text (cond (string? code) (last (string/split "#" code))
                        header (first (string/split ":" header))
                        (string status))
                  (let [m (or (p :message) (p :Message))] (if (string? m) m "UnknownError"))))

(def- stop-reasons {"end_turn" :stop "stop_sequence" :stop "max_tokens" :length
                    "model_context_window_exceeded" :length "tool_use" :tool-use})

(defn parse-stream
  ```Read the decoded event-stream messages into a turn result. An exception
  message raises its text; a stream that ends for any other reason than
  those Bedrock names raises.```
  [next-message model on-event]
  (def text @"")
  (def thinking @[])
  (def calls @[])
  (def slots @{})
  (def usage (turn/new-usage))
  (var stop nil)
  (var raw-stop nil)
  (defn settle [slot]
    (case (slot :kind)
      :tool (let [args (string (slot :args))
                  input (if (empty? args) {} (json/decode args))
                  call {:id (slot :id) :code (get input :code "")}]
              (array/push calls call)
              (on-event {:type :call :id (call :id) :code (call :code)}))
      :thinking (array/push thinking (table/to-struct
                                       (merge {:text (string (slot :text))}
                                              (if (slot :redacted)
                                                {:signature (http/base64 (slot :redacted-bytes)) :redacted true}
                                                (if (empty? (slot :signature)) {} {:signature (string (slot :signature))})))))
      nil))
  (while (def msg (next-message))
    (def parsed (let [p (try (json/decode (string/trim (msg :payload))) ([_] nil))] (if (dictionary? p) p {})))
    (when-let [ex (msg :exception-type)]
      (errorf "provider: %s" (exception-text ex (let [m (parsed :message)] (if (string? m) m "no detail")))))
    (def kind (msg :event-type))
    (def d (if (and kind (get parsed (keyword kind))) (parsed (keyword kind)) parsed))
    (def i (get d :contentBlockIndex 0))
    (case kind
      "messageStart"
      (unless (= (d :role) "assistant")
        (error "provider: Unexpected assistant message start but got user message start instead"))
      "contentBlockStart"
      (when-let [tool (get-in d [:start :toolUse])]
        (put slots i @{:kind :tool :id (tool :toolUseId) :args @""}))
      "contentBlockDelta"
      (let [delta (get d :delta {})]
        (cond
          (string? (delta :text))
          (do (unless (slots i) (put slots i @{:kind :text}))
            (when (= :text ((slots i) :kind))
              (buffer/push text (delta :text))
              (on-event {:type :text :delta (delta :text)})))
          (get-in delta [:toolUse :input])
          (when-let [s (slots i)] (buffer/push (s :args) (get-in delta [:toolUse :input])))
          (delta :reasoningContent)
          (let [r (delta :reasoningContent)]
            (unless (slots i) (put slots i @{:kind :thinking :text @"" :signature @"" :redacted-bytes @""}))
            (def s (slots i))
            (when (= :thinking (s :kind))
              (when (string? (r :text)) (buffer/push (s :text) (r :text)) (on-event {:type :thinking :delta (r :text)}))
              (when (string? (r :signature)) (buffer/push (s :signature) (r :signature)))
              (when (string? (r :redactedContent))
                (put s :redacted true)
                (buffer/push (s :redacted-bytes) (http/base64-decode (r :redactedContent))))))))
      "contentBlockStop"
      (when-let [s (slots i)] (put slots i nil) (settle s))
      "messageStop"
      (do (set raw-stop (d :stopReason)) (set stop (get stop-reasons raw-stop :error)))
      "metadata"
      (when-let [u (d :usage)]
        (put usage :input (get u :inputTokens 0))
        (put usage :output (get u :outputTokens 0))
        (put usage :cache-read (get u :cacheReadInputTokens 0))
        (put usage :cache-write (get u :cacheWriteInputTokens 0)))
      nil))
  (eachp [_ s] slots (settle s))
  (when (= stop :error) (errorf "provider: the response ended %v" raw-stop))
  (def u (table/to-struct usage))
  {:message (table/to-struct (merge {:role :assistant :text (string text) :calls (tuple/slice calls)
                                     :model (model :id) :api (model :api)}
                                    (if (empty? thinking) {} {:thinking (tuple/slice thinking)})))
   :usage u :stop (or stop :stop) :cost (turn/cost model u)})

(defn stream-turn
  "Run one turn against Bedrock's Converse Stream."
  [target request on-event]
  (def model (target :model))
  (def env (or (target :env) {}))
  (def body (build-body model request env))
  (when-let [hook (request :on-payload)] (hook body))
  (def payload (json/encode-string body))
  (def [base region] (endpoint model env))
  (def path (string "/model/" (uri-encode (model :id) "") "/converse-stream"))
  (def u (http/parse-url (string base path)))
  (def caller (seq [[k v] :pairs (merge (get model :headers {}) (get request :headers {}))
                    :when (not (index-of (string/ascii-lower k) ["authorization" "host" "x-amz-date" "x-amz-security-token"
                                                                 "content-type" "accept"]))]
                [(string/ascii-lower k) v]))
  (def bearer (or (target :key) (env-of env "AWS_BEARER_TOKEN_BEDROCK")))
  (def auth
    (if (and bearer (not= "1" (env-of env "AWS_BEDROCK_SKIP_AUTH")))
      {"Authorization" (string "Bearer " bearer)}
      (let [creds (or (credentials env) (error "provider: No AWS credentials available for Bedrock"))
            signed (sigv4-headers {:method "POST" :path path :region region
                                   # The Host header as sent: the port when it is not the scheme's.
                                   :host (if (index-of (u :port) [80 443]) (u :host) (string (u :host) ":" (u :port))) :service "bedrock"
                                   :body payload :extra caller}
                                  creds (os/time))]
        {"x-amz-date" (signed :x-amz-date) "Authorization" (signed :authorization)
         "x-amz-security-token" (signed :x-amz-security-token)})))
  (def sent (merge request))
  (put sent :on-payload nil)
  (turn/stream (merge target {:base (string base path)}) ""
               (turn/merge-headers {"Accept" "application/json"} (from-pairs caller) auth)
               payload sent on-event |(parse-stream $0 model $1)
               :error-text error-text :events events-of))
