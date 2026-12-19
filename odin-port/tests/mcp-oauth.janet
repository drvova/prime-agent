# MCP OAuth login (agent/mcp.janet, oauth.odin) against the fixture OAuth server and
# protected MCP endpoint of tests/mcp-http-server.janet: discovery (the 401's
# resource_metadata pointer, protected-resource and authorization-server metadata on another
# origin), dynamic registration and a configured clientId with an {"env": NAME} secret,
# PKCE and state (a forged state and a code issued for another verifier both fail), the
# token exchange, refresh before expiry and after a 401 (and a token another process
# refreshed adopted without a new grant), origin binding, logout, the trust gate, and that
# neither Janet nor cells nor the transcript see a token.
# A daemon (`serve`, so the login's address reaches a client as a question; the test is
# both user and browser) runs cells through the scripted model of tests/http-server.janet;
# a child host shares its PRIME_DATA for the checks made from host Janet.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def model-origin (string "http://127.0.0.1:" port))

(defn- get-body [url]
  (def body @"")
  (def r (http-stream {:url url :method "GET"} (fn [_ chunk] (buffer/push body chunk) nil)))
  [(r :status) (string body)])

(defn- unescape [s]
  (first (peg/match ~(% (any (+ (* "%" (/ (<- 2) ,|(string/from-bytes (scan-number $ 16)))) (<- 1)))) s)))

(defn- query-param [url name]
  (when-let [m (peg/match ~(* (thru "?") (any (* (not (* ,name "=")) (thru "&"))) ,name "=" (<- (to (+ "&" -1)))) url)]
    (unescape (first m))))

(defn- child [mcp-origin]
  (def data (os/getenv "PRIME_DATA"))
  (def other (string/replace "127.0.0.1" "localhost" mcp-origin))
  (defn fixture-state [] (json-decode ((get-body (string mcp-origin "/state")) 1)))
  # Host Janet cannot read the store; the secret left the environment.
  (def store (string data "/mcp-oauth.json"))
  (assert (string/find "not readable from Janet" (try (slurp store) ([e] e))) "the store is guarded")
  (assert (string/find "not readable from Janet" (try (file/open store :r) ([e] e))))
  (assert (nil? (os/getenv "MCP_CLIENT_SECRET")) "the client secret was scrubbed")
  (assert (= :valid (native/oauth-status "mcp:secure")) "another process's login is read from the store")
  (assert (= :none (native/oauth-status "mcp:plain")))
  # Origin binding: the token goes to the MCP server's origin only.
  (assert (native/credential-bound? "mcp:secure" (string mcp-origin "/oauth-mcp")))
  (assert (not (native/credential-bound? "mcp:secure" (string other "/oauth-mcp"))) "not to the authorization server's origin")
  (assert (string/find "not bound" (try (native/http-open {:url (string other "/oauth-mcp") :credential "mcp:secure"
                                                           :auth {:header "authorization" :prefix "Bearer "}})
                                     ([e] e))))
  (def mcp (load-mcp))
  (assert (not (string/find "client-secret-value" (string/format "%q" mcp))) "Janet holds no client secret")
  # Seventh review: discovery's requests (native/http-open :oauth-server) connect under the
  # server's OAuth address policy, decided natively from its configuration: anywhere at its
  # configured origin, elsewhere public addresses only, loopback too when that server is local.
  (defn status-of [request]
    (def id (native/http-open (merge {:method "GET" :url (string mcp-origin "/state")} request)))
    (defer (native/http-close id)
      (var r (native/http-read id))
      (while (not (r :done)) (native/http-wait id) (set r (native/http-read id)))
      (or (r :error) (r :status))))
  (assert (string/has-prefix? "address not allowed" (status-of {:oauth-server "plain"})) "not an OAuth server: public only")
  (assert (string/has-prefix? "address not allowed" (status-of {:oauth-server "unknown"})))
  (assert (= 200 (status-of {:oauth-server "secure"})) "the configured origin")
  (assert (= 200 (status-of {:url (string other "/state") :oauth-server "secure"})) "loopback: the configured server is local")
  (assert (= 200 (status-of {})))
  (def moved (new-mcp {:secure {:type "http" :url (string other "/oauth-mcp") :oauth true}} ((native/mcp-servers) :credentials)))
  (assert (string/find "not bound" (try (mcp-tools moved "secure") ([e] e))) "a server pointed elsewhere gets no token")
  (defer (mcp-close mcp)
    # A refused token (revoked at the server) is refreshed once and the request sent again.
    (def before ((fixture-state) :oauth))
    (get-body (string mcp-origin "/oauth/revoke"))
    (assert (deep= @{:sum 7} (mcp-call-tool mcp "secure" "add" {:a 3 :b 4})))
    (def after (fixture-state))
    (assert (= (+ 1 (before :refreshes)) (get-in after [:oauth :refreshes])) "one refresh after the 401")
    (assert (index-of "revoked" (after :seen-oauth)) "the revoked token was refused first")
    # Logout forgets the login, here and (through the store) in the daemon.
    (assert (native/oauth-logout "mcp:pinned"))
    (assert (= :none (native/oauth-status "mcp:pinned")))
    (assert (string/find "ask the user to log in" (try (mcp-tools mcp "pinned") ([e] e))))
    (assert (not (native/oauth-logout "mcp:pinned")) "nothing left to forget"))
  (print "MCP OAuth child checks passed"))

