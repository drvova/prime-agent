(use ./harness)
(import ../src/session :as session)
(import ../src/log :as log)
(import ../src/types :as types)
(import ../src/auth :as auth)
(import ../src/mcp_client :as mcp)
(import ../src/mcp :as kernel-mcp)
(import ../src/mcp_oauth :as mcp-oauth)
(import ../src/mcp_transforms :as transforms)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/std/sha256 :as sha256)
(use ../src/std/deadline)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-mcp-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def fixture (string (os/cwd) "/test/mcp-fixture-server.janet"))
(def janet (dyn *executable*))
(var dirs 0)

(defn fresh-dir []
  (def d (string tmp "/" (++ dirs)))
  (os/mkdir d)
  d)

(defn scope [&opt env]
  (types/make-scope :cwd tmp :env (merge {"PATH" (os/getenv "PATH") "HOME" tmp} (or env {})) :session-id "t"))

(defn stdio [log & mode] {:command janet :args [fixture log ;mode]})

(defn log-lines [path] (if (os/stat path) (filter |(not (empty? $)) (string/split "\n" (slurp path))) @[]))

(defn op
  ```One host call to the manager from a kernel that has applied every
  namespace change and printed every [mcp] line before it:
  {:value|:error :namespaces :seen :notice :lines-seen}.```
  [m operation &opt payload]
  (mcp/handle m "mcp" {:operation operation :payload (or payload {}) :seen (length (m :changes))
                       :lines-seen (mcp/lines-end m)}))

(defn wait-for
  "Wait until (ready) holds, checking as the event loop turns; an error after `secs`."
  [secs ready]
  (def deadline (+ (os/clock :monotonic) secs))
  (while (not (ready))
    (when (> (os/clock :monotonic) deadline) (error "the condition never held"))
    (ev/sleep 0.01)))

(defn value [r] (if (r :error) (errorf "unexpected error: %s" (r :error)) (r :value)))

# ------------------------------------------------------------------
# stdio servers

(deftest a-stdio-server-opens-on-first-use-and-lists-every-page
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope) {:fixture (stdio log)}))
  (defer (mcp/close m)
    (is= @[] (log-lines log))
    (def r (op m "list_tools" {:server "fixture"}))
    (is= @["echo" "pid" "fail" "hang" "shape" "ask" "secret"] (map |($ :name) (r :value)))
    (is (string/find "[mcp] fixture is mounted: call its tools as functions from the next cell: (fixture/echo :message), (fixture/pid)" (r :notice))
        (r :notice))
    (is= [["fixture" :define (r :value)]] (r :namespaces))
    # The second listing reuses the connection and announces nothing.
    (def again (op m "list_tools" {:server "fixture"}))
    (is= nil (again :notice))
    (is= @["initialize" "initialized" "tools/list" "tools/list"] (log-lines log))))

(deftest tools-resources-and-prompts-reach-the-server-in-order
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope) {:fixture (stdio log)}))
  (defer (mcp/close m)
    (is= "hi" (value (op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "hi"}})))
    (is= {:rows 2 :tags ["a" "b"]} (value (op m "call_tool" {:server "fixture" :tool "shape"})))
    (is= "answered" (value (op m "call_tool" {:server "fixture" :tool "ask"})))
    (is= @[{:uri "memo://one" :name "one"}] (value (op m "list_resources" {:server "fixture"})))
    (is= @[{:uriTemplate "memo://{name}" :name "memo"}] (value (op m "list_resource_templates" {:server "fixture"})))
    (is= {:contents [{:uri "memo://one" :text "the first memo"}]}
         (value (op m "read_resource" {:server "fixture" :uri "memo://one"})))
    (is= @[{:name "greet" :arguments [{:name "who" :required true}]}] (value (op m "list_prompts" {:server "fixture"})))
    (is= {:messages [{:role "user" :content {:type "text" :text "Greet Ada"}}]}
         (value (op m "get_prompt" {:server "fixture" :name "greet" :arguments {"who" "Ada"}})))
    (is= @["initialize" "initialized" "tools/list" "tools/list" "call echo" "call shape" "call ask"
           "resources/list" "resources/templates/list" "resources/read" "prompts/list" "prompts/get"]
         (log-lines log))))

(deftest refusals-name-what-went-wrong
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope) {:fixture (merge (stdio log) {:disabledTools ["pid"]}) :off {:command "x" :enabled false}}))
  (defer (mcp/close m)
    (defn err [operation payload] ((op m operation payload) :error))
    (is= "the tool refused" (err "call_tool" {:server "fixture" :tool "fail"}))
    (is= "the MCP server answered with error -32002: Resource not found"
         (err "read_resource" {:server "fixture" :uri "memo://none"}))
    (is= "MCP tool 'pid' is disabled for server 'fixture'" (err "call_tool" {:server "fixture" :tool "pid"}))
    (is= "MCP server 'fixture' has no tool 'nope'" (err "call_tool" {:server "fixture" :tool "nope"}))
    (is= "MCP server 'ghost' is not declared in the user's settings" (err "list_tools" {:server "ghost"}))
    (is= "MCP server 'off' is disabled" (err "list_tools" {:server "off"}))
    # A disabled tool is not listed either.
    (is (not (find |(= ($ :name) "pid") (value (op m "list_tools" {:server "fixture"})))))
    # An argument the schema does not list is refused before it is sent.
    (is= `unknown argument "mesage". Did you mean "message"? echo accepts "message"`
         (err "call_tool" {:server "fixture" :tool "echo" :arguments {"mesage" "x"}}))
    (is (not (index-of "call echo" (log-lines log))))))

