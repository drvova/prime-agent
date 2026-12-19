# The Codex lane (provider openai-codex: the Codex dialect of agent/protocols/
# openai-responses.janet) against the loopback fixture (tests/http-server.janet, which
# answers with the request it received): OMP's URL, headers and body shape, the token's
# account/residency headers from its identity claims (credential-info :claims) for the
# token variable and for an agent.db login, per-session thread and turn ids, and a 401 renewing
# the login natively (refresh_reason unauthorized_recovery) and retrying once.
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/omp-codex-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))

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

# Fixture tokens (unsigned JWTs; their last part names them): the variable's (account
# acct-env, unconstrained residency), and a stored login's stale one (account acct-1).
(def env-token "e30.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC1lbnYiLCJjaGF0Z3B0X2RhdGFfcmVzaWRlbmN5Ijoibm9fY29uc3RyYWludCJ9fQ.env")
(def stale-token "e30.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0xIn19.stale")
(def session-id "019b2f3a-1c2d-7e4f-8a9b-0c1d2e3f4a5b")

# Runs requests in a child host (credentials are read at its startup); the fixture's
# answers (the requests as JSON) come back on stdout, one per line.
(defn run-child [env source]
  (def script (string base "/child.janet"))
  (spit script source)
  (def proc (os/spawn [(os/getenv "OMP_BIN") ;modules "tests/support.janet" script] :pe
                      (merge {"PATH" (os/getenv "PATH") "TMPDIR" base "OMP_DATA" (string base "/data")} env
                             {:out :pipe :err :pipe})))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  (def status (os/proc-wait proc))
  (unless (= 0 status) (eprint (string err)))
  (assert (= 0 status) "the child's requests failed")
  (map json-decode (string/split "\n" (string/trim (string out)))))

(defn make-home [name]
  (def home (string base "/" name))
  (each d [home (string home "/.omp") (string home "/.omp/agent")] (os/mkdir d))
  (spit (string home "/.omp/agent/models.yml")
        (string "providers:\n  openai-codex:\n    baseUrl: " origin "/backend-api\n    api: openai-codex-responses\n"))
  home)

(def turn ``
(def registry (apply-custom-providers (standard-registry) (load-models (data-dirs))))
(defn send [request]
  (def message (provider-call registry :openai-codex (merge {:model "gpt-6.1-sol"} request)))
  (when (message :error-message) (eprint (message :error-message)) (os/exit 1))
  (print (text-of (message :content))))
``)