(defn- remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))

(defn- read-port [proc]
  (def out @"")
  (ev/with-deadline 10
    (while (not (peg/match '(* "port " (some :d) "\n") out))
      (unless (:read (proc :out) 64 out) (error "the MCP fixture exited"))))
  (string/trim (string/slice out 5)))

(defn- eventually [what f]
  (var ok nil)
  (for _ 0 400 (unless ok (set ok (f)) (unless ok (ev/sleep 0.025))))
  (assert ok what)
  ok)

(defn- parent []
  (def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-mcp-oauth-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
  (def work (string base "/work"))
  # The data directory lies inside the cells' root, so a cell could name the store.
  (def data (string work "/.prime"))
  (os/mkdir base)
  (os/mkdir work)
  (os/mkdir data)
  (def fixture (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/mcp-http-server.janet"] :pe
                         (merge (os/environ) {"MCP_FIXTURE_PORT" "0" :out :pipe})))
  (def model (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
  (var daemon nil)
  (defer (do (each p [fixture model daemon] (when p (os/proc-kill p) (os/proc-wait p))) (remove-tree base))
    (def mcp-origin (string "http://127.0.0.1:" (read-port fixture)))
    (defn fixture-state [] (json-decode ((get-body (string mcp-origin "/state")) 1)))
    (eventually "model fixture did not start" |(= 200 ((get-body (string model-origin "/ready")) 0)))
    (spit (string data "/mcp.json")
          (json-encode {:mcpServers
                        {:secure {:type "http" :url (string mcp-origin "/oauth-mcp") :oauth true}
                         :pinned {:type "http" :url (string mcp-origin "/oauth-mcp") :oauth true :clientId "pre-registered"
                                  :clientSecret {:env "MCP_CLIENT_SECRET"} :scopes "mcp.read"}
                         :plain {:type "http" :url (string mcp-origin "/json")}
                         :leaky {:type "http" :url (string mcp-origin "/oauth-mcp") :oauth true :clientSecret "literal"}}}))
    (spit (string data "/providers.jdn")
          (string/format "%j" [{:id :script :protocol :openai-chat :endpoint (string model-origin "/script")
                                :credential "PRIME_TEST_KEY"}]))
    (def env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" data "HOME" base "PATH" (os/getenv "PATH") "PI_OFFLINE" "1"
              "PRIME_TEST_KEY" "test-secret" "PRIME_CREDENTIAL_BINDINGS" (string "PRIME_TEST_KEY=" model-origin)
              "MCP_CLIENT_SECRET" "client-secret-value"})
    (def socket (string base "/d.sock"))
    (set daemon (os/spawn [(os/getenv "PRIME_ODIN") "serve" "--socket" socket] :pe (merge env {:err :pipe})))
    (eventually "daemon did not start" |(os/stat socket))
    (def store (string data "/mcp-oauth.json"))
    (assert (= "rw-------" (os/stat store :permissions)) "the store is created 0600")
    (def everything @[]) # every message the client saw, for the leak check
    (var browse nil) # what the "user" does with the next login question
    (var asked nil)
    (defn turn [text &opt untrusted]
      (def seen @[])
      (def done (daemon-request socket (merge {:type "prompt" :session "s" :text text :cwd work :provider "script"
                                               :model "m" :access "shell"}
                                              (if untrusted {:untrusted untrusted} {}))
                                (fn [m]
                                  (array/push seen m)
                                  (array/push everything (json-encode (put (table/clone m) :send nil)))
                                  (when (= "question" (m :type))
                                    (set asked m)
                                    ((m :send) {:type "answer" :id (m :id) :answer (browse m)})))))
      (assert (= "complete" (done :status)) (string/format "%q" seen))
      (string/join (keep |(when (= "tool-result" ($ :type)) ($ :text)) seen) "\n"))
    (defn login-url [question] (first (peg/match '(* (thru "there:\n  ") (<- (to "\n"))) (question :text))))
    # The user opens the address; the browser follows the redirect to the listener.
    (defn browser [question]
      (def [status location] (get-body (login-url question)))
      (assert (= 302 status) location)
      # Seventh review: a request to the listener without the login's state (a page or a
      # local process that found the port) is refused and does not end the login.
      (def wrong (string/replace (string "state=" (query-param location "state")) "state=forged" location))
      (assert (= 400 ((get-body wrong) 0)) "a wrong state is refused")
      (assert (= 400 ((get-body (first (string/split "?" location))) 0)) "no state is refused")
      (def [back page] (get-body location))
      (assert (and (= 200 back) (string/find "authentication completed" page)) page)
      "yes")

    # The trust gate: an untrusted turn cannot start a login, and nobody is asked.
    (set browse (fn [_] (error "an untrusted turn asked the user")))
    (assert (string/find "refused for an untrusted turn: mcp-reload"
                         (turn `RUN:(mcp-reload "secure" :login true)` "webhook")))
    # Before a login the server's credentials are unavailable; a literal secret is refused.
    (def unavailable (turn `RUN:(mcp-call "secure" "add" {:a 1 :b 2})`))
    (assert (string/find "ask the user to log in" unavailable) unavailable)
    (assert (string/find "carries a secret" (turn `RUN:(mcp-reload "leaky" :login true)`)))
    (assert (string/find "does not log in with OAuth" (turn `RUN:(mcp-reload "plain" :login true)`)))

    # A pasted redirect whose state is not the login's.
    (set browse (fn [q] (string "http://localhost:53700/callback?code=forged&state=" (query-param (login-url q) "state") "x")))
    (def mismatch (turn `RUN:(mcp-reload "secure" :login true)`))
    (assert (and (string/find `"failed"` mismatch) (string/find "OAuth state mismatch" mismatch)) mismatch)
    (assert (= "confirm" (asked :kind)))
    (assert (string/find "[login] Log in to the MCP server 'secure'" (asked :text)) (asked :text))
    # A code issued for another PKCE challenge (an attacker's), delivered with the right state.
    (set browse (fn [q]
                  (def url (login-url q))
                  (def forged (string (first (string/split "?" url)) "?client_id=" (query-param url "client_id")
                                      "&redirect_uri=" (query-param url "redirect_uri") "&response_type=code"
                                      "&code_challenge=attacker-challenge&code_challenge_method=S256&state="
                                      (query-param url "state") "&resource=" (query-param url "resource")))
                  (def [_ location] (get-body forged))
                  (get-body location)
                  "yes"))
    (def forged (turn `RUN:(mcp-reload "secure" :login true)`))
    (assert (string/find "the token endpoint refused the request (HTTP 400)" forged) forged)
    (assert (index-of "pkce" (get-in (fixture-state) [:oauth :failures])) "the server saw a wrong verifier")
    (assert (zero? (get-in (fixture-state) [:oauth :logins])))

    # The login: discovery found the protected resource's scopes and audience, the client
    # was registered, the code exchanged with the verifier. Its token expires within the
    # buffer, so the first call refreshes it.
    (get-body (string mcp-origin "/oauth/control?expires=60"))
    (set browse browser)
    (def login (turn `RUN:(mcp-reload "secure" :login true)`))
    (assert (string/find `"logged_in"` login) login)
    (assert (not (string/find "state=" login)) "the cell never sees the login's address")
    (def url (login-url asked))
    (assert (= "S256" (query-param url "code_challenge_method")))
    (assert (string/has-prefix? "http://127.0.0.1:" (query-param url "redirect_uri")))
    (def after-login ((fixture-state) :oauth))
    (assert (= 1 (after-login :logins)))
    (assert (>= (after-login :registered) 1))
    (assert (= "mcp.read mcp.write" (last (after-login :scopes))) "scopes from the protected-resource metadata")
    (assert (= (string mcp-origin "/oauth-mcp") (last (after-login :resources))) "the resource indicator")
    (def stored (json-decode (slurp store)))
    (def entry (get stored (keyword "mcp:secure")))
    (assert (and (= "oauth" (entry :type)) (= (string mcp-origin "/oauth-mcp") (entry :endpoint)) (= "exact" (entry :audienceMode))
                 (string/has-suffix? "/as/token" (entry :tokenEndpoint)) (string/has-prefix? "client-" (entry :clientId)))
            "Rust's auth.json entry shape")
    (def first-call (turn `RUN:(mcp-call "secure" "add" {:a 2 :b 3})`))
    (assert (string/find "sum" first-call) first-call)
    (def refreshed ((fixture-state) :oauth))
    (assert (= 1 (refreshed :refreshes)) "the expiring token was refreshed before the call")
    (assert (= "ok" (last ((fixture-state) :seen-oauth))))
    (assert (string/find "5" (turn `RUN:((mcp-call "secure" "add" {:a 2 :b 3}) :sum)`)))

    # A configured client: no registration, its secret sent to the token endpoint only.
    (get-body (string mcp-origin "/oauth/control?expires=3600"))
    (def registered (refreshed :registered))
    (assert (string/find `"logged_in"` (turn `RUN:(mcp-reload "pinned" :login true)`)))
    (assert (= "pre-registered" (query-param (login-url asked) "client_id")))
    (assert (= "mcp.read" (last (get-in (fixture-state) [:oauth :scopes]))) "configured scopes win")
    (assert (= registered (get-in (fixture-state) [:oauth :registered])))
    (assert (pos? (get-in (fixture-state) [:oauth :secret-checked])))
    (assert (string/find "2" (turn `RUN:((mcp-call "pinned" "add" {:a 1 :b 1}) :sum)`)))
    # Cells cannot read the store.
    (assert (string/find "not reachable from cells" (turn `RUN:(fs-read ".prime/mcp-oauth.json")`)))

    # Under `run` a login is asked through its in-process daemon's line client, answered on
    # stdin (here at its end, so nobody answers); like a cell's ask it counts against the
    # cell's 16 questions to the user (MAX_CELL_QUESTIONS), whichever way it is asked.
    (defn run-cell [code]
      (def out (string base "/run.out"))
      (with [f (file/open out :w)]
        (with [none (file/open "/dev/null" :r)]
          (os/execute ["setsid" (os/getenv "PRIME_ODIN") "run" "--provider" "script" "--model" "m" "--session" "terminal" code]
                      :pe (merge env {:in none :out f :err f}))))
      (slurp out))
    (def unanswered (run-cell `RUN:(mcp-reload "secure" :login true)`))
    (assert (string/find "interactive login is not available" unanswered) unanswered)
    (def capped (run-cell `RUN:(repeat 16 (ask "Again?")) (mcp-reload "secure" :login true)`))
    (assert (string/find "too many questions to the user in one cell" capped) capped)

    # A second process: guarded store, origin binding, a 401's refresh, logout.
    (def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
    (def child-out (string base "/child.out"))
    (def status (os/execute [(os/getenv "PRIME_ODIN") ;modules "tests/support.janet" "tests/mcp-oauth.janet"] :pe
                            (merge env {"MCP_OAUTH_CHILD" mcp-origin "PRIME_APPROVAL_KEY_FILE" (string base "/approval.key")
                                        :out (file/open child-out :w)})))
    (assert (= 0 status) "the child's checks failed")
    # The daemon's token was revoked; the child's refresh is adopted from the store, no new grant.
    (def grants (get-in (fixture-state) [:oauth :refreshes]))
    (assert (string/find "10" (turn `RUN:((mcp-call "secure" "add" {:a 5 :b 5}) :sum)`)))
    (assert (= grants (get-in (fixture-state) [:oauth :refreshes])) "another process's refresh is adopted")
    (assert (string/find "ask the user to log in" (turn `RUN:(mcp-call "pinned" "add" {:a 1 :b 1})`))
            "a logout elsewhere applies here")
    (assert (zero? (get-in (fixture-state) [:oauth :bearer-elsewhere])) "no bearer token reached the OAuth server or metadata")
    # A stored login that does not name its token endpoint (Rust's auth.json may omit it) is
    # not refreshed: its refresh token would go wherever the server's metadata now points.
    (def logins (json-decode (slurp store)))
    (def secure (keyword "mcp:secure"))
    (put logins secure (merge (struct ;(kvs (logins secure)) :expires 0) {:tokenEndpoint nil}))
    (put logins secure (table/to-struct (tabseq [[k v] :pairs (logins secure) :when (not= k :tokenEndpoint)] k v)))
    (spit store (json-encode logins))
    (def refreshes (get-in (fixture-state) [:oauth :refreshes]))
    (def unbound (turn `RUN:(mcp-call "secure" "add" {:a 1 :b 1})`))
    (assert (string/find "does not name its token endpoint" unbound) unbound)
    (assert (= refreshes (get-in (fixture-state) [:oauth :refreshes])) "no refresh was sent")

    # No token, refresh token or client secret in what the client saw, the transcript, the
    # daemon's output or the child's.
    (os/proc-kill daemon)
    (def err-text (string (:read (daemon :err) :all)))
    (os/proc-wait daemon)
    (set daemon nil)
    (def transcript (string/join (seq [f :in (os/dir (string data "/sessions"))] (slurp (string data "/sessions/" f)))))
    (def issued (get-in (fixture-state) [:oauth :issued]))
    (assert (>= (length issued) 8))
    (each secret [;issued "client-secret-value"]
      (each [what text] [["messages" (string/join everything)] ["transcript" transcript] ["daemon" err-text]
                         ["child" (slurp child-out)]]
        (assert (not (string/find secret text)) (string "a secret reached the " what))))
    (assert (string/find "MCP OAuth child checks passed" (slurp child-out)))
    # Seventh review: a store is guarded even in a process that configures no OAuth server
    # (here no mcp.json at all): it may still hold logins.
    (def bare (string work "/bare"))
    (os/mkdir bare)
    (spit (string bare "/mcp-oauth.json") (slurp store))
    (os/chmod (string bare "/mcp-oauth.json") 8r600)
    (def bare-out (string base "/bare.out"))
    (assert (= 0 (os/execute [(os/getenv "PRIME_ODIN") ;modules "tests/support.janet" "tests/mcp-oauth.janet"] :pe
                             (merge env {"MCP_OAUTH_UNCONFIGURED" "1" "PRIME_DATA" bare
                                         "PRIME_APPROVAL_KEY_FILE" (string base "/approval.key")
                                         :out (file/open bare-out :w)})))
            (slurp bare-out))
    (assert (string/find "MCP OAuth unconfigured checks passed" (slurp bare-out)))
    (print "MCP OAuth fixtures passed")))

# A process whose mcp.json configures no OAuth server, over a store that holds logins.
(defn- unconfigured []
  (def data (os/getenv "PRIME_DATA"))
  (def store (string data "/mcp-oauth.json"))
  (assert (string/find "not readable from Janet" (try (slurp store) ([e] e))) "the store is guarded")
  (def s (open-eval-session :timeout 10 :limits {:root data :access :read}))
  (defer (close-eval-session s)
    (def r (eval-cell s `(fs-read "mcp-oauth.json")`))
    (assert (and (not (r :ok)) (string/find "not reachable from cells" (r :error))) (string/format "%q" r)))
  (print "MCP OAuth unconfigured checks passed"))

(cond
  (os/getenv "MCP_OAUTH_CHILD") (child (os/getenv "MCP_OAUTH_CHILD"))
  (os/getenv "MCP_OAUTH_UNCONFIGURED") (unconfigured)
  (parent))
