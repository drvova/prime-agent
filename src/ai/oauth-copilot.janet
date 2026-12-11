# The GitHub Copilot sign-in (pa-ai oauth/github_copilot.rs): GitHub's
# device flow (github.com or an Enterprise domain), the exchange of the
# GitHub token for a Copilot token, and the refresh that repeats that
# exchange. The stored credential keeps the GitHub token as its refresh
# token and the Enterprise domain as `enterpriseUrl`; a Copilot token names
# the API host its requests go to (`base-url`).

(import ./oauth :as oauth)
(import ./models :as models)
(import ../std/json :as json)

(def client-id "Iv1.b507a08c87ecfe98")
(def client-headers
  "The headers Copilot's endpoints expect of an editor client."
  {"User-Agent" "GitHubCopilotChat/0.48.1" "Editor-Version" "vscode/1.136.1"
   "Editor-Plugin-Version" "copilot-chat/0.48.1" "Copilot-Integration-Id" "vscode-chat"})
(def- initial-multiplier 1.2)
(def- slow-down-multiplier 1.4)
(def- request-timeout 30)
(def- refresh-timeout 8)
(def- expiry-skew-ms (* 5 60 1000))

(def- status-texts {400 "Bad Request" 401 "Unauthorized" 403 "Forbidden" 404 "Not Found" 408 "Request Timeout"
                    429 "Too Many Requests" 500 "Internal Server Error" 502 "Bad Gateway"
                    503 "Service Unavailable" 504 "Gateway Timeout"})

(defn normalize-domain
  "The host an Enterprise URL or domain names, or nil (blank or unparseable)."
  [input]
  (def trimmed (string/trim input))
  (unless (empty? trimmed)
    (def rest (if-let [i (string/find "://" trimmed)] (string/slice trimmed (+ i 3)) trimmed))
    (def authority (first (peg/match ~(<- (any (if-not (set "/?#") 1))) rest)))
    (def host (string/ascii-lower (let [h (last (string/split "@" authority))]
                                    (if-let [c (string/find ":" h)] (string/slice h 0 c) h))))
    (when (and (not (empty? host)) (peg/match ~(* (some (+ (range "az" "09") (set "-."))) -1) host))
      host)))

(defn base-url
  ```The Copilot API base a token's `proxy-ep` names (proxy.X becomes
  api.X), else the Enterprise domain's, else the individual plan's.```
  [token enterprise-domain]
  (def from-token
    (when-let [i (and token (string/find "proxy-ep=" token))]
      (def host (first (string/split ";" (string/slice token (+ i 9)))))
      (unless (empty? host)
        (string "https://" (if (string/has-prefix? "proxy." host) (string "api." (string/slice host 6)) host)))))
  (or from-token
      (when enterprise-domain (string "https://copilot-api." enterprise-domain))
      "https://api.individual.githubcopilot.com"))

(defn- failure [r] (string (r :status) " " (get status-texts (r :status) "") ": " (r :body)))

(defn- ok? [r] (and (>= (r :status) 200) (< (r :status) 300)))

(defn refresh
  ```Exchange a GitHub token for a Copilot token: {:access :refresh (the
  GitHub token) :expires :enterprise-url}.```
  [github-token enterprise-domain &named send env]
  (def r ((or send oauth/send)
           {:method "GET" :url (string "https://api." (or enterprise-domain "github.com") "/copilot_internal/v2/token")
            :headers (merge {"Accept" "application/json" "Authorization" (string "Bearer " github-token)} client-headers)
            :timeout refresh-timeout :env env}))
  (unless (ok? r) (error (failure r)))
  (def d (try (json/decode (r :body)) ([_] (error "Invalid Copilot token response"))))
  (def token (when (dictionary? d) (d :token)))
  (def expires-at (when (dictionary? d) (d :expires_at)))
  (unless (and (string? token) (not (empty? token)) (number? expires-at) (> expires-at 0))
    (error "Invalid Copilot token response fields"))
  {:access token :refresh github-token :enterprise-url enterprise-domain
   :expires (- (math/floor (* 1000 expires-at)) expiry-skew-ms)})

