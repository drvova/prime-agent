# OAuth for MCP servers: discovery (RFC 9728 protected-resource metadata,
# then the origin-level authorization server; RFC 8414 and OIDC metadata),
# dynamic client registration, the PKCE login against a local callback
# server, and the refresh that keeps every binding the login made.
#
# Every request goes through `open` (fn [method url opts] -> the response of
# std/http's `open`), the seam a test serves from a fixture server. URLs the
# flow reads or sends to must be absolute HTTPS without credentials or a
# fragment. A login's credential, stored under `mcp:<server>` in auth.json,
# has the Rust release's shape: {"type": "oauth", "access", "refresh",
# "expires", "endpoint", "tokenEndpoint", "clientId", "resource", "issuer",
# "audienceMode"}; it is bound to the endpoint it was issued for.

(import ./std/http :as http)
(import ./std/json :as json)
(use ./std/deadline)
(import ./ai/oauth :as oauth)

(def token-expiry-buffer-ms "Taken off a token's lifetime, so it never expires mid-request." (* 5 60 1000))
(def callback-port-base 53700)
(def callback-port-count 10)
(def callback-path "/callback")
(def login-timeout "Seconds a login waits for the browser's redirect." 300)
(def request-timeout "Seconds one OAuth request may take." 30)

# ------------------------------------------------------------------
# URLs

(def- url-grammar
  (peg/compile
    ~{:scheme (<- (* (range "az" "AZ") (any (+ (range "az" "AZ" "09") (set "+-.")))))
      :authority (<- (any (if-not (set "/?#") 1)))
      :path (<- (any (if-not (set "?#") 1)))
      :query (+ (* "?" (<- (any (if-not "#" 1)))) (constant nil))
      :fragment (+ (* "#" (<- (any 1))) (constant nil))
      :main (* :scheme "://" :authority :path :query :fragment -1)}))

(defn parse-url
  ```An absolute URL as {:scheme :userinfo :host :port :path :query :fragment
  :origin}, or nil. The path is "/" when empty; :port only when written and
  not the scheme's default.```
  [text]
  (when-let [[scheme authority path query fragment] (and (string? text) (peg/match url-grammar text))]
    (def scheme (string/ascii-lower scheme))
    (def at (last (string/find-all "@" authority)))
    (def userinfo (when at (string/slice authority 0 at)))
    (def hostport (if at (string/slice authority (inc at)) authority))
    (def colon (string/find ":" hostport))
    (def host (string/ascii-lower (if colon (string/slice hostport 0 colon) hostport)))
    (def port (when colon (scan-number (string/slice hostport (inc colon)))))
    (def port (unless (or (nil? port) (and (= scheme "https") (= port 443)) (and (= scheme "http") (= port 80))) port))
    (unless (empty? host)
      {:scheme scheme :userinfo userinfo :host host :port port :path (if (empty? path) "/" path)
       :query query :fragment fragment
       :origin (string scheme "://" host (if port (string ":" port) ""))})))

(defn validated-https-url
  "`value` parsed, when it is an absolute HTTPS URL without credentials or a fragment; else an error naming it."
  [value name]
  (def u (parse-url value))
  (unless u (errorf "%s must be an absolute HTTPS URL" name))
  (when (or (not= (u :scheme) "https") (u :userinfo) (u :fragment))
    (errorf "%s must be an absolute HTTPS URL without credentials or a fragment" name))
  u)

(defn canonical-resource
  "A URL as a resource indicator: its origin, then its path and query unless they are bare."
  [u]
  (if (and (= (u :path) "/") (nil? (u :query)))
    (u :origin)
    (string (u :origin) (u :path) (if (u :query) (string "?" (u :query)) ""))))

(defn- form-encode [params]
  (string/join (map (fn [[k v]] (string (oauth/url-encode k) "=" (oauth/url-encode v))) params) "&"))

# ------------------------------------------------------------------
# Requests

(defn fetch
  "One request through `open`, read whole: {:status :headers :body}."
  [open method url &opt headers body]
  (def r (within request-timeout
                 (fn []
                   (def res (open method url {:headers (or headers {}) :body body}))
                   (defer ((res :close))
                     {:status (res :status) :headers (res :headers) :body (string (http/read-all (res :next-chunk)))}))))
  (when (= r :timed-out) (errorf "%s %s did not answer within %d s" method url request-timeout))
  r)

