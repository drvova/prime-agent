# Agent trace uploads (ported from pa-core agent_traces/{tests,http}.rs):
# the credential order, the endpoint and its retries, the cursor, the trace
# context of a subagent, the preview, and continuous delivery never holding
# a session's turn.
(use ./harness)
(import ../src/agent_traces :as traces)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/types :as types)
(import ../src/auth :as auth)
(import ../src/transcript :as transcript)
(import ../src/std/json :as json)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/bus :as bus)
(import ../src/tui/commands :as commands)
(import ../src/tui/traces_command)
(import ../src/std/http :as http)

(def root (string (os/getenv "TMPDIR" "/tmp") "/pa-traces-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir root)
(var n 0)
(defn agent-dir
  "A fresh agent dir with trace sharing `enabled` (or not) and its store."
  [enabled]
  (def dir (string root "/a" (++ n)))
  (os/mkdir dir)
  (spit (string dir "/settings.json") (json/encode-string {:agentTraces {:enabled enabled}}))
  [dir (log/open (string dir "/agent.wal"))])
(defn scope-in [dir &opt env] (types/make-scope :cwd dir :env (or env {"PRIME_AGENT_TRACES_API_KEY" "tk"})))
(defn add-row [st id row] (session/append-line st id (transcript/line row)))

(defn recorder
  "An HTTP seam answering `statuses` in order (the last repeats), recording each request."
  [statuses &opt body headers]
  (def seen @[])
  [seen (fn [url hs b _]
          (array/push seen {:url url :headers hs :body b})
          {:status (statuses (min (dec (length seen)) (dec (length statuses))))
           :headers (or headers {}) :body (or body `{"trace_id":"t1","bytes_stored":7}`)})])

(deftest the-credential-follows-the-rust-order
  (def [dir _] (agent-dir true))
  (def path (auth/auth-path dir))
  (def none (traces/credential (scope-in dir {}) path))
  (auth/set-credential path "prime-inference" {"type" "api_key" "key" "pi"})
  (def inference (traces/credential (scope-in dir {}) path))
  (def prime-env (traces/credential (scope-in dir {"PRIME_API_KEY" "pk"}) path))
  (auth/set-credential path "prime-agent-traces" {"type" "api_key" "key" "stored"})
  (def stored (traces/credential (scope-in dir {"PRIME_API_KEY" "pk"}) path))
  (is= [nil {:key "pi" :label "Prime Inference credential"} {:key "pk" :label "PRIME_API_KEY"}
        {:key "stored" :label "Prime Agent Traces credential"}
        {:key "tk" :label "PRIME_AGENT_TRACES_API_KEY"}]
       [none inference prime-env stored (traces/credential (scope-in dir) path)]))

(deftest the-endpoints-helpers
  (def at (* 1000 (os/mktime {:year 1994 :month 10 :month-day 5 :hours 8 :minutes 49 :seconds 37})))
  (def delays (map (fn [_] (traces/retry-delay 1)) (range 50)))
  (is= ["https://api.primeintellect.ai" "http://x" "a%20b%2Fc!~*'()" "bad key" "nope" "Not here" "HTTP 404"
        1500 60000 3000 nil true]
       [(traces/base-url (scope-in root {})) (traces/base-url (scope-in root {"PRIME_AGENT_TRACES_BASE_URL" "http://x/api/v1/"}))
        (traces/encode-uri-component "a b/c!~*'()")
        (traces/response-message 401 `{"error":{"message":"bad key"}}`) (traces/response-message 400 `{"detail":"nope"}`)
        (traces/response-message 404 "Not here") (traces/response-message 404 "")
        (traces/retry-after-ms "1.5" 60000) (traces/retry-after-ms "120" 60000)
        (traces/retry-after-ms "Sun, 06 Nov 1994 08:49:40 GMT" 60000 at) (traces/retry-after-ms "soon" 60000)
        (all |(<= 800 $ 1200) delays)]))

(deftest an-upload-sends-the-transcript-once-and-retries-transient-failures
  (def [dir st] (agent-dir true))
  (session/create st :cwd dir :id "s1")
  (add-row st "s1" {:type "message" :id "m1" :parentId nil :message {:role "user" :content "hi"}})
  (add-row st "s1" {:type "git_state" :id "g1" :parentId "m1" :git {:repoUrl "git@x:r" :commit "abc"}})
  (def [seen put] (recorder [500 502 200]))
  (def waits @[])
  (def first-upload (traces/upload st "s1" :scope (scope-in dir) :auth-path (auth/auth-path dir) :agent-dir dir
                                   :http-put put :sleep |(array/push waits $)))
  (def again (traces/upload st "s1" :scope (scope-in dir) :auth-path (auth/auth-path dir) :agent-dir dir :http-put put))
  (def req (first seen))
  (is= [{:status :uploaded :session-id "s1" :trace-id "t1" :bytes-stored 7} {:status :unchanged} 3 2
        "https://api.primeintellect.ai/api/v1/agent-traces/sessions/s1"
        @["Bearer tk" "application/x-ndjson" "s1" dir "git@x:r" "abc" nil]
        (string/join (session/lines st "s1"))]
       [first-upload again (length seen) (length waits) (req :url)
        (map |(get-in req [:headers $]) ["Authorization" "Content-Type" "X-Trace-Id" "X-Cwd" "X-Git-Repo" "X-Git-Commit" "X-Parent-Session"])
        (req :body)]))

(deftest one-upload-of-a-session-runs-at-a-time
  # pa-core continuous.rs delivery_lease: a competing delivery never sends
  # twice; the delivery fiber's does not wait, a sweep's reads the new cursor.
  (def [dir st] (agent-dir true))
  (session/create st :cwd dir :id "s1")
  (add-row st "s1" {:type "message" :id "m1" :parentId nil :message {:role "user" :content "hi"}})
  (def requested (ev/chan 1))
  (def release (ev/chan 1))
  (var sent 0)
  (defn put-fn [url headers body timeout]
    # Only the first request waits on `release`: without the lease a second
    # one is sent at once, and the test fails on the count instead of hanging.
    (when (= 1 (++ sent))
      (ev/give requested true)
      (ev/take release))
    {:status 200 :headers {} :body "{}"})
  (defn up [& opts]
    (traces/upload st "s1" :scope (scope-in dir) :auth-path (auth/auth-path dir) :agent-dir dir :http-put put-fn ;opts))
  (def results (ev/chan 2))
  (ev/go (fn [] (ev/give results [:first (up)])))
  (ev/take requested)
  (ev/go (fn [] (ev/give results [:waiter (up)])))
  (def busy (up :no-wait true))
  (ev/give release true)
  (def got (ev/with-deadline 10 (from-pairs [(ev/take results) (ev/take results)])))
  (is= [{:status :busy} :uploaded {:status :unchanged} 1]
       [busy (get-in got [:first :status]) (got :waiter) sent]))

(deftest a-503-waits-as-told-and-a-final-failure-reports-its-message
  (def [dir st] (agent-dir true))
  (session/create st :cwd dir :id "s1")
  (def waits @[])
  (def [seen put] (recorder [503 400] `{"detail":"bad trace"}` {"retry-after" "2"}))
  (is= [{:status :failed :status-code 400 :message "bad trace" :retry-after-ms 2000} @[2000]]
       [(traces/upload st "s1" :scope (scope-in dir) :auth-path (auth/auth-path dir) :agent-dir dir
                       :http-put put :sleep |(array/push waits $))
        waits]))

(deftest consent-credentials-and-the-transcript-gate-an-upload
  (def [off st-off] (agent-dir false))
  (session/create st-off :cwd off :id "s1")
  (def [dir st] (agent-dir true))
  (session/create st :cwd dir :id "s1")
  (def [seen put] (recorder [200]))
  (defn up [store d id &opt env] (traces/upload store id :scope (scope-in d env) :auth-path (auth/auth-path d)
                                                :agent-dir d :http-put put))
  (is= [{:status :disabled} {:status :missing-credentials} {:status :no-session} @[]]
       [(up st-off off "s1") (up st dir "s1" {}) (up st dir "none") seen]))

(deftest a-subagent-uploads-under-its-roots-trace
  (def [dir st] (agent-dir true))
  (def parent (session/create st :cwd dir :id "root"))
  (session/create st :cwd dir :id "child" :parent-session (parent :locator))
  (session/create st :cwd dir :id "grandchild" :parent-session "child")
  (def [seen put] (recorder [200]))
  (traces/upload st "grandchild" :scope (scope-in dir) :auth-path (auth/auth-path dir) :agent-dir dir :http-put put)
  (is= @["root" "child"] (map |(get-in (first seen) [:headers $]) ["X-Trace-Id" "X-Parent-Session"])))

(deftest the-preview-keeps-both-ends
  (def [dir st] (agent-dir true))
  (session/create st :cwd dir :id "s1")
  (add-row st "s1" {:type "message" :id "m1" :parentId nil :message {:role "user" :content (string/repeat "x" 1000)}})
  (def p (traces/preview st "s1" (scope-in dir) 300))
  (is= ["s1" "s1" true 300 true]
       [(p :session-id) (p :trace-id) (p :truncated) (length (p :content-preview))
        (truthy? (string/find "\n... middle of trace omitted ...\n" (p :content-preview)))]))

(deftest delivery-never-holds-a-sessions-turn
  # A traces endpoint that accepts the connection and never answers.
  (def accepted (ev/chan 1))
  (def server (net/server "127.0.0.1" "0" (fn [stream] (ev/give accepted true) (ev/take (ev/chan)))))
  (def [dir st] (agent-dir true))
  (def d (traces/delivery st :debounce-ms 0))
  (def env {"PRIME_AGENT_TRACES_API_KEY" "tk"
            "PRIME_AGENT_TRACES_BASE_URL" (string "http://127.0.0.1:" (in (net/localname server) 1))})
  (def s (session/open st "s1" {:dir dir :create true :cwd dir :model "faux" :env env :script @[{:text "done"}]}))
  (def r (session/turn st s "hi"))
  # The turn ended while the upload it scheduled is still waiting on the endpoint.
  (is= true (ev/with-deadline 10 (ev/take accepted)))
  (is= [{:text "done" :steps 1 :stop :answered} nil true]
       [r (get-in d [:results "s1"]) (d :running)])
  (session/close s)
  (:close server))

(deftest the-rate-gate-spaces-requests-and-backs-off-on-a-rate-limit
  (var clock 0)
  (def waits @[])
  (def gate (traces/make-gate :window-ms 60000 :now (fn [] clock) :sleep |(array/push waits $)))
  # Five a minute: the second request waits 12 s after the first.
  (traces/gate-acquire gate)
  (traces/gate-acquire gate)
  (is= @[12000] waits)
  (traces/gate-finish gate 429)
  (traces/gate-finish gate 200)
  # A rate limit halved the rate and the slots; a success won one back.
  (is= [3 2 0] [(gate :rate) (gate :concurrency) (gate :in-flight)])
  (set clock 24000)
  (traces/gate-acquire gate)
  (is= [@[12000] 44000] [waits (gate :next-at)])
  (traces/gate-finish gate 200)
  # A slot frees for a waiter.
  (put gate :concurrency 1)
  (traces/gate-acquire gate)
  (def admitted (ev/chan 1))
  (ev/go (fn [] (traces/gate-acquire gate) (ev/give admitted true)))
  (ev/sleep 0)
  (is= 0 (ev/count admitted))
  (traces/gate-finish gate 200)
  (is= true (ev/take admitted)))

(defn prime-fixture
  ```A loopback Prime API (auth/prime_traces.rs's scripted transport): whoami
  grants agent trace writes to "good" only; the challenge answers pending
  once, then "good" encrypted to the posted key (by the openssl program).
  Returns [server base-url].```
  [dir]
  (var polls 0)
  (var public nil)
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (def target (req :target))
                  (cond
                    (string/has-prefix? "/api/v1/user/whoami" target)
                    {:status 200
                     :body (json/encode-string
                             {:data {:scope (if (= (get-in req [:headers "authorization"]) "Bearer good")
                                              {:agent_traces {:write true}} {})}})}
                    (string/has-prefix? "/api/v1/auth_challenge/generate" target)
                    (do (set public ((json/decode (req :body)) :encryptionPublicKey))
                      {:status 200 :body `{"challenge":"ABC-123","status_auth_token":"st"}`})
                    (= target "/api/v1/auth_challenge/status?challenge=ABC-123")
                    (if (zero? (-- polls))
                      {:status 200 :body `{"result":null}`}
                      (do
                        (spit (string dir "/pub.pem") public)
                        (spit (string dir "/plain") "good")
                        (os/execute ["openssl" "pkeyutl" "-encrypt" "-pubin" "-inkey" (string dir "/pub.pem")
                                     "-pkeyopt" "rsa_padding_mode:oaep" "-pkeyopt" "rsa_oaep_md:sha256"
                                     "-pkeyopt" "rsa_mgf1_md:sha256" "-in" (string dir "/plain")
                                     "-out" (string dir "/cipher")] :px)
                        {:status 200 :body (json/encode-string {:result (http/base64 (slurp (string dir "/cipher")))})}))
                    {:status 404 :body "not found"}))))
  (set polls 1)
  [server (string "http://127.0.0.1:" (in (net/localname server) 1))])

