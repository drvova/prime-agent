# The ChatGPT (Codex), GitHub Copilot and xAI sign-ins and their refresh
# (pa-ai oauth/openai_codex.rs, github_copilot.rs, xai.rs; pa-core
# auth/provider_oauth.rs; pa-cli subscription_login.rs). Every token
# endpoint is a scripted transport and every wait a recorded one.
(use ./harness)
(import ../src/types :as types)
(import ../src/auth :as auth)
(import ../src/ai/oauth :as oauth)
(import ../src/ai/oauth-codex :as codex)
(import ../src/ai/oauth-copilot :as copilot)
(import ../src/ai/oauth-xai :as xai)
(import ../src/ai/models :as models)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-oauth-subs-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh-path [] (++ n) (def d (string tmp "/a" n)) (os/mkdir d) (auth/auth-path d))
(defn now-ms [] (math/floor (* 1000 (os/time))))

(defn scripted
  ```A transport answering each URL from its queue of [status body] (the
  last answer repeats); `seen` records [url form-or-nil headers].```
  [script]
  (def queues (tabseq [[url answers] :pairs script] url (array/slice answers)))
  (def seen @[])
  (defn send [req]
    (def q (or (queues (req :url)) (errorf "unscripted request to %s" (req :url))))
    (array/push seen [(req :url) (when (req :body) (oauth/query-params (req :body))) (req :headers)])
    (def [status body] (first q))
    (when (> (length q) 1) (array/remove q 0))
    (if (= status :fail) (error body) {:status status :body (if (string? body) body (json/encode-string body))}))
  [send seen])

(defn jwt [claims]
  (string (oauth/base64url `{"alg":"none"}`) "." (oauth/base64url (json/encode-string claims)) ".sig"))

(def codex-access (jwt {"https://api.openai.com/auth" {"chatgpt_account_id" "acct-1"}}))

(defn ui [&named paste prompts cancelled]
  # A UI whose paste channel already holds `paste` and whose prompt answers
  # from `prompts` in order; `auth` records what it was shown.
  (def manual (when paste (let [c (ev/chan 1)] (ev/give c paste) c)))
  (def answers (array/slice (or prompts [])))
  (def shown @[])
  {:on-auth (fn [url text] (array/push shown [url text])) :on-progress (fn [_])
   :manual manual :shown shown
   :prompt (fn [message] (array/push shown message) (let [a (first answers)] (array/remove answers 0) a))
   :cancelled? (fn [] (truthy? cancelled))})

(defn clock
  ```A device flow's scripted time: its :sleep records each wait in `waits`
  and moves the :now clock by it.```
  [&opt waits]
  (var t 0)
  {:sleep (fn [ms] (when waits (array/push waits ms)) (+= t ms)) :now (fn [] t)})

(defn without-expires [c] (table/to-struct (put (merge c) :expires nil)))

# ------------------------------------------------------------------
# ChatGPT (Codex)

(deftest codex-the-authorization-url-carries-the-reference-parameters
  (def url (codex/authorization-url "chal" "st"))
  (def i (string/find "?" url))
  (is= ["https://auth.openai.com/oauth/authorize"
        @{"response_type" "code" "client_id" "app_EMoamEEZ73f0CkXaXp7hrann"
          "redirect_uri" "http://localhost:1455/auth/callback" "scope" "openid profile email offline_access"
          "code_challenge" "chal" "code_challenge_method" "S256" "state" "st" "id_token_add_organizations" "true"
          "codex_cli_simplified_flow" "true" "originator" "pi"}]
       [(string/slice url 0 i) (oauth/query-params (string/slice url (inc i)))]))

(deftest codex-a-pasted-code-is-exchanged-with-the-verifier
  (def [send seen] (scripted {codex/token-url [[200 {:access_token codex-access :refresh_token "r1" :expires_in 3600}]]}))
  (def u (ui :paste "code-1"))
  (def before (now-ms))
  (def c (codex/login u :send send :port false))
  (is= {:access codex-access :refresh "r1" :account-id "acct-1"} (without-expires c))
  (is (<= (+ before 3600000) (c :expires) (+ (now-ms) 3600000)))
  (def [url form headers] (first seen))
  (def verifier (form "code_verifier"))
  (is= [codex/token-url {"grant_type" "authorization_code" "client_id" codex/client-id "code" "code-1"
                         "code_verifier" verifier "redirect_uri" codex/redirect-uri}
        "application/x-www-form-urlencoded"]
       [url (table/to-struct form) (headers "Content-Type")])
  # The URL shown carries the verifier's challenge.
  (def shown-url (first (first (u :shown))))
  (is= (oauth/base64url (oauth/sha256 verifier))
       ((oauth/query-params (string/slice shown-url (inc (string/find "?" shown-url)))) "code_challenge")))

