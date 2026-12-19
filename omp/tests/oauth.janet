# OMP's OAuth logins, natively (oauth.odin): agent.db oauth rows bound and refreshed at
# startup and before a request, written back in OMP's row shape (checked with sqlite3), the
# refresh lease of another process honoured, Anthropic's OAuth request shaping, and
# `omp login` (PKCE code pasted on stdin, then the loopback callback), `--api-key` and
# `omp logout` against a loopback token endpoint (OMP_OAUTH_ENDPOINTS).
(def port (scan-number (or (os/getenv "OMP_TEST_PORT") "18471")))
(def callback-port (+ port 1))
(def origin (string "http://127.0.0.1:" port))
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/omp-oauth-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
(def client-id "9d1c250a-e61b-44d9-88ed-5944d1962f5e")

(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))

(defn sqlite [db sql]
  (def proc (os/spawn ["sqlite3" db] :p {:in :pipe :out :pipe :err :pipe}))
  (:write (proc :in) sql)
  (:close (proc :in))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  (assert (= 0 (os/proc-wait proc)) (string "sqlite3 failed: " err))
  (string/trimr (string (or out ""))))

(assert (zero? (os/execute ["sh" "-c" "command -v sqlite3 >/dev/null"] :p)) "this test needs the sqlite3 command")