(deftest a-subscribed-resource-change-is-a-line-for-the-next-cell
  (def m (mcp/manager (scope) {:fixture (stdio (string (fresh-dir) "/log"))}))
  (defer (mcp/close m)
    (value (op m "subscribe_resource" {:server "fixture" :uri "memo://one"}))
    # The server's updates arrive before its answer to the call.
    (def r (op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "touch"}}))
    (is= (string "[mcp] fixture: resource memo://one changed; read it again with (mcp-list \"fixture\" :kind \"resources\" :uri \"memo://one\")\n"
                 "[mcp] fixture: its resource list changed; (mcp-list \"fixture\" :kind \"resources\") lists it\n")
         (r :notice))
    (value (op m "unsubscribe_resource" {:server "fixture" :uri "memo://one"}))
    (def quiet (op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "touch"}}))
    (is= "[mcp] fixture: its resource list changed; (mcp-list \"fixture\" :kind \"resources\") lists it\n" (quiet :notice))))

(deftest a-changed-tool-list-is-listed-again-on-next-use
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope) {:fixture (stdio log)}))
  (defer (mcp/close m)
    (value (op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "relist"}}))
    (def r (op m "call_tool" {:server "fixture" :tool "added"}))
    (is= "added" (r :value))
    (is (string/find "[mcp] fixture changed its tools" (r :notice)) (r :notice))
    (is= ["fixture" :define] (slice (first (r :namespaces)) 0 2))
    (is (find |(= ($ :name) "added") (get-in r [:namespaces 0 2])))))

(defn cell-reader
  ```A kernel's view between cells: each call is one cell's
  {:changes :notice}, the lines it has not printed before.```
  [m]
  (var seen 0)
  (fn []
    (def told (mcp/between-cells m))
    (def u (kernel-mcp/unprinted told seen))
    (set seen (u :lines-seen))
    {:changes (told :changes) :notice (u :notice)}))

(deftest a-changed-tool-list-is-relisted-in-the-background-and-told-between-cells
  (def m (mcp/manager (scope) {:fixture (stdio (string (fresh-dir) "/log"))}))
  (def next-cell (cell-reader m))
  (defer (mcp/close m)
    (is= {:changes [] :notice nil} (next-cell))
    (is= @[{:server "fixture" :tools @["echo" "pid" "fail" "hang" "shape" "ask" "secret"]}]
         (map |{:server ($ :server) :tools (map (fn [t] (t :name)) ($ :tools))} (mcp/settle m)))
    (def mounted (next-cell))
    (is (string/has-prefix? "[mcp] fixture is mounted" (mounted :notice)) (mounted :notice))
    (is= nil ((next-cell) :notice))
    (value (op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "relist"}}))
    # No call follows: the server's notice alone has the tools listed again.
    (wait-for 10 |(= 2 (length (m :changes))))
    (def relisted (next-cell))
    (is (string/has-prefix? "[mcp] fixture changed its tools" (relisted :notice)) (relisted :notice))
    (is (find |(= ($ :name) "added") (get-in relisted [:changes 1 2])))))

(deftest each-kernel-prints-every-mcp-line-once
  # A parent's kernel and a child's share one client: a line one prints is
  # still the other's to print, once; a kernel started later prints from its start.
  (def m (mcp/manager (scope) {:fixture (stdio (string (fresh-dir) "/log"))}))
  (def parent (cell-reader m))
  (def child (cell-reader m))
  (defer (mcp/close m)
    (mcp/settle m)
    (def mounted ((child) :notice))
    (is (string/has-prefix? "[mcp] fixture is mounted" mounted) mounted)
    (is= nil ((child) :notice))
    (is= mounted ((parent) :notice))
    (is= nil ((parent) :notice))
    (is= {:notice nil :lines-seen 1} (kernel-mcp/unprinted (mcp/between-cells m) (mcp/lines-end m)))))

(deftest a-call-past-its-time-is-cancelled
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope) {:fixture (merge (stdio log) {:callTimeoutMs 300})}))
  (defer (mcp/close m)
    (is= "MCP server 'fixture' did not answer tools/call within 300 ms"
         ((op m "call_tool" {:server "fixture" :tool "hang"}) :error))
    # The server hears the cancel before it answers the next request.
    (value (op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "after"}}))
    (is= ["call hang" "cancelled 4" "call echo"] (slice (log-lines log) 4))))

(deftest a-wait-for-a-busy-server-that-times-out-leaves-it-free
  (def m (mcp/manager (scope) {:fixture (merge (stdio (string (fresh-dir) "/log")) {:callTimeoutMs 500})}))
  (defer (mcp/close m)
    (value (op m "list_tools" {:server "fixture"}))
    (def held (ev/chan 1))
    (ev/go (fn [] (ev/give held (op m "call_tool" {:server "fixture" :tool "hang"}))) nil (ev/chan 1))
    # The background listing waits on the busy server and gives up first.
    (is= [{:server "fixture" :error "Timeout: no tool listing within 50 ms"}]
         (tuple ;(value (op m "status" {:servers ["fixture"] :timeout-ms 50}))))
    (ev/take held)
    (is= {:value "free"}
         (within 10 |(struct :value ((op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "free"}}) :value))))))

(deftest a-server-that-dies-at-startup-shows-its-stderr-redacted
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope) {:fixture (stdio log "crash")}))
  (def e ((op m "list_tools" {:server "fixture"}) :error))
  (is (string/has-prefix? "MCP stdio server 'fixture' failed during startup (" e) e)
  (is (string/has-suffix? " Stderr tail:\nwarming up\nfixture: cannot open [REDACTED]" e) e)
  (is (not (string/find log e))))

(deftest a-write-to-a-server-that-is-gone-is-an-error-not-sigpipe
  # A server that exits before the client's first write (the race above can
  # go either way) leaves a pipe with no reader: the write fails, and this
  # process lives on.
  (def p (os/spawn ["/bin/true"] :p {:in :pipe}))
  (os/proc-wait p)
  (throws (ev/write (p :in) "{}\n") "Broken pipe"))