(deftest codex-the-refresh-body-matches-the-reference-grant
  (def [send seen] (scripted {codex/token-url [[200 {:access_token codex-access :refresh_token "r2" :expires_in 60}]]}))
  (is= {:access codex-access :refresh "r2" :account-id "acct-1"} (without-expires (codex/refresh "r1" :send send)))
  (is= @{"grant_type" "refresh_token" "refresh_token" "r1" "client_id" codex/client-id} ((first seen) 1)))

(deftest codex-token-failures-are-named-and-never-leak-the-token
  (defn refresh-with [answer] (codex/refresh "r" :send ((scripted {codex/token-url [answer]}) 0)))
  (throws (refresh-with [400 "bad grant"]) "OpenAI Codex token refresh failed (400): bad grant")
  (throws (refresh-with [500 ""]) "OpenAI Codex token refresh failed (500): HTTP 500")
  (throws (refresh-with [200 "secret-token not json"]) "OpenAI Codex token refresh response is not valid JSON")
  (throws (refresh-with [200 {:access_token "a" :expires_in 1}]) "OpenAI Codex token refresh response missing field: refresh_token")
  (throws (refresh-with [:fail "connection refused"]) "OpenAI Codex token refresh error: connection refused")
  (throws (refresh-with [200 {:access_token (jwt {}) :refresh_token "r" :expires_in 1}]) "Failed to extract accountId from token")
  (def [ok err] (protect (refresh-with [200 "{\"access_token\":\"secret-token\""])))
  (is (not (string/find "secret-token" (string err)))))

(deftest codex-pastes-and-prompts
  (def [send] (scripted {codex/token-url [[200 {:access_token codex-access :refresh_token "r" :expires_in 1}]]}))
  (throws (codex/login (ui :paste "http://localhost:1455/auth/callback?code=c&state=other") :send send :port false)
          "State mismatch")
  # A paste without a code falls back to the prompt.
  (def u (ui :paste "#" :prompts ["code-2"]))
  (is= "r" ((codex/login u :send send :port false) :refresh))
  (is= "Paste the authorization code (or full redirect URL):" (last (u :shown)))
  (throws (codex/login (ui :prompts []) :send send :port false) "Login cancelled")
  (throws (codex/login (ui :prompts ["  "]) :send send :port false) "Missing authorization code")
  (throws (codex/login (ui :cancelled true) :send send :port false) "Login cancelled"))

# ------------------------------------------------------------------
# GitHub Copilot

(def copilot-token "tid=1;exp=2;proxy-ep=proxy.individual.githubcopilot.com;sku=x")

(deftest copilot-domains-and-base-urls
  (is= @["company.ghe.com" "company.ghe.com" nil nil]
       (map copilot/normalize-domain ["company.ghe.com" " https://user@Company.GHE.com:443/path " "  " "not a domain"]))
  (is= ["https://api.individual.githubcopilot.com" "https://api.business.githubcopilot.com"
        "https://copilot-api.company.ghe.com" "https://api.individual.githubcopilot.com"]
       [(copilot/base-url copilot-token nil) (copilot/base-url "proxy-ep=proxy.business.githubcopilot.com" "x")
        (copilot/base-url "tid=1" "company.ghe.com") (copilot/base-url nil nil)]))