(defn- json-metadata [r url]
  (unless (= (r :status) 200) (errorf "GET %s failed: %d" url (r :status)))
  (def kind (string/ascii-lower (string/trim (first (string/split ";" (get-in r [:headers "content-type"] ""))))))
  (unless (= kind "application/json") (errorf "GET %s did not return application/json" url))
  (try (json/decode (r :body) :string) ([_] (errorf "GET %s did not return application/json" url))))

(defn- strings-of [v] (when (indexed? v) (tuple/slice (filter string? v))))

# ------------------------------------------------------------------
# Discovery

(defn- authorization-server-metadata [v issuer exact]
  (unless (dictionary? v) (errorf "Authorization server metadata for %s is invalid" issuer))
  (def meta-issuer (get v "issuer"))
  (unless (string? meta-issuer) (errorf "Authorization server metadata for %s is missing its issuer" issuer))
  (if exact
    # One trailing slash is the only tolerated difference.
    (unless (= (string/trimr meta-issuer "/") (string/trimr issuer "/"))
      (errorf "Authorization server metadata issuer does not exactly match %s" issuer))
    (let [advertised (validated-https-url meta-issuer "Authorization server metadata issuer")
          expected (validated-https-url issuer "Authorization server issuer")]
      (when (or (not= (advertised :origin) (expected :origin)) (advertised :query))
        (errorf "Origin authorization server metadata issuer must stay on %s" (expected :origin)))))
  (def authorize (get v "authorization_endpoint"))
  (def token (get v "token_endpoint"))
  (unless (and (string? authorize) (string? token))
    (errorf "Authorization server metadata for %s is missing required endpoints" issuer))
  (validated-https-url authorize "Authorization endpoint")
  (validated-https-url token "Token endpoint")
  (def register (get v "registration_endpoint"))
  (when register (validated-https-url (if (string? register) register "") "Registration endpoint"))
  {:issuer meta-issuer :authorization-endpoint authorize :token-endpoint token
   :registration-endpoint register :scopes (strings-of (get v "scopes_supported"))})

(defn- discover-authorization-server [open issuer exact]
  (def u (validated-https-url issuer "Authorization server issuer"))
  (when (u :query) (error "Authorization server issuer must not contain a query string"))
  (def path (if (= (u :path) "/") "" (string/trimr (u :path) "/")))
  (def candidates [(string (u :origin) "/.well-known/oauth-authorization-server" path)
                   (string (u :origin) path "/.well-known/openid-configuration")])
  (var last-error nil)
  (var found nil)
  (each candidate candidates
    (unless found
      (def [ok r] (protect (fetch open "GET" candidate)))
      (cond
        (not ok) (set last-error (string r))
        (= (r :status) 404) nil
        (let [[ok meta] (protect (authorization-server-metadata (json-metadata r candidate) issuer exact))]
          (if ok (set found meta) (set last-error (string meta)))))))
  (or found
      (errorf "Could not discover OAuth metadata for %s. Tried %s. Last error: %s"
              issuer (string/join candidates ", ") (or last-error ""))))

(defn- audience-mode [endpoint declared]
  (def r (validated-https-url declared "Protected-resource resource"))
  (def same-origin (= (r :origin) (endpoint :origin)))
  (cond
    (and same-origin (= (r :path) (endpoint :path)) (= (r :query) (endpoint :query))) "exact"
    (and same-origin (= (r :path) "/") (nil? (r :query))) "origin"
    (errorf "Protected-resource metadata resource does not match the configured endpoint %s or its origin"
            (canonical-resource endpoint))))

(defn- resource-metadata [v endpoint]
  (def declared (when (dictionary? v) (get v "resource")))
  (unless (string? declared) (error "Protected-resource metadata is invalid"))
  (def servers (get v "authorization_servers"))
  (when (or (not (indexed? servers)) (empty? servers))
    (error "Protected-resource metadata has no authorization_servers"))
  (each s servers
    (unless (string? s) (error "Protected-resource metadata has an invalid authorization server"))
    (validated-https-url s "Authorization server issuer"))
  (audience-mode endpoint declared)
  {:resource declared :authorization-servers (tuple/slice servers) :scopes (strings-of (get v "scopes_supported"))})

