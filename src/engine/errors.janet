# Error classification: what a failed model request's message says about the
# failure, without passing the message itself on.
#
# The evidence is read strongest first: a bounded HTTP status, a typed error
# code (errno or provider code, matched in any case), a transport disclosure
# the provider layer writes as a prefix, then a reviewed literal (the only
# raw text a classification may carry, as :safe-message). Anything else is
# `unknown`, with the generic diagnostic.

(def diagnostics
  "A fixed diagnostic per subtype: what may be shown or recorded instead of the raw message."
  {"credential_missing" "No API key found for [provider]."
   "credential_invalid" "Provider rejected the supplied credentials."
   "credential_expired" "Provider credentials have expired."
   "authentication_rejected" "Provider rejected authentication; the underlying reason is unknown."
   "permission_denied" "Provider denied access to the requested resource."
   "model_access_denied" "The selected model is not accessible."
   "insufficient_balance" "The provider reported insufficient balance."
   "quota_exceeded" "The provider reported an exhausted quota."
   "rate_limited" "Provider rate limit exceeded."
   "network_error" "A network connection failed."
   "timeout" "The operation timed out."
   "provider_unavailable" "The provider is temporarily unavailable."
   "refusal" "The provider refused the request or blocked the response."
   "malformed_response" "Provider returned a malformed response."
   "stream_drop" "The provider ended the response stream without a stop signal."
   "context_limit" "The request exceeded the model context limit."
   "configuration_error" "The application could not load or use its configuration."
   "filesystem_error" "A local file operation failed."
   "session_unavailable" "The requested session is unavailable."
   "cancelled" "Request was aborted."
   "unknown" "An error occurred; private error details were omitted."})

(def- transport-disclosures
  [["Connection error." "network_error"]
   ["Request timed out" "timeout"]
   ["Unable to connect. Is the computer able to access the url?" "network_error"]
   ["Unexpected HTTP client error: TypeError: Unable to connect" "network_error"]
   ["Protocol error" "network_error"]
   ["Stream closed with error code" "network_error"]
   ["Session closed with error code" "network_error"]
   ["The pending stream has been canceled" "network_error"]])

(def- reviewed-messages
  [["cancelled" "Request was aborted"]
   ["cancelled" "The operation was aborted."]
   ["cancelled" "The operation was aborted"]
   ["network_error" "fetch failed"]
   ["provider_unavailable" "Provider overloaded"]
   ["rate_limited" "Provider rate limit exceeded"]
   ["malformed_response" "Provider returned a malformed response"]
   ["refusal" "Model refused to respond"]
   ["refusal" "Response blocked by provider safety filters"]
   ["refusal" "Provider finish_reason: content_filter"]
   ["network_error" "Provider finish_reason: network_error"]
   ["provider_unavailable" "Provider server error"]
   ["authentication_rejected" "Provider authentication failed"]
   ["permission_denied" "Provider denied access to the requested resource"]
   ["malformed_response" "Provider rejected the request"]
   ["network_error" "Provider stream failed"]
   ["filesystem_error" "Failed to acquire auth storage lock"]
   ["filesystem_error" "Auth storage lock was compromised"]])

(def- code-subtypes
  [["invalid_api_key" "credential_invalid"] ["invalid_token" "credential_invalid"]
   ["invalid_grant" "credential_invalid"] ["token_expired" "credential_expired"]
   ["expired_token" "credential_expired"] ["missing_api_key" "credential_missing"]
   ["authentication_error" "authentication_rejected"] ["unauthorized" "authentication_rejected"]
   ["permission_error" "permission_denied"] ["permission_denied" "permission_denied"]
   ["access_denied" "permission_denied"] ["forbidden" "permission_denied"]
   ["model_not_found" "model_access_denied"] ["model_access_denied" "model_access_denied"]
   ["usage_not_included" "model_access_denied"] ["insufficient_funds" "insufficient_balance"]
   ["insufficient_balance" "insufficient_balance"] ["insufficient_quota" "quota_exceeded"]
   ["quota_exceeded" "quota_exceeded"] ["resource_exhausted" "quota_exceeded"]
   ["rate_limit_error" "rate_limited"] ["rate_limit_exceeded" "rate_limited"]
   ["too_many_requests" "rate_limited"] ["overloaded_error" "provider_unavailable"]
   ["server_error" "provider_unavailable"] ["api_error" "provider_unavailable"]
   ["service_unavailable" "provider_unavailable"] ["refusal" "refusal"]
   ["content_filter" "refusal"] ["safety" "refusal"]
   ["malformed_response" "malformed_response"] ["stream_drop" "stream_drop"]
   ["context_length_exceeded" "context_limit"] ["context_window_exceeded" "context_limit"]
   ["ECONNRESET" "network_error"] ["ECONNREFUSED" "network_error"]
   ["EHOSTUNREACH" "network_error"] ["ENETUNREACH" "network_error"]
   ["ENOTFOUND" "network_error"] ["EAI_AGAIN" "network_error"] ["EPIPE" "network_error"]
   ["ETIMEDOUT" "timeout"] ["UND_ERR_CONNECT_TIMEOUT" "timeout"]
   ["UND_ERR_HEADERS_TIMEOUT" "timeout"] ["UND_ERR_BODY_TIMEOUT" "timeout"]
   ["UND_ERR_SOCKET" "network_error"] ["ENOENT" "filesystem_error"]
   ["EACCES" "filesystem_error"] ["EPERM" "filesystem_error"] ["ENOSPC" "filesystem_error"]
   ["EMFILE" "filesystem_error"] ["EROFS" "filesystem_error"] ["ELOCKED" "filesystem_error"]])