(deftest a-server-that-never-answers-times-out-at-startup
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope) {:fixture (merge (stdio log "mute") {:startupTimeoutMs 400})}))
  (def e ((op m "list_tools" {:server "fixture"}) :error))
  (is (string/has-prefix? "MCP stdio server 'fixture' failed during startup (MCP server 'fixture' did not finish starting within 400 ms)" e) e)
  # Its process group is gone.
  (def pid (scan-number (first (log-lines log))))
  (is (not (os/stat (string "/proc/" pid "/status"))) "the mute server was killed"))

(deftest a-server-still-starting-stops-when-its-session-closes
  # Its startup timeout is a minute away: the close ends the start at once.
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope) {:fixture (merge (stdio log "mute") {:startupTimeoutMs 60000})}))
  (def listed (ev/chan 1))
  (ev/go (fn [] (ev/give listed (op m "list_tools" {:server "fixture"}))) nil (ev/chan 1))
  (wait-for 5 |(not (empty? (log-lines log))))
  (def pid (scan-number (first (log-lines log))))
  (mcp/close m)
  (def r (ev/with-deadline 5 (ev/take listed)))
  (is (string/find "closed its connection" (r :error)) (r :error))
  (is (not (os/stat (string "/proc/" pid "/status"))) "the starting server was killed"))

(deftest the-background-listing-starts-every-server-at-once-within-its-startup-timeout
  # Two servers that never answer: both start before either's startup
  # timeout ends (one after the other, the second would start 6 s later),
  # and each listing fails on its own timeout.
  (def logs (map (fn [_] (string (fresh-dir) "/log")) [1 2]))
  (def m (mcp/manager (scope) {:one (merge (stdio (logs 0) "mute") {:startupTimeoutMs 6000})
                               :two (merge (stdio (logs 1) "mute") {:startupTimeoutMs 6000})}))
  (def settled (ev/chan 1))
  (ev/go (fn [] (ev/give settled (mcp/settle m))) nil (ev/chan 1))
  (defer (mcp/close m)
    (wait-for 5 (fn [] (all |(not (empty? (log-lines $))) logs)))
    (is= @[["one" true] ["two" true]]
         (map |[($ :server) (truthy? (string/find (string "MCP server '" ($ :server) "' did not finish starting within 6000 ms") ($ :error)))]
              (ev/take settled)))))

(defn running?
  "Whether process `pid` runs (a zombie waiting to be reaped has ended)."
  [pid]
  (def status (try (slurp (string "/proc/" pid "/status")) ([_] nil)))
  (and status (not (string/find "State:\tZ" status))))

(deftest closing-a-stdio-server-ends-its-process-group
  # The server starts a program of its own before it serves; closing the
  # session's connection ends that program with it.
  (def dir (fresh-dir))
  (def child (string dir "/child"))
  (def m (mcp/manager (scope) {:fixture {:command "/bin/sh"
                                         :args ["-c" (string "/bin/sleep 600 & echo $! > " child "; exec \"$0\" \"$1\" \"$2\"")
                                                janet fixture (string dir "/log")]}}))
  (value (op m "list_tools" {:server "fixture"}))
  (def pid (scan-number (string/trim (slurp child))))
  (is (running? pid) "the server's program runs")
  (mcp/close m)
  (wait-for 5 |(not (running? pid))))

(deftest two-sessions-share-one-stdio-server-until-the-last-lets-it-go
  (def log (string (fresh-dir) "/log"))
  (def pool @{})
  (def one (mcp/manager (scope) {:files (stdio log)} :pool pool))
  (def two (mcp/manager (scope) {:files (stdio log)} :pool pool))
  (defn pid [m] (value (op m "call_tool" {:server "files" :tool "pid"})))
  (def pids [(pid one) (pid two)])
  (mcp/close one)
  (def after (pid two))
  (mcp/close two)
  (wait-for 5 |(not (running? (scan-number (pids 0)))))
  (is= [(pids 0) (pids 0) 1 @{}]
       [(pids 1) after (length (filter |(= $ "initialize") (log-lines log))) pool]))

(deftest a-server-resolved-otherwise-or-not-shared-gets-its-own-process
  (def log (string (fresh-dir) "/log"))
  (def pool @{})
  (defn pid-of [extra]
    (def m (mcp/manager (scope) {:files (merge (stdio log) extra)} :pool pool))
    [m (value (op m "call_tool" {:server "files" :tool "pid"}))])
  (def opened (map pid-of [{} {:shared false} {:callTimeoutMs 30000} {}]))
  (defer (each [m] opened (mcp/close m))
    (def [shared unshared other joined] (map last opened))
    (is= [false false true] [(= unshared shared) (= other shared) (= joined shared)])))

(deftest a-shared-servers-resource-update-reaches-only-the-subscribed-session
  (def log (string (fresh-dir) "/log"))
  (def pool @{})
  (def subscribed (mcp/manager (scope) {:files (stdio log)} :pool pool))
  (def toucher (mcp/manager (scope) {:files (stdio log)} :pool pool))
  (defer (do (mcp/close subscribed) (mcp/close toucher))
    (value (op subscribed "subscribe_resource" {:server "files" :uri "memo://one"}))
    (value (op toucher "subscribe_resource" {:server "files" :uri "memo://one"}))
    (value (op toucher "unsubscribe_resource" {:server "files" :uri "memo://one"}))
    (def touched (op toucher "call_tool" {:server "files" :tool "echo" :arguments {"message" "touch"}}))
    (def listed "[mcp] files: its resource list changed; (mcp-list \"files\" :kind \"resources\") lists it\n")
    (is= [listed
          (string "[mcp] files: resource memo://one changed; read it again with (mcp-list \"files\" :kind \"resources\" :uri \"memo://one\")\n" listed)
          1 0]
         [(touched :notice) ((op subscribed "list_tools" {:server "files"}) :notice)
          (length (filter |(= $ "resources/subscribe") (log-lines log)))
          (length (filter |(= $ "resources/unsubscribe") (log-lines log)))])))

