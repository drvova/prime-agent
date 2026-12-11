# Subscription sign-in (OAuth 2 with PKCE): the PKCE pair, the local
# callback server a browser redirects to, the paste fallback, and the
# Anthropic (Claude subscription) login and token refresh.
#
# A login drives a UI given as a table of functions:
#   {:on-auth (fn [url instructions]) :on-progress (fn [message])
#    :manual (a channel the user's pasted code or redirect URL arrives on, or nil)
#    :prompt (fn [message] -> the line the user typed, nil when cancelled)
#    :cancelled? (fn [] -> true once the user gave up; optional)}
# The callback server and the paste race; whichever answers first wins.
# The other subscriptions' flows (oauth-codex, oauth-copilot, oauth-xai)
# send their requests through a `send` function (default: `send` below), so
# tests script the token endpoints. A device flow's deadline counts wall
# time on a `now` clock and waits through a `sleep` function that a cancel
# ends at once (`wait-ms`); a test gives both, so it never waits in real
# time.

(import ../std/http :as http)
(import ../std/json :as json)

# ------------------------------------------------------------------
# SHA-256 and base64url (for the PKCE challenge)

(def- k256
  (map int/u64
       [0x428a2f98 0x71374491 0xb5c0fbcf 0xe9b5dba5 0x3956c25b 0x59f111f1 0x923f82a4 0xab1c5ed5
        0xd807aa98 0x12835b01 0x243185be 0x550c7dc3 0x72be5d74 0x80deb1fe 0x9bdc06a7 0xc19bf174
        0xe49b69c1 0xefbe4786 0x0fc19dc6 0x240ca1cc 0x2de92c6f 0x4a7484aa 0x5cb0a9dc 0x76f988da
        0x983e5152 0xa831c66d 0xb00327c8 0xbf597fc7 0xc6e00bf3 0xd5a79147 0x06ca6351 0x14292967
        0x27b70a85 0x2e1b2138 0x4d2c6dfc 0x53380d13 0x650a7354 0x766a0abb 0x81c2c92e 0x92722c85
        0xa2bfe8a1 0xa81a664b 0xc24b8b70 0xc76c51a3 0xd192e819 0xd6990624 0xf40e3585 0x106aa070
        0x19a4c116 0x1e376c08 0x2748774c 0x34b0bcb5 0x391c0cb3 0x4ed8aa4a 0x5b9cca4f 0x682e6ff3
        0x748f82ee 0x78a5636f 0x84c87814 0x8cc70208 0x90befffa 0xa4506ceb 0xbef9a3f7 0xc67178f2]))

(def- mask (int/u64 0xffffffff))
(defn- add32 [& xs] (band (+ ;xs) mask))
(defn- rotr [x n] (band (bor (brushift x n) (blshift x (- 32 n))) mask))

(defn sha256
  "The SHA-256 digest of a byte string, as 32 raw bytes."
  [data]
  (def msg (buffer data))
  (def bits (* 8 (length data)))
  (buffer/push-byte msg 0x80)
  (while (not= 56 (% (length msg) 64)) (buffer/push-byte msg 0))
  (loop [i :down-to [7 0]] (buffer/push-byte msg (band (math/floor (/ bits (math/pow 2 (* 8 i)))) 0xff)))
  (def h (map int/u64 [0x6a09e667 0xbb67ae85 0x3c6ef372 0xa54ff53a 0x510e527f 0x9b05688c 0x1f83d9ab 0x5be0cd19]))
  (def w (array/new-filled 64 (int/u64 0)))
  (loop [chunk :range [0 (length msg) 64]]
    (for i 0 16
      (def o (+ chunk (* 4 i)))
      (put w i (int/u64 (+ (* (msg o) 0x1000000) (* (msg (+ o 1)) 0x10000) (* (msg (+ o 2)) 0x100) (msg (+ o 3))))))
    (for i 16 64
      (def a (w (- i 15)))
      (def b (w (- i 2)))
      (put w i (add32 (w (- i 16)) (bxor (rotr a 7) (rotr a 18) (brushift a 3))
                      (w (- i 7)) (bxor (rotr b 17) (rotr b 19) (brushift b 10)))))
    (var [a b c d e f g hh] h)
    (for i 0 64
      (def t1 (add32 hh (bxor (rotr e 6) (rotr e 11) (rotr e 25))
                     (bxor (band e f) (band (bxor e mask) g)) (k256 i) (w i)))
      (def t2 (add32 (bxor (rotr a 2) (rotr a 13) (rotr a 22)) (bxor (band a b) (band a c) (band b c))))
      (set hh g) (set g f) (set f e) (set e (add32 d t1))
      (set d c) (set c b) (set b a) (set a (add32 t1 t2)))
    (eachp [i v] [a b c d e f g hh] (put h i (add32 (h i) v))))
  (def out @"")
  (each v h
    (each shift [24 16 8 0]
      (buffer/push-byte out (int/to-number (band (brushift v shift) 0xff)))))
  (string out))