(defn base64url [bytes]
  (def alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
  (def out @"")
  (var bits 0) (var n 0)
  (each b bytes
    (set bits (band (bor (blshift bits 8) b) 0xffff)) (+= n 8)
    (while (>= n 6) (-= n 6) (buffer/push out (alphabet (band (brshift bits n) 63)))))
  (when (pos? n) (buffer/push out (alphabet (band (blshift bits (- 6 n)) 63))))
  (string out))

# --- the loopback fixture: OMP's token endpoint and the Anthropic Messages endpoint -------

(def seen @{:token @[] :messages @[]})
# Refresh tokens the fixture accepts, and what each mints.
(def grants
  @{"rt-old" {:access_token "at-new" :refresh_token "rt-new" :expires_in 100
              :account {:uuid "acc-1" :email_address "me@example.com"}}
    "rt-new" {:access_token "at-newer" :refresh_token "rt-newer" :expires_in 28800}})
# Codex's access token carries its identity in claims (OMP's openai-codex-profile hook).
(def codex-access (string "e30." (base64url (json-encode {"https://api.openai.com/auth" {:chatgpt_account_id "ws-2"}
                                                          "https://api.openai.com/profile" {:email "Cx@Example.com"}}))
                          ".sig"))
(put grants "cx-refresh" {:access_token codex-access :refresh_token "cx-refresh-2" :expires_in 3600})
(def login-tokens {:access_token "at-login" :refresh_token "rt-login" :expires_in 3600
                   :account {:uuid "acc-1" :email_address "Me@Example.com"}
                   :organization {:uuid "org-9" :name "Team"} :scope "user:inference"})

(defn- read-request [conn]
  (def buf @"")
  (var head-end nil)
  (while (and (nil? head-end) (:read conn 4096 buf))
    (set head-end (string/find "\r\n\r\n" buf)))
  (when head-end
    (def [start & lines] (string/split "\r\n" (string/slice buf 0 head-end)))
    (def headers @{})
    (each line lines
      (def colon (string/find ":" line))
      (put headers (string/ascii-lower (string/slice line 0 colon)) (string/trim (string/slice line (+ colon 1)))))
    (def size (scan-number (get headers "content-length" "0")))
    (while (< (- (length buf) head-end 4) size) (:read conn 4096 buf))
    (def [method path] (string/split " " start))
    {:method method :path path :headers headers :body (string/slice buf (+ head-end 4))}))

(defn- respond [conn status type body &opt extra]
  (:write conn (string "HTTP/1.1 " status "\r\nContent-Type: " type "\r\nContent-Length: " (length body)
                       (or extra "") "\r\nConnection: close\r\n\r\n" body)))

(def sse (string/join (map |(string "event: " ($ :type) "\ndata: " (json-encode $) "\n\n")
                           [{:type "message_start" :message {:id "m1" :model "claude" :usage {:input_tokens 1 :output_tokens 0}}}
                            {:type "content_block_start" :index 0 :content_block {:type "text" :text ""}}
                            {:type "content_block_delta" :index 0 :delta {:type "text_delta" :text "hello"}}
                            {:type "message_delta" :delta {:stop_reason "end_turn"} :usage {:output_tokens 1}}
                            {:type "message_stop"}])))
# A turn calling a tool under Claude Code's wire name.
(def tool-sse (string/join (map |(string "event: " ($ :type) "\ndata: " (json-encode $) "\n\n")
                                [{:type "message_start" :message {:id "msg_2" :model "claude" :usage {:input_tokens 1 :output_tokens 0}}}
                                 {:type "content_block_start" :index 0 :content_block {:type "tool_use" :id "toolu_9" :name "_lookup" :input {}}}
                                 {:type "content_block_delta" :index 0 :delta {:type "input_json_delta" :partial_json `{"q":"x"}`}}
                                 {:type "message_delta" :delta {:stop_reason "tool_use"} :usage {:output_tokens 1}}
                                 {:type "message_stop"}])))

(defn- handle [conn]
  (def req (read-request conn))
  (when req
    (cond
      (index-of (req :path) ["/v1/oauth/token" "/oauth/token"])
      (let [body (if (= "application/json" (get-in req [:headers "content-type"]))
                   (json-decode (req :body))
                   (tabseq [pair :in (string/split "&" (req :body)) :let [[k v] (string/split "=" pair)]]
                     (keyword k) v))]
        (array/push (seen :token) {:headers (req :headers) :body body})
        (case (body :grant_type)
          "refresh_token" (if-let [grant (get grants (body :refresh_token))]
                            (respond conn "200 OK" "application/json" (json-encode grant))
                            (respond conn "400 Bad Request" "application/json" `{"error":"invalid_grant"}`))
          "authorization_code" (if (= "the-code" (body :code))
                                 (respond conn "200 OK" "application/json" (json-encode login-tokens))
                                 (respond conn "400 Bad Request" "application/json" `{"error":"invalid_grant"}`))
          (respond conn "400 Bad Request" "application/json" `{"error":"unsupported_grant_type"}`)))
      (string/has-prefix? "/v1/messages" (req :path))
      (let [body (json-decode (req :body))]
        (array/push (seen :messages) {:path (req :path) :headers (req :headers) :body body :raw (req :body)})
        (respond conn "200 OK" "text/event-stream" (if (body :tools) tool-sse sse) "\r\nrequest-id: req_abc"))
      (respond conn "404 Not Found" "text/plain" "no"))))

(def server (net/listen "127.0.0.1" port))
(ev/go (fn [] (try (net/accept-loop server (fn [conn] (defer (:close conn) (try (handle conn) ([_] nil))))) ([_] nil))))

# --- an OMP install with oauth rows ------------------------------------------------------

(def home (string base "/home"))
(def agent (string home "/.omp/agent"))
(def db (string agent "/agent.db"))
(def now (math/floor (* 1000 (os/clock :realtime))))
(def stored-anthropic (string `{"access":"at-old","refresh":"rt-old","expires":` (- now 1000)
                              `,"email":"me@example.com","accountId":"acc-1","orgId":"org-1","authorizedAt":123}`))
(def child-env @{"PATH" (os/getenv "PATH") "HOME" home "TMPDIR" base "OMP_DATA" (string base "/data")
                 "OMP_OAUTH_ENDPOINTS" (string "anthropic=" origin ";openai-codex=" origin)})

(defn run-child [source]
  (def script (string base "/child.janet"))
  (spit script source)
  (def proc (os/spawn [(os/getenv "OMP_BIN") ;modules "tests/support.janet" script] :pe (merge child-env {:out :pipe :err :pipe})))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  (def status (os/proc-wait proc))
  (unless (= 0 status) (eprint (string out) (string err)))
  (assert (= 0 status) "the child's checks failed"))

(defer (do (:close server) (remove-tree base))
  (os/mkdir base)
  (os/mkdir home)
  (os/mkdir (string home "/.omp"))
  (os/mkdir agent)
  (sqlite db (string (slurp "tests/fixtures/omp/agent-db.sql")
                     # The fixture's rows go; only its schema (OMP's) stays.
                     "DELETE FROM auth_credentials;"
                     "INSERT INTO auth_credentials (id, provider, credential_type, data, identity_key) VALUES "
                     "(1, 'anthropic', 'oauth', '" stored-anthropic "', 'email:me@example.com|org:org-1'),"
                     "(2, 'openai-codex', 'oauth', '{\"access\":\"cx-access\",\"refresh\":\"cx-refresh\",\"expires\":" (- now 1000) ",\"accountId\":\"ws-1\",\"orgId\":\"ws-1\"}', 'account:ws-1'),"
                     "(3, 'github-copilot', 'oauth', '{\"access\":\"gho\",\"refresh\":\"ghr\",\"expires\":1}', NULL);"))
  # Anthropic's endpoint moves to the fixture (models.yml baseUrl, as OMP's override).
  (spit (string agent "/models.yml")
        (string "providers:\n  anthropic:\n    baseUrl: " origin "\n    api: anthropic-messages\n"))

  # Startup refreshes the expired login (at-new, which is due again: expires_in 100 is
  # inside Anthropic's 5-minute window), the request renews it once more (at-newer) and
  # goes out shaped as Claude Code's.
  (run-child (string/format ``
(do
(def fail @[])
(defn check [ok what] (unless ok (array/push fail what)))
(def a (native/credential-info "omp:anthropic"))
(check (and a (= "oauth" (a :kind)) (= "agent.db" (a :source)) (= 1 (a :row)) (= "acc-1" (a :account))) (string/format "anthropic %%j" a))
(check (> (a :expires) (* 1000 (os/clock :realtime))) "refreshed at startup")
(check (deep= @["%s:%d"] (a :origins)) (string/format "bound to the models.yml origin %%j" (a :origins)))
(def x (native/credential-info "omp:openai-codex"))
(check (and x (= "oauth" (x :kind)) (deep= @["https://chatgpt.com:443"] (x :origins))) (string/format "codex %%j" x))
(check (deep= @{"chatgpt_account_id" "ws-2"} (x :claims)) (string/format "the token's identity claims only %%j" (x :claims)))
(check (find |(string/find "oauth" ($ :reason)) (get (native/credential-info "omp:github-copilot") :gaps)) "copilot gap")
# Everything Janet can learn of these credentials, for any URL: no token, refresh token or
# signature of the fixtures (nor of what the refreshes minted) is in it.
(def facts (string/format "%%j" (seq [n :in ["omp:anthropic" "omp:openai-codex" "omp:github-copilot" "ANTHROPIC_API_KEY"
                                             "OPENAI_CODEX_OAUTH_TOKEN" "omp:nobody"]
                                     url :in [nil "%s:%d/v1/messages" "https://chatgpt.com/backend-api"]]
                                 (native/credential-info n url))))
(each secret ["at-" "rt-" "cx-" "e30." "eyJ" ".sig" "gho" "ghr"]
  (check (not (string/find secret facts)) (string "a secret in the facts: " secret)))
(def registry (apply-custom-providers (standard-registry) (load-models (data-dirs))))
(def cell (get-in registry [:providers :anthropic]))
(check (deep= {:header "authorization" :prefix "Bearer "} (cell :auth)) "bearer")
(def message (provider-call registry :anthropic
                            {:model "claude-opus-5-5" :system "be brief" :session-id "sess-1" :reasoning :high
                             :turn {:prompts 2 :prompt-ms 1700000000000 :previous-request-id "req_prev" :previous-message-id "msg_prev"}
                             :tools [{:name "lookup" :description "Find" :parameters {:type "object" :properties {:q {:type "string"}}}}]
                             :messages [{:role :user :content [{:type :text :text "hello world, this is a test"}]}
                                        {:role :assistant :content [{:type :tool-call :id "toolu_1" :name "lookup" :arguments {:q "a"}}]}
                                        {:role :tool-result :id "toolu_1" :name "lookup" :content [{:type :text :text "found"}]}
                                        {:role :user :content [{:type :text :text "again"}]}]}))
(check (nil? (message :error-message)) (string/format "the request failed: %%j" (message :error-message)))
# The answer's call comes back under the tool's own name; the request id is recorded.
(check (= "lookup" (get-in message [:content 0 :name])) (string/format "prefix stripped %%j" (message :content)))
(check (= "req_abc" (message :request-id)) "request id")
(check (> (get (native/credential-info "omp:anthropic") :expires) (+ (* 1000 (os/clock :realtime)) 3600000)) "renewed before the request")
(unless (empty? fail) (eprint "failed: " (string/join fail ", ")) (os/exit 1)))
`` "http://127.0.0.1" port "http://127.0.0.1" port))

  # Codex: a form-encoded refresh grant with its refresh_reason; the identity from the new
  # token's claims merged into the stored row.
  (def codex (find |(= "cx-refresh" (get-in $ [:body :refresh_token])) (seen :token)))
  (assert (deep= {:grant_type "refresh_token" :refresh_token "cx-refresh" :client_id "app_EMoamEEZ73f0CkXaXp7hrann"
                  :refresh_reason "proactive_expiry"} (table/to-struct (codex :body))) (string/format "codex refresh %j" codex))
  (assert (peg/match ~(* `{"access":"` ,codex-access `","refresh":"cx-refresh-2","expires":` :d+ `,"accountId":"ws-2","orgId":"ws-1","email":"cx@example.com"}` -1)
                     (sqlite db "SELECT data FROM auth_credentials WHERE id = 2"))
          (sqlite db "SELECT data FROM auth_credentials WHERE id = 2"))
  (def refreshes (filter |(and (= "refresh_token" (get-in $ [:body :grant_type])) (not= codex $)) (seen :token)))
  (assert (= 2 (length refreshes)) (string/format "two refreshes: %j" refreshes))
  (def first-refresh (first refreshes))
  (assert (deep= {:grant_type "refresh_token" :refresh_token "rt-old" :client_id client-id
                  :scope "user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload user:plugins"}
                 (table/to-struct (first-refresh :body))) (string/format "refresh body %j" (first-refresh :body)))
  (assert (= "axios/1.15.2" (get-in first-refresh [:headers "user-agent"])))
  (assert (= "application/json" (get-in first-refresh [:headers "content-type"])))
  (assert (= "rt-new" (get-in refreshes [1 :body :refresh_token])) "the rotated refresh token is used")
  # The request: the renewed token as a bearer, Claude Code's fingerprint.
  (def sent (first (seen :messages)))
  (assert (= "/v1/messages?beta=true" (sent :path)) (sent :path))
  (assert (= "Bearer at-newer" (get-in sent [:headers "authorization"])))
  (assert (nil? (get-in sent [:headers "x-api-key"])))
  (assert (= "cli" (get-in sent [:headers "x-app"])))
  (assert (string/has-prefix? "claude-cli/" (get-in sent [:headers "user-agent"])))
  # Claude Code's beta profile of an agent-loop thinking request on claude-opus-5-5.
  (assert (= (string "claude-code-20250219,oauth-2025-04-20,interleaved-thinking-2025-05-14,context-management-2025-06-27,"
                     "prompt-caching-scope-2026-01-05,per-turn-control-2026-07-01,mid-conversation-tool-changes-2026-07-01,"
                     "tool-provenance-2026-10-26,thinking-token-count-2026-05-13,mid-conversation-system-clear-at-2026-08-21,"
                     "effort-2025-11-24,thinking-binding-controls-2026-08-01,extended-cache-ttl-2025-04-11,"
                     "cache-diagnosis-2026-04-07,fallback-credit-2026-06-01")
             (get-in sent [:headers "anthropic-beta"])) (get-in sent [:headers "anthropic-beta"]))
  # Per-request attribution: class, prompt id, the tools used under their wire names.
  (def prompt-id "aa5e54a6-1f41-4c36-8b09-f88d96249255")
  (each [k v] [["x-claude-1p-request-class" "main"] ["x-claude-code-request-class" "main"]
               ["x-claude-code-prompt-id" prompt-id] ["x-claude-code-session-id" "sess-1"]
               ["x-claude-code-sandy-plover" `[{"name":"_lookup"}]`]]
    (assert (= v (get-in sent [:headers k])) (string k ": " (get-in sent [:headers k]))))
  (assert (peg/match ~(* (repeat 8 :h) "-" (repeat 4 :h) "-4" (repeat 3 :h) "-" (repeat 4 :h) "-" (repeat 12 :h) -1)
                     (get-in sent [:headers "x-client-request-id"])))
  # The billing block (its cch attested: XXH64 of the body sent with the placeholder in
  # place, checked here), the identity, then the prompt with a
  # 1-hour breakpoint.
  (def system (get-in sent [:body :system]))
  (def billing (peg/match ~(* "x-anthropic-billing-header: cc_version=2.1.336.ceb; cc_entrypoint=cli; cch=" (<- (repeat 5 (range "09" "af")))
                              "; cc_prev_req=req_prev; cc_prompt_id=" ,prompt-id "; cc_turn_origin=human; cc_prompt_index=2; cc_turn_index=2;" -1)
                          (get-in system [0 :text])))
  (assert (and billing (not= "00000" (billing 0))) (get-in system [0 :text]))
  (def unattested (string/replace (string "cch=" (billing 0) ";") "cch=00000;" (sent :raw)))
  (assert (= (billing 0) (string/slice (native/digest :xxh64 unattested "4d659218e32a3268") 11)) "the attestation")
  (assert (deep= @[@{:type "text" :text "You are Claude Code, Anthropic's official CLI for Claude."}
                   @{:type "text" :text "be brief" :cache_control @{:type "ephemeral" :ttl "1h"}}]
                 (array/slice system 1)) (string/format "%j" system))
  # Custom tools and replayed calls carry Claude Code's prefix.
  (assert (= "_lookup" (get-in sent [:body :tools 0 :name])))
  (assert (= "_lookup" (get-in sent [:body :messages 1 :content 0 :name])))
  # metadata.user_id: the device id from OMP's install id and the login's account.
  (def install (string/trim (slurp (string home "/.omp/install-id"))))
  (assert (= (string `{"device_id":"` (native/digest :sha256 (string "omp-claude-device-id-v2\0" install "\0acc-1"))
                     `","account_uuid":"acc-1","session_id":"sess-1"}`)
             (get-in sent [:body :metadata :user_id])) (get-in sent [:body :metadata :user_id]))
  (assert (nil? (get-in sent [:body :diagnostics])) "diagnostics go to the first-party API only")
  # Written back in OMP's shape: stored keys keep their order, identity and authorizedAt stay.
  (def data (sqlite db "SELECT data FROM auth_credentials WHERE id = 1"))
  (def stored (peg/match ~(* `{"access":"at-newer","refresh":"rt-newer","expires":` (<- :d+)
                             `,"email":"me@example.com","accountId":"acc-1","orgId":"org-1","authorizedAt":123}` -1) data))
  (assert stored (string "row data " data))
  (assert (> (scan-number (stored 0)) (+ now 3600000)))
  (assert (= "email:me@example.com|org:org-1|" (sqlite db "SELECT identity_key || '|' || IFNULL(disabled_cause, '') FROM auth_credentials WHERE id = 1")))
  (assert (= "0" (sqlite db "SELECT count(*) FROM auth_credential_refresh_leases")) "the lease is released")

  # Another process holds the refresh lease and saves its token meanwhile: this one waits,
  # re-reads the row and adopts that token instead of refreshing.
  (sqlite db (string "UPDATE auth_credentials SET data = '{\"access\":\"at-stale\",\"refresh\":\"rt-gone\",\"expires\":" (- now 1000) "}' WHERE id = 1;"
                     "INSERT INTO auth_credential_refresh_leases VALUES (1, 'peer', " (+ now 600000) ", 0);"))
  (ev/spawn (ev/sleep 1)
            (sqlite db (string "UPDATE auth_credentials SET data = '{\"access\":\"at-peer\",\"refresh\":\"rt-peer\",\"expires\":" (+ now 7200000) "}' WHERE id = 1;"
                               "DELETE FROM auth_credential_refresh_leases;")))
  (def before (length (seen :token)))
  (run-child ``
(do
(def registry (apply-custom-providers (standard-registry) (load-models (data-dirs))))
(def message (provider-call registry :anthropic {:model "claude-opus-5-5" :messages [{:role :user :content [{:type :text :text "hi"}]}]}))
(unless (nil? (message :error-message)) (eprint (message :error-message)) (os/exit 1)))
``)
  (assert (= before (length (seen :token))) "no refresh grant: the peer's token is adopted")
  (assert (= "Bearer at-peer" (get-in (last (seen :messages)) [:headers "authorization"])))

  # --- omp login --------------------------------------------------------------------------
  (def login-home (string base "/login-home"))
  (os/mkdir login-home)
  (def login-db (string login-home "/.omp/agent/agent.db"))
  (def login-env (merge child-env {"HOME" login-home "OMP_ROOT" (os/cwd)
                                   "PI_ANTHROPIC_OAUTH_CALLBACK_PORT" (string callback-port)}))
  (defn omp [args &opt input]
    (def proc (os/spawn [(os/getenv "OMP_BIN") ;args] :pe (merge login-env {:in :pipe :out :pipe :err :pipe})))
    (when input (:write (proc :in) input) (:close (proc :in)))
    (def out (:read (proc :out) :all))
    (def err (:read (proc :err) :all))
    {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})

  # An API key first (stdin, never through Janet): an api_key row as OMP's login keys.
  (def keyed (omp ["login" "anthropic" "--api-key"] "sk-ant-login\n"))
  (assert (= 0 (keyed :exit)) (keyed :err))
  (assert (= `api_key|{"key":"sk-ant-login","source":"login"}|`
             (sqlite login-db "SELECT credential_type || '|' || data || '|' || IFNULL(disabled_cause, '') FROM auth_credentials")))

  (defn hex-bytes [hex] (seq [i :range [0 (length hex) 2]] (scan-number (string/slice hex i (+ i 2)) 16)))

  # Starts `omp login anthropic`; returns the process and the authorize URL's parameters.
  (defn start-login []
    (def proc (os/spawn [(os/getenv "OMP_BIN") "login" "anthropic"] :pe (merge login-env {:in :pipe :out :pipe :err :pipe})))
    (def out @"")
    (var url nil)
    (for _ 0 400
      (unless url
        (:read (proc :out) 4096 out)
        (set url (peg/match ~(* (thru (<- (* ,origin "/oauth/authorize?" (some (if-not "\n" 1))))) "\n") out))))
    (assert url (string "no authorize URL: " out))
    (def query (tabseq [pair :in (string/split "&" (last (string/split "?" (url 0))))
                        :let [[k v] (string/split "=" pair)]]
                 k v))
    [proc query out])

  (defn check-exchange [query]
    (def exchange (last (seen :token)))
    (def body (exchange :body))
    (assert (= "authorization_code" (body :grant_type)))
    (assert (= client-id (body :client_id)))
    (assert (= (query "state") (body :state)) "the state goes with the exchange")
    (assert (= (string "http://localhost:" callback-port "/callback") (body :redirect_uri)))
    (assert (= (query "code_challenge") (base64url (hex-bytes (native/digest :sha256 (body :code_verifier))))) "PKCE S256")
    (assert (= "S256" (query "code_challenge_method")))
    (assert (= "true" (query "code")) "Anthropic's code=true")
    (assert (= (string/replace-all ":" "%3A" (string/replace-all " " "+" "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload"))
               (query "scope"))))

  # The code pasted on stdin as Anthropic shows it (code#state).
  (def [proc query] (start-login))
  (:write (proc :in) (string "the-code#" (query "state") "\n"))
  (def rest (:read (proc :out) :all))
  (def login-err (:read (proc :err) :all))
  (assert (= 0 (os/proc-wait proc)) (string rest login-err))
  (assert (string/find "Logged in to Anthropic (Claude Pro/Max) as Me@Example.com (Team)" rest) (string rest))
  (check-exchange query)
  (def row (sqlite login-db "SELECT id || '|' || identity_key || '|' || data FROM auth_credentials WHERE credential_type = 'oauth' AND disabled_cause IS NULL"))
  (assert (peg/match ~(* "2|email:me@example.com|org:org-9|"
                         `{"access":"at-login","refresh":"rt-login","expires":` :d+
                         `,"email":"Me@Example.com","accountId":"acc-1","orgId":"org-9","orgName":"Team","scope":"user:inference","authorizedAt":` :d+ "}" -1)
                    row) row)
  (assert (= "replaced by oauth login" (sqlite login-db "SELECT disabled_cause FROM auth_credentials WHERE id = 1")) "the API key is retired")

  # The browser's redirect to the loopback listener; the same identity updates its row.
  (def [proc query] (start-login))
  (def callback (http-stream {:url (string "http://127.0.0.1:" callback-port "/callback?code=the-code&state=" (query "state")) :method "GET"}
                             (fn [_ _] nil)))
  (assert (= 200 (callback :status)) (string/format "callback %j" callback))
  (def rest (:read (proc :out) :all))
  (assert (= 0 (os/proc-wait proc)) (string rest))
  (check-exchange query)
  (assert (= "2" (sqlite login-db "SELECT group_concat(id) FROM auth_credentials WHERE credential_type = 'oauth' AND disabled_cause IS NULL"))
          "one login per identity")

  # A wrong state on the callback is refused; a bare code on stdin still completes.
  (def [proc query] (start-login))
  (def forged (http-stream {:url (string "http://127.0.0.1:" callback-port "/callback?code=evil&state=other") :method "GET"} (fn [_ _] nil)))
  (assert (= 400 (forged :status)))
  (:write (proc :in) "the-code\n")
  (def rest (:read (proc :out) :all))
  (assert (= 0 (os/proc-wait proc)) (string rest))
  (assert (= "the-code" (get-in (last (seen :token)) [:body :code])))

  # A refused exchange fails the command.
  (def [proc query] (start-login))
  (:write (proc :in) "bad-code\n")
  (:read (proc :out) :all)
  (def err (:read (proc :err) :all))
  (assert (= 1 (os/proc-wait proc)))
  (assert (string/find "token exchange failed: 400" err) (string err))

  # logout retires every row of the provider, as OMP's "deleted by user".
  (def out (omp ["logout" "anthropic"]))
  (assert (= 0 (out :exit)) (out :err))
  (assert (string/find "Removed 1 stored credential for anthropic" (out :out)) (out :out))
  (assert (= "0" (sqlite login-db "SELECT count(*) FROM auth_credentials WHERE disabled_cause IS NULL")))
  (assert (= "deleted by user" (sqlite login-db "SELECT disabled_cause FROM auth_credentials WHERE id = 2")))
  (assert (= 1 ((omp ["login" "nobody"]) :exit)) "an unknown provider")
  (print "OMP OAuth fixtures passed"))