(deftest a-settings-env-names-a-variable-of-the-session
  (def log (string (fresh-dir) "/log"))
  (def m (mcp/manager (scope {"SECRET_SOURCE" "from-scope"})
                      {:fixture (merge (stdio log "where") {:env {:FIXTURE_VAR {:env "SECRET_SOURCE"}}})
                       :literal (merge (stdio log "where") {:env {:FIXTURE_VAR "literal"}})}))
  (defer (mcp/close m)
    (is= (string tmp "|from-scope") (value (op m "call_tool" {:server "fixture" :tool "where"})))
    (is= `MCP stdio env values must use {"env": "NAME"} references` ((op m "list_tools" {:server "literal"}) :error))))

(deftest connections-and-search
  (def m (mcp/manager (scope) {:fixture (stdio (string (fresh-dir) "/log")) :ghost {:url "https://ghost.invalid/mcp" :oauth true}
                               :off {:command "x" :enabled false}}))
  (defer (mcp/close m)
    (is= @[{:connectionId "fixture" :transport "stdio" :status "not_connected" :source "settings"}
          {:connectionId "ghost" :transport "http" :status "not_connected" :source "settings"}
          {:connectionId "off" :transport "stdio" :status "disabled" :source "settings"}]
         (value (op m "list_connections")))
    (is= {:truncated false :searched ["fixture"]
          :tools [{:connectionId "fixture" :name "echo" :description "Echo a message"}]
          :unavailable [{:connectionId "ghost"
                         :error "CredentialsUnavailable: credentials for this connection are not available; the user must connect it"}]}
         (value (op m "search_tools" {:query "ECHO" :limit 5})))
    (is= "connected" ((first (value (op m "list_connections"))) :status))
    (is= @[{:server "ghost" :error "CredentialsUnavailable: MCP credentials for 'ghost' are not available. Ask the user to connect it (/mcp login ghost); do not ask them to set environment variables."}]
         (value (op m "status" {:servers ["ghost"] :timeout-ms 5000})))))

# ------------------------------------------------------------------
# Streamable HTTP servers

(defn http-fixture
  ```A streamable-HTTP MCP server on loopback, ported from the Rust tests'
  HTTP fixture: it hands out session S1 and requires it (and the negotiated
  protocol header) afterwards, wants `bearer` when one is given, answers
  `ask` with a stream that asks the client for a ping first, never answers
  `hang`, and records every request as [method rpc-method] in `seen`.
  Every OAuth path of the login test is served too: `oauth` is the issuer's
  public origin. Returns {:url :seen :close}.```
  [&named bearer oauth]
  (def seen @[])
  (def codes @{})
  (def pending (ev/chan 1))
  (defn json-reply [v &opt extra]
    {:status 200 :headers (merge {"Content-Type" "application/json"} (or extra {})) :body (json/encode v)})
  (def server
    (http/serve
      "127.0.0.1" 0
      (fn [req]
        (def path (first (string/split "?" (req :target))))
        (def m (try (json/decode (req :body)) ([_] nil)))
        (array/push seen [(req :method) path (get m :method (when (get m :result) "answer"))])
        (def auth (get-in req [:headers "authorization"]))
        (cond
          (and oauth (= path "/.well-known/oauth-protected-resource/mcp"))
          (json-reply {:resource (string oauth "/mcp") :authorization_servers [oauth]})
          (and oauth (= path "/.well-known/oauth-authorization-server"))
          (json-reply {:issuer oauth :authorization_endpoint (string oauth "/authorize")
                       :token_endpoint (string oauth "/token") :registration_endpoint (string oauth "/register")})
          (and oauth (= path "/register")) (json-reply {:client_id "client-1"})
          (and oauth (= path "/token"))
          (let [form (req :body)
                code (get (peg/match ~(* (thru "code=") (<- (some (if-not "&" 1)))) form) 0)]
            (cond
              (and code (codes code) (string/find "code_verifier=" form) (string/find "client_id=client-1" form))
              (json-reply {:access_token "issued" :refresh_token "r1" :expires_in 3600})
              (and (string/find "grant_type=refresh_token" form) (string/find "refresh_token=r1" form))
              (json-reply {:access_token "issued" :expires_in 3600})
              {:status 400 :body "bad grant"}))
          (not= path "/mcp") {:status 404}
          (and bearer (not= auth (string "Bearer " bearer)))
          {:status 401 :headers (if oauth {"WWW-Authenticate" (string `Bearer resource_metadata="` oauth `/.well-known/oauth-protected-resource/mcp"`)} {})}
          (= (req :method) "DELETE") {:status 204}
          (= (req :method) "GET") {:status 405}
          (get m :result) {:status 202}
          (nil? (get m :id)) {:status 202}
          (= (m :method) "initialize")
          (json-reply {:jsonrpc "2.0" :id (m :id) :result {:protocolVersion "2025-06-18" :instructions "Remote notes."}}
                      {"Mcp-Session-Id" "S1"})
          (or (not= (get-in req [:headers "mcp-session-id"]) "S1")
              (not= (get-in req [:headers "mcp-protocol-version"]) "2025-06-18"))
          {:status 400 :body "no session"}
          (= (m :method) "tools/list")
          (json-reply {:jsonrpc "2.0" :id (m :id)
                       :result {:tools [{:name "add" :inputSchema {:type "object" :properties {:a {} :b {}}}}
                                        {:name "ask"} {:name "hang"}]}})
          (= (get-in m [:params :name]) "hang") (do (ev/take pending) {:status 500})
          (= (get-in m [:params :name]) "ask")
          {:status 200 :headers {"Content-Type" "text/event-stream"}
           :body (string "data: " (json/encode {:jsonrpc "2.0" :id 77 :method "ping"}) "\n\n"
                         ": keep-alive\n\n"
                         "data: " (json/encode {:jsonrpc "2.0" :id (m :id) :result {:content [{:type "text" :text "asked"}]}}) "\n\n")}
          {:status 200 :headers {"Content-Type" "text/event-stream"}
           :body (string "event: message\ndata: "
                         (json/encode {:jsonrpc "2.0" :id (m :id)
                                       :result {:content [{:type "text"
                                                           :text (string (+ (get-in m [:params :arguments :a])
                                                                            (get-in m [:params :arguments :b])))}]}})
                         "\n\n")}))))
  (def port (in (net/localname server) 1))
  {:url (string "http://127.0.0.1:" port "/mcp") :port port :seen seen :codes codes
   :close (fn [] (ev/give pending true) (:close server))})

