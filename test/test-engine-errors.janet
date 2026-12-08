# Ported from pa-core session_engine/error_classify.rs.
(use ./harness)
(import ../src/engine/errors :as errors)

(deftest http-status-is-the-strongest-evidence
  (def c (errors/classify "API Error: 429 rate limit exceeded"))
  (is= {:subtype "rate_limited" :http-status 429 :category "rate_limit" :source "http_status"
        :retryable true :diagnostic "Provider rate limit exceeded."}
       c)
  (is (not (string/find "API Error" (c :diagnostic)))))

(deftest status-digits-are-bounded
  (is= 503 (errors/http-status "error 503 unavailable"))
  (is= nil (errors/http-status "error 4012 nope"))
  (is= nil (errors/http-status "14043"))
  (is= nil (errors/http-status "no status at all"))
  (is= nil (errors/http-status "timed out after 500ms"))
  (is= nil (errors/http-status "retry in 429s"))
  (is= nil (errors/http-status "wait 30m")))

(deftest safe-codes-classify-without-uploading-text
  (def c (errors/classify "ECONNRESET while streaming: user-secret-token"))
  (is= ["network_error" "ECONNRESET" "network" "typed_error" nil]
       [(c :subtype) (c :code) (c :category) (c :source) (c :safe-message)]))

(deftest errno-tokens-match-lowercase-messages
  (def c (errors/classify "request failed: econnreset during stream"))
  (is= ["network_error" "ECONNRESET"] [(c :subtype) (c :code)]))

(deftest reviewed-literals-are-the-only-kept-text
  (def c (errors/classify "Provider rate limit exceeded"))
  (is= ["rate_limited" "reviewed_message" ["reviewed_literal" "Provider rate limit exceeded"]]
       [(c :subtype) (c :source) (c :safe-message)])
  (is= "cancelled" ((errors/classify "Request was aborted") :subtype))
  (def near (errors/classify "Provider rate limit exceeded for model glm-4.6"))
  (is= [nil "unknown" "unknown"] [(near :safe-message) (near :source) (near :subtype)]))

(deftest stream-drop-messages-classify-as-stream-drop
  (each m ["Provider dropped the response stream (stream_drop): the stream ended inside a thinking block before the stop signal"
           "Provider dropped the response stream (stream_drop): the stream ended before any response content or stop signal"]
    (def c (errors/classify m))
    (is= ["stream_drop" "network" "stream_drop" "typed_error" true nil
          "The provider ended the response stream without a stop signal."]
         [(c :subtype) (c :category) (c :code) (c :source) (c :retryable) (c :safe-message) (c :diagnostic)])))

(deftest unmatched-messages-get-the-generic-diagnostic
  (def c (errors/classify "Provider exploded with secret details about /home/user"))
  (is= {:subtype "unknown" :category "other" :retryable false :source "unknown"
        :diagnostic "An error occurred; private error details were omitted."}
       c))

(deftest auth-and-billing-split
  (def auth (errors/classify "invalid_api_key"))
  (is= ["credential_invalid" "authentication" false] [(auth :subtype) (auth :category) (auth :retryable)])
  (def billing (errors/classify "402"))
  (is= ["insufficient_balance" "other" 402] [(billing :subtype) (billing :category) (billing :http-status)]))

(deftest transport-disclosures-classify-the-connection-family
  (each [m subtype] [["Connection error." "network_error"]
                     ["Request timed out." "timeout"]
                     ["Request timed out: fetch timed out" "timeout"]
                     ["Unable to connect. Is the computer able to access the url?" "network_error"]
                     ["Unexpected HTTP client error: TypeError: Unable to connect. Is the computer able to access the url?" "network_error"]
                     ["Protocol error" "network_error"]
                     ["Stream closed with error code 0x2" "network_error"]
                     ["The pending stream has been canceled" "network_error"]]
    (def c (errors/classify m))
    (is= [m subtype "transport_disclosure" true] [m (c :subtype) (c :source) (errors/model-transport? c)]))
  # A disclosure embedded mid-message is not evidence.
  (def embedded (errors/classify "tool output: Request timed out mid-run"))
  (is= ["unknown" false] [(embedded :subtype) (errors/model-transport? embedded)]))

(deftest model-transport-covers-only-the-connection-family
  (each m ["ECONNRESET mid-stream"
           "Provider dropped the response stream (stream_drop): the stream ended inside a thinking block before the stop signal"]
    (is (errors/model-transport? (errors/classify m)) m))
  (each m ["API Error: 429 rate limit exceeded" "401 unauthorized" "402 insufficient credits"
           "500 Internal Server Error" "408 Request Timeout" "context_length_exceeded"]
    (is (not (errors/model-transport? (errors/classify m))) m)))

(deftest every-subtype-has-a-diagnostic
  (eachp [subtype d] errors/diagnostics
    (is (and (not (empty? d)) (not (string/find "{" d))) subtype)))

(report)