(deftest copilot-the-device-flow-backs-off-and-enables-the-models
  (def [send seen]
    (scripted {"https://github.com/login/device/code"
               [[200 {:device_code "dev" :user_code "AB-12" :verification_uri "https://github.com/login/device"
                      :interval 5 :expires_in 900}]]
               "https://github.com/login/oauth/access_token"
               [[200 {:error "authorization_pending"}] [200 {:error "slow_down" :interval 10}]
                [200 {:access_token "gho_1"}]]
               "https://api.github.com/copilot_internal/v2/token" [[200 {:token copilot-token :expires_at 2000000000}]]}))
  (def waits @[])
  (def u (ui :prompts [""]))
  # Enabling posts to every Copilot model; the transport answers them all.
  (def policy @[])
  (defn send-all [req]
    (if (string/has-suffix? "/policy" (req :url))
      (do (array/push policy (req :url)) {:status 200 :body "{}"})
      (send req)))
  (def c (let [c (clock waits)] (copilot/login u :send send-all :sleep (c :sleep) :now (c :now))))
  (is= {:access copilot-token :refresh "gho_1" :expires (- 2000000000000 300000)} c)
  (is= [@[6000 6000 14000] ["https://github.com/login/device" "Enter code: AB-12"]]
       [waits (first (filter indexed? (u :shown)))])
  (is= @{"client_id" copilot/client-id "device_code" "dev" "grant_type" "urn:ietf:params:oauth:grant-type:device_code"}
       ((seen 1) 1))
  (is= "Bearer gho_1" (get-in seen [4 2 "Authorization"]))
  (is= (length (distinct (map |($ :id) (filter |(= ($ :provider) :github-copilot) models/catalog)))) (length policy))
  (is (string/has-prefix? "https://api.individual.githubcopilot.com/models/" (first policy))))

(deftest copilot-device-flow-failures
  (defn flow [answers &opt prompt]
    (def [send] (scripted {"https://github.com/login/device/code"
                           [[200 {:device_code "d" :user_code "U" :verification_uri "https://x" :interval 1 :expires_in 3}]]
                           "https://github.com/login/oauth/access_token" answers}))
    (let [c (clock)] (copilot/login (ui :prompts [(or prompt "")]) :send send :sleep (c :sleep) :now (c :now))))
  (throws (flow [[200 {:error "access_denied" :error_description "denied by user"}]])
          "Device flow failed: access_denied: denied by user")
  (throws (flow [[200 {:error "authorization_pending"}]]) "Device flow timed out")
  (throws (flow [[200 {:error "slow_down"}]]) "Device flow timed out after one or more slow_down responses")
  (throws (flow [[401 "nope"]]) "401 Unauthorized: nope")
  (throws (flow [] "not a domain") "Invalid GitHub Enterprise URL/domain"))

# ------------------------------------------------------------------
# xAI

(def xai-device
  {:device_code "dev" :user_code "ABCD-1234" :verification_uri "https://accounts.x.ai/device" :interval 5 :expires_in 600})

(deftest xai-the-device-flow-polls-until-granted
  (def [send seen]
    (scripted {xai/device-code-url [[200 xai-device]]
               xai/token-url [[400 {:error "authorization_pending"}] [400 {:error "slow_down"}]
                              [200 {:access_token "xa" :refresh_token "xr" :expires_in 3600}]]}))
  (def waits @[])
  (def u (ui))
  (def before (now-ms))
  (def c (let [c (clock waits)] (xai/login u :send send :sleep (c :sleep) :now (c :now))))
  (is= {:access "xa" :refresh "xr"} (without-expires c))
  (is (<= (+ before 3300000) (c :expires) (+ (now-ms) 3300000)))
  (is= [@[5000 5000 10000] @[["https://accounts.x.ai/device" "Enter code: ABCD-1234"]]
        @{"client_id" xai/client-id "scope" "openid profile email offline_access grok-cli:access api:access" "referrer" "pi"}]
       [waits (u :shown) ((first seen) 1)]))

(deftest xai-device-responses-are-checked
  (defn flow [device &opt answers]
    (def [send] (scripted {xai/device-code-url [[200 device]] xai/token-url (or answers [[400 {:error "authorization_pending"}]])}))
    (let [c (clock)] (xai/login (ui) :send send :sleep (c :sleep) :now (c :now))))
  (throws (flow (merge xai-device {:verification_uri "http://accounts.x.ai/device"})) "Untrusted verification URI")
  (throws (flow (merge xai-device {:verification_uri "https://user:pw@accounts.x.ai/device"})) "Untrusted verification URI")
  (throws (flow (merge xai-device {:user_code "AB CD"})) "Invalid xAI OAuth response field: user_code")
  (throws (flow (merge xai-device {:expires_in 0})) "Invalid xAI OAuth response field: expires_in")
  (throws (flow xai-device) "xAI device code expired; sign in again")
  (throws (flow xai-device [[400 {:error "access_denied"}]]) "xAI device authorization was denied")
  (throws (flow xai-device [[400 {:error "invalid_grant"}]])
          "xAI OAuth device token polling failed (HTTP 400): authorization expired or revoked; sign in again")
  (is= "https://accounts.x.ai/" (xai/verification-uri "https://Accounts.x.ai")))