(deftest an-http-server-keeps-its-session-and-answers-pings
  (def f (http-fixture))
  (def m (mcp/manager (scope) {:calc {:url (f :url) :callTimeoutMs 400}}))
  (defer ((f :close))
    (is= "5" (value (op m "call_tool" {:server "calc" :tool "add" :arguments {"a" 2 "b" 3}})))
    (is= "asked" (value (op m "call_tool" {:server "calc" :tool "ask"})))
    (is= "MCP server 'calc' did not answer tools/call within 400 ms" ((op m "call_tool" {:server "calc" :tool "hang"}) :error))
    (wait-for 5 |(find |(= ($ 2) "notifications/cancelled") (f :seen)))
    (wait-for 5 |(find |(= ($ 2) "answer") (f :seen)))
    (mcp/close m)
    (is= ["DELETE" "/mcp" nil] (last (f :seen)))
    (is= ["initialize" "notifications/initialized" "tools/list" "tools/call"]
         (tuple/slice (distinct (filter identity (map |($ 2) (slice (f :seen) 0 4))))))))

(deftest an-http-bearer-is-a-stored-credential-bound-to-its-endpoint
  (def dir (fresh-dir))
  (def f (http-fixture :bearer "fresh"))
  (def refreshed @[])
  (defn manager [] (mcp/manager (scope) {:remote {:url (f :url) :oauth true}} :agent-dir dir
                                :refresh (fn [server config stored]
                                           (array/push refreshed (get stored "refresh"))
                                           (merge stored {"access" "fresh" "expires" (+ (* 1000 (os/time)) 3600000)}))))
  (defer ((f :close))
    # A credential stored for another endpoint is not this server's: nothing is sent.
    (auth/set-credential (string dir "/auth.json") "mcp:remote"
                         {"type" "oauth" "access" "stale" "refresh" "r0" "expires" 0 "endpoint" "https://elsewhere.test/mcp"})
    (def m (manager))
    (is (string/has-prefix? "MCP credentials for 'remote' are not available." ((op m "list_tools" {:server "remote"}) :error)))
    (is= @[] (f :seen))
    # One about to expire is refreshed first, and the refreshed one is kept.
    (auth/set-credential (string dir "/auth.json") "mcp:remote"
                         {"type" "oauth" "access" "stale" "refresh" "r0" "expires" 0 "endpoint" (f :url)})
    (is= @["add" "ask" "hang"] (map |($ :name) (value (op m "list_tools" {:server "remote"}))))
    (is= @["r0"] refreshed)
    (is= "fresh" (get-in (auth/load (string dir "/auth.json")) ["mcp:remote" "access"]))
    (mcp/close m)))

(deftest an-oauth-login-stores-a-credential-the-server-takes
  (def dir (fresh-dir))
  (def issuer "https://mcp.example.test")
  (def f (http-fixture :bearer "issued" :oauth issuer))
  # Every request of the flow reaches the fixture: its public HTTPS origin is the loopback server.
  (defn open [method url opts]
    (http/open method (string/replace issuer (string "http://127.0.0.1:" (f :port)) url) opts))
  (def shown @[])
  (defn browser [server url]
    # The user's browser: the authorization server sends it back to the callback with a code.
    (array/push shown server)
    (def state (get (peg/match ~(* (thru "state=") (<- (some (if-not "&" 1)))) url) 0))
    (def port (get (peg/match ~(* (thru "localhost%3A") (<- (some (range "09")))) url) 0))
    (is (string/has-prefix? (string issuer "/authorize?client_id=client-1&") url) url)
    (is (string/find (string "resource=" (string/replace-all ":" "%3A" (string/replace-all "/" "%2F" (string issuer "/mcp")))) url) url)
    (put (f :codes) "the-code" true)
    (def r (http/request "GET" (string "http://127.0.0.1:" port "/callback?code=the-code&state=" state)))
    (is= 200 (r :status)))
  (def m (mcp/manager (scope) {:remote {:url (string issuer "/mcp") :oauth true}} :agent-dir dir :open open :login-ui browser))
  (defer (do (mcp/close m) ((f :close)))
    (is= {:server "remote" :status "logged_in" :message "logged in to remote"} (value (op m "login" {:server "remote"})))
    (is= @["remote"] shown)
    (def stored (get (auth/load (string dir "/auth.json")) "mcp:remote"))
    (is= {"type" "oauth" "access" "issued" "refresh" "r1" "endpoint" (string issuer "/mcp")
          "tokenEndpoint" (string issuer "/token") "clientId" "client-1" "resource" (string issuer "/mcp")
          "issuer" issuer "audienceMode" "exact"}
         (table/to-struct (put (merge stored) "expires" nil)))
    (is= "5" (value (op m "call_tool" {:server "remote" :tool "add" :arguments {"a" 2 "b" 3}})))
    # Without a way to show the user a login, it is unavailable.
    (def headless (mcp/manager (scope) {:remote {:url (string issuer "/mcp") :oauth true}} :agent-dir dir :open open))
    (is= "unavailable" ((value (op headless "login" {:server "remote"})) :status))
    (is= "failed" ((value (op m "login" {:server "ghost"})) :status))))