(defn- subtype-category [subtype]
  (case subtype
    "credential_missing" "authentication"
    "credential_invalid" "authentication"
    "credential_expired" "authentication"
    "authentication_rejected" "authentication"
    "quota_exceeded" "rate_limit"
    "rate_limited" "rate_limit"
    "network_error" "network"
    "stream_drop" "network"
    "timeout" "timeout"
    "provider_unavailable" "provider_unavailable"
    "context_limit" "context_limit"
    "other"))

(def- retryable-subtypes
  {"quota_exceeded" true "rate_limited" true "network_error" true "stream_drop" true
   "timeout" true "provider_unavailable" true "malformed_response" true "insufficient_balance" true})

(defn- digit? [c] (and c (<= (chr "0") c (chr "9"))))

(defn http-status
  ```The first three-digit 4xx/5xx number in `message` that stands alone: no
  digit before or after it, and no unit letter right after it ("500ms",
  "429s" are not statuses). nil when there is none.```
  [message]
  (var found nil)
  (def n (length message))
  (for i 0 n
    (def c (message i))
    (when (and (nil? found) (or (= c (chr "4")) (= c (chr "5"))) (< (+ i 2) n)
               (digit? (message (+ i 1))) (digit? (message (+ i 2)))
               (not (and (pos? i) (digit? (message (dec i)))))
               (not (digit? (get message (+ i 3))))
               (not (when-let [c (get message (+ i 3))]
                      (or (<= (chr "a") c (chr "z")) (<= (chr "A") c (chr "Z"))))))
      (set found (scan-number (string/slice message i (+ i 3))))))
  found)

(defn- classified [subtype source &named code status safe]
  {:diagnostic (diagnostics subtype) :safe-message safe :category (subtype-category subtype)
   :subtype subtype :code code :http-status status :source source
   :retryable (truthy? (retryable-subtypes subtype))})

(defn classify
  ```Classify a failure message: {:subtype :category :diagnostic :code
  :http-status :source :retryable :safe-message}. :source names the evidence
  (http_status, typed_error, transport_disclosure, reviewed_message,
  unknown); only a reviewed literal is kept as :safe-message.```
  [message]
  (def lowered (string/ascii-lower message))
  (if-let [status (http-status message)]
    (classified (cond
                  (or (= status 401) (= status 403)) "authentication_rejected"
                  (= status 402) "insufficient_balance"
                  (= status 404) "model_access_denied"
                  (= status 408) "timeout"
                  (= status 413) "context_limit"
                  (= status 429) "rate_limited"
                  (<= 500 status 599) "provider_unavailable"
                  "unknown")
                "http_status" :status status)
    (if-let [[code subtype] (find |(string/find (string/ascii-lower ($ 0)) lowered) code-subtypes)]
      (classified subtype "typed_error" :code code)
      (if-let [[_ subtype] (find |(string/has-prefix? ($ 0) message) transport-disclosures)]
        (classified subtype "transport_disclosure")
        (if-let [[subtype reviewed] (find |(= ($ 1) message) reviewed-messages)]
          (classified subtype "reviewed_message" :safe ["reviewed_literal" reviewed])
          (classified "unknown" "unknown"))))))

(defn model-transport?
  ```Whether a classification is the connection family (a broken or timed-out
  connection with no HTTP status): a reply that never arrived, not a
  provider's rejection.```
  [c]
  (truthy? (and (index-of (c :subtype) ["network_error" "stream_drop" "timeout"])
                (nil? (c :http-status)))))