(defn- header-resource-metadata [value]
  # A `resource_metadata="..."` parameter of a WWW-Authenticate header.
  (when value
    (def lower (string/ascii-lower value))
    (var found nil)
    (each at (string/find-all "resource_metadata" lower)
      (when (and (nil? found) (or (zero? at) (index-of (lower (dec at)) (string/bytes ", \t"))))
        (when-let [m (peg/match ~(* (any (set " \t")) "=" (any (set " \t")) "\""
                                    (% (any (+ (* "\\" (<- 1)) (<- (if-not "\"" 1))))) "\"")
                                value (+ at (length "resource_metadata")))]
          (set found (first m)))))
    found))

(defn discover
  ```The OAuth setup of the MCP endpoint `url`: {:metadata (the authorization
  server's) :protected (its protected-resource metadata, or nil) :resource
  :issuer :audience-mode}, the last three nil without protected-resource
  metadata.```
  [open url]
  (def endpoint (validated-https-url url "MCP endpoint"))
  # The probe carries no Authorization header: it never leaks a token, and a
  # failing probe is not an error.
  (def probe (protect (fetch open "GET" url)))
  (def pointer (when (probe 0) (header-resource-metadata (get-in probe [1 :headers "www-authenticate"]))))
  (def candidate (if pointer
                   (do (validated-https-url pointer "resource_metadata") pointer)
                   (string (endpoint :origin) "/.well-known/oauth-protected-resource"
                           (if (= (endpoint :path) "/") "" (endpoint :path))
                           (if (endpoint :query) (string "?" (endpoint :query)) ""))))
  (def r (fetch open "GET" candidate))
  (if (and (= (r :status) 404) (nil? pointer))
    {:metadata (discover-authorization-server open (endpoint :origin) false)}
    (let [prm (resource-metadata (json-metadata r candidate) endpoint)
          issuer (first (prm :authorization-servers))]
      {:metadata (discover-authorization-server open issuer true)
       :protected prm :resource (prm :resource) :issuer issuer
       :audience-mode (audience-mode endpoint (prm :resource))})))

(defn- redirect-uris [callback-port]
  (map |(string "http://localhost:" $ callback-path)
       (if callback-port [callback-port] (range callback-port-base (+ callback-port-base callback-port-count)))))

(defn register-client
  "Register a public client by dynamic registration; its client id."
  [open endpoint label scope callback-port]
  (validated-https-url endpoint "Registration endpoint")
  (def body (merge {:client_name (string "Prime Agent (" label ")")
                    :redirect_uris (redirect-uris callback-port)
                    :grant_types ["authorization_code" "refresh_token"]
                    :response_types ["code"] :token_endpoint_auth_method "none"}
                   (if (empty? (or scope "")) {} {:scope scope})))
  (def r (fetch open "POST" endpoint {"Content-Type" "application/json"} (json/encode body)))
  (unless (<= 200 (r :status) 299) (errorf "POST %s failed: %d" endpoint (r :status)))
  (def v (try (json/decode (r :body) :string) ([_] (errorf "POST %s returned invalid JSON" endpoint))))
  (def id (when (dictionary? v) (get v "client_id")))
  (unless (and (string? id) (not (empty? id)))
    (errorf "Dynamic client registration at %s returned no client_id" endpoint))
  id)

(defn exchange-token
  "POST a form to the token endpoint; {:access :refresh :expires-in} (the last two may be nil)."
  [open endpoint params]
  (validated-https-url endpoint "Token endpoint")
  (def r (fetch open "POST" endpoint {"Content-Type" "application/x-www-form-urlencoded"} (form-encode params)))
  (unless (<= 200 (r :status) 299) (errorf "Token request to %s failed: %d" endpoint (r :status)))
  (def v (try (json/decode (r :body) :string) ([_] (errorf "Token request to %s returned invalid JSON" endpoint))))
  (def access (when (dictionary? v) (get v "access_token")))
  (unless (and (string? access) (not (empty? access)))
    (errorf "Token request to %s returned no access_token" endpoint))
  (def refresh (get v "refresh_token"))
  (unless (or (nil? refresh) (string? refresh))
    (errorf "Token request to %s returned an invalid refresh_token" endpoint))
  (def expires-in (get v "expires_in"))
  (unless (or (nil? expires-in) (int? expires-in))
    (errorf "Token request to %s returned an invalid expires_in" endpoint))
  {:access access :refresh refresh :expires-in expires-in})

