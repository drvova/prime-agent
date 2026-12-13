# The models.json `oauth` descriptor's sign-in (pa-core
# tests/descriptor_oauth_auth.rs): the browser flow through the loopback
# callback and the device-code flow, against a loopback authorization server.
(use ./harness)
(import ../src/types :as types)
(import ../src/auth :as auth)
(import ../src/ai/oauth :as oauth)
(import ../src/ai/descriptor_oauth :as descriptor)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-descriptor-oauth-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn now-ms [] (math/floor (* 1000 (os/time))))

(defn server
  ```An authorization server answering (handler request earlier) on loopback;
  records each request as {:path :query :form :at}. Returns [stream url-fn log].```
  [handler]
  (def log @[])
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (def target (req :target))
                       (def qi (string/find "?" target))
                       (def r {:path (if qi (string/slice target 0 qi) target)
                               :query (table/to-struct (oauth/query-params (if qi (string/slice target (inc qi)) "")))
                               :form (table/to-struct (oauth/query-params (string (req :body))))
                               :at (os/clock :monotonic)})
                       (def earlier (array/slice log))
                       (array/push log r)
                       (handler r earlier))))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  [s |(string base $) log])

(defn json-response [status body]
  {:status status :headers {"Content-Type" "application/json"} :body (json/encode-string body)})

(defn tokens [i]
  (json-response 200 {:access_token (string "at-" i) :refresh_token (string "rt-" i)
                      :expires_in 3600 :token_type "Bearer"}))

(defn agent-dir [url]
  (++ n)
  (def dir (string tmp "/a" n))
  (os/mkdir dir)
  (spit (string dir "/models.json")
        (json/encode-string
          {"providers" {"acme" {"baseUrl" (url "/v1") "api" "openai-completions"
                                "auth" {"strategy" "oauth" "authorizationUrl" (url "/authorize")
                                        "deviceAuthorizationUrl" (url "/device") "tokenUrl" (url "/token")
                                        "clientId" "cli" "clientSecret" "cs-literal-1"
                                        "scopes" ["openid" "offline_access"] "audience" "https://api.acme.test"
                                        "extraAuthParams" {"prompt" "consent"}
                                        "redirect" {"path" "/oauth/done"}}
                                "models" [{"id" "acme-chat"}]}}}))
  dir)

(defn sign-in [dir flow ui timing]
  (def path (auth/auth-path dir))
  (descriptor/sign-in dir "acme" flow ui :timing timing
                      :scope (types/make-scope :cwd dir :env {})
                      :resolve-config-value auth/resolve-config-value
                      :store |(auth/set-credential path "acme" $)))

(defn stored-with-expiry-checked
  "The stored credential, its expiry replaced by whether it is an hour from `before`."
  [dir before]
  (def c ((auth/load (auth/auth-path dir)) "acme"))
  (merge c {"expires" (<= (+ before 3600000) (c "expires") (+ (now-ms) 3600000))}))

(defn ui-recording [shown &opt on-url]
  {:show-url (fn [url] (when on-url (ev/spawn (on-url url))))
   :show-device-code (fn [url code] (array/push shown [url code]))
   :progress (fn [_])
   :cancelled? (fn [] false)})

(deftest the-browser-sign-in-exchanges-a-pkce-code-through-the-loopback-callback
  (var challenge nil)
  (def [s url log]
    (server (fn [r _]
              (case (r :path)
                "/authorize" (do (set challenge ((r :query) "code_challenge"))
                               {:status 302 :headers {"Location" (string ((r :query) "redirect_uri") "?code=code-1&state="
                                                                         (oauth/url-encode ((r :query) "state")))}})
                "/token" (if (= challenge (oauth/base64url (oauth/sha256 (get (r :form) "code_verifier" ""))))
                           (tokens 1)
                           (json-response 400 {:error "invalid_grant"}))
                (json-response 404 {})))))
  (defer (:close s)
    (def dir (agent-dir url))
    (def statuses @[])
    # The browser: a forged callback with the wrong state first, then the real redirect.
    (defn browse [authorize]
      (def q (oauth/query-params (string/slice authorize (inc (string/find "?" authorize)))))
      (array/push statuses ((http/request "GET" (string (q "redirect_uri") "?code=forged&state=wrong")) :status))
      (def r (http/request "GET" authorize))
      (array/push statuses (r :status))
      (array/push statuses ((http/request "GET" (get-in r [:headers "location"])) :status)))
    (def before (now-ms))
    (is= {:method :browser :result :ok}
         (sign-in dir :browser (ui-recording @[] browse) {:callback-timeout 20 :poll-unit 1}))
    (def authorize (find |(= "/authorize" ($ :path)) log))
    (def redirect-uri ((authorize :query) "redirect_uri"))
    (is (string/has-prefix? "http://127.0.0.1:" redirect-uri))
    (is (string/has-suffix? "/oauth/done" redirect-uri))
    (def state ((authorize :query) "state"))
    (is= {"response_type" "code" "client_id" "cli" "redirect_uri" redirect-uri "code_challenge" challenge
          "code_challenge_method" "S256" "state" state "scope" "openid offline_access"
          "audience" "https://api.acme.test" "prompt" "consent"}
         (authorize :query))
    (is= {"grant_type" "authorization_code" "code" "code-1" "redirect_uri" redirect-uri
          "client_id" "cli" "client_secret" "cs-literal-1"}
         (table/to-struct (put (merge ((find |(= "/token" ($ :path)) log) :form)) "code_verifier" nil)))
    (is= @[400 302 200] statuses)
    (is= @{"type" "oauth" "access" "at-1" "refresh" "rt-1" "expires" true
           "tokenEndpoint" (url "/token") "clientId" "cli"}
         (stored-with-expiry-checked dir before))))

