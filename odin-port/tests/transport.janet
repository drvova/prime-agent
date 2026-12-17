# End-to-end: Janet protocol layer -> native libcurl transport -> loopback fixture server.
# run-tests.sh binds PRIME_TEST_KEY to the loopback origin and sets its secret natively.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((native/http {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")

  (def registry (standard-registry))
  (each [id path] [[:local "/v1"] [:limited "/limited"] [:overflow "/overflow"]
                   [:redirect "/redirect"] [:cut "/cut"] [:drip "/drip"]]
    (define-provider registry {:id id :protocol :openai-chat :endpoint (string origin path)
                               :credential "PRIME_TEST_KEY"}))
  (define-provider registry {:id :anonymous :protocol :openai-chat :endpoint (string origin "/v1")})
  (define-provider registry {:id :stolen :protocol :openai-chat :endpoint (string origin "/v1")
                             :credential "OPENAI_API_KEY"})
  (def request {:model "glm" :messages [{:role :user :content [{:type :text :text "7*8?"}]}]})

  # Streams the recorded fixture through real sockets and matches the offline decode.
  (def seen @[])
  (def message (provider-call registry :local request :on-event |(array/push seen ($ :type))))
  (def offline (provider-stream registry :local))
  (feed-all offline (read-fixture "openai-chat-reasoning.sse"))
  (assert (deep= (stream-finish offline) message))
  (assert (= :stop (message :stop)))
  (assert (has-value? seen :thinking))
  (assert (has-value? seen :text))

  # Credentials are injected natively, never visible to Janet, and never misdirected.
  (assert (nil? (os/getenv "PRIME_TEST_KEY")) "secrets leave the process environment at startup")
  (assert (nil? (os/getenv "PRIME_CREDENTIAL_BINDINGS")))
  (def probe {:url (string origin "/echo") :credential "PRIME_TEST_KEY"
              :auth {:header "authorization" :prefix "Bearer "}})
  (assert (fails? |(native/http (merge probe {:method "GET /x HTTP/1.1\r\nHost: evil"}) (fn [_ _] nil))))
  (assert (fails? |(native/http (merge probe {:method "TRACE"}) (fn [_ _] nil))))
  (each reserved ["Host" "Content-Length" "Transfer-Encoding" "Proxy-Authorization"]
    (assert (fails? |(native/http (merge probe {:headers {reserved "x"}}) (fn [_ _] nil))) reserved))
  (assert (fails? |(native/http probe (fn [_ _] (native/http probe (fn [_ _] nil))))) "no nested transfers")
  (os/setenv "http_proxy" "http://127.0.0.1:1")
  (def echoed @"")
  (assert (= 200 ((native/http probe (fn [_ chunk] (buffer/push echoed chunk) nil)) :status)) "proxy env ignored")
  (os/setenv "http_proxy" nil)
  (assert (= "Bearer test-secret" ((json-decode echoed) :authorization)))
  (assert (native/credential-bound? "PRIME_TEST_KEY" (string origin "/anything")))
  (assert (not (native/credential-bound? "PRIME_TEST_KEY" "https://example.com")))
  (assert (not (native/credential-bound? "OPENAI_API_KEY" origin)))
  (assert (fails? |(provider-call registry :stolen request)))
  (def anonymous (provider-call registry :anonymous request))
  (assert (= :auth (get-in anonymous [:failure :kind])))
  (assert (= "Incorrect API key provided" (anonymous :error-message)))
  (assert (fails? |(native/http {:url (string origin "/echo") :credential "PRIME_TEST_KEY"
                                 :auth {:header "x-evil" :prefix ""}} (fn [_ _] nil))))

  # HTTP failures are classified once; redirects are never followed.
  (def limited (provider-call registry :limited request))
  (assert (= :rate-limit (get-in limited [:failure :kind])))
  (assert (get-in limited [:failure :retryable]))
  (assert (= :context-overflow (get-in (provider-call registry :overflow request) [:failure :kind])))
  (def redirected (provider-call registry :redirect request))
  (assert (= 302 (get-in redirected [:failure :status])))

  # Truncated streams keep partial content; cancellation stops an endless stream.
  (def cut (provider-call registry :cut request))
  (assert (= :error (cut :stop)))
  (assert (> (length (cut :content)) 0))
  (var deltas 0)
  (def stopped (provider-call registry :drip request
                              :on-event |(when (= :text ($ :type)) (when (= 5 (++ deltas)) :cancel))))
  (assert (= :aborted (stopped :stop)))
  (assert (= "xxxxx" (get-in stopped [:content 0 :text])))

  # Transport failures are retryable values, not exceptions.
  (define-provider registry {:id :down :protocol :openai-chat :endpoint "http://127.0.0.1:1/v1"})
  (def down (provider-call registry :down request))
  (assert (= :transport (get-in down [:failure :kind])))
  (assert (deep= {:models @[{:id "glm-5.3-flash"} {:id "glm-5.3"}]}
                 (provider-list-models registry :local)))

  # A full agent turn crosses the native transport twice: tool call, then answer.
  (define-provider registry {:id :agent :protocol :openai-chat :endpoint (string origin "/agent")
                             :credential "PRIME_TEST_KEY"})
  (def tools @{})
  (define-tool tools {:name "add" :description "Add" :params [[:a :integer true] [:b :integer true]]
                      :run (fn [{:a a :b b}] (+ a b))})
  (def agent @{:context (new-context) :call |(provider-call registry :agent $0 :on-event $1)
               :model "m" :tools tools :budget 4})
  (def turn (agent-turn agent "add 40 and 2"))
  (assert (= :complete (turn :status)) (string/format "%j" turn))
  (assert (= "The sum is 42." (get-in turn [:message :content 0 :text])))
  (assert (= 2 (turn :steps)))
  (print "Native transport end-to-end fixtures passed"))