(defn hmac-sha256
  "The HMAC-SHA256 (RFC 2104) of `data` under `key`, as 32 raw bytes."
  [key data]
  (def k (if (> (length key) 64) (sha256 key) key))
  (def ipad (buffer/new-filled 64 0x36))
  (def opad (buffer/new-filled 64 0x5c))
  (for i 0 (length k)
    (put ipad i (bxor 0x36 (k i)))
    (put opad i (bxor 0x5c (k i))))
  (sha256 (string opad (sha256 (string ipad data)))))

(defn base64url
  "Base64url without padding (RFC 4648 section 5)."
  [data]
  (def alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
  (def out @"")
  (var i 0)
  (def n (length data))
  (while (< i n)
    (def b0 (data i))
    (def b1 (if (< (+ i 1) n) (data (+ i 1)) 0))
    (def b2 (if (< (+ i 2) n) (data (+ i 2)) 0))
    (def v (+ (* b0 65536) (* b1 256) b2))
    (buffer/push-byte out (alphabet (band (math/floor (/ v 262144)) 63)) (alphabet (band (math/floor (/ v 4096)) 63)))
    (when (< (+ i 1) n) (buffer/push-byte out (alphabet (band (math/floor (/ v 64)) 63))))
    (when (< (+ i 2) n) (buffer/push-byte out (alphabet (band v 63))))
    (+= i 3))
  (string out))

(def- base64-digits
  ```Each byte's base64 digit value, base64url's and the standard alphabet's
  + and / alike; 255 for a byte that is no digit. A table, so decoding an
  image's payload costs one lookup per character.```
  (let [t (buffer/new-filled 256 255)]
    (eachp [i c] "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" (put t c i))
    (put t 43 62)
    (put t 47 63)
    (string t)))

(defn base64url-decode
  ```The bytes of base64url text (padding and the standard alphabet's + and /
  accepted too); nil for text that is not base64.```
  [text]
  (def out @"")
  (var acc 0)
  (var bits 0)
  (var ok true)
  (each c (string/trimr text "=")
    (def v (base64-digits c))
    (if (= v 255)
      (set ok false)
      (do (set acc (bor (blshift (band acc 0xffff) 6) v))
          (+= bits 6)
          (when (>= bits 8)
            (-= bits 8)
            (buffer/push-byte out (band (brushift acc bits) 0xff))))))
  (when ok (string out)))

(defn pkce
  ```A fresh PKCE pair {:verifier :challenge}: a random 43-character
  verifier (32 bytes, base64url) and its S256 challenge.```
  []
  (def verifier (base64url (os/cryptorand 32)))
  {:verifier verifier :challenge (base64url (sha256 verifier))})

# ------------------------------------------------------------------
# URLs and query strings

(defn url-encode "Percent-encode a query component." [s]
  (def out @"")
  (each b s
    (if (or (and (>= b 48) (<= b 57)) (and (>= b 65) (<= b 90)) (and (>= b 97) (<= b 122))
            (index-of b [45 46 95 126]))
      (buffer/push-byte out b)
      (buffer/push out (string/format "%%%02X" b))))
  (string out))

(defn- url-decode [s]
  (def out @"")
  (var i 0)
  (while (< i (length s))
    (def b (s i))
    (cond
      (and (= b 37) (<= (+ i 3) (length s)))
      (if-let [n (scan-number (string/slice s (+ i 1) (+ i 3)) 16)]
        (do (buffer/push-byte out n) (+= i 3))
        (do (buffer/push-byte out b) (++ i)))
      (= b 43) (do (buffer/push-byte out 32) (++ i))
      (do (buffer/push-byte out b) (++ i))))
  (string out))

(defn query-params
  "The parameters of a query string (without its `?`) as a table of strings."
  [query]
  (def out @{})
  (each pair (string/split "&" query)
    (unless (empty? pair)
      (def i (string/find "=" pair))
      (def k (url-decode (if i (string/slice pair 0 i) pair)))
      (unless (has-key? out k) (put out k (url-decode (if i (string/slice pair (inc i)) ""))))))
  out)

(defn- non-empty [s] (unless (or (nil? s) (empty? s)) s))

(defn parse-authorization-input
  ```What a user pasted: a full redirect URL, `code#state`, a `code=...` query,
  or the bare code. Returns {:code :state} (either may be nil).```
  [input]
  (def v (string/trim input))
  (cond
    (empty? v) {}
    (peg/match ~(* (+ "http://" "https://") (some 1)) v)
    (let [q (if-let [i (string/find "?" v)] (query-params (first (string/split "#" (string/slice v (inc i))))) @{})]
      {:code (non-empty (q "code")) :state (non-empty (q "state"))})
    (string/find "#" v)
    (let [i (string/find "#" v)]
      {:code (non-empty (string/slice v 0 i)) :state (non-empty (string/slice v (inc i)))})
    (string/find "code=" v)
    (let [q (query-params v)] {:code (non-empty (q "code")) :state (non-empty (q "state"))})
    {:code v}))

# ------------------------------------------------------------------
# The local callback server

(defn- page [title detail]
  (string "<!doctype html><html><body><h1>" title "</h1>" (if detail (string "<p>" detail "</p>") "") "</body></html>"))

(defn callback-server
  ```Listen on host:port for the browser's redirect to `path`. A request with
  a code and the expected `state` settles the server; anything else gets an
  error page. Returns {:port :result (a channel that receives {:code :state})
  :close (fn [])}. Port 0 picks a free port.```
  [host port path state &opt label]
  (def result (ev/chan 1))
  (var settled false)
  (def server
    (http/serve host port
                (fn [req]
                  (def target (req :target))
                  (def qi (string/find "?" target))
                  (def p (if qi (string/slice target 0 qi) target))
                  (def q (query-params (if qi (string/slice target (inc qi)) "")))
                  (def html {"Content-Type" "text/html; charset=utf-8"})
                  (cond
                    (not= p path) {:status 404 :headers html :body (page "Callback route not found." nil)}
                    (q "error") {:status 400 :headers html
                                 :body (page (string (or label "The") " authentication did not complete.")
                                             (string "Error: " (q "error")))}
                    (or (empty? (get q "code" "")) (nil? (q "state")))
                    {:status 400 :headers html :body (page "Missing code or state parameter." nil)}
                    (not= (q "state") state) {:status 400 :headers html :body (page "State mismatch." nil)}
                    (do
                      (unless settled
                        (set settled true)
                        (ev/give result {:code (q "code") :state (q "state")}))
                      {:status 200 :headers html
                       :body (page (string (or label "The") " authentication completed. You can close this window.") nil)})))))
  {:port (in (net/localname server) 1) :result result :close (fn [] (:close server))})

# ------------------------------------------------------------------
# Token requests

(defn form-encode "A form body (application/x-www-form-urlencoded) of [name value] pairs." [pairs]
  (string/join (map (fn [[k v]] (string (url-encode k) "=" (url-encode v))) pairs) "&"))

(defn send
  ```The subscription flows' transport: one request {:method :url :headers
  :body :timeout (seconds) :env}, answered {:status :body}. Redirects are
  never followed. A transport failure raises its message, a timeout "the
  request timed out".```
  [req]
  (def [ok r] (protect (http/request (req :method) (req :url)
                                     {:headers (req :headers) :body (req :body) :timeout (req :timeout)
                                      :proxy (http/proxy-for (req :env) (http/parse-url (req :url)))})))
  (cond
    ok {:status (r :status) :body (string (r :body))}
    (string/find "deadline" (string r)) (error "the request timed out")
    (error (string r))))