(deftest the-device-sign-in-polls-through-pending-and-slow-down
  (def [s url log]
    (server (fn [r earlier]
              (case (r :path)
                "/device" (json-response 200 {:device_code "dc-1" :user_code "ABCD-EFGH"
                                              :verification_uri "https://acme.test/activate"
                                              :interval 1 :expires_in 600})
                "/token" (case (count |(= "/token" ($ :path)) earlier)
                           0 (json-response 400 {:error "authorization_pending"})
                           1 (json-response 400 {:error "slow_down"})
                           (tokens 1))
                (json-response 404 {})))))
  (defer (:close s)
    (def dir (agent-dir url))
    (def shown @[])
    (def unit 0.01)
    (def before (now-ms))
    (is= {:method :device-code :result :ok}
         (sign-in dir :device-code (ui-recording shown) {:callback-timeout 5 :poll-unit unit}))
    (is= @[["https://acme.test/activate" "ABCD-EFGH"]] shown)
    (is= {"client_id" "cli" "client_secret" "cs-literal-1" "scope" "openid offline_access"
          "audience" "https://api.acme.test" "prompt" "consent"}
         ((find |(= "/device" ($ :path)) log) :form))
    (def polls (filter |(= "/token" ($ :path)) log))
    (def grant {"grant_type" "urn:ietf:params:oauth:grant-type:device_code" "device_code" "dc-1"
                "client_id" "cli" "client_secret" "cs-literal-1"})
    (is= @[grant grant grant] (map |($ :form) polls))
    # `slow_down` adds five seconds (here: units) to the one-unit interval.
    (is (>= (- ((polls 2) :at) ((polls 1) :at)) (* 6 unit)))
    (is= @{"type" "oauth" "access" "at-1" "refresh" "rt-1" "expires" true
           "tokenEndpoint" (url "/token") "clientId" "cli"}
         (stored-with-expiry-checked dir before))))

(deftest a-descriptor-without-the-oauth-strategy-or-with-a-bad-field-is-refused
  (++ n)
  (def dir (string tmp "/a" n))
  (os/mkdir dir)
  (spit (string dir "/models.json")
        (json/encode-string {"providers" {"keyed" {"auth" {"strategy" "api-key"}}
                                          "plain" {"auth" {"strategy" "oauth" "tokenUrl" "http://auth.example.test/token"
                                                           "authorizationUrl" "https://auth.example.test/a" "clientId" "c"}}}}))
  (def ui (ui-recording @[]))
  (is= @[{:method nil :result [:failed "Provider \"keyed\" does not declare the \"oauth\" auth strategy in models.json"]}
        {:method nil :result [:failed "Provider plain: invalid \"auth\": \"tokenUrl\" must use https (plain http only for loopback hosts)"]}
        {:method nil :result [:failed "Provider \"none\" has no \"auth\" block in models.json"]}]
       (map |(descriptor/sign-in dir $ :auto ui :store (fn [_] (error "never stored"))) ["keyed" "plain" "none"]))
  (is= @[] (descriptor/oauth-providers dir)))

# The request path's refresh (descriptor_oauth_auth.rs): the provider's key
# resolves through auth/api-key, which refreshes a sign-in near its expiry.

(defn store-sign-in [dir url access refresh expires]
  (auth/set-credential (auth/auth-path dir) "acme"
                       {"type" "oauth" "access" access "refresh" refresh "expires" expires
                        "tokenEndpoint" (url "/token") "clientId" "cli"}))

