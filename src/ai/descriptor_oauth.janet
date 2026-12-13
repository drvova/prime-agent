# The `oauth` provider-auth descriptor and its sign-in (pa-core
# `auth/descriptor.rs`'s oauth arm, `auth/descriptor_oauth.rs`'s token
# requests and `auth/descriptor_oauth_login.rs`): a models.json provider
# whose `auth` block declares the `oauth` strategy signs in through the
# browser (authorization code + PKCE S256, a loopback callback that checks
# the state) or the RFC 8628 device-code flow, and its token answer is
# stored in auth.json as an `oauth` credential bound to the descriptor's
# token endpoint and client.
#
# A sign-in's `ui` is {:show-url (fn [url]) :show-device-code (fn [url code])
# :progress (fn [text]) :cancelled? (fn [] bool)}: each shows what it is
# given and returns at once; `cancelled?` is read between waits and before
# the credential is written.

(import ../std/http :as http)
(import ../std/json :as json)
(import ./oauth :as oauth)

(def device-code-grant "RFC 8628's device grant type." "urn:ietf:params:oauth:grant-type:device_code")
(def- default-device-interval 5)
(def- slow-down-step 5)
(def- default-device-expires-in 600)
(def- cancel-check 0.1)
(def- default-timeout-ms 10000)
(def- max-timeout-ms 60000)
(def- epoch-ms-threshold 1e12)
# The expiry stored for a token without one (serves until rejected): the
# largest epoch millisecond a JSON integer reader on every side keeps exactly.
(def- no-expiry 8640000000000000)
(def- reserved-auth-params ["response_type" "client_id" "client_secret" "redirect_uri" "state"
                            "code_challenge" "code_challenge_method" "scope" "audience"])

(def default-timing
  "The waits one sign-in bounds: the browser callback (seconds) and the length
  of one device-flow interval second."
  {:callback-timeout 300 :poll-unit 1})

# ------------------------------------------------------------------
# The descriptor

(defn endpoint-url
  "`raw` when it is an https URL (plain http only for a loopback host), else the error naming `field`."
  [field raw]
  (def u (try (http/parse-url raw) ([_] (errorf "\"%s\" is not a valid URL" field))))
  (def host (string/ascii-lower (u :host)))
  (def loopback (or (= host "localhost") (= host "[::1]") (string/has-prefix? "127." host)))
  (unless (or (= (u :scheme) "https") (and (= (u :scheme) "http") loopback))
    (errorf "\"%s\" must use https (plain http only for loopback hosts)" field))
  raw)

(defn json-pointer
  "`p` when it is a JSON pointer, else the error naming `field`."
  [field p]
  (unless (string/has-prefix? "/" p)
    (errorf "\"%s\" must be a JSON pointer starting with \"/\"" field))
  p)

