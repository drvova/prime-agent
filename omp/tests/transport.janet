# End-to-end: Janet protocol layer -> native libcurl transport -> loopback fixture server.
# run-tests.sh binds OMP_TEST_KEY to the loopback origin and sets its secret natively.
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")

  (def registry (standard-registry))
  (each [id path] [[:local "/v1"] [:limited "/limited"] [:overflow "/overflow"]
                   [:redirect "/redirect"] [:cut "/cut"] [:drip "/drip"]]
    (define-provider registry {:id id :protocol :openai-chat :endpoint (string origin path)
                               :credential "OMP_TEST_KEY"}))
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
  (assert (nil? (os/getenv "OMP_TEST_KEY")) "secrets leave the process environment at startup")
  (assert (nil? (os/getenv "OMP_CREDENTIAL_BINDINGS")))
  (def probe {:url (string origin "/echo") :credential "OMP_TEST_KEY"
              :auth {:header "authorization" :prefix "Bearer "}})
  (assert (fails? |(http-stream (merge probe {:method "GET /x HTTP/1.1\r\nHost: evil"}) (fn [_ _] nil))))
  (assert (fails? |(http-stream (merge probe {:method "TRACE"}) (fn [_ _] nil))))
  (each reserved ["Host" "Content-Length" "Transfer-Encoding" "Proxy-Authorization"]
    (assert (fails? |(http-stream (merge probe {:headers {reserved "x"}}) (fn [_ _] nil))) reserved))
  (def open-ids (seq [_ :range [0 32]] (native/http-open probe)))
  (assert (fails? |(native/http-open probe)) "at most 32 open transfers")
  (each id open-ids (native/http-close id))
  (native/http-close (first open-ids)) # closing is idempotent
  (os/setenv "http_proxy" "http://127.0.0.1:1")
  (def echoed @"")
  (assert (= 200 ((http-stream probe (fn [_ chunk] (buffer/push echoed chunk) nil)) :status)) "proxy env ignored")
  (os/setenv "http_proxy" nil)
  (assert (= "Bearer test-secret" ((json-decode echoed) :authorization)))
  (assert (get (credential-info "OMP_TEST_KEY" (string origin "/anything")) :bound))
  (assert (not (get (credential-info "OMP_TEST_KEY" "https://example.com") :bound)))
  (assert (not (get (credential-info "OPENAI_API_KEY" origin) :bound)))
  # A Unicode host never matches a binding: case folding must not map kagİ.com onto a bound
  # ASCII host that curl would then resolve as a different (IDN) name.
  (assert (not (get (credential-info "KAGI_API_KEY" "https://kag\xC4\xB0.com/") :bound)))
  (assert (not (get (credential-info "OMP_TEST_KEY" (string/replace "http://" "http://\xC4\xB0" origin)) :bound)))
  # Header names are tokens: a trailing space or tab cannot slip past the reserved checks.
  (each name ["Cookie " "X-Api-Key\t" "Bad Name" "a:b" ""]
    (assert (fails? |(http-stream (merge probe {:headers {name "x"}}) (fn [_ _] nil))) (string/format "%q" name)))
  (assert (fails? |(provider-call registry :stolen request)))
  (def anonymous (provider-call registry :anonymous request))
  (assert (= :auth (get-in anonymous [:failure :kind])))
  (assert (= "401 Incorrect API key provided" (anonymous :error-message)))
  (assert (fails? |(http-stream {:url (string origin "/echo") :credential "OMP_TEST_KEY"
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

  # Transfers overlap: each stream's progress is observed by the other while both run
  # (one after the other, the first would reach its bound of 500 deltas alone). Once
  # both have streamed, SIGINT cancels every open transfer.
  (def counts @[0 0])
  (def outcomes @[nil nil])
  (def finished (ev/chan))
  (var interrupted false)
  (def pid (first (string/split " " (slurp "/proc/self/stat"))))
  (each i [0 1]
    (ev/go (fn []
             (put outcomes i
                  (provider-call registry :drip request
                                 :on-event (fn [event]
                                             (when (= :text (event :type)) (put counts i (+ 1 (counts i))))
                                             (when (and (not interrupted) (all |(>= $ 3) counts))
                                               (set interrupted true)
                                               (os/execute ["kill" "-INT" pid] :p))
                                             (when (>= (counts i) 500) :cancel))))
             (ev/give finished true))))
  (ev/take finished)
  (ev/take finished)
  (assert interrupted)
  (each i [0 1]
    (assert (< (counts i) 500) "the transfers ran concurrently")
    (assert (= :cancelled (get-in outcomes [i :failure :kind])) (string/format "%q" (outcomes i))))
  # The interrupt cancels the rest of its turn, and only its turn.
  (assert (= :cancelled (get-in (provider-call registry :local request) [:failure :kind]))
          "an interrupt between transfers of a turn is not lost")
  (native/turn-start)
  (assert (= :stop ((provider-call registry :local request) :stop)) "a new turn forgets the interrupt")

  # An idle transfer waits on its sockets on a thread (native/http-wait): a turn's cancel is
  # noticed within a wait slice, and a waiting fiber cancelled outright closes its transfer
  # while the wait is still running (the wait frees it when it returns).
  (def slow {:url (string origin "/slow/1") :method "GET"})
  (def turn-cancel @{:cancelled false})
  (ev/spawn (ev/sleep 0.1) (put turn-cancel :cancelled true))
  (def started (os/clock :monotonic))
  (assert ((http-stream slow (fn [_ _] nil) turn-cancel) :cancelled))
  (assert (< (- (os/clock :monotonic) started) 0.5) "a cancel does not wait for the server")
  (var abandoned nil)
  (def waiter (ev/spawn (try (http-stream slow (fn [_ _] nil)) ([err] (set abandoned err)))))
  (ev/sleep 0.1)
  (ev/cancel waiter "abandoned")
  (ev/sleep 0.1)
  (assert (= "abandoned" abandoned))
  (assert (= :stop ((provider-call registry :local request) :stop)) "transfers work after an abandoned wait")

  # Transport failures are retryable values, not exceptions.
  (define-provider registry {:id :down :protocol :openai-chat :endpoint "http://127.0.0.1:1/v1"})
  (def down (provider-call registry :down request))
  (assert (= :transport (get-in down [:failure :kind])))
  (assert (deep= {:models @[{:id "glm-5.3-flash"} {:id "glm-5.3"}]}
                 (provider-list-models registry :local)))

  # A full agent turn crosses the native transport twice: tool call, then answer.
  (define-provider registry {:id :agent :protocol :openai-chat :endpoint (string origin "/agent")
                             :credential "OMP_TEST_KEY"})
  (def tools @{})
  (define-tool tools {:name "add" :description "Add" :params [[:a :integer true] [:b :integer true]]
                      :run (fn [{:a a :b b}] (+ a b))})
  (def agent @{:context (new-context) :call |(provider-call registry :agent $0 :on-event $1)
               :model "m" :tools tools :budget 4})
  (def turn (agent-turn agent "add 40 and 2"))
  (assert (= :complete (turn :status)) (string/format "%j" turn))
  (assert (= "The sum is 42." (get-in turn [:message :content 0 :text])))
  (assert (= 2 (turn :steps)))
  # Connection reuse (tests/http-server.janet numbers each /keep/ connection): transfers
  # that send the same credential to the same origin share a connection; another
  # credential (or none), another host name for the same address, and a transfer that
  # was aborted mid-body each get a connection of their own.
  (defn keep [path &opt credential host]
    (def body @"")
    (def request (merge {:url (string "http://" (or host "127.0.0.1") ":" port path) :method "GET"}
                        (if credential {:credential "OMP_TEST_KEY"
                                        :auth {:header "authorization" :prefix "Bearer "}} {})))
    (def outcome (http-stream request (fn [_ chunk] (buffer/push body chunk) nil)))
    (assert (= 200 (outcome :status)) (string/format "%q" outcome))
    (json-decode body))
  (def keyed (keep "/keep/echo" true))
  (assert (= "Bearer test-secret" (keyed :authorization)))
  (def anonymous-keep (keep "/keep/echo"))
  (assert (nil? (anonymous-keep :authorization)))
  (assert (not= (keyed :conn) (anonymous-keep :conn)) "no credential, no credentialed connection")
  (for _ 0 3
    (assert (= (keyed :conn) ((keep "/keep/echo" true) :conn)) "a credential's connection is reused")
    (assert (= (anonymous-keep :conn) ((keep "/keep/echo") :conn)) "an anonymous connection is reused"))
  (def other-host (keep "/keep/echo" nil "localhost"))
  (assert (not (has-value? [(keyed :conn) (anonymous-keep :conn)] (other-host :conn))) "connections stay with their host")
  (assert (= "cancelled" ((http-stream {:url (string origin "/keep/slow") :credential "OMP_TEST_KEY"
                                        :auth {:header "authorization" :prefix "Bearer "}}
                                       (fn [_ _] :cancel)) :error)))
  (def after-abort (keep "/keep/echo" true))
  (assert (> (after-abort :conn) (other-host :conn)) "an aborted transfer's connection is not reused")
  # Model turns reuse it too (a fresh registry: providers hold no transport state).
  (define-provider registry {:id :keep :protocol :openai-chat :endpoint (string origin "/keep/v1")
                             :credential "OMP_TEST_KEY"})
  (def turns (seq [_ :range [0 3]] (get-in (provider-call registry :keep request) [:content 0 :text])))
  (assert (deep= @[(string "conn " (after-abort :conn))] (distinct turns)) (string/format "%q" turns))
  (print "Native transport end-to-end fixtures passed"))
