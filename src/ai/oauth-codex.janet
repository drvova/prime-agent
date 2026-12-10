# The ChatGPT (Codex) subscription sign-in (pa-ai oauth/openai_codex.rs):
# PKCE in the browser with the redirect to localhost:1455, the paste
# fallback, a form-encoded token exchange at auth.openai.com, and the
# refresh. The access token is a JWT whose claims carry the ChatGPT
# account id the Codex requests send (providers/openai-codex.janet).
#
# `originator: "pi"` is a wire identifier the endpoint knows the client
# by, not branding.

(import ./oauth :as oauth)
(import ./providers/openai-codex :as codex)
(import ../std/json :as json)

(def client-id "app_EMoamEEZ73f0CkXaXp7hrann")
(def authorize-url "https://auth.openai.com/oauth/authorize")
(def token-url "https://auth.openai.com/oauth/token")
(def redirect-uri "http://localhost:1455/auth/callback")
(def- callback-port 1455)
(def- scope "openid profile email offline_access")
(def originator "pi")
(def- exchange-timeout 30)
(def- refresh-timeout 8)
(def- auth-instructions "A browser window should open. Complete login to finish.")
(def- prompt-message "Paste the authorization code (or full redirect URL):")

(defn authorization-url
  "The browser URL that starts a ChatGPT sign-in for a PKCE challenge and state."
  [challenge state]
  (string authorize-url "?"
          (oauth/form-encode [["response_type" "code"] ["client_id" client-id] ["redirect_uri" redirect-uri]
                              ["scope" scope] ["code_challenge" challenge] ["code_challenge_method" "S256"]
                              ["state" state] ["id_token_add_organizations" "true"]
                              ["codex_cli_simplified_flow" "true"] ["originator" originator]])))

(defn- token-post
  # One token request; errors name the step and never the token.
  [send params label timeout env]
  (def [ok r] (protect (send {:method "POST" :url token-url :timeout timeout :env env
                              :headers {"Content-Type" "application/x-www-form-urlencoded"}
                              :body (oauth/form-encode params)})))
  (unless ok (errorf "OpenAI Codex token %s error: %s" label r))
  (unless (and (>= (r :status) 200) (< (r :status) 300))
    (errorf "OpenAI Codex token %s failed (%d): %s" label (r :status)
            (if (empty? (r :body)) (string "HTTP " (r :status)) (r :body))))
  (def d (try (json/decode (r :body)) ([_] (errorf "OpenAI Codex token %s response is not valid JSON" label))))
  (defn text [k]
    (def v (when (dictionary? d) (d k)))
    (if (and (string? v) (not (empty? v))) v (errorf "OpenAI Codex token %s response missing field: %s" label k)))
  (def access (text :access_token))
  (def refresh (text :refresh_token))
  (def expires-in (when (dictionary? d) (d :expires_in)))
  (unless (number? expires-in) (errorf "OpenAI Codex token %s response missing field: expires_in" label))
  (def account (try (codex/account-id access) ([_] (error "Failed to extract accountId from token"))))
  {:access access :refresh refresh :account-id account
   :expires (+ (math/floor (* 1000 (os/time))) (math/floor (* 1000 expires-in)))})

(defn refresh
  "Fresh Codex credentials {:access :refresh :expires :account-id} for a refresh token."
  [refresh-token &named send env]
  (token-post (or send oauth/send)
              [["grant_type" "refresh_token"] ["refresh_token" refresh-token] ["client_id" client-id]]
              "refresh" refresh-timeout env))

(defn- parse-paste [input state]
  (def parsed (oauth/parse-authorization-input input))
  (when (and (parsed :state) (not= (parsed :state) state)) (error "State mismatch"))
  (parsed :code))

(defn login
  ```Sign in to a ChatGPT subscription: listen for the browser's redirect on
  `port` (default 1455; false for none, as when it is taken), show the
  authorization URL, and take the code from the redirect or the user's
  paste, whichever comes first; a paste without a code falls back to the
  prompt. Returns {:access :refresh :expires :account-id}.```
  [ui &named send env port]
  (oauth/check-cancelled ui)
  (def p (oauth/pkce))
  (def state (string/join (map |(string/format "%02x" $) (os/cryptorand 16))))
  (def server (unless (= port false)
                (let [[ok s] (protect (oauth/callback-server "127.0.0.1" (if (nil? port) callback-port port)
                                                             "/auth/callback" state "OpenAI"))]
                  (when ok s))))
  (defer (when server ((server :close)))
    ((ui :on-auth) (authorization-url (p :challenge) state) auth-instructions)
    (def sources (filter identity [(when server (server :result)) (ui :manual)]))
    (var code nil)
    (unless (empty? sources)
      (def [kind ch answer] (ev/select ;sources))
      (oauth/check-cancelled ui)
      (set code (cond
                  (and server (= ch (server :result))) (answer :code)
                  (or (= kind :close) (nil? answer)) (error oauth/login-cancelled)
                  (parse-paste answer state))))
    (unless code
      (def answer ((ui :prompt) prompt-message))
      (oauth/check-cancelled ui)
      (unless answer (error oauth/login-cancelled))
      (set code (or (parse-paste answer state) (error "Missing authorization code"))))
    (when-let [progress (ui :on-progress)] (progress "Exchanging authorization code for tokens..."))
    (token-post (or send oauth/send)
                [["grant_type" "authorization_code"] ["client_id" client-id] ["code" code]
                 ["code_verifier" (p :verifier)] ["redirect_uri" redirect-uri]]
                "exchange" exchange-timeout env)))
