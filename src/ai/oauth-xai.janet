# The xAI (Grok) sign-in (pa-ai oauth/xai.rs): the device-code flow at
# auth.x.ai with strict response checks (an https verification URI without
# credentials or control characters, a plain user code, a positive
# lifetime), the `slow_down` backoff, and a refresh that keeps the old
# refresh token when the endpoint sends none. Redirects are refused.
#
# `referrer: "pi"` is a wire identifier, not branding.

(import ./oauth :as oauth)
(import ../std/json :as json)

(def client-id "b1a00492-073a-47ea-816f-4c329264a828")
(def- scope "openid profile email offline_access grok-cli:access api:access")
(def device-code-url "https://auth.x.ai/oauth2/device/code")
(def token-url "https://auth.x.ai/oauth2/token")
(def- request-timeout-ms 30000)
(def- refresh-timeout-ms 8000)
(def- refresh-skew-ms (* 5 60 1000))
(def- default-interval-ms 5000)
(def- expired "xAI device code expired; sign in again")

(defn- post-form [send url params timeout-ms env]
  (def [ok r] (protect (send {:method "POST" :url url :timeout (/ (min timeout-ms request-timeout-ms) 1000) :env env
                              :headers {"Accept" "application/json" "Content-Type" "application/x-www-form-urlencoded"}
                              :body (oauth/form-encode params)})))
  (unless ok
    (error (if (string/find "timed out" (string r))
             "xAI OAuth request timed out. Try signing in again."
             "xAI OAuth request failed. Check your connection and try again.")))
  (def [parsed d] (protect (json/decode (r :body))))
  (unless parsed (errorf "xAI OAuth returned invalid JSON (HTTP %d)" (r :status)))
  {:ok (and (>= (r :status) 200) (< (r :status) 300)) :status (r :status) :body (if (dictionary? d) d {})})

(defn- request-failure [action r]
  (string "xAI OAuth " action " failed (HTTP " (r :status) ")"
          (if (= (get-in r [:body :error]) "invalid_grant") ": authorization expired or revoked; sign in again" "")))

(defn- required [body field]
  (def v (body field))
  (if (and (string? v) (not (empty? (string/trim v)))) v (errorf "Invalid xAI OAuth response field: %s" field)))

(defn- positive-seconds [v]
  (if (and (number? v) (> v 0) (< v math/inf)) (math/floor v) (error "Invalid xAI OAuth response field: expires_in")))

(defn- credentials [body previous-refresh]
  (def access (required body :access_token))
  (def refresh (if (has-key? body :refresh_token)
                 (let [v (body :refresh_token)]
                   (if (and (string? v) (not (empty? (string/trim v)))) v
                     (error "Invalid xAI OAuth response field: refresh_token")))
                 (or previous-refresh (error "Invalid xAI OAuth response field: refresh_token"))))
  (def lifetime (* 1000 (positive-seconds (get body :expires_in 3600))))
  {:access access :refresh refresh
   :expires (- (+ (math/floor (* 1000 (os/time))) lifetime) (min refresh-skew-ms (div lifetime 2)))})

(defn verification-uri
  ```The verification URI a device response names, when it is an https URL
  without credentials or control characters; raises otherwise.```
  [raw]
  (def untrusted "Untrusted verification URI in xAI OAuth response")
  (unless (string/has-prefix? "https://" (string/ascii-lower raw)) (error untrusted))
  (each i (range (length raw))
    (def b (raw i))
    (when (or (<= b 0x20) (= b 0x7f) (and (= b 0xc2) (< (inc i) (length raw)) (<= 0x80 (raw (inc i)) 0x9f)))
      (error untrusted)))
  (def rest (string/slice raw 8))
  (def authority (first (peg/match ~(<- (any (if-not (set "/?#") 1))) rest)))
  (when (or (empty? authority) (string/find "@" authority)) (error untrusted))
  # A bare host reads as its root, as a parsed URL prints.
  (string "https://" (string/ascii-lower authority)
          (let [tail (string/slice rest (length authority))] (if (string/has-prefix? "/" tail) tail (string "/" tail)))))

(defn refresh
  "Fresh xAI credentials {:access :refresh :expires} for a refresh token."
  [refresh-token &named send env]
  (def r (post-form (or send oauth/send) token-url
                    [["grant_type" "refresh_token"] ["client_id" client-id] ["refresh_token" refresh-token]]
                    refresh-timeout-ms env))
  (unless (r :ok) (error (request-failure "token refresh" r)))
  (credentials (r :body) refresh-token))

(defn login
  ```Sign in to xAI with the device flow: show the code, poll the token
  endpoint (`sleep` waits between polls, in milliseconds; a cancel ends
  the default wait at once) until it grants, refuses or the code expires on
  the `now` clock (milliseconds of wall time, default monotonic). Returns
  {:access :refresh :expires}.```
  [ui &named send sleep env now]
  (def send (or send oauth/send))
  (def sleep (or sleep |(oauth/wait-ms ui $)))
  (def now (or now oauth/monotonic-ms))
  (oauth/check-cancelled ui)
  (def r (post-form send device-code-url [["client_id" client-id] ["scope" scope] ["referrer" "pi"]]
                    request-timeout-ms env))
  (oauth/check-cancelled ui)
  (unless (r :ok) (error (request-failure "device authorization" r)))
  (def body (r :body))
  (def device-code (required body :device_code))
  (def user-code (required body :user_code))
  (unless (peg/match ~(* (some (+ (range "az" "AZ" "09") "-")) -1) user-code)
    (error "Invalid xAI OAuth response field: user_code"))
  (def url (verification-uri (required body :verification_uri)))
  (def lifetime (* 1000 (positive-seconds (body :expires_in))))
  (var interval (let [s (body :interval)]
                  (if (and (number? s) (> s 0) (< s math/inf)) (max 1000 (math/floor (* 1000 s))) default-interval-ms)))
  ((ui :on-auth) url (string "Enter code: " user-code))
  (def deadline (+ (now) lifetime))
  (var result nil)
  (while (and (nil? result) (< (now) deadline))
    (oauth/check-cancelled ui)
    (sleep (min interval (- deadline (now))))
    (oauth/check-cancelled ui)
    (when (>= (now) deadline) (break))
    (def t (post-form send token-url [["grant_type" "urn:ietf:params:oauth:grant-type:device_code"]
                                      ["client_id" client-id] ["device_code" device-code]]
                      (- deadline (now)) env))
    (oauth/check-cancelled ui)
    (if (t :ok)
      (set result (credentials (t :body) nil))
      (case (get-in t [:body :error])
        "authorization_pending" nil
        "slow_down" (let [s (get-in t [:body :interval])]
                      (set interval (if (and (number? s) (> s 0) (< s math/inf))
                                      (max (+ interval 5000) (math/floor (* 1000 s)))
                                      (+ interval 5000))))
        "access_denied" (error "xAI device authorization was denied")
        "authorization_denied" (error "xAI device authorization was denied")
        "expired_token" (error expired)
        (error (request-failure "device token polling" t)))))
  (or result (error expired)))