(deftest a-login-over-the-wire-takes-a-pasted-redirect-and-the-page-shows-it
  (def dir (fresh-dir))
  (def issuer "https://mcp.example.test")
  (def f (http-fixture :bearer "issued" :oauth issuer))
  (defn open [method url opts]
    (http/open method (string/replace issuer (string "http://127.0.0.1:" (f :port)) url) opts))
  (spit (string dir "/settings.json") (json/encode {:mcpServers {:remote {:url (string issuer "/mcp") :oauth true}}}))
  (def rt (runtime/make-runtime dir))
  (def conn (rpc/make-conn (fn [_] nil)))
  (defn call [m p] (table/to-struct (rpc/dispatch rt conn {:id 1 :method m :params p})))
  (runtime/open-session rt "w1" {:create true :cwd tmp :model "faux" :env {"PATH" (os/getenv "PATH")} :mcp-open open})
  (def sub (bus/subscribe (rt :bus) "agent/w1/stream"))
  (defn next-notice []
    (var d nil)
    (while (not= "notify" (get d :type)) (set d ((ev/take (sub :chan)) :data)))
    (d :text))
  (defer (do (call "session.stop" {:id "w1"}) ((f :close)))
    (is= {:id 1 :error "no login to 'remote' is waiting"}
         (call "session.mcp_login_paste" {:id "w1" :server "remote" :text "x"}))
    (is= {:id 1 :result {:started true}} (call "session.mcp_login" {:id "w1" :server "remote"}))
    # The browser is elsewhere: the user pastes the address it ended on.
    (def shown (next-notice))
    (is (string/has-prefix? (string "Log in to remote: open " issuer "/authorize?client_id=client-1&") shown) shown)
    (def state (get (peg/match ~(* (thru "state=") (<- (some (if-not (set "&\n") 1)))) shown) 0))
    (put (f :codes) "the-code" true)
    (is= {:id 1 :result true}
         (call "session.mcp_login_paste" {:id "w1" :server "remote"
                                          :text (string "http://localhost:53700/callback?code=the-code&state=" state)}))
    (is= "MCP remote: logged_in (logged in to remote)" (next-notice))
    (def page (get (call "session.mcp_connections" {:id "w1"}) :result))
    (is= @[{:connectionId "remote" :transport "http" :status "not_connected" :source "settings"
           :login "oauth" :credential true :waiting false}]
         (map |(table/to-struct (put (merge $) :tools nil)) page))
    (is= {:id 1 :result {:removed true}} (call "session.mcp_logout" {:id "w1" :server "remote"}))
    (is= false ((first ((call "session.mcp_connections" {:id "w1"}) :result)) :credential))))

(deftest a-refresh-keeps-every-binding-of-the-login
  (def issuer "https://mcp.example.test")
  (def f (http-fixture :oauth issuer))
  (defn open [method url opts]
    (http/open method (string/replace issuer (string "http://127.0.0.1:" (f :port)) url) opts))
  (def config {:server "remote" :label "remote" :url (string issuer "/mcp")})
  (def stored @{"type" "oauth" "access" "old" "refresh" "r1" "expires" 0 "endpoint" (string issuer "/mcp")
                "tokenEndpoint" (string issuer "/token") "clientId" "client-1" "resource" (string issuer "/mcp")
                "issuer" issuer "audienceMode" "exact"})
  (defer ((f :close))
    # The refreshed credential keeps the refresh token the server did not replace.
    (def fresh (mcp-oauth/refresh open config stored))
    (is= (merge stored {"access" "issued"}) (put (merge fresh) "expires" (stored "expires")))
    (is (> (fresh "expires") (* 1000 (os/time))))
    # A binding that drifted needs a fresh login: nothing is sent to the token endpoint.
    (def before (length (filter |(= ($ 1) "/token") (f :seen))))
    (throws (mcp-oauth/refresh open config (merge stored {"issuer" "https://other.example.test"}))
            "do not match current protected-resource metadata")
    (throws (mcp-oauth/refresh open config (merge stored {"tokenEndpoint" "https://other.example.test/token"}))
            "token endpoint does not match")
    (throws (mcp-oauth/refresh open (merge config {:url "https://mcp.example.test/other"}) stored)
            "not bound to https://mcp.example.test/other")
    (is= before (length (filter |(= ($ 1) "/token") (f :seen))))))

# ------------------------------------------------------------------
# Result transforms

(deftest each-built-in-reshapes-the-result-and-a-bad-spec-or-pointer-is-an-error
  (def pipeline (transforms/configured "files" {:resultTransforms ["parse-json" {:pick "/page"} "html-to-markdown" {:maxChars 22}]}))
  (defn run [ts v] (try [:ok (transforms/apply-transforms ts v)] ([err] [:err err])))
  (is= [[:ok "# Title\n\nSome **bold**\n[5 more characters cut by {\"maxChars\": 22}]"]
        [:ok "short"]
        [:err `{"pick": "/page"} found no value at "/page"`]
        [:ok "not json"]]
       [(run pipeline `{"page": "<h1>Title</h1><p>Some <b>bold</b> text</p>"}`)
        (run pipeline {:page "short"})
        (run pipeline `{"other": 1}`)
        (run (transforms/configured "files" {:resultTransforms ["parse-json"]}) "not json")])
  (throws (transforms/configured "files" {:resultTransforms ["parse-json" "to-yaml"]})
          `MCP server 'files' resultTransforms: unknown transform "to-yaml"; the built-ins are "parse-json", "html-to-markdown", {"pick": "/json/pointer"} and {"maxChars": N}`))

(deftest a-servers-result-transforms-apply-unless-the-call-asks-for-the-raw-result
  (def m (mcp/manager (scope) {:fixture (merge (stdio (string (fresh-dir) "/log"))
                                               {:resultTransforms ["parse-json" {:pick "/1"}]})}))
  (defer (mcp/close m)
    (is= [2 "[1,2]" `MCP server 'fixture' tool 'shape': result transform {"pick": "/1"} found no value at "/1"`]
         [(value (op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "[1,2]"}}))
          (value (op m "call_tool" {:server "fixture" :tool "echo" :arguments {"message" "[1,2]"} :raw true}))
          ((op m "call_tool" {:server "fixture" :tool "shape"}) :error)])))

