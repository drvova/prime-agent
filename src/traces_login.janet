# The Prime Agent Traces login (pa-cli traces_login.rs over pa-core
# auth/prime_traces.rs): `/traces login` without a key.
#
# The flow: a Prime CLI key (`~/.prime/config.json`, only against the
# production API and a stock config) is reused when it may write agent
# traces; otherwise a browser challenge: a fresh RSA key's public half is
# posted to `/api/v1/auth_challenge/generate`, the user is shown the
# dashboard URL with the challenge code, and `/api/v1/auth_challenge/status`
# is polled until it holds the issued API key, encrypted to that key
# (RSA-OAEP over SHA-256, OpenSSL's through csrc/tls.c). The key's
# `agent_traces` write scope is checked (`/api/v1/user/whoami`) before it
# is stored as the `prime-agent-traces` credential.
#
# A pasted key (`/traces login <key>`) races the browser: it stops a
# browser login still waiting, is checked the same way, and is stored. The
# daemon runs the browser flow on its own task; its progress, the URL and
# the outcome reach the session as `notify` lines, so no command waits on
# the network.

(import ./std/http :as http)
(import ./std/json :as json)
(import ./std/natives :as natives)
(import ./auth :as auth)
(import ./agent_traces :as traces)
(import ./types :as types)

(def provider-name "The credential's display name." "Prime Agent Traces")
(def frontend-url "The dashboard the challenge URL opens." "https://app.primeintellect.ai")
(def default-poll-ms "How often the challenge's status is read." 5000)
(def- timeout-seconds 30)

(def- rsa
  (delay
    (def path (string (natives/native-dir) "/tls.so"))
    (def env (try (native path)
               ([err] (errorf "traces login: the TLS shim is not available at %s (%s)" path err))))
    {:keypair (get-in env ['rsa-keypair :value]) :decrypt (get-in env ['rsa-oaep-decrypt :value])}))

(defn- request [method url bearer &opt body]
  (http/request method url {:headers (merge {"Authorization" (string "Bearer " bearer)}
                                            (if body {"Content-Type" "application/json"} {}))
                            :body body :timeout timeout-seconds}))

(defn- object-of
  "The JSON object of response `r`'s body, else the error `invalid`."
  [r invalid]
  (def [ok v] (protect (json/decode (r :body))))
  (if (and ok (dictionary? v)) v (error invalid)))

(defn- ok-status? [r] (<= 200 (r :status) 299))

(defn denial
  ```Why key `key` may not write agent traces at `base` (the API's host), as
  the Rust `PrimeAccessFailure` formats it, or nil when it may. A request
  that fails, or an answer that is not JSON, raises.```
  [base key]
  (def r (request "GET" (string base "/api/v1/user/whoami") key))
  (if (not (ok-status? r))
    (string "HTTP " (r :status) ": " (traces/response-message (r :status) (r :body)))
    (let [user (get (object-of r "Prime whoami returned an invalid response") :data)
          scope (when (dictionary? user) (user :scope))
          scoped (when (dictionary? scope) (scope :agent_traces))]
      (cond
        (not (dictionary? user)) "Prime whoami response missing user data"
        (not (dictionary? scope)) "Prime token is missing permission scope data"
        (not (dictionary? scoped)) "Prime token is missing agent trace permissions"
        (not= true (scoped :write)) "Prime token does not have agent trace write permission"))))

(defn prime-cli-key
  ```The API key a stock Prime CLI config file (`path`) holds, or nil: a file
  whose base, frontend or inference URL points anywhere else is not used.```
  [path]
  (def [ok v] (protect (json/decode (slurp path))))
  (defn url [k] (when-let [x (and ok (dictionary? v) (v k))] (when (string? x) (string/trimr (string/trim x) "/"))))
  (when (and ok (dictionary? v)
             (all (fn [[k expected]] (or (nil? (v k)) (= (url k) expected)))
                  [[:base_url traces/default-base-url] [:frontend_url frontend-url]
                   [:inference_url "https://api.pinference.ai/api/v1"]]))
    (when-let [k (v :api_key)] (when (and (string? k) (not (empty? (string/trim k)))) (string/trim k)))))

