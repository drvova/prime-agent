# Credentials: `<agent dir>/auth.json`, in the format the Rust release
# writes (so an existing install's sign-ins keep working), and the order a
# provider's key is resolved in.
#
# auth.json maps a provider id to one credential:
#   {"type": "api_key", "key": "sk-..." | "ENV_VAR_NAME" | "!command"}
#   {"type": "oauth", "access": "...", "refresh": "...", "expires": epoch-ms, ...}
#   {"type": "mcp_static_token", "bearer": "..."}
#   {"type": "token_exchange", "refresh": "...", "access": "...", "expires": epoch-ms}
# Unknown fields and entries are kept as they are on every write.

(import ./types :as types)
(import ./shell :as shell)
(import ./std/json :as json)
(import ./ai/models :as models)
(import ./ai/oauth :as oauth)
(import ./profiles :as profiles)
(import ./ai/oauth-codex :as oauth-codex)
(import ./ai/oauth-copilot :as oauth-copilot)
(import ./ai/oauth-xai :as oauth-xai)
(import ./ai/admission :as admission)
(import ./ai/descriptor_oauth :as descriptor)
(import ./ai/token_exchange :as token-exchange)

(defn auth-path "The credentials file of an agent dir." [agent-dir]
  (string agent-dir "/auth.json"))

(defn load
  ```Read the credentials file: a table of provider id (string) to credential.
  A missing file is empty; a malformed one is an error naming it.```
  [path]
  (def text (when (os/stat path) (slurp path)))
  (if (or (nil? text) (empty? (string/trim text)))
    @{}
    (let [d (try (json/decode text :string) ([err] (errorf "auth: %s is not valid JSON: %s" path err)))]
      (unless (dictionary? d) (errorf "auth: %s must hold a JSON object" path))
      (table ;(kvs d)))))

(def- lock-stale-after 10)

(defn- with-lock [path f]
  # A lock directory beside the file, as the Rust release takes it; a lock
  # older than ten seconds belongs to a writer that died and is taken over.
  (def lock (string path ".lock"))
  (var held false)
  (for attempt 0 100
    (when (try (do (os/mkdir lock) true) ([_] false))
      (set held (os/stat lock :modified))
      (break))
    (when-let [m (os/stat lock :modified)]
      (when (> (- (os/time) m) lock-stale-after) (try (os/rmdir lock) ([_] nil))))
    (ev/sleep 0.02))
  (unless held (errorf "auth: could not lock %s (held by another writer)" path))
  (defer (try (os/rmdir lock) ([_] nil))
    (f)))