(deftest the-traces-command-family-on-the-daemon
  (def [dir _] (agent-dir false))
  (def rt (runtime/make-runtime dir))
  (def [seen http-put] (recorder [200]))
  (put rt :traces-http-put http-put)
  (put rt :traces-gate (traces/make-gate :window-ms 0))
  (def told (bus/subscribe (rt :bus) "runtime/traces"))
  (defn call [method params]
    (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result))
  (defn traces [sid text]
    (def action (commands/parse (string "/traces " text)))
    (commands/render-answer "traces" (call (action :method) (merge (action :params) {:id sid}))))
  (defer (runtime/shutdown rt)
    (def [server base] (prime-fixture dir))
    (defer (:close server)
      (def bare ((call "session.create" {:cwd dir :model "faux" :script []
                                         :env {"PRIME_AGENT_TRACES_BASE_URL" base "HOME" dir}}) :id))
      (is (string/has-prefix? "Trace sharing needs a Prime API key" (traces bare "on")))
      (is= (string "Saved API key for Prime Agent Traces. Credentials saved to " dir "/auth.json") (traces bare "login good"))
      (is (string/find "Credential: Prime Agent Traces credential" (traces bare "status"))))
    (def sid ((call "session.create" {:cwd dir :model "faux" :script [{:text "hi"}]
                                      :env {"PRIME_AGENT_TRACES_API_KEY" "tk"}}) :id))
    (runtime/wait-task rt ((call "session.prompt" {:id sid :text "hello"}) :id) 10)
    # Consent is written to the global settings, and the session uploads at once.
    (is= "Trace sharing enabled. Trace uploaded (7 bytes)." (traces sid "on"))
    (is= true (get-in (json/decode (slurp (string dir "/settings.json"))) [:agentTraces :enabled]))
    (is= "Trace sharing disabled." (traces sid "off"))
    (is= false (get-in (json/decode (slurp (string dir "/settings.json"))) [:agentTraces :enabled]))
    # Every saved session goes up in a sweep, its progress published.
    (array/clear seen)
    (is= "Uploaded 2 of 2 traces; 14 bytes stored." (traces sid "upload-all"))
    (is= 2 (length seen))
    (is= {:completed 2 :total 2} (last (seq [_ :range [0 (ev/count (told :chan))]] ((ev/take (told :chan)) :data))))
    (is= "No trace upload is running." (traces sid "cancel"))
    (is (string/has-prefix? "Usage: /traces" (traces sid "sideways")))))