(defn- form-post [send url params env]
  (def r (send {:method "POST" :url url :timeout request-timeout :env env :body (oauth/form-encode params)
                :headers {"Accept" "application/json" "Content-Type" "application/x-www-form-urlencoded"
                          "User-Agent" (client-headers "User-Agent")}}))
  (unless (ok? r) (error (failure r)))
  (def d (try (json/decode (r :body)) ([_] (error "Invalid device code response"))))
  (if (dictionary? d) d {}))

(defn login
  ```Sign in to GitHub Copilot: ask for an Enterprise domain (blank for
  github.com), show the device code, poll until GitHub grants the token
  (`sleep` waits between polls, in milliseconds; a cancel ends the default
  wait at once) or the code expires on the `now` clock (milliseconds of wall
  time, default monotonic), exchange it for a Copilot token and enable the
  catalog's Copilot models. Returns the credentials `refresh` returns.```
  [ui &named send sleep env now]
  (def send (or send oauth/send))
  (def sleep (or sleep |(oauth/wait-ms ui $)))
  (def now (or now oauth/monotonic-ms))
  (oauth/check-cancelled ui)
  (def input ((ui :prompt) "GitHub Enterprise URL/domain (blank for github.com)"))
  (unless input (error oauth/login-cancelled))
  (oauth/check-cancelled ui)
  (def enterprise (normalize-domain input))
  (when (and (not (empty? (string/trim input))) (nil? enterprise)) (error "Invalid GitHub Enterprise URL/domain"))
  (def domain (or enterprise "github.com"))
  (def device (form-post send (string "https://" domain "/login/device/code")
                         [["client_id" client-id] ["scope" "read:user"]] env))
  (each k [:device_code :user_code :verification_uri]
    (unless (and (string? (device k)) (not (empty? (device k)))) (error "Invalid device code response fields")))
  (each k [:interval :expires_in]
    (unless (and (number? (device k)) (>= (device k) 0)) (error "Invalid device code response fields")))
  ((ui :on-auth) (device :verification_uri) (string "Enter code: " (device :user_code)))
  (def deadline (+ (now) (* 1000 (math/floor (device :expires_in)))))
  (var interval (max 1000 (* 1000 (math/floor (device :interval)))))
  (var multiplier initial-multiplier)
  (var slow-downs 0)
  (var github-token nil)
  (while (and (nil? github-token) (< (now) deadline))
    (oauth/check-cancelled ui)
    (sleep (min (math/ceil (* interval multiplier)) (- deadline (now))))
    (oauth/check-cancelled ui)
    (def d (form-post send (string "https://" domain "/login/oauth/access_token")
                      [["client_id" client-id] ["device_code" (device :device_code)]
                       ["grant_type" "urn:ietf:params:oauth:grant-type:device_code"]] env))
    (def token (d :access_token))
    (if (and (string? token) (not (empty? token)))
      (set github-token token)
      (case (d :error)
        "authorization_pending" nil
        "slow_down" (do (++ slow-downs)
                        (set interval (let [s (d :interval)]
                                        (if (and (number? s) (> s 0)) (math/floor (* 1000 s)) (max 1000 (+ interval 5000)))))
                        (set multiplier slow-down-multiplier))
        (errorf "Device flow failed: %s%s" (or (d :error) "")
                (let [desc (d :error_description)] (if (and (string? desc) (not (empty? desc))) (string ": " desc) ""))))))
  (unless github-token
    (error (if (pos? slow-downs)
             "Device flow timed out after one or more slow_down responses. This is often caused by clock drift in WSL or VM environments. Please sync or restart the VM clock and try again."
             "Device flow timed out")))
  (def credentials (refresh github-token enterprise :send send :env env))
  (when-let [progress (ui :on-progress)] (progress "Enabling models..."))
  # Enabling a model is best effort, as in the reference: a model the plan
  # does not offer answers an error and stays off.
  (def base (base-url (credentials :access) enterprise))
  (each id (distinct (map |($ :id) (filter |(= ($ :provider) :github-copilot) models/catalog)))
    (protect (send {:method "POST" :url (string base "/models/" id "/policy") :timeout request-timeout :env env
                    :body `{"state":"enabled"}`
                    :headers (merge {"Content-Type" "application/json" "Authorization" (string "Bearer " (credentials :access))
                                     "openai-intent" "chat-policy" "x-interaction-type" "chat-policy"}
                                    client-headers)})))
  credentials)