(deftest xai-the-device-deadline-counts-wall-time-and-a-cancel-ends-the-wait
  # Each poll takes 400 s of wall time while the waits take none: the
  # 600 s code expires after two polls, not after 600 s of waits.
  (var t 0)
  (def [send seen] (scripted {xai/device-code-url [[200 xai-device]]
                              xai/token-url [[400 {:error "authorization_pending"}]]}))
  (throws (xai/login (ui) :send (fn [req] (+= t 400000) (send req)) :sleep (fn [_]) :now (fn [] t))
          "xAI device code expired; sign in again")
  (is= 3 (length seen))
  # The default wait (5 s here) ends as soon as the user cancels.
  (def [send] (scripted {xai/device-code-url [[200 xai-device]]}))
  (var cancelled false)
  (def u (merge (ui) {:on-auth (fn [_ _] (ev/go (fn [] (set cancelled true)))) :cancelled? (fn [] cancelled)}))
  (def started (os/clock :monotonic))
  (throws (xai/login u :send send) "Login cancelled")
  (is (< (- (os/clock :monotonic) started) 1)))

(deftest xai-the-refresh-keeps-the-old-token-and-names-transport-failures
  (defn refresh-with [answer] (xai/refresh "old" :send ((scripted {xai/token-url [answer]}) 0)))
  (is= {:access "a2" :refresh "old"} (without-expires (refresh-with [200 {:access_token "a2" :expires_in 600}])))
  (throws (refresh-with [200 {:access_token "a2" :refresh_token " "}]) "Invalid xAI OAuth response field: refresh_token")
  (throws (refresh-with [:fail "the request timed out"]) "xAI OAuth request timed out. Try signing in again.")
  (throws (refresh-with [:fail "connection refused"]) "xAI OAuth request failed. Check your connection and try again.")
  (throws (refresh-with [502 "<html>"]) "xAI OAuth returned invalid JSON (HTTP 502)"))

# ------------------------------------------------------------------
# Stored credentials

(deftest a-subscription-login-stores-its-credential
  (def path (fresh-path))
  (def [send] (scripted {codex/token-url [[200 {:access_token codex-access :refresh_token "r1" :expires_in 3600}]]}))
  (auth/login-subscription path "openai-codex" (ui :paste "code") :send send)
  (is= {"type" "oauth" "access" codex-access "refresh" "r1" "accountId" "acct-1"}
       (table/to-struct (put (merge ((auth/load path) "openai-codex")) "expires" nil))))

(deftest a-copilot-sign-in-refreshes-with-its-enterprise-domain-and-routes-to-its-host
  (def path (fresh-path))
  (auth/set-credential path "github-copilot" {"type" "oauth" "access" "old" "refresh" "gho" "expires" 0
                                              "enterpriseUrl" "company.ghe.com"})
  (def scope (types/make-scope :cwd "/tmp" :env {}))
  (defn refresh [provider token env credential]
    (copilot/refresh token (credential "enterpriseUrl")
                     :send ((scripted {"https://api.company.ghe.com/copilot_internal/v2/token"
                                       [[200 {:token "tid=2;proxy-ep=proxy.enterprise.githubcopilot.com" :expires_at 2000000000}]]}) 0)))
  (is= {:key "tid=2;proxy-ep=proxy.enterprise.githubcopilot.com" :type "oauth"}
       (auth/api-key scope path :github-copilot :refresh refresh))
  (is= "company.ghe.com" (((auth/load path) "github-copilot") "enterpriseUrl"))
  (def model (find |(= ($ :provider) :github-copilot) models/catalog))
  (is= "https://api.enterprise.githubcopilot.com" ((auth/target scope path (string "github-copilot/" (model :id))) :base)))

(report)