(defn resolve [dir]
  (auth/api-key (types/make-scope :cwd dir :env {}) (auth/auth-path dir) "acme"))

(defn rotating-server
  ```A token endpoint that rotates its refresh token: `rt-N` answers `at-N+1`
  and `rt-N+1`, and any spent refresh token is `invalid_grant`. With
  `hold-first`, the first refresh is held until a second would arrive (or
  a deadline passes): an observable arrival, never a fixed sleep.```
  [hold-first]
  (var valid 1)
  (def arrived (ev/chan 8))
  (server (fn [r earlier]
            (when (= (r :path) "/token")
              (ev/give arrived true)
              (when (and hold-first (empty? earlier))
                (ev/go (fn [] (ev/sleep 1.5) (ev/give arrived :timeout)))
                (ev/take arrived)
                (ev/take arrived))
              (if (= ((r :form) "refresh_token") (string "rt-" valid))
                (do (++ valid) (tokens valid))
                (json-response 400 {:error "invalid_grant"}))))))

(defn sent-refreshes [log] (map |(($ :form) "refresh_token") (filter |(= ($ :path) "/token") log)))

(deftest a-near-expiry-token-refreshes-and-the-rotated-refresh-token-is-sent-next
  (def [s url log] (rotating-server false))
  (def dir (agent-dir url))
  (store-sign-in dir url "at-1" "rt-1" (+ (now-ms) 30000))
  (def baseline (auth/auth-metrics))
  (def before (now-ms))
  # Inside the minute's margin it refreshes; the fresh token then serves alone.
  (def first-key (resolve dir))
  (def second-key (resolve dir))
  (def stored (stored-with-expiry-checked dir before))
  # Expired again: the rotated refresh token is the one sent.
  (auth/set-credential (auth/auth-path dir) "acme" (merge ((auth/load (auth/auth-path dir)) "acme") {"expires" 1}))
  (def third-key (resolve dir))
  (:close s)
  (is= [{:key "at-2" :type "oauth"} {:key "at-2" :type "oauth"}
        @{"type" "oauth" "access" "at-2" "refresh" "rt-2" "expires" true "tokenEndpoint" (url "/token") "clientId" "cli"}
        {:key "at-3" :type "oauth"} @["rt-1" "rt-2"]]
       [first-key second-key stored third-key (sent-refreshes log)])
  # A session's end reports the strategy its credentials took (nothing when none resolved).
  (is= [{:auth_strategy "oauth" :auth_token_exchange_count 0 :auth_refresh_failed_count 0 :auth_rejected_retry_count 0} {}]
       [(auth/auth-strategy-properties baseline) (auth/auth-strategy-properties (auth/auth-metrics))]))

(deftest concurrent-resolutions-single-flight-one-refresh
  # With rotation a second refresh would spend rt-1 twice and fail.
  (def [s url log] (rotating-server true))
  (def dir (agent-dir url))
  (store-sign-in dir url "at-1" "rt-1" 1)
  (def done (ev/chan 4))
  (for _ 0 4 (ev/go (fn [] (ev/give done (try (resolve dir) ([err] err))))))
  (def resolved (seq [_ :range [0 4]] (ev/take done)))
  (:close s)
  (is= [(array/new-filled 4 {:key "at-2" :type "oauth"}) @["rt-1"]] [resolved (sent-refreshes log)]))

(deftest a-failed-refresh-surfaces-the-sign-in-again-error
  # Never a silent fallback; no token named even when the server echoes one;
  # the stored credential stays for the next sign-in to replace.
  (def [s url log] (server (fn [_ _] (json-response 400 {:error "invalid_grant"
                                                         :error_description "refresh token rt-secret-1 revoked"}))))
  (def dir (agent-dir url))
  (store-sign-in dir url "at-secret-1" "rt-secret-1" 1)
  (def baseline (auth/auth-metrics))
  (def err (try (resolve dir) ([e] e)))
  (is= 1 ((auth/auth-strategy-properties baseline) :auth_refresh_failed_count))
  (:close s)
  (is= ["Authentication failed for \"acme\": the token refresh failed (the token endpoint answered HTTP 400 (invalid_grant)).\n\nSign in again: prime-agent login acme"
        {"type" "oauth" "access" "at-secret-1" "refresh" "rt-secret-1" "expires" 1
          "tokenEndpoint" (url "/token") "clientId" "cli"}]
       [err ((auth/load (auth/auth-path dir)) "acme")]))

(os/execute ["rm" "-rf" tmp] :p)
(report)