(defn- write-private [path text]
  (def dir (string/slice path 0 (last (string/find-all "/" path))))
  (unless (os/stat dir) (os/mkdir dir) (os/chmod dir 8r700))
  (def tmp (string path ".tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
  (def f (file/open tmp :w))
  (os/chmod tmp 8r600)
  (file/write f text)
  (file/flush f)
  (file/close f)
  (os/rename tmp path))

(defn update-file
  ```Change the credentials file under its lock: (f data) receives the current
  table and returns the table to write. Returns what was written.```
  [path f]
  (with-lock path
    (fn []
      (def updated (f (load path)))
      (write-private path (json/encode-string updated))
      updated)))

(defn set-credential "Store `credential` for `provider` (a string id)." [path provider credential]
  (update-file path |(put $ provider credential)))

(defn remove-credential "Forget `provider`'s credential." [path provider]
  (update-file path |(put $ provider nil)))

(defn resolve-config-value
  ```A configured key value: `!command` runs the command (in the scope's
  directory and environment) and takes its trimmed output; a name the
  scope's environment sets is that variable's value; anything else is the
  literal key. nil when a command fails or prints nothing.```
  [scope value]
  (cond
    (string/has-prefix? "!" value)
    (let [r (shell/run scope (string/slice value 1) :timeout 30)
          out (string/trim (r :stdout))]
      (when (and (zero? (r :exit)) (not (empty? out))) out))
    (has-key? (scope :env) value) (let [v (types/scope-getenv scope value)] (unless (empty? v) v))
    value))

(defn- now-ms [] (math/floor (* 1000 (os/time))))

(defn default-refresh
  ```Refresh a subscription provider's tokens: (provider refresh-token env
  credential) -> {:access :refresh :expires}, plus :account-id (Codex) or
  :enterprise-url (Copilot, read from the stored credential's
  "enterpriseUrl").```
  [provider token env credential]
  (case provider
    "anthropic" (oauth/refresh-anthropic token :env env)
    "openai-codex" (oauth-codex/refresh token :env env)
    "github-copilot" (oauth-copilot/refresh token (credential "enterpriseUrl") :env env)
    "xai" (oauth-xai/refresh token :env env)
    (errorf "no token refresh for %s" provider)))

(defn- stored-oauth
  # The auth.json form of a flow's credentials.
  [c]
  (table/to-struct
    (merge @{"type" "oauth" "access" (c :access) "refresh" (c :refresh) "expires" (c :expires)}
           (if (c :account-id) {"accountId" (c :account-id)} {})
           (if (c :enterprise-url) {"enterpriseUrl" (c :enterprise-url)} {}))))

(defn- refresh-oauth [path scope provider credential refresh fallback]
  # A failed refresh falls back to the environment's key when there is one
  # (the Rust lookup's rule); without one the failure is the call's error.
  (def [ok fresh] (protect (refresh provider (credential "refresh") (scope :env) credential)))
  (cond
    ok
    # Written only while the stored credential is still the one refreshed, so a
    # sign-in or a peer's refresh that landed meanwhile is never overwritten.
    (let [written (update-file path
                               (fn [data]
                                 (def current (data provider))
                                 (if (and current (= (current "refresh") (credential "refresh")))
                                   (put data provider (merge current (stored-oauth fresh)))
                                   data)))]
      {:key (get-in written [provider "access"]) :type "oauth"})
    fallback fallback
    (errorf "Authentication failed for \"%s\": %s.\n\nSign in again: prime-agent login %s"
            provider fresh provider)))

# ------------------------------------------------------------------
# Named credentials (`auth::accounts`): `<agent dir>/auth-accounts.json`
# beside auth.json's default slots,
#   {"version": 1, "providers": {"<provider>": [
#     {"id": "c_<16 hex>", "label": "work", "addedAt": ms, "credential": {...}}]}}
# A session pinned to one resolves its provider through exactly that
# credential, never the default slot.

(def accounts-version "The accounts document version this build reads and writes." 1)

(defn accounts-path "The named-credential document of an agent dir." [agent-dir]
  (string agent-dir "/auth-accounts.json"))

(defn load-accounts
  ```Every provider's named credentials: a table of provider -> array of
  {"id" "label" "addedAt" "credential"} (string keys). A missing file is
  empty; raises for invalid JSON or a document a newer build wrote.```
  [path]
  (def d (load path))
  (when (> (get d "version" 0) accounts-version)
    (errorf "auth: %s was written by a newer Prime Agent (version %v)" path (d "version")))
  (tabseq [[p xs] :pairs (get d "providers" {}) :when (indexed? xs)] p (array ;xs)))

(defn select-credential
  ```The pin a `--credential <label|id>` selector names: {:provider :id
  :label} of the one stored credential whose id, or label (without case),
  matches across every provider. Raises otherwise.```
  [agent-dir selector]
  (def selector (string/trim selector))
  (def matches (seq [[p xs] :pairs (load-accounts (accounts-path agent-dir)) a :in xs
                     :when (or (= (a "id") selector)
                               (= (string/ascii-lower (string (a "label"))) (string/ascii-lower selector)))]
                 {:provider p :id (a "id") :label (a "label")}))
  (case (length matches)
    1 (first matches)
    0 (errorf "no stored credential is named '%s'; /login and choose Add another to store one" selector)
    (errorf "the label '%s' names credentials of several providers; pass the credential id instead" selector)))

(defn new-session-pin
  ```The named credential a new session is pinned to: the profile's mapping
  for `provider` (src/profiles.janet `credential-for`), else the
  `credential` selector; nil pins nothing. Raises for a profile that does
  not exist or a selector no stored credential answers.```
  [agent-dir &named profile provider credential]
  (def p (when profile
           (or (profiles/load-profile agent-dir profile)
               (errorf "profile '%s' does not exist; /profile new %s saves one" profile profile))))
  (when-let [selector (or (when p (profiles/credential-for p provider)) credential)]
    (select-credential agent-dir selector)))

(defn- pinned-key
  # The key the pinned credential serves: an API key as stored, a sign-in's
  # token (refreshed once it expired and written back under the document's
  # lock, unless a peer refreshed it first).
  [path pin refresh env]
  (def provider (pin :provider))
  (defn stored-in [document]
    (find |(= ($ "id") (pin :id)) (get-in document ["providers" provider] [])))
  (def account (stored-in (load path)))
  (unless account
    (errorf "credential '%s' for %s is no longer stored; /login or choose another" (pin :label) provider))
  (def c (account "credential"))
  (case (c "type")
    "api_key" {:key (c "key") :type "api_key"}
    "oauth" (if (< (now-ms) (get c "expires" 0))
              {:key (c "access") :type "oauth"}
              (let [fresh (try (refresh provider (c "refresh") env)
                            ([err] (errorf "Authentication failed for \"%s\": %s.\n\nSign in again: prime-agent login %s"
                                           provider err provider)))
                    written (update-file
                              path
                              (fn [document]
                                (def accounts (array ;(get-in document ["providers" provider] [])))
                                (def i (find-index |(= ($ "id") (pin :id)) accounts))
                                # Only while it is still the credential refreshed: a peer's refresh stands.
                                (when (and i (= (get-in accounts [i "credential" "refresh"]) (c "refresh")))
                                  (put accounts i (merge (accounts i)
                                                         {"credential" (merge c {"access" (fresh :access) "refresh" (fresh :refresh)
                                                                                 "expires" (fresh :expires)})}))
                                  (put document "providers" (merge (document "providers") {provider accounts})))
                                document))]
                {:key (get-in (stored-in written) ["credential" "access"]) :type "oauth"}))
    (errorf "credential '%s' for %s is a %s credential; a session pins only an API key or a subscription sign-in"
            (pin :id) provider (c "type"))))

(def- refresh-flights "Each descriptor provider's refresh lock: concurrent requests share one refresh." @{})

(def- metrics
  # The resolver's counters, process-wide (pa-core auth/resolver
  # `AuthMetrics`): a models.json descriptor's resolves (a static key's, an
  # exchanged token's, a sign-in's), its exchanges and refreshes and their
  # failures, and the rejected tokens dropped for a retry. Counts only.
  @{:static-descriptor-resolves 0 :token-exchange-resolves 0 :exchanges 0 :exchange-failures 0
    :rejected-retries 0 :oauth-resolves 0 :oauth-refreshes 0 :oauth-refresh-failures 0})

(defn auth-metrics "The resolver's counters now (a session's baseline)." [] (table/to-struct metrics))

(defn auth-strategy-properties
  ```The `agent session ended` auth properties for what the resolver counted
  since `baseline` (pa-core session_engine/telemetry): the strategy the
  session's credentials took (token_exchange over oauth over api_key) with
  the exchange, refresh-failure and rejected-retry counts; nothing when no
  descriptor resolved a credential.```
  [baseline]
  (def d (tabseq [[k v] :pairs metrics] k (max 0 (- v (get baseline k 0)))))
  (if (pos? (+ (d :static-descriptor-resolves) (d :token-exchange-resolves) (d :oauth-resolves)))
    {:auth_strategy (cond (pos? (d :token-exchange-resolves)) "token_exchange"
                          (pos? (d :oauth-resolves)) "oauth"
                          "api_key")
     :auth_token_exchange_count (d :exchanges)
     :auth_refresh_failed_count (+ (d :exchange-failures) (d :oauth-refresh-failures))
     :auth_rejected_retry_count (d :rejected-retries)}
    {}))

(defn- descriptor-key
  # A models.json `oauth` descriptor's sign-in (pa-core
  # auth/descriptor_oauth.rs's resolver), on the request path only: its
  # access token while it is more than a minute from expiry, else refreshed
  # at the descriptor's own token endpoint, once for every request waiting
  # on it, the rotated refresh token written back while the stored sign-in
  # is still the one refreshed. A sign-in bound to another endpoint or
  # client is refused; a failed refresh is the request's error, never a
  # fallback to another key.
  [path scope provider]
  (update metrics :oauth-resolves inc)
  (defn fail [reason]
    (errorf "Authentication failed for \"%s\": %s.\n\nSign in again: prime-agent login %s" provider reason provider))
  (def [found s] (protect (descriptor/spec (string/slice path 0 (last (string/find-all "/" path))) provider)))
  (unless found (fail s))
  (defn bound []
    (def c ((load path) provider))
    (unless (and c (= (c "type") "oauth") (= (c "tokenEndpoint") (s :token-url)) (= (c "clientId") (s :client-id)))
      (fail "the stored sign-in was issued for a different token endpoint or client"))
    c)
  (defn fresh [c]
    (when (and (not (empty? (get c "access" ""))) (< (+ (now-ms) descriptor/refresh-margin-ms) (get c "expires" 0)))
      {:key (c "access") :type "oauth"}))
  (or (fresh (bound))
      # A one-place channel: the fiber that fills it holds the refresh.
      (let [flight (or (refresh-flights provider) (let [l (ev/chan 1)] (put refresh-flights provider l) l))]
        (ev/give flight true)
        (defer (ev/take flight)
          # A waiter re-reads: the winner's fresh token serves it.
          (def c (bound))
          (or (fresh c)
              (let [[ok updated] (protect (descriptor/refresh-grant s c scope resolve-config-value))]
                (update metrics (if ok :oauth-refreshes :oauth-refresh-failures) inc)
                (unless ok (fail updated))
                (update-file path (fn [data]
                                    (when (= (get-in data [provider "refresh"]) (c "refresh"))
                                      (put data provider updated))
                                    data))
                {:key (updated "access") :type "oauth"}))))))

(def- exchange-flights "Each (provider, account)'s exchange lock: concurrent requests share one exchange." @{})

(def- exchange-margin-ms "A cached exchanged token this close to its expiry is exchanged again." 60000)

(defn- exchange-key
  # A models.json `token-exchange` descriptor's token (pa-core
  # auth/token_exchange.rs's resolver), on the request path only: the token
  # cached in the provider's auth.json `token_exchange` entry while it is
  # more than a minute from its expiry, else exchanged at the descriptor's
  # endpoint, once for every request waiting on it (a waiter re-reads and
  # takes the winner's token), the token and a rotated refresh written
  # back only while the stored entry is still the one exchanged. The token
  # rides the provider's key slot and the descriptor's header. A failed
  # exchange is the request's error, never a fallback to another key.
  [path scope provider s]
  (update metrics :token-exchange-resolves inc)
  (defn stored []
    (def c ((load path) provider))
    (unless (and c (= (c "type") "token_exchange"))
      (errorf "Provider \"%s\" authenticates by token exchange, but auth.json holds no token_exchange credential for it." provider))
    c)
  (defn served [access]
    {:key access :type "token_exchange" :headers {(s :header-name) (string (s :header-prefix) access)}})
  (defn cached [c]
    (def access (c "access"))
    (when (and (string? access) (not (empty? access))
               (let [expires (c "expires")] (or (nil? expires) (< (+ (now-ms) exchange-margin-ms) expires))))
      (served access)))
  (def first-read (stored))
  (or (cached first-read)
      (let [key (string provider "\x1f" (get first-read "accountId" ""))
            flight (or (exchange-flights key) (let [l (ev/chan 1)] (put exchange-flights key l) l))]
        (ev/give flight true)
        (defer (ev/take flight)
          (def c (stored))
          (or (cached c)
              (match (token-exchange/exchange s c (get scope :env {}))
                [:ok token]
                (do (update metrics :exchanges inc)
                  (def fresh (merge c {"access" (token :access) "refresh" (or (token :refresh) (c "refresh"))}))
                  # A token without an expiry serves until it is rejected.
                  (put fresh "expires" (token :expires))
                  (update-file path (fn [data]
                                      (when (deep= (get data provider) c) (put data provider fresh))
                                      data))
                  (served (token :access)))
                [:error reason]
                (do (update metrics :exchange-failures inc)
                  (errorf "Authentication failed for \"%s\": the token exchange failed (%s).\n\nUpdate the provider's token_exchange credential in auth.json."
                          provider reason))))))))

(defn refresh-rejected
  ```Drop the credential `provider`'s requests were rejected with (a 401),
  so the retry's resolution refreshes it once (pa-core
  `refresh_rejected_oauth`): an exchanged token is forgotten and a sign-in's
  access token expired, only while the stored entry is still the one served
  (a token a peer already refreshed stays). A descriptor's credential counts
  a rejected retry. A runtime override, a pinned named credential and a
  static key are left as they are.```
  [path provider &named overrides pin]
  (def pid (string provider))
  (unless (or (get overrides pid) (and pin (= (pin :provider) pid)))
    (def served ((load path) pid))
    (def invalidated
      (case (get served "type")
        "token_exchange" (when (served "access") (put (put (merge served) "access" nil) "expires" nil))
        "oauth" (merge served {"expires" 0})))
    (when invalidated
      (when (or (= (served "type") "token_exchange") (served "tokenEndpoint"))
        (update metrics :rejected-retries inc))
      (update-file path (fn [data]
                          (when (deep= (get data pid) served) (put data pid invalidated))
                          data)))))

(defn api-key
  ```The key a provider's requests use, or nil, in the Rust release's order:
  a runtime override (`overrides`, e.g. `--api-key`); for prime-inference
  the environment first; the stored credential (an expired OAuth sign-in
  is refreshed and written back); the scope's environment. Returns
  {:key :type} where type is "api_key", "oauth", "mcp_static_token",
  "token_exchange" or "env". `refresh` replaces `default-refresh`; when a
  refresh fails the environment's key serves, and without one the failure
  is the error. A `pin` ({:provider :id :label}, see `new-session-pin`) of
  this provider resolves through that named credential only. It never
  runs a models.json `token-exchange` descriptor's exchange: a model
  request resolves through `request-key`.```
  [scope path provider &named overrides refresh pin]
  (def pid (string provider))
  (def env-key (models/env-key scope (keyword pid)))
  (def stored ((load path) pid))
  (cond
    (get overrides pid) {:key (get overrides pid) :type "api_key"}
    (and pin (= (pin :provider) pid))
    (pinned-key (string (string/slice path 0 (last (string/find-all "/" path))) "/auth-accounts.json")
                pin (or refresh default-refresh) (scope :env))
    (and (= pid "prime-inference") env-key) {:key env-key :type "env"}
    stored
    (case (stored "type")
      "api_key" (when-let [k (resolve-config-value scope (stored "key"))] {:key k :type "api_key"})
      "oauth" (cond
                # A models.json descriptor's sign-in is bound to its token endpoint.
                (stored "tokenEndpoint") (descriptor-key path scope pid)
                (< (now-ms) (stored "expires")) {:key (stored "access") :type "oauth"}
                (refresh-oauth path scope pid stored (or refresh default-refresh)
                               (when env-key {:key env-key :type "env"})))
      "mcp_static_token" {:key (stored "bearer") :type "mcp_static_token"}
      # Without its descriptor, a stored exchanged token serves as it is until it expires.
      "token_exchange" (when (and (stored "access") (or (nil? (stored "expires")) (< (now-ms) (stored "expires"))))
                         {:key (stored "access") :type "token_exchange"})
      (errorf "auth: %s holds an unknown credential type %v for %s" path (stored "type") pid))
    env-key {:key env-key :type "env"}))

(defn request-key
  ```The credential a model request sends (pa-core ModelRegistry's request
  auth, the one resolver seam): a provider whose models.json `auth` block
  declares `token-exchange` resolves its exchanged token (with :headers,
  the descriptor's header) unless a runtime override or a pinned named
  credential serves; every other provider resolves as `api-key` does. A
  declared descriptor that resolves a static key (`api-key`, or another
  strategy an override serves) counts a static descriptor resolve. Only the
  request path calls it: a probe of which providers have a key reads
  `api-key`, which exchanges and counts nothing.```
  [scope path provider &named overrides pin]
  (def pid (string provider))
  (def agent-dir (if-let [i (last (string/find-all "/" path))] (string/slice path 0 i) "."))
  (def declared (descriptor/declared-strategy agent-dir pid))
  (when (or (= declared "api-key") (and declared (get overrides pid)))
    (update metrics :static-descriptor-resolves inc))
  (if (and (= declared "token-exchange") (not (get overrides pid)) (not (and pin (= (pin :provider) pid))))
    (exchange-key path scope pid (token-exchange/spec agent-dir pid))
    (api-key scope path provider :overrides overrides :pin pin)))

(defn login-anthropic
  ```Sign in to a Claude subscription (see oauth/login-anthropic for `ui`)
  and store the credential. Returns the stored credential.```
  [path ui &named host port token-url env]
  (def credential (stored-oauth (oauth/login-anthropic ui :host host :port port :token-url token-url :env env)))
  (set-credential path "anthropic" credential)
  credential)

(def subscription-logins
  "The subscriptions `login-subscription` signs in to, by provider id."
  {"openai-codex" (fn [ui send sleep env] (oauth-codex/login ui :send send :env env))
   "github-copilot" (fn [ui send sleep env] (oauth-copilot/login ui :send send :sleep sleep :env env))
   "xai" (fn [ui send sleep env] (oauth-xai/login ui :send send :sleep sleep :env env))})

(defn login-subscription
  ```Sign in to a ChatGPT (openai-codex), GitHub Copilot or xAI
  subscription (see the oauth-* modules for `ui`, `send` and `sleep`) and
  store the credential. Returns the stored credential.```
  [path provider ui &named send sleep env]
  (def flow (or (subscription-logins provider) (errorf "%s has no subscription sign-in" provider)))
  (def credential (stored-oauth (flow ui send sleep env)))
  (set-credential path provider credential)
  credential)

(defn target
  ```How a scope reaches a model with its stored credentials: models/target
  with the key `request-key` resolves (when one does). A Copilot sign-in's
  token names the API host its requests go to.```
  [scope path model-id &named overrides pin]
  (def m (models/find-model model-id))
  (def resolved (unless (= (m :provider) :faux) (request-key scope path (m :provider) :overrides overrides :pin pin)))
  (def base (when (and (= (m :provider) :github-copilot) (= (get resolved :type) "oauth"))
              (oauth-copilot/base-url (resolved :key) (get ((load path) "github-copilot") "enterpriseUrl"))))
  (def t (let [t (models/target scope model-id :key (get resolved :key) :base base)]
            # An exchanged token also rides its descriptor's header.
            (if-let [h (get resolved :headers)]
              (table/to-struct (merge t {:model (table/to-struct (merge (t :model) {:headers (merge (get-in t [:model :headers] {}) h)}))}))
              t)))
  # A pinned named credential is its own admission identity: an OAuth
  # refresh that rotates its token keeps its learned limits.
  (if (and pin (= (pin :provider) (string (m :provider))))
    (merge t {:admission-credential (admission/credential-identity (pin :provider) (pin :id))})
    t))