(deftest the-browser-login-stores-the-issued-key-and-a-pasted-key-is-checked
  # pa-cli traces_login.rs and auth/prime_traces.rs: a key without the
  # agent_traces write scope is refused; the browser challenge's key is
  # decrypted, checked and stored, its URL and outcome told as notify lines.
  (def [dir _] (agent-dir false))
  (def rt (runtime/make-runtime dir))
  (put rt :traces-poll-ms 10)
  (def [server base] (prime-fixture dir))
  (defn call [method params]
    (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result))
  (defer (do (:close server) (runtime/shutdown rt))
    (def sid ((call "session.create" {:cwd dir :model "faux" :script []
                                      :env {"PRIME_AGENT_TRACES_BASE_URL" base "HOME" dir}}) :id))
    (def stream (bus/subscribe (rt :bus) (string "agent/" sid "/stream")))
    (defn traces [text]
      (def action (commands/parse (string "/traces " text)))
      (commands/render-answer "traces" (call (action :method) (merge (action :params) {:id sid}))))
    (is= "Failed to login to Prime Agent Traces: Prime API key does not have Prime Agent trace access (Prime token is missing agent trace permissions)"
         (traces "login weak"))
    (is= "Starting Prime Agent Traces login..." (traces "login"))
    (def told @[])
    (ev/with-deadline 20
      (while (not (string/has-prefix? "Saved API key" (or (last told) "")))
        (def e ((ev/take (stream :chan)) :data))
        (when (= (e :type) "notify") (array/push told (e :text)))))
    (is= @["No Prime CLI API key found. Starting browser login..."
           "Open https://app.primeintellect.ai/dashboard/tokens/challenge?code=ABC-123&scope=agent_traces to sign in (Code: ABC-123), or paste a Prime API key with /traces login <key>."
           "Checking Prime Agent trace access..."
           (string "Saved API key for Prime Agent Traces. Credentials saved to " dir "/auth.json")]
         told)
    (is= "good" (get-in (json/decode (slurp (string dir "/auth.json")) :string) ["prime-agent-traces" "key"]))))