(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree base))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir base)

  # The Codex dialect's name-based ids (Bun.randomUUIDv5).
  (assert (= "2ed6657d-e927-568b-95e1-2665a8aea6a2" (uuid-v5 "dns" "www.example.com")))

  # --- The token variable (OMP's getEnvApiKey for openai-codex), moved to the fixture.
  (def home (make-home "env-home"))
  (def [first-turn continued next-turn]
    (run-child {"HOME" home "OPENAI_CODEX_OAUTH_TOKEN" env-token
                "OMP_CREDENTIAL_BINDINGS" (string "OPENAI_CODEX_OAUTH_TOKEN=" origin)}
               (string turn (string/format ``
(def hi {:role :user :content [{:type :text :text "hi"}]})
(def call {:role :assistant :content [{:type :thinking :text "plan" :signature `{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"enc"}`}
                                      {:type :text :text "checking" :signature "msg_9"}
                                      {:type :tool-call :id "call_1|fc_1" :name "read" :arguments {:path "a"}}]})
(def result {:role :tool-result :id "call_1|fc_1" :name "read" :content [{:type :text :text "A"}]})
(def tools [{:name "read" :description "Read a file" :parameters {:type "object" :properties {:path {:type "string"}}}}])
(def base {:system "be brief" :session-id %j :tools tools :reasoning :high :temperature 0.5 :max-tokens 1000})
(do # one fiber: the requests go one after another
  # The token's facts: its identity claims, never the token or its signature.
  (def info (native/credential-info "OPENAI_CODEX_OAUTH_TOKEN"))
  (unless (deep= @{"chatgpt_account_id" "acct-env" "chatgpt_data_residency" "no_constraint"} (info :claims))
    (eprint "claims " (string/format "%%j" info)) (os/exit 1))
  (when (some |(string/find $ (string/format "%%j" info)) ["e30." "eyJ" ".env"]) (eprint "a token in the facts") (os/exit 1))
  (send (merge base {:messages [hi]}))
  (send (merge base {:messages [hi call result]}))
  (send (merge base {:messages [hi call result {:role :assistant :content [{:type :text :text "done"}]} hi]})))
`` session-id))))

  (def headers (first-turn :headers))
  (def body (first-turn :body))
  (assert (= "/backend-api/codex/responses" (first-turn :path)) (first-turn :path))
  (assert (= "env" (headers :authorization)) "the variable's token as a bearer")
  (assert (= "acct-env" (headers :chatgpt-account-id)) "the account from the token's claims")
  (assert (nil? (headers :x-openai-internal-codex-residency)) "an unconstrained account declares no residency")
  (assert (= "omp" (headers :originator)))
  (assert (= "0.172.0" (headers :version)))
  (assert (= (string "omp/" build-version) (headers :user-agent)))
  (assert (= "model=gpt-6.1-sol" (headers :x-codex-routing-hint)))
  (assert (= session-id (headers :session-id)))
  (assert (= session-id (headers :x-client-request-id)))
  (assert (= "text/event-stream" (headers :accept)))
  (assert (= "application/json" (headers :content-type)))
  (def metadata (json-decode (headers :x-codex-turn-metadata)))
  (assert (string/has-prefix? `{"installation_id":` (headers :x-codex-turn-metadata)) "OMP's key order")
  (assert (= session-id (metadata :session_id)))
  (assert (= "turn" (metadata :request_kind)))
  (assert (= (headers :thread-id) (metadata :thread_id)))
  (assert (= (headers :x-codex-window-id) (metadata :window_id)))
  (assert (let [t (metadata :turn_started_at_unix_ms)] (and (number? t) (= t (math/floor t)) (> t 1e12))))
  (def install (string/trim (slurp (string home "/.omp/install-id"))))
  (assert (= install (metadata :installation_id)) "OMP's install id, created once")
  (assert (deep= {:x-codex-installation-id install :session_id session-id :thread_id (metadata :thread_id)
                  :x-codex-window-id (metadata :window_id) :turn_id (metadata :turn_id)
                  :x-codex-turn-metadata (headers :x-codex-turn-metadata)}
                 (table/to-struct (body :client_metadata))) (string/format "%j" (body :client_metadata)))

  (assert (= "gpt-6.1-sol" (body :model)))
  (assert (= false (body :store)))
  (assert (= true (body :stream)))
  (assert (= session-id (body :prompt_cache_key)))
  (assert (deep= @["reasoning.encrypted_content"] (body :include)))
  (assert (deep= @{:effort "high" :summary "auto"} (body :reasoning)) (string/format "%j" (body :reasoning)))
  (each k [:instructions :max_output_tokens :temperature :top_p] (assert (nil? (body k)) k))
  (assert (= "read" (get-in body [:tools 0 :name])))
  (def developer (get-in body [:input 0]))
  (assert (deep= @{:id "msg_3558f9a2-5301-567f-ab5e-71e507d91748" :type "message" :role "developer"
                   :content @[@{:type "input_text" :text "be brief"}]
                   :internal_chat_message_metadata_passthrough @{:content_item_kinds @["model.base_instructions"]}}
                 developer) (string/format "%j" developer))
  (assert (= "user" (get-in body [:input 1 :role])))

  # A tool result continues the turn: same thread, window and turn; replayed items go
  # without their ids (the encrypted reasoning, the message, the call).
  (def again (json-decode (get-in continued [:headers :x-codex-turn-metadata])))
  (assert (= (metadata :turn_id) (again :turn_id)) "a tool result continues the turn")
  (assert (= (metadata :thread_id) (again :thread_id)))
  (def items (get-in continued [:body :input]))
  (assert (deep= @["message" nil "reasoning" "message" "function_call" "function_call_output"]
                 (map |($ :type) items)) (string/format "%j" items))
  (assert (= "enc" (get-in items [2 :encrypted_content])))
  (assert (all |(nil? ($ :id)) (slice items 1)) "replayed items carry no ids")
  (assert (= "call_1" (get-in items [4 :call_id])))
  (assert (= "call_1" (get-in items [5 :call_id])))
  # A new user message starts a new turn of the same thread.
  (def later (json-decode (get-in next-turn [:headers :x-codex-turn-metadata])))
  (assert (not= (metadata :turn_id) (later :turn_id)) "a user message starts a turn")
  (assert (= (metadata :thread_id) (later :thread_id)))

  # --- An agent.db login whose token the backend refuses: renewed natively (OMP's
  # auth-recovery refresh) and the request retried once with the new token.
  (def home (make-home "db-home"))
  (def db (string home "/.omp/agent/agent.db"))
  (def now (math/floor (* 1000 (os/clock :realtime))))
  (sqlite db (string (slurp "tests/fixtures/omp/agent-db.sql")
                     "DELETE FROM auth_credentials;"
                     "INSERT INTO auth_credentials (id, provider, credential_type, data, identity_key) VALUES "
                     "(1, 'openai-codex', 'oauth', '{\"access\":\"" stale-token "\",\"refresh\":\"cx-refresh\",\"expires\":" (+ now 3600000)
                     ",\"accountId\":\"acct-1\"}', 'account:acct-1');"))
  (def [recovered]
    (run-child {"HOME" home "OMP_OAUTH_ENDPOINTS" (string "openai-codex=" origin)}
               (string turn ``
(do
  (unless (= "omp:openai-codex" (get-in registry [:providers :openai-codex :credential])) (eprint "not the login") (os/exit 1))
  (def facts (string/format "%j" (map native/credential-info ["omp:openai-codex" "OPENAI_CODEX_OAUTH_TOKEN"])))
  (each secret ["e30." "eyJ" ".stale" ".fresh" "cx-refresh"]
    (when (string/find secret facts) (eprint "a token in the facts: " secret) (os/exit 1)))
  (send {:messages [{:role :user :content [{:type :text :text "hi"}]}]}))
``)))
  (def headers (recovered :headers))
  (assert (= "fresh" (headers :authorization)) "retried with the renewed token")
  (assert (= "acct-1" (headers :chatgpt-account-id)))
  (assert (= "eu" (headers :x-openai-internal-codex-residency)) "the renewed token's residency")
  (assert (nil? (get-in recovered [:body :prompt_cache_key])) "no session, no cache key")
  (assert (nil? (headers :x-client-request-id)))
  (def data (sqlite db "SELECT data FROM auth_credentials WHERE id = 1"))
  (assert (peg/match ~(* `{"access":"e30.` (thru `.fresh","refresh":"cx-refresh-2","expires":`) :d+ `,"accountId":"acct-1"}` -1) data)
          "the renewed login is written back")
  (print "Codex lane passed"))