(defn monotonic-ms "The device flows' default clock: wall time in milliseconds." [] (* 1000 (os/clock :monotonic)))

(defn wait-ms
  ```The device flows' default wait: `ms` milliseconds of wall time, ended
  early once the UI's cancellation is set (the flow's check-cancelled then
  raises), checked every 100 ms.```
  [ui ms]
  (def end (+ (monotonic-ms) ms))
  (def cancelled? (get ui :cancelled?))
  (while (and (not (and cancelled? (cancelled?))) (< (monotonic-ms) end))
    (ev/sleep (/ (min 100 (- end (monotonic-ms))) 1000))))

(defn check-cancelled
  "Raise `Login cancelled` once the UI says the user gave up."
  [ui]
  (when-let [c (get ui :cancelled?)] (when (c) (error "Login cancelled"))))

(defn token-request
  ```POST a JSON token request and read {:access :refresh :expires} from the
  answer, `expires` in epoch milliseconds less a five-minute skew. Errors
  name the request (`label`) and the URL, never a token.```
  [url body label &named timeout env]
  (def r (try (http/request "POST" url {:headers {"Content-Type" "application/json" "Accept" "application/json"}
                                       :body (json/encode-string body) :timeout (or timeout 30)
                                       :proxy (http/proxy-for env (http/parse-url url))})
           ([err] (errorf "%s request failed. url=%s; details=%s" label url err))))
  (unless (and (>= (r :status) 200) (< (r :status) 300))
    (errorf "%s request failed. url=%s; status=%d; body=%s" label url (r :status) (r :body)))
  (def d (try (json/decode (r :body)) ([err] (errorf "%s returned invalid JSON. url=%s; details=%s" label url err))))
  (defn field [k]
    (def v (get d k))
    (if (or (nil? v) (= v :null) (= v "") (and (number? v) (<= v 0)))
      (errorf "%s response missing field: %s" label k)
      v))
  {:access (field :access_token) :refresh (field :refresh_token)
   :expires (- (+ (math/floor (* 1000 (os/time))) (* 1000 (math/floor (field :expires_in)))) (* 5 60 1000))})