(defn- credential [token token-endpoint client-id endpoint binding previous-refresh]
  (def c @{"type" "oauth" "access" (token :access)
           "expires" (- (+ (math/floor (* 1000 (os/time))) (* 1000 (or (token :expires-in) 3600)))
                        token-expiry-buffer-ms)
           "endpoint" endpoint "tokenEndpoint" token-endpoint})
  (when-let [r (or (token :refresh) previous-refresh)] (put c "refresh" r))
  (unless (empty? (or client-id "")) (put c "clientId" client-id))
  (each [k v] [["resource" (binding :resource)] ["issuer" (binding :issuer)] ["audienceMode" (binding :audience-mode)]]
    (when v (put c k v)))
  c)

# ------------------------------------------------------------------
# Login and refresh

(defn- callback-server [label callback-port state]
  (var last-error nil)
  (var server nil)
  (each port (if callback-port [callback-port] (range callback-port-base (+ callback-port-base callback-port-count)))
    (unless server
      (def [ok s] (protect (oauth/callback-server "127.0.0.1" port callback-path state label)))
      (if ok (set server s) (set last-error s))))
  (or server (errorf "No OAuth callback port is free for %s: %s" label last-error)))

(defn login
  ```Run one interactive login and return the credential to store under
  `mcp:<server>`. `config`: {:server :label :url :client-id :callback-port
  :client-secret :scopes}; `ui`: {:progress (fn [message]) :auth (fn [url])
  :manual channel}, where :auth shows the authorization URL to the user and
  the wait ends with their browser's redirect to the local callback or, when
  the browser is on another machine, the redirect URL (or the code) they
  paste, which arrives on :manual; nil there cancels the login.```
  [open config ui]
  (when (= (config :callback-port) 0) (error "OAuth callbackPort must be between 1 and 65535"))
  (def d (discover open (config :url)))
  (def meta (d :metadata))
  ((ui :progress) (string "Discovered " (or (d :issuer) (meta :issuer))))
  (def scope (or (config :scopes) (when-let [s (get-in d [:protected :scopes])] (string/join s " ")) ""))
  (def client-id
    (or (config :client-id)
        (let [endpoint (or (meta :registration-endpoint)
                           (errorf "%s does not support dynamic client registration and no clientId was configured. Set a pre-registered client id for this server."
                                   (config :label)))]
          ((ui :progress) "Registering OAuth client…")
          (register-client open endpoint (config :label) scope (config :callback-port)))))
  (def {:verifier verifier :challenge challenge} (oauth/pkce))
  (def state (oauth/base64url (os/cryptorand 32)))
  (def callback (callback-server (config :label) (config :callback-port) state))
  (defer ((callback :close))
    (def redirect-uri (string "http://localhost:" (callback :port) callback-path))
    (def params @[["client_id" client-id] ["response_type" "code"] ["redirect_uri" redirect-uri]
                  ["code_challenge" challenge] ["code_challenge_method" "S256"] ["state" state]])
    (unless (empty? scope) (array/push params ["scope" scope]))
    (when (d :resource) (array/push params ["resource" (d :resource)]))
    # Google issues a refresh token only for offline access, and again only on consent.
    (when (= (meta :issuer) "https://accounts.google.com")
      (array/push params ["access_type" "offline"] ["prompt" "consent"]))
    (def authorize (meta :authorization-endpoint))
    ((ui :auth) (string authorize (if (string/find "?" authorize) "&" "?") (form-encode params)))
    (def sources (filter identity [(callback :result) (ui :manual)]))
    (def picked (within login-timeout |(ev/select ;sources)))
    (when (= picked :timed-out) (error "Missing authorization code"))
    (def [kind ch answer] picked)
    (def result
      (cond
        (= ch (callback :result)) answer
        (or (= kind :close) (nil? answer)) (error "Login cancelled")
        # A paste without its state is the code alone.
        (let [parsed (oauth/parse-authorization-input answer)]
          (unless (parsed :code) (error "Missing authorization code"))
          {:code (parsed :code) :state (or (parsed :state) state)})))
    (unless (= (result :state) state) (error "OAuth state mismatch"))
    ((ui :progress) "Exchanging authorization code for tokens…")
    (def token-params @[["grant_type" "authorization_code"] ["code" (result :code)]
                        ["redirect_uri" redirect-uri] ["client_id" client-id] ["code_verifier" verifier]])
    (when-let [secret (config :client-secret)] (array/push token-params ["client_secret" secret]))
    (when (d :resource) (array/push token-params ["resource" (d :resource)]))
    (credential (exchange-token open (meta :token-endpoint) token-params)
                (meta :token-endpoint) client-id (config :url) d nil)))

