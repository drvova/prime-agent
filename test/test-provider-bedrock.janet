# Amazon Bedrock Converse Stream (pa-ai bedrock tests: eventstream, auth's
# SigV4 vectors, convert, events, the HTTP error shape).
(use ./harness)
(import ../src/types :as types)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/bedrock :as bedrock)
(import ../src/ai/models :as models)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/kernel/processes :as processes)

(defn- be32 [n] (string/from-bytes ;(map |(% (math/floor (/ n $)) 256) [16777216 65536 256 1])))

(defn raw-frame
  "Frame `body` (headers then payload) with a prelude declaring `headers-len`."
  [headers-len body]
  (def head (string (be32 (+ 16 (length body))) (be32 headers-len)))
  (def message (string head (be32 (bedrock/crc32 head)) body))
  (string message (be32 (bedrock/crc32 message))))

(defn frame [event-type payload &opt header-name]
  (def headers @"")
  (each [k v] [[":message-type" (if header-name "exception" "event")] [":content-type" "application/json"]
               [(or header-name ":event-type") event-type]]
    (buffer/push headers (string/from-bytes (length k)) k "\x07" (string/from-bytes 0 (length v)) v))
  (raw-frame (length headers) (string headers payload)))

(deftest crc32-matches-the-reference-value
  (is= 0xCBF43926 (bedrock/crc32 "123456789")))

(deftest decodes-framed-messages-across-chunk-boundaries
  (def f1 (frame "messageStart" `{"messageStart":{"role":"assistant"}}`))
  (def f2 (frame "metadata" `{"metadata":{"usage":{"inputTokens":5}}}`))
  (def half (div (length f2) 2))
  (def decode (bedrock/event-stream-decoder))
  (def all [;(decode f1) ;(decode (string/slice f2 0 half)) ;(decode (string/slice f2 half))])
  (is= [["messageStart" `{"messageStart":{"role":"assistant"}}`] ["metadata" `{"metadata":{"usage":{"inputTokens":5}}}`]]
       (tuple ;(map |[($ :event-type) ($ :payload)] all))))

(deftest a-header-overrunning-its-section-stops-header-parsing-and-an-overrunning-frame-is-skipped
  (def m1 ((bedrock/event-stream-decoder) (string (raw-frame 4 "\0\x07\xFF\x7E") (frame "metadata" "{}"))))
  (def m2 ((bedrock/event-stream-decoder) (string (raw-frame 0xFF7E "") (frame "metadata" "{}"))))
  (is= [[[nil ""] ["metadata" "{}"]] [["metadata" "{}"]]]
       [(tuple ;(map |[($ :event-type) ($ :payload)] m1)) (tuple ;(map |[($ :event-type) ($ :payload)] m2))]))

(def sigv4-path "/model/anthropic.claude-3-5-haiku-20241022-v1%3A0/converse-stream")

(defn sign [extra token]
  (bedrock/sigv4-headers {:method "POST" :path sigv4-path :host "bedrock-runtime.us-east-1.amazonaws.com"
                          :region "us-east-1" :service "bedrock" :body `{"messages":[]}` :extra extra}
                         {:access-key-id "AKIDEXAMPLE" :secret-access-key "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
                          :session-token token}
                         1440938160))

(deftest the-signature-matches-the-aws-sdks
  (def cred "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/bedrock/aws4_request, SignedHeaders=")
  (is= [{:x-amz-date "20150830T123600Z"
         :authorization (string cred "content-type;host;x-amz-date, Signature=2b962e4a0a2957cde2764ba8f78dae35436939649a081a25a45c3bd64dfe16d2")}
        {:x-amz-date "20150830T123600Z" :x-amz-security-token "session-token"
         :authorization (string cred "content-type;host;x-amz-date;x-amz-security-token;x-amzn-bedrock-request-metadata, Signature=607ee2b6778ba42dc6f50e8aa52b419c3aa6eaeb0d4ef441787fcb6a3b2cdb15")}
        {:x-amz-date "20150830T123600Z"
         :authorization (string cred "content-type;host;x-amz-date;x-amzn-bedrock-request-metadata;x-pi-session-id, Signature=3ee824dddb30fc24da1b999c04e0a424d7b57a8082de2b6bbb0e08e69a89764b")}]
       [(sign [] nil)
        (sign [["x-amzn-bedrock-request-metadata" `{"team":  "a"}`]] "session-token")
        (sign [["x-amzn-bedrock-request-metadata" `{"team":"a"}`] ["x-pi-session-id" "conversation"]] nil)]))