# ------------------------------------------------------------------
# Anthropic (Claude subscription)

(def anthropic-client-id "9d1c250a-e61b-44d9-88ed-5944d1962f5e")
(def anthropic-authorize-url "https://claude.ai/oauth/authorize")
(def anthropic-token-url "https://platform.claude.com/v1/oauth/token")
(def- anthropic-scopes "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload")
(def login-cancelled "Login cancelled")

(defn anthropic-authorization-url
  "The browser URL that starts a Claude sign-in for a PKCE pair and redirect URI."
  [p redirect-uri]
  (string anthropic-authorize-url "?"
          (string/join (map (fn [[k v]] (string k "=" (url-encode v)))
                            [["code" "true"] ["client_id" anthropic-client-id] ["response_type" "code"]
                             ["redirect_uri" redirect-uri] ["scope" anthropic-scopes]
                             ["code_challenge" (p :challenge)] ["code_challenge_method" "S256"]
                             ["state" (p :verifier)]])
                       "&")))

(defn refresh-anthropic
  "Fresh Claude credentials {:access :refresh :expires} for a refresh token."
  [refresh-token &named token-url env]
  (token-request (or token-url anthropic-token-url)
                 {:grant_type "refresh_token" :client_id anthropic-client-id :refresh_token refresh-token}
                 "Anthropic token refresh" :timeout 8 :env env))

(defn login-anthropic
  ```Sign in to a Claude subscription: open the callback server (host from
  :host, default 127.0.0.1, port 53692), show the authorization URL, take the
  code from the browser's redirect or the user's paste, whichever comes
  first, and exchange it. Returns {:access :refresh :expires}. A paste of
  nil, or a closed paste channel, cancels the login. The redirect URI names
  the port the server listens on (53692 is the one Anthropic registered).```
  [ui &named host port token-url env]
  (def p (pkce))
  (def server (callback-server (or host "127.0.0.1") (if (nil? port) 53692 port) "/callback"
                               (p :verifier) "Anthropic"))
  (def redirect-uri (string "http://localhost:" (server :port) "/callback"))
  (defer ((server :close))
    ((ui :on-auth) (anthropic-authorization-url p redirect-uri)
                   "Complete login in your browser. If the browser is on another machine, paste the final redirect URL here.")
    (def sources (filter identity [(server :result) (ui :manual)]))
    (def [kind ch answer] (ev/select ;sources))
    (def got
      (cond
        (= ch (server :result)) answer
        (or (= kind :close) (nil? answer)) (error login-cancelled)
        (let [parsed (parse-authorization-input answer)]
          (when (and (parsed :state) (not= (parsed :state) (p :verifier))) (error "OAuth state mismatch"))
          (unless (parsed :code) (error "Missing authorization code"))
          {:code (parsed :code) :state (or (parsed :state) (p :verifier))})))
    (when-let [progress (ui :on-progress)] (progress "Exchanging authorization code for tokens..."))
    (token-request (or token-url anthropic-token-url)
                   {:grant_type "authorization_code" :client_id anthropic-client-id :code (got :code)
                    :state (got :state) :redirect_uri redirect-uri :code_verifier (p :verifier)}
                   "Token exchange" :env env)))
