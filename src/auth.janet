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
  ```Refresh a subscription provider's tokens: (provider refresh-token env) ->
  {:access :refresh :expires}.```
  [provider token env]
  (case provider
    "anthropic" (oauth/refresh-anthropic token :env env)
    (errorf "no token refresh for %s" provider)))

(defn- refresh-oauth [path scope provider credential refresh fallback]
  # A failed refresh falls back to the environment's key when there is one
  # (the Rust lookup's rule); without one the failure is the call's error.
  (def [ok fresh] (protect (refresh provider (credential "refresh") (scope :env))))
  (cond
    ok
    # Written only while the stored credential is still the one refreshed, so a
    # sign-in or a peer's refresh that landed meanwhile is never overwritten.
    (let [written (update-file path
                               (fn [data]
                                 (def current (data provider))
                                 (if (and current (= (current "refresh") (credential "refresh")))
                                   (put data provider (merge current {"access" (fresh :access) "refresh" (fresh :refresh)
                                                                      "expires" (fresh :expires)}))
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

(defn api-key
  ```The key a provider's requests use, or nil, in the Rust release's order:
  a runtime override (`overrides`, e.g. `--api-key`); for prime-inference
  the environment first; the stored credential (an expired OAuth sign-in
  is refreshed and written back); the scope's environment. Returns
  {:key :type} where type is "api_key", "oauth", "mcp_static_token",
  "token_exchange" or "env". `refresh` replaces `default-refresh`; when a
  refresh fails the environment's key serves, and without one the failure
  is the error. A `pin` ({:provider :id :label}, see `new-session-pin`) of
  this provider resolves through that named credential only.```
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
      "oauth" (if (< (now-ms) (stored "expires"))
                {:key (stored "access") :type "oauth"}
                (refresh-oauth path scope pid stored (or refresh default-refresh)
                               (when env-key {:key env-key :type "env"})))
      "mcp_static_token" {:key (stored "bearer") :type "mcp_static_token"}
      "token_exchange" (when (and (stored "access") (or (nil? (stored "expires")) (< (now-ms) (stored "expires"))))
                         {:key (stored "access") :type "token_exchange"})
      (errorf "auth: %s holds an unknown credential type %v for %s" path (stored "type") pid))
    env-key {:key env-key :type "env"}))

(defn login-anthropic
  ```Sign in to a Claude subscription (see oauth/login-anthropic for `ui`)
  and store the credential. Returns the stored credential.```
  [path ui &named host port token-url env]
  (def c (oauth/login-anthropic ui :host host :port port :token-url token-url :env env))
  (def credential {"type" "oauth" "access" (c :access) "refresh" (c :refresh) "expires" (c :expires)})
  (set-credential path "anthropic" credential)
  credential)

(defn target
  ```How a scope reaches a model with its stored credentials: models/target
  with the key `api-key` resolves (when one does).```
  [scope path model-id &named overrides pin]
  (def m (models/find-model model-id))
  (def resolved (unless (= (m :provider) :faux) (api-key scope path (m :provider) :overrides overrides :pin pin)))
  (models/target scope model-id :key (get resolved :key)))