(deftest an-http-error-reads-as-the-sdks-exception
  (is= ["Validation error: model id is invalid" "Throttling error: UnknownError" "500: oops"]
       [(bedrock/error-text 400 {} `{"__type":"com.amazonaws.bedrock#ValidationException","message":"model id is invalid"}`)
        (bedrock/error-text 429 {"X-Amzn-ErrorType" "ThrottlingException:http://internal"} "")
        (bedrock/error-text 500 {} `{"message":"oops"}`)]))

(deftest the-endpoint-follows-the-configured-region-or-the-models-own
  (def standard {:base-url "https://bedrock-runtime.eu-central-1.amazonaws.com"})
  (is= [["https://bedrock-runtime.eu-central-1.amazonaws.com" "eu-central-1"]
        ["https://bedrock-runtime.us-west-2.amazonaws.com" "us-west-2"]
        ["https://gateway.example.com" "us-west-2"]]
       [(bedrock/endpoint standard {})
        (bedrock/endpoint standard {"AWS_REGION" "us-west-2"})
        (bedrock/endpoint {:base-url "https://gateway.example.com/"} {"AWS_REGION" "us-west-2"})]))

(deftest the-credentials-come-from-the-keys-else-the-profiles-section-of-the-shared-file
  (def dir (string (os/getenv "TMPDIR" "/tmp") "/pa-bedrock-creds-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
  (os/mkdir dir)
  (defer (os/execute ["rm" "-rf" dir] :p)
    (spit (string dir "/credentials") "[default]\naws_access_key_id = AKD\naws_secret_access_key = SD\n\n[work]\naws_access_key_id=AKW\naws_secret_access_key=SW\naws_session_token = TW\n")
    (spit (string dir "/config") "[profile work]\nregion = eu-west-1\n")
    (def files {"AWS_SHARED_CREDENTIALS_FILE" (string dir "/credentials") "AWS_CONFIG_FILE" (string dir "/config")})
    (is= [{:access-key-id "AKD" :secret-access-key "SD"}
          {:access-key-id "AKW" :secret-access-key "SW" :session-token "TW"}
          {:access-key-id "AKE" :secret-access-key "SE"}
          nil
          ["https://bedrock-runtime.eu-west-1.amazonaws.com" "eu-west-1"]]
         [(bedrock/credentials files)
          (bedrock/credentials (merge files {"AWS_PROFILE" "work"}))
          (bedrock/credentials (merge files {"AWS_PROFILE" "work" "AWS_ACCESS_KEY_ID" "AKE" "AWS_SECRET_ACCESS_KEY" "SE"}))
          (bedrock/credentials {"HOME" dir})
          (bedrock/endpoint {:base-url "https://bedrock-runtime.us-east-1.amazonaws.com"} (merge files {"AWS_PROFILE" "work"}))])))

(defn- stub-script
  # An executable script in `dir` that runs `body`.
  [dir name body]
  (def path (string dir "/" name))
  (spit path (string "#!/bin/sh\n" body "\n"))
  (os/chmod path 8r755)
  path)

(defn- line-count [path] (length (filter |(not (empty? $)) (string/split "\n" (or (try (slurp path) ([_] nil)) "")))))

(deftest a-credential-process-runs-once-until-its-credentials-near-expiry
  # pa-ai credential_process.rs: cached per profile and command, fetched
  # again inside the refresh margin, a changed command never served the old
  # one's, a failing or malformed run gives none.
  (def dir (string (os/getenv "TMPDIR" "/tmp") "/pa-bedrock-cp-" (os/time) "-" (math/floor (* 1e6 (math/random)))))
  (os/mkdir dir)
  (defer (os/execute ["rm" "-rf" dir] :p)
    (defn printer [name key expiry]
      (stub-script dir name (string "echo run >> '" dir "/" name ".runs'\nprintf '%s' '{\"Version\":1,\"AccessKeyId\":\"" key
                                    "\",\"SecretAccessKey\":\"s\",\"SessionToken\":\"t\"" expiry "}'")))
    (def cached (printer "cached" "AKIDSTUB" ",\"Expiration\":\"2999-01-01T00:00:00Z\""))
    (def soon (printer "soon" "AKIDSOON" ",\"Expiration\":\"2000-01-01T00:00:00Z\""))
    (def other (printer "other" "AKIDNEW" ""))
    (def failing (stub-script dir "failing" "exit 1"))
    (spit (string dir "/config")
          (string "[profile cp-cached]\ncredential_process = " cached "\n[profile cp-soon]\ncredential_process = " soon
                  "\n[profile cp-failing]\ncredential_process = " failing
                  "\n[profile cp-malformed]\ncredential_process = echo '{\"AccessKeyId\":\"x\"}'\n"))
    (def env {"AWS_CONFIG_FILE" (string dir "/config") "AWS_SHARED_CREDENTIALS_FILE" (string dir "/none") "HOME" dir})
    (defn creds [profile] (bedrock/credentials (merge env {"AWS_PROFILE" profile})))
    (def expected {:access-key-id "AKIDSTUB" :secret-access-key "s" :session-token "t"})
    (is= [expected expected] [(creds "cp-cached") (creds "cp-cached")])
    (creds "cp-soon")
    (creds "cp-soon")
    (is= [1 2] [(line-count (string dir "/cached.runs")) (line-count (string dir "/soon.runs"))])
    (is= [nil nil] [(creds "cp-failing") (creds "cp-malformed")])
    # The profile's command edited: the new command runs.
    (spit (string dir "/config") (string "[profile cp-cached]\ncredential_process = " other "\n"))
    (is= "AKIDNEW" ((creds "cp-cached") :access-key-id))))

(deftest a-cancelled-resolution-stops-its-credential-process
  (def dir (string (os/getenv "TMPDIR" "/tmp") "/pa-bedrock-cp-stall-" (os/time) "-" (math/floor (* 1e6 (math/random)))))
  (os/mkdir dir)
  (defer (os/execute ["rm" "-rf" dir] :p)
    (def pid-file (string dir "/pid"))
    (spit (string dir "/config") (string "[default]\ncredential_process = echo $$ > '" pid-file "'; exec sleep 600\n"))
    (def resolving (ev/go (fn [] (bedrock/credentials {"AWS_CONFIG_FILE" (string dir "/config") "HOME" dir})) nil (ev/chan 1)))
    (var pid nil)
    (while (nil? pid)
      (ev/sleep 0.01)
      (set pid (scan-number (string/trim (or (try (slurp pid-file) ([_] nil)) "")))))
    (ev/cancel resolving "request cancelled")
    (while (processes/running? pid) (ev/sleep 0.01))
    (is (not (processes/running? pid)))))

(def claude {:id "anthropic.claude-sonnet-4-20250514-v1:0" :name "Claude Sonnet 4" :api "bedrock-converse-stream"
             :provider :amazon-bedrock :reasoning true :input ["text" "image"] :context 200000 :max-output 8192})

(deftest a-claude-request-carries-cache-points-and-its-signed-thinking
  (def body (bedrock/build-body claude {:system "sys" :cache-retention :long :thinking :medium
                                        :messages [{:role :user :text "hi"}
                                                   {:role :assistant :text "ok" :model (claude :id) :api (claude :api)
                                                    :thinking [{:text "hmm" :signature "sig"}]
                                                    :calls [{:id "call:1" :code "(+ 1 1)"}]}
                                                   {:role :tool :id "call:1" :text "2"}]}
                                {}))
  (is= [{:text "sys"} {:cachePoint {:type "default" :ttl "1h"}}] (body :system))
  (is= [@{:role "user" :content @[{:text "hi"}]}
        @{:role "assistant" :content @[{:reasoningContent {:reasoningText {:text "hmm" :signature "sig"}}} {:text "ok"}
                                       {:toolUse {:toolUseId "call_1" :name "eval" :input {:code "(+ 1 1)"}}}]}
        @{:role "user" :content @[{:toolResult {:toolUseId "call_1" :content [{:text "2"}] :status "success"}}
                                  {:cachePoint {:type "default" :ttl "1h"}}]}]
       (tuple/slice (body :messages)))
  (is= {:thinking {:type "enabled" :budget_tokens 8192 :display "summarized"}
        :anthropic_beta ["interleaved-thinking-2025-05-14"]}
       (body :additionalModelRequestFields)))

(deftest a-turn-end-to-end-over-the-event-stream
  (def stream
    (string (frame "messageStart" `{"role":"assistant"}`)
            (frame "contentBlockDelta" `{"contentBlockIndex":0,"delta":{"reasoningContent":{"text":"think"}}}`)
            (frame "contentBlockDelta" `{"contentBlockIndex":0,"delta":{"reasoningContent":{"signature":"sig1"}}}`)
            (frame "contentBlockStop" `{"contentBlockIndex":0}`)
            (frame "contentBlockDelta" `{"contentBlockIndex":1,"delta":{"text":"hello"}}`)
            (frame "contentBlockStop" `{"contentBlockIndex":1}`)
            (frame "contentBlockStart" `{"contentBlockIndex":2,"start":{"toolUse":{"toolUseId":"tu_1","name":"eval"}}}`)
            (frame "contentBlockDelta" `{"contentBlockIndex":2,"delta":{"toolUse":{"input":"{\"code\":"}}}`)
            (frame "contentBlockDelta" `{"contentBlockIndex":2,"delta":{"toolUse":{"input":"\"(+ 1 1)\"}"}}}`)
            (frame "contentBlockStop" `{"contentBlockIndex":2}`)
            (frame "messageStop" `{"stopReason":"tool_use"}`)
            (frame "metadata" `{"usage":{"inputTokens":10,"outputTokens":5,"cacheReadInputTokens":3,"totalTokens":18}}`)))
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0
                          (fn [req] (array/push seen req)
                            {:status 200 :headers {"Content-Type" "application/vnd.amazon.eventstream"} :body stream})))
  (defer (:close server)
    (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
    (models/register (merge claude {:id "anthropic.claude-sonnet-4-e2e" :base-url base :input-price 0 :output-price 0}))
    (def events @[])
    (def r (providers/stream-turn (models/target (types/make-scope :cwd "/tmp" :env {"AWS_ACCESS_KEY_ID" "AKID" "AWS_SECRET_ACCESS_KEY" "secret"})
                                                 "anthropic.claude-sonnet-4-e2e")
                                  {:messages [{:role :user :text "go"}]} |(array/push events $)))
    (is= {:role :assistant :text "hello" :calls [{:id "tu_1" :code "(+ 1 1)"}] :model "anthropic.claude-sonnet-4-e2e"
          :api "bedrock-converse-stream" :thinking [{:text "think" :signature "sig1"}]}
         (r :message))
    (is= [{:input 10 :output 5 :cache-read 3 :cache-write 0} :tool-use] [(r :usage) (r :stop)])
    (is= @[{:type :thinking :delta "think"} {:type :text :delta "hello"} {:type :call :id "tu_1" :code "(+ 1 1)"}] events)
    (def req (first seen))
    (is= ["/model/anthropic.claude-sonnet-4-e2e/converse-stream" true]
         [(req :target) (string/has-prefix? "AWS4-HMAC-SHA256 Credential=AKID/" (get-in req [:headers "authorization"]))])))

(deftest an-exception-frame-is-the-turns-error
  (def server (http/serve "127.0.0.1" 0
                          (fn [_] {:status 200 :headers {}
                                   :body (frame "ThrottlingException" `{"message":"slow down"}` ":exception-type")})))
  (defer (:close server)
    (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
    (models/register (merge claude {:id "anthropic.claude-sonnet-4-throttled" :base-url base :input-price 0 :output-price 0}))
    (throws (providers/stream-turn (models/target (types/make-scope :cwd "/tmp" :env {"AWS_BEARER_TOKEN_BEDROCK" "tok"})
                                                  "anthropic.claude-sonnet-4-throttled")
                                   {:messages [{:role :user :text "go"}]})
            "provider: Throttling error: slow down")))

(report)