(defn- validate [block]
  (def at (fn [k] (let [v (get block k)] (unless (= v :null) v))))
  (def token-url (endpoint-url "tokenUrl" (or (at "tokenUrl") (error "\"tokenUrl\" is required for \"oauth\""))))
  (def expiry
    (match [(at "expiresAtPath") (at "expiresInPath")]
      [(a (string? a)) (b (string? b))] (error "set one of \"expiresAtPath\" and \"expiresInPath\", not both")
      [(a (string? a)) _] [:at (json-pointer "expiresAtPath" a)]
      [_ (b (string? b))] [:in (json-pointer "expiresInPath" b)]
      _ [:optional-in "/expires_in"]))
  (def header (at "header"))
  (def timeout-ms (or (at "timeoutMs") default-timeout-ms))
  (unless (and (int? timeout-ms) (<= 1 timeout-ms max-timeout-ms))
    (errorf "\"timeoutMs\" must be between 1 and %d" max-timeout-ms))
  (def authorization-url (when-let [u (at "authorizationUrl")] (endpoint-url "authorizationUrl" u)))
  (def device-url (when-let [u (at "deviceAuthorizationUrl")] (endpoint-url "deviceAuthorizationUrl" u)))
  (unless (or authorization-url device-url)
    (error "\"oauth\" needs \"authorizationUrl\" (browser sign-in), \"deviceAuthorizationUrl\" (device code), or both"))
  (def client-id (at "clientId"))
  (unless (and (string? client-id) (not (empty? (string/trim client-id))))
    (error "\"clientId\" is required for \"oauth\""))
  (when (= "" (at "clientSecret")) (error "\"clientSecret\" must not be empty"))
  (def scopes (or (at "scopes") []))
  (when (some |(or (not (string? $)) (empty? $) (peg/find '(set " \t\r\n") $)) scopes)
    (error "every \"scopes\" entry is one non-empty scope without spaces"))
  (def redirect (at "redirect"))
  (when (and redirect (nil? authorization-url))
    (error "\"redirect\" needs an \"authorizationUrl\" (the browser sign-in)"))
  (def port (get redirect "port"))
  (when (and port (not (and (int? port) (<= 1 port 65535))))
    (error "\"redirect.port\" must be between 1 and 65535"))
  (def path (or (get redirect "path") "/callback"))
  (when (or (not (string/has-prefix? "/" path)) (string/find "?" path) (string/find "#" path) (string/find " " path))
    (error "\"redirect.path\" must be a URL path starting with \"/\" (no query or fragment)"))
  (def extra (or (at "extraAuthParams") {}))
  (when-let [reserved (find |(has-key? extra $) reserved-auth-params)]
    (errorf "\"extraAuthParams\" may not set \"%s\" (the sign-in sets it)" reserved))
  {:authorization-url authorization-url :device-authorization-url device-url :token-url token-url
   :client-id client-id :client-secret (at "clientSecret") :scopes (tuple ;scopes)
   :redirect-port port :redirect-path path
   :audience (let [a (at "audience")] (unless (or (nil? a) (empty? a)) a))
   :extra-auth-params (sort (pairs extra))
   :token-path (json-pointer "tokenPath" (or (at "tokenPath") "/access_token"))
   :refresh-path (json-pointer "refreshPath" (or (at "refreshPath") "/refresh_token"))
   :expiry expiry
   :header-name (if header (header "name") "Authorization")
   :header-prefix (if header (get header "prefix" "") "Bearer ")
   :timeout (/ timeout-ms 1000)})

(defn models-config
  "The `providers` object of `agent-dir`'s models.json; an error naming why it cannot be read."
  [agent-dir]
  (def file (string agent-dir "/models.json"))
  (def text (try (slurp file) ([_] (errorf "%s could not be read" file))))
  (def d (try (json/decode text :string) ([err] (errorf "models.json does not parse: %s" err))))
  (unless (dictionary? d) (error "models.json must hold a JSON object"))
  (get d "providers" {}))

(defn spec
  ```The provider's validated `oauth` descriptor from `agent-dir`'s
  models.json, or an error with the Rust release's wording.```
  [agent-dir provider]
  (def block (get-in (models-config agent-dir) [provider "auth"]))
  (unless (dictionary? block)
    (errorf "Provider \"%s\" has no \"auth\" block in models.json" provider))
  (unless (= "oauth" (block "strategy"))
    (errorf "Provider \"%s\" does not declare the \"oauth\" auth strategy in models.json" provider))
  (try (validate block)
    ([err] (errorf "Provider %s: invalid \"auth\": %s" provider err))))

(defn declared-strategy
  ```The strategy `provider`'s models.json `auth` block declares under
  `agent-dir` ("api-key", "token-exchange" or "oauth"), unvalidated; nil
  without a readable models.json or an auth block.```
  [agent-dir provider]
  (def [ok providers] (protect (models-config agent-dir)))
  (when (and ok (dictionary? providers))
    (def block (get-in providers [provider "auth"]))
    (when (dictionary? block)
      (def strategy (block "strategy"))
      (when (string? strategy) strategy))))

(defn oauth-providers
  ```The models.json providers under `agent-dir` whose `auth` block declares a
  valid `oauth` strategy, sorted. A missing or invalid models.json lists none.```
  [agent-dir]
  (def [ok providers] (protect (models-config agent-dir)))
  (sort (if ok
          (seq [[p entry] :pairs providers
                :when (and (dictionary? entry) (dictionary? (entry "auth")) (= "oauth" (get-in entry ["auth" "strategy"]))
                           (first (protect (validate (get entry "auth")))))]
            p)
          @[])))

# ------------------------------------------------------------------
# Token requests

(defn form-encode
  "Form fields ([name value] pairs) as an urlencoded body."
  [fields]
  (string/join (map (fn [[k v]] (string (oauth/url-encode k) "=" (oauth/url-encode v))) fields) "&"))

(defn- pointer [value p]
  (reduce (fn [v segment]
            (def key (->> segment (string/replace-all "~1" "/") (string/replace-all "~0" "~")))
            (cond
              (dictionary? v) (get v key)
              (indexed? v) (when-let [i (scan-number key)] (get v i))))
          value (slice (string/split "/" p) 1)))

(defn- client-fields [s scope resolve-config-value]
  (if-let [config (s :client-secret)]
    [["client_id" (s :client-id)]
     ["client_secret" (or (resolve-config-value scope config)
                          (error "the \"clientSecret\" config value resolved to nothing"))]]
    [["client_id" (s :client-id)]]))

(defn- post-form
  # One form POST, its JSON answer: [:ok body], [:oauth status code] for an
  # RFC 6749 error body, or [:other sentence]. Nothing carries a token or URL.
  [s url fields env]
  (def [sent r] (protect (http/request "POST" url {:headers {"Content-Type" "application/x-www-form-urlencoded"
                                                              "Accept" "application/json"}
                                                    :body (form-encode fields) :timeout (s :timeout)
                                                    :proxy (http/proxy-for env (http/parse-url url))})))
  (def body (when sent (let [[ok d] (protect (json/decode (r :body) :string))] (when ok d))))
  (def code (when (dictionary? body) (body "error")))
  (cond
    (not sent) [:other (if (string/find "deadline" (string r))
                         (string/format "the token endpoint did not answer within %dms" (math/round (* 1000 (s :timeout))))
                         "the token endpoint could not be reached")]
    (<= 200 (r :status) 299) (if (nil? body) [:other "the token endpoint answered without a JSON body"] [:ok body])
    (string? code) [:oauth (r :status)
                    (if (and (<= 1 (length code) 64) (peg/match '(* (some (+ (range "az" "AZ" "09") (set "_.-"))) -1) code))
                      code "unrecognized error")]
    [:other (string/format "the token endpoint answered HTTP %d" (r :status))]))

(defn- describe [answer]
  (match answer
    [:oauth status code] (string/format "the token endpoint answered HTTP %d (%s)" status code)
    [:other sentence] sentence))

(defn token-answer
  ```A token response `body` read through a token-endpoint descriptor `s`'s
  pointers (:token-path, :refresh-path when it declares one, :expiry):
  {:access :expires :refresh}, the expiry epoch ms or nil and the rotated
  refresh token or nil. Errors name only the pointer, never a value.```
  [s body]
  (def access (pointer body (s :token-path)))
  (unless (and (string? access) (not (empty? access)))
    (errorf "the token response has no token at %s" (s :token-path)))
  (defn number-at [p]
    (def v (pointer body p))
    (def n (cond (number? v) v (string? v) (scan-number v)))
    (when (and n (>= n 0) (< n math/inf)) n))
  (defn required [p] (or (number-at p) (errorf "the token response has no number at %s" p)))
  (def now (math/floor (* 1000 (os/time))))
  (def expires
    (match (s :expiry)
      [:at p] (let [at (required p)] (math/floor (if (>= at epoch-ms-threshold) at (* at 1000))))
      [:in p] (+ now (math/floor (* 1000 (required p))))
      [:optional-in p] (when-let [n (number-at p)] (+ now (math/floor (* 1000 n))))
      [:unknown] nil))
  (def refresh (when (s :refresh-path) (pointer body (s :refresh-path))))
  {:access access :expires expires :refresh (when (and (string? refresh) (not (empty? refresh))) refresh)})

(defn- token-grant
  # [:ok token] or the failed answer.
  [s grant scope resolve-config-value env]
  (def answer (post-form s (s :token-url) [;grant ;(client-fields s scope resolve-config-value)] env))
  (if (= :ok (first answer))
    (let [[ok token] (protect (token-answer s (answer 1)))]
      (if ok [:ok token] [:other token]))
    answer))

(defn credential
  ```The auth.json credential a token answer becomes: bound to the descriptor's
  token endpoint and client. One without a rotated refresh token keeps
  `previous-refresh`; one without an expiry serves until a rejection.```
  [s token &opt previous-refresh]
  (def refresh (or (token :refresh) previous-refresh))
  (merge {"type" "oauth" "access" (token :access) "expires" (or (token :expires) no-expiry)
          "tokenEndpoint" (s :token-url) "clientId" (s :client-id)}
         (if refresh {"refresh" refresh} {})))

(def refresh-margin-ms
  "A stored token this close to its expiry is refreshed before it is sent."
  60000)

(defn refresh-grant
  ```Refresh a descriptor sign-in: `stored`'s refresh token sent to the
  descriptor's own token endpoint. Returns the credential to store (the
  refresh token rotated, or kept when the answer names none); raises the
  reason, naming no token or URL, when it holds no refresh token or the
  endpoint refuses.```
  [s stored scope resolve-config-value]
  (def refresh (get stored "refresh" ""))
  (when (empty? refresh)
    (error "the access token expired and the sign-in holds no refresh token"))
  (match (token-grant s [["grant_type" "refresh_token"] ["refresh_token" refresh]]
                      scope resolve-config-value (get scope :env {}))
    [:ok token] (credential s token refresh)
    failure (errorf "the token refresh failed (%s)" (describe failure))))

# ------------------------------------------------------------------
# The sign-in flows

(defn- wait-unless-cancelled
  # Wait `seconds`, polling the UI's cancellation; false when cancelled.
  [ui seconds]
  (def deadline (+ (os/clock :monotonic) seconds))
  (var finished nil)
  (while (nil? finished)
    (def now (os/clock :monotonic))
    (cond
      ((ui :cancelled?)) (set finished false)
      (>= now deadline) (set finished true)
      (ev/sleep (min cancel-check (- deadline now)))))
  finished)

(defn- authorization-extras [s]
  [;(if (empty? (s :scopes)) [] [["scope" (string/join (s :scopes) " ")]])
   ;(if (s :audience) [["audience" (s :audience)]] [])
   ;(s :extra-auth-params)])

(defn- browser-sign-in [s provider timing ui scope resolve-config-value env]
  (unless (s :authorization-url)
    (errorf "Provider \"%s\" has no \"authorizationUrl\" for a browser sign-in" provider))
  (def p (oauth/pkce))
  (def state (oauth/base64url (os/cryptorand 32)))
  # Loopback only: the callback never listens beyond 127.0.0.1.
  (def server (oauth/callback-server "127.0.0.1" (or (s :redirect-port) 0) (s :redirect-path) state provider))
  (def redirect-uri (string "http://127.0.0.1:" (server :port) (s :redirect-path)))
  (defer ((server :close))
    (def base (s :authorization-url))
    ((ui :show-url)
      (string base (if (string/find "?" base) "&" "?")
              (form-encode [["response_type" "code"] ["client_id" (s :client-id)] ["redirect_uri" redirect-uri]
                            ["code_challenge" (p :challenge)] ["code_challenge_method" "S256"] ["state" state]
                            ;(authorization-extras s)])))
    ((ui :progress) "Waiting for the browser sign-in...")
    # The wait ends with the callback too: its last check reads `arrived`.
    (var arrived false)
    (def waited (ev/chan 1))
    (ev/go (fn [] (ev/give waited (wait-unless-cancelled {:cancelled? |(or arrived ((ui :cancelled?)))}
                                                         (timing :callback-timeout)))))
    (def [_ ch answer] (ev/select (server :result) waited))
    (set arrived true)
    (when (= ch waited)
      (if answer
        (errorf "the browser sign-in did not complete within %ds" (timing :callback-timeout))
        (error :cancelled)))
    (unless (= (answer :state) state) (error "the sign-in callback's state did not match"))
    ((ui :progress) "Exchanging the authorization code...")
    (match (token-grant s [["grant_type" "authorization_code"] ["code" (answer :code)]
                           ["redirect_uri" redirect-uri] ["code_verifier" (p :verifier)]]
                        scope resolve-config-value env)
      [:ok token] token
      failure (errorf "the code exchange failed (%s)" (describe failure)))))

(defn- device-sign-in [s provider timing ui scope resolve-config-value env]
  (def device-url (or (s :device-authorization-url)
                      (errorf "Provider \"%s\" has no \"deviceAuthorizationUrl\" for a device-code sign-in" provider)))
  (def answer
    (match (post-form s device-url [;(client-fields s scope resolve-config-value) ;(authorization-extras s)] env)
      [:ok body] body
      failure (errorf "the device authorization failed (%s)" (describe failure))))
  (defn text [field] (let [v (get answer field)] (when (and (string? v) (not (empty? v))) v)))
  (defn missing [field] (errorf "the device authorization answer has no %s" field))
  (def device-code (or (text "device_code") (missing "device_code")))
  (def user-code (or (text "user_code") (missing "user_code")))
  # `verification_url` is the pre-RFC spelling some servers still send.
  (def verification (or (text "verification_uri") (text "verification_url") (missing "verification_uri")))
  (defn seconds [field default]
    (let [v (get answer field)] (if (and (int? v) (>= v 0)) v default)))
  (var interval (seconds "interval" default-device-interval))
  (def deadline (+ (os/clock :monotonic) (* (timing :poll-unit) (seconds "expires_in" default-device-expires-in))))
  ((ui :show-device-code) verification user-code)
  ((ui :progress) "Waiting for the code to be entered...")
  (var token nil)
  (while (nil? token)
    (unless (wait-unless-cancelled ui (* (timing :poll-unit) interval)) (error :cancelled))
    (when (>= (os/clock :monotonic) deadline)
      (error "the device code expired before the sign-in completed"))
    (match (token-grant s [["grant_type" device-code-grant] ["device_code" device-code]]
                        scope resolve-config-value env)
      [:ok t] (set token t)
      [:oauth _ "authorization_pending"] nil
      [:oauth _ "slow_down"] (+= interval slow-down-step)
      [:oauth _ "access_denied"] (error "the sign-in was denied")
      [:oauth _ "expired_token"] (error "the device code expired before the sign-in completed")
      failure (errorf "the device sign-in failed (%s)" (describe failure))))
  token)

(defn can-open-browser?
  ```Whether a browser opened here would reach the user: never over SSH
  without a forwarded display, and on Linux/BSD only with a display.```
  [env]
  (def set? |(not (empty? (get env $ ""))))
  (def display (or (set? "DISPLAY") (set? "WAYLAND_DISPLAY")))
  (if (= :windows (os/which))
    (or display (not (or (set? "SSH_CONNECTION") (set? "SSH_TTY"))))
    display))

(defn sign-in
  ```Sign `provider` in through its models.json `oauth` descriptor under
  `agent-dir`. `flow` is :auto (the browser when the descriptor has an
  authorizationUrl and a browser can open here, else the device code),
  :browser or :device-code. `store` writes the credential (fn [credential]);
  `resolve-config-value` resolves a clientSecret config value under `scope`.
  Returns {:method (:browser, :device-code or nil when it never started)
  :result (:ok, :cancelled, or [:failed reason])}.```
  [agent-dir provider flow ui &named timing scope resolve-config-value store]
  (def env (get scope :env {}))
  (def [ok s] (protect (spec agent-dir provider)))
  (if (not ok)
    {:method nil :result [:failed s]}
    (let [method (cond
                   (= flow :browser) :browser
                   (= flow :device-code) :device-code
                   (not (s :device-authorization-url)) :browser
                   (not (s :authorization-url)) :device-code
                   (can-open-browser? env) :browser
                   :device-code)
          timing (or timing default-timing)
          [done token] (protect ((if (= method :browser) browser-sign-in device-sign-in)
                                  s provider timing ui scope resolve-config-value env))]
      {:method method
       :result (cond
                 (and (not done) (= token :cancelled)) :cancelled
                 (not done) [:failed (string token)]
                 # The surface closed while the sign-in ran: no credential lands.
                 ((ui :cancelled?)) :cancelled
                 (let [[saved err] (protect (store (credential s token)))]
                   (if saved :ok [:failed (string "the sign-in could not be saved (" err ")")])))})))