(defn refresh
  ```Refresh a stored credential (a table of auth.json's string keys). Every
  binding the login established must still hold: the endpoint, the
  resource audience (an "exact" grant pins the canonical endpoint, an
  "origin" grant its origin), the issuer and the token endpoint; anything
  drifted needs a fresh login, and so does a credential without a refresh
  token.```
  [open config stored]
  (def server (config :server))
  (def label (config :label))
  (unless (= (get stored "type") "oauth")
    (errorf "Stored credentials for %s are not OAuth; re-run /mcp login %s" label server))
  (unless (= (get stored "endpoint") (config :url))
    (errorf "Stored OAuth credentials are not bound to %s; re-run /mcp login %s" (config :url) server))
  (def endpoint (validated-https-url (config :url) "MCP endpoint"))
  (def resource (get stored "resource"))
  (def issuer (get stored "issuer"))
  (def mode (get stored "audienceMode"))
  (when resource
    (def stored-audience (canonical-resource (validated-https-url resource "Stored resource audience")))
    (def allowed (if (= mode "origin") (endpoint :origin) (canonical-resource endpoint)))
    (unless (= stored-audience allowed)
      (errorf "Stored OAuth credentials are not bound to %s; re-run /mcp login %s" allowed server)))
  (unless (= (nil? resource) (nil? issuer))
    (errorf "Stored OAuth credentials for %s have incomplete resource binding; re-run /mcp login %s" label server))
  (when (and resource mode (not (index-of mode ["exact" "origin"])))
    (errorf "Stored OAuth credentials for %s have an unknown audience mode; re-run /mcp login %s" label server))
  (when issuer (validated-https-url issuer "Stored authorization server issuer"))
  (def refresh-token (get stored "refresh"))
  (when (empty? (or refresh-token ""))
    (errorf "No refresh token stored for %s; re-run /mcp login %s" label server))
  (def d (discover open (config :url)))
  (unless (= (nil? resource) (nil? (d :resource)))
    (errorf "OAuth discovery mode changed for %s; re-run /mcp login %s" (config :url) server))
  (when resource
    (when (or (not= resource (d :resource)) (not= issuer (d :issuer)))
      (errorf "Stored OAuth credentials do not match current protected-resource metadata for %s" (config :url)))
    # Credentials from before audience modes were only issued under exact matching.
    (if (nil? mode)
      (unless (= (d :audience-mode) "exact")
        (errorf "Stored OAuth credentials for %s predate origin-level resource audiences and may not be refreshed against them; re-run /mcp login %s"
                label server))
      (unless (= (d :audience-mode) mode)
        (errorf "Stored OAuth credentials do not match current resource audience for %s; re-run /mcp login %s"
                (config :url) server))))
  (def stored-endpoint (get stored "tokenEndpoint"))
  (when (and stored-endpoint (not= stored-endpoint (get-in d [:metadata :token-endpoint])))
    (errorf "Stored OAuth token endpoint does not match current authorization-server metadata for %s" (config :url)))
  (def token-endpoint (or stored-endpoint (get-in d [:metadata :token-endpoint])))
  (def client-id (or (get stored "clientId") (config :client-id) ""))
  (def params @[["grant_type" "refresh_token"] ["refresh_token" refresh-token]])
  (unless (empty? client-id) (array/push params ["client_id" client-id]))
  (when-let [secret (config :client-secret)] (array/push params ["client_secret" secret]))
  (when resource (array/push params ["resource" resource]))
  (credential (exchange-token open token-endpoint params) token-endpoint client-id (config :url)
              {:resource resource :issuer issuer :audience-mode mode} refresh-token))
