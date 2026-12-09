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

(report)