(deftest a-pasted-key-ends-a-waiting-browser-login-without-its-failure
  # traces_login.rs: the pasted key wins the race; the browser login it
  # stops tells the user nothing more (it neither failed nor finished).
  (def [dir _] (agent-dir false))
  (def rt (runtime/make-runtime dir))
  # The challenge stays pending: the login waits in its poll's interval.
  (put rt :traces-poll-ms 600000)
  (def [server base] (prime-fixture dir))
  (defn call [method params]
    (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
    (when (r :error) (error (r :error)))
    (r :result))
  (defer (do (:close server) (runtime/shutdown rt))
    (def sid ((call "session.create" {:cwd dir :model "faux" :script []
                                      :env {"PRIME_AGENT_TRACES_BASE_URL" base "HOME" dir}}) :id))
    (def stream (bus/subscribe (rt :bus) (string "agent/" sid "/stream")))
    (defn traces [text]
      (def action (commands/parse (string "/traces " text)))
      (commands/render-answer "traces" (call (action :method) (merge (action :params) {:id sid}))))
    (defn notices []
      (def out @[])
      (while (pos? (ev/count (stream :chan)))
        (def e ((ev/take (stream :chan)) :data))
        (when (= (e :type) "notify") (array/push out (e :text))))
      out)
    (is= "Starting Prime Agent Traces login..." (traces "login"))
    (ev/with-deadline 20
      (while (not (string/has-prefix? "Open " (or (last (notices)) ""))) (ev/sleep 0.005)))
    (is= (string "Saved API key for Prime Agent Traces. Credentials saved to " dir "/auth.json") (traces "login good"))
    (ev/with-deadline 20 (while (rt :traces-login) (ev/sleep 0.005)))
    (is= @[] (notices))))

(os/execute ["rm" "-rf" root] :p)
(report)