# ------------------------------------------------------------------
# The kept catalog and the prompt

(deftest the-catalog-keeps-tools-and-instructions-under-their-settings
  (def dir (fresh-dir))
  (def servers {:fixture (stdio (string dir "/log"))})
  (def m (mcp/manager (scope) servers :agent-dir dir))
  (is (not (string/find "Instructions" (mcp/prompt-section m))) "nothing kept yet")
  (value (op m "list_tools" {:server "fixture"}))
  (mcp/close m)
  # A later session defines the namespace and names it in the prompt without opening the server.
  (def later (mcp/manager (scope) servers :agent-dir dir))
  (is= ["fixture" :define] (slice (first (mcp/kept later)) 0 2))
  (def section (mcp/prompt-section later))
  (is (string/find "- `fixture`: fixture/echo, fixture/pid, fixture/fail" section) section)
  (is (string/find "Instructions from `fixture`:\nFixture notes: echo repeats its message." section) section)
  # Listing the same tools again announces nothing.
  (is= nil ((op later "list_tools" {:server "fixture"}) :notice))
  (mcp/close later)
  # Under changed settings the entry is not current.
  (def changed (mcp/manager (scope) {:fixture (merge (servers :fixture) {:disabledTools ["pid"]})} :agent-dir dir))
  (is= [] (mcp/kept changed))
  (is (string/find "first discover its tools with `(mcp-list \"fixture\")`" (mcp/prompt-section changed))))

(deftest the-prompt-lists-each-kept-servers-functions-at-its-detail
  (def dir (fresh-dir))
  (def servers {:files {:command "files-server"} :uncatalogued {:command "other"}})
  (mcp/record-catalog dir "files"
                      {:fingerprint (sha256/digest (json/encode {:type "stdio" :command "files-server"}))
                       :tools [{:name "echo" :description "Echo it back.\nMore." :inputSchema {:properties {:message {}}}}
                               {:name "pid"}]})
  (def m (mcp/manager (scope) servers :agent-dir dir))
  (defn listing [detail] (filter |(string/has-prefix? "- `" $) (string/split "\n" (mcp/prompt-section m detail))))
  (is= [@[] @["- `files`: files/echo, files/pid"] @["- `files`:"]]
       [(listing "off") (listing "catalog") (listing "full")])
  (is (string/find "- `files`:\n  - (files/echo :message): Echo it back.\n  - (files/pid)" (mcp/prompt-section m "full"))))

(deftest a-reload-retires-a-server-the-settings-dropped
  (def dir (fresh-dir))
  (var servers {:fixture (stdio (string dir "/log"))})
  (def m (mcp/manager (scope) servers :agent-dir dir :read-servers (fn [] servers)))
  (defer (mcp/close m)
    (value (op m "list_tools" {:server "fixture"}))
    (set servers {})
    (def r (op m "reload"))
    (is= [["fixture" :remove]] (r :namespaces))
    (is= "[mcp] fixture is no longer configured: its functions now raise\n" (r :notice))))

# ------------------------------------------------------------------
# Client servers

(deftest client-servers-are-fenced-by-their-owner
  (def m (mcp/manager (scope) {}))
  (throws (mcp/set-client-servers m "" []) "ACP MCP owner id is required")
  (is= {:changed true :servers @["a"]} (mcp/set-client-servers m "acp:1" [{:name "a" :command janet :args [fixture "/dev/null"]}]))
  (throws (mcp/set-client-servers m "acp:2" [{:name "b" :command "x"}]) "ACP MCP configuration is owned by another client")
  (is= {:changed false :servers @["a"]} (mcp/set-client-servers m "acp:2" []))
  (throws (mcp/set-client-servers m "acp:1" [{:name "a" :command "x"} {:name "a" :command "y"}]) "Duplicate ACP MCP server: a")
  (is= "client" ((first (value (op m "list_connections"))) :source))
  (is= {:changed true :servers @[]} (mcp/set-client-servers m "acp:1" []))
  (is= {:changed true :servers @["b"]} (mcp/set-client-servers m "acp:2" [{:name "b" :command "x"}])))

# ------------------------------------------------------------------
# In a session's kernel

(defn session-results
  "Run `cells` as one turn of a new session in agent dir `dir`: the tool results' texts and the system prompt."
  [dir name cells &opt env]
  (def st (log/open (string dir "/agent-" name ".wal")))
  (def s (session/open st name {:dir dir :create true :cwd tmp :model "faux"
                                :env (merge {"PATH" (os/getenv "PATH")} (or env {}))
                                :script @[;(map |{:code $} cells) {:text "done"}]}))
  (defer (session/close s)
    (session/turn st s "go")
    [(map |($ :text) (filter |(= ($ :role) :tool) (s :messages))) (s :system)]))