(defn save
  "Store `key` as the traces credential of `agent-dir`; the status line."
  [agent-dir key]
  (auth/set-credential (auth/auth-path agent-dir) traces/provider-id {"type" "api_key" "key" key})
  (string "Saved API key for " provider-name ". Credentials saved to " (auth/auth-path agent-dir)))

(defn paste
  "A pasted key: checked for agent trace access, then stored. The outcome line."
  [scope agent-dir key]
  (def [ok why] (protect (denial (traces/base-url scope) key)))
  (cond
    (not ok) (string "Failed to login to " provider-name ": " why)
    why (string "Failed to login to " provider-name ": Prime API key does not have Prime Agent trace access (" why ")")
    (save agent-dir key)))

(defn browser
  ```The browser login of `scope`'s user into `agent-dir`: the Prime CLI key,
  else the challenge. `notify` (fn [text]) hears its progress and the URL;
  :poll-ms the status poll's interval (`default-poll-ms`). Returns the
  outcome line; the challenge's failure tells the user to paste a key.```
  [scope agent-dir notify &named poll-ms]
  (def base (traces/base-url scope))
  (defn fail [why] (string "Failed to login to " provider-name ": " why))
  (def cli-key (when (= base traces/default-base-url)
                 (when-let [home (types/scope-getenv scope "HOME")] (prime-cli-key (string home "/.prime/config.json")))))
  (def cli-denial (when cli-key
                    (notify "Checking existing Prime CLI credentials...")
                    (denial base cli-key)))
  (cond
    (and cli-key (nil? cli-denial)) (save agent-dir cli-key)
    (do
      (notify (if cli-key
                (string "Existing Prime CLI key cannot upload Prime Agent traces (" cli-denial "). Starting browser login...")
                "No Prime CLI API key found. Starting browser login..."))
      (def [ok key]
        (protect
          (do
            (def [private public] ((get (rsa) :keypair)))
            (def r (http/request "POST" (string base "/api/v1/auth_challenge/generate")
                                 {:headers {"Content-Type" "application/json"}
                                  :body (json/encode-string {:encryptionPublicKey public}) :timeout timeout-seconds}))
            (unless (ok-status? r)
              (errorf "Failed to generate Prime login challenge: %s" (traces/response-message (r :status) (r :body))))
            (def data (object-of r "Prime login challenge returned an invalid response"))
            (def field |(let [x (data $)] (when (and (string? x) (not (empty? (string/trim x)))) (string/trim x))))
            (def [code token] [(field :challenge) (field :status_auth_token)])
            (unless (and code token) (error "Prime login challenge response missing required fields"))
            (def query (string "code=" (string/replace-all "%20" "+" (traces/encode-uri-component code)) "&scope=agent_traces"))
            (notify (string "Open " frontend-url "/dashboard/tokens/challenge?" query " to sign in (Code: " code
                            "), or paste a Prime API key with /traces login <key>."))
            (var issued nil)
            (while (nil? issued)
              (def s (request "GET" (string base "/api/v1/auth_challenge/status?challenge="
                                            (string/replace-all "%20" "+" (traces/encode-uri-component code)))
                              token))
              (when (= 404 (s :status)) (error "Prime login challenge expired"))
              (unless (ok-status? s)
                (errorf "Failed to check Prime login status: %s" (traces/response-message (s :status) (s :body))))
              (def result (get (object-of s "Prime login status returned an invalid response") :result))
              (if (and (string? result) (not (empty? result)))
                (set issued ((get (rsa) :decrypt) private
                              (try (http/base64-decode result)
                                ([_] (error "Prime login challenge result could not be decoded")))))
                (ev/sleep (/ (or poll-ms default-poll-ms) 1000))))
            issued)))
      (if (not ok)
        (do (notify (string "Browser sign-in unavailable (" key ")."))
          "Paste a Prime API key with /traces login <key>.")
        (do
          (notify "Checking Prime Agent trace access...")
          (def [checked why] (protect (denial base key)))
          (cond
            (not checked) (fail why)
            why (fail (string "Prime API key does not have Prime Agent trace access (" why ")"))
            (save agent-dir key)))))))