(deftest a-servers-tools-are-kernel-functions
  (def dir (fresh-dir))
  (spit (string dir "/settings.json")
        (json/encode {:mcpServers {:fixture (stdio (string dir "/log"))}}))
  (def [results system]
    (session-results dir "k1"
                     [`(map |($ :name) (mcp-list "fixture"))`
                      `(fixture/echo :message "ab")`
                      `(fixture/echo :mesage "ab")`
                      `(mcp-call "fixture" "echo" {:message "c"} :raw true)`
                      `(mcp-list "fixture" :kind "resources" :tool "echo")`
                      `(mcp-list :kind "connections")`
                      `(mcp-reload "fixture" :login true)`]))
  (is (string/has-prefix? "[mcp] fixture is mounted: call its tools as functions from the next cell: (fixture/echo :message)" (results 0))
      (results 0))
  (is (string/has-suffix? `@["echo" "pid" "fail" "hang" "shape" "ask" "secret"]` (results 0)) (results 0))
  (is= `"ab"` (results 1))
  (is (string/find `fixture/echo: unknown option :mesage. Did you mean :message? fixture/echo accepts :message` (results 2)) (results 2))
  (is= `"c"` (results 3))
  (is (string/find `mcp-list: :tool does not apply to :kind "resources", which takes :uri :subscribe :remove` (results 4)) (results 4))
  (is (string/find `"connected"` (results 5)) (results 5))
  (is (string/find `"unavailable"` (results 6)) (results 6))
  (is (not (string/find "Instructions from" system)) "nothing was kept when the session started")
  # The next session's kernel has the namespace from its start, and its
  # prompt names it; dropped from the settings, its functions raise after a reload.
  (def [later later-system]
    (session-results dir "k2" [`(fixture/echo :message "again")`
                               (string/format "(fs-write %j `{\"mcpServers\": {}}`)" (string dir "/settings.json"))
                               `(mcp-reload)`
                               `(fixture/echo :message "x")`]))
  (is= `"again"` (later 0))
  (is (string/find "Instructions from `fixture`:\nFixture notes" later-system) later-system)
  (is (string/find "[mcp] fixture is no longer configured" (later 2)) (later 2))
  (is (string/find "fixture/echo: MCP server 'fixture' is no longer configured" (later 3)) (later 3)))

(deftest a-server-the-background-listing-mounts-is-told-by-the-next-cell
  (def dir (fresh-dir))
  (spit (string dir "/settings.json")
        (json/encode {:mcpServers {:fixture (stdio (string dir "/log"))}}))
  (def st (log/open (string dir "/agent-k6.wal")))
  (def s (session/open st "k6" {:dir dir :create true :cwd tmp :model "faux"
                                :env {"PATH" (os/getenv "PATH")}
                                :script @[{:code `(+ 1 2)`} {:code `(fixture/echo :message "x")`} {:text "done"}]}))
  (defer (session/close s)
    (wait-for 10 |(= 1 (length ((s :mcp) :changes))))
    (session/turn st s "go")
    (def results (map |($ :text) (filter |(= ($ :role) :tool) (s :messages))))
    (is (string/has-prefix? "[mcp] fixture is mounted: call its tools as functions from the next cell" (results 0)) (results 0))
    (is (string/has-suffix? "3" (results 0)) (results 0))
    (is= `"x"` (results 1))))

(deftest a-server-a-child-mounts-is-defined-in-its-parent-too
  # A child's kernel shares its parent's MCP client: the namespace the
  # child's call mounts reaches the parent's kernel at its next MCP call.
  (def dir (fresh-dir))
  (spit (string dir "/settings.json")
        (json/encode {:mcpServers {:fixture (stdio (string dir "/log"))}}))
  (def child [{:code `(mcp-call "fixture" "echo" {:message "child"})`} {:text "child done"}])
  (def [results _]
    (session-results dir "k3" [`(rlm-spawn "mount it")`
                               `(mcp-list :kind "connections")`
                               `(fixture/echo :message "parent")`]
                     {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode child)}))
  (is (string/has-suffix? `"child done"` (results 0)) (results 0))
  (is (string/find `"connected"` (results 1)) (results 1))
  (is= `"parent"` (results 2)))

(deftest a-childs-kernel-defines-the-kept-namespaces-from-its-start
  (def dir (fresh-dir))
  (spit (string dir "/settings.json")
        (json/encode {:mcpServers {:fixture (stdio (string dir "/log"))}}))
  (session-results dir "k4" [`(mcp-list "fixture")`])
  # The child's first cell calls the kept namespace with no MCP call before it.
  (def child [{:code `(fixture/echo :message "from the start")`} {:text "child done"}])
  (def st (log/open (string dir "/agent-k5.wal")))
  (def s (session/open st "k5" {:dir dir :create true :cwd tmp :model "faux"
                                :env {"PATH" (os/getenv "PATH") "PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode child)}
                                :script @[{:code `(rlm-spawn "use it")`} {:text "done"}]}))
  (defer (session/close s)
    (session/turn st s "go")
    (def kid (first (values (get-in s [:family :children]))))
    (def results (map |($ :text) (filter |(= ($ :role) :tool) ((kid :session) :messages))))
    (is= @[`"from the start"`] results)
    (is (string/find "- `fixture`: fixture/echo" ((kid :session) :system)) ((kid :session) :system))))

(deftest a-client-sets-its-servers-over-the-runtime
  (def dir (fresh-dir))
  (def rt (runtime/make-runtime dir))
  (def conn (rpc/make-conn (fn [_] nil)))
  (defn call [m p] (table/to-struct (rpc/dispatch rt conn {:id 1 :method m :params p})))
  (def id ((call "session.create" {:cwd tmp :model "faux" :env {"PATH" (os/getenv "PATH")}}) :result))
  (def servers [{:name "fixture" :command janet :args [fixture (string dir "/log") "where"] :env {"FIXTURE_VAR" "literal"}}])
  (is= {:id 1 :error "ACP MCP owner id is required"}
       (call "session.set_mcp_servers" {:id (id :id) :servers servers}))
  (is= {:id 1 :result {:changed true :servers @["fixture"]}}
       (call "session.set_mcp_servers" {:id (id :id) :owner "acp:1" :servers servers}))
  (is= {:id 1 :error "ACP MCP configuration is owned by another client"}
       (call "session.set_mcp_servers" {:id (id :id) :owner "acp:2" :servers servers}))
  # The client's literal env reaches its server, which the kernel reaches by name.
  (def s (get-in rt [:sessions (id :id) :session]))
  (is= (string tmp "|literal") (value (op (s :mcp) "call_tool" {:server "fixture" :tool "where"})))
  (is= {:owner "acp:1" :servers servers} (get-in rt [:sessions (id :id) :opts :client-mcp]))
  # The prompt's tail names the client's server from the next request on.
  (is (string/find "Enabled MCP servers: `fixture`." (s :system)) (s :system))
  (call "session.stop" {:id (id :id)}))

(report)
