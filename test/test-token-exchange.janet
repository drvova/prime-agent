# The models.json `token-exchange` descriptor and its resolver (pa-core
# tests/token_exchange_auth.rs and auth/descriptor.rs's tests), against a
# loopback token endpoint, with the resolver counters `agent session ended`
# reports (pa-core auth/resolver `AuthMetrics`).
(use ./harness)
(import ../src/types :as types)
(import ../src/auth :as auth)
(import ../src/agent :as agent)
(import ../src/ai/token_exchange :as token-exchange)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/runtime/switch_commands :as switch-commands)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-token-exchange-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn now-ms [] (math/floor (* 1000 (os/time))))

(defn json-response [status body]
  {:status status :headers {"Content-Type" "application/json"} :body (json/encode-string body)})

(defn token-server
  ```A token endpoint: each request is recorded ({:method :headers :body})
  and answered by `(answer i request)` (i counts from 1). Returns [stream
  url-fn log].```
  [answer]
  (def log @[])
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (def r {:method (req :method) :path (req :target) :headers (req :headers)
                               :body (string (req :body))})
                       (array/push log r)
                       (answer (length log) r))))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  [s |(string base $) log])

(defn issued [i &opt rotated]
  (json-response 200 (merge {:access_token (string "short-" i) :expires_in 3600}
                            (if rotated {:refresh_token (string "r-" i)} {}))))

(defn agent-dir
  "An agent dir whose `provider` exchanges at `url`'s /token, holding an expired cached token."
  [url &opt provider auth-extra]
  (default provider "acme")
  (++ n)
  (def dir (string tmp "/a" n))
  (os/mkdir dir)
  (spit (string dir "/models.json")
        (json/encode-string
          {"providers" {provider {"baseUrl" (url "/v1") "api" "openai-completions"
                                  "auth" (merge {"strategy" "token-exchange" "tokenUrl" (url "/token")
                                                 "requestHeaders" {"x-account" "{{accountId}}"}
                                                 "requestBody" {"refresh_token" "{{refresh}}" "account" "{{accountId}}"
                                                                "org" "{{orgId}}"}
                                                 "tokenPath" "/access_token" "expiresInPath" "/expires_in"}
                                                (or auth-extra {}))
                                  "models" [{"id" "acme-chat"}]}}}))
  (auth/set-credential (auth/auth-path dir) provider
                       {"type" "token_exchange" "refresh" "r-long" "accountId" "acc_1" "orgId" "wrk_1"
                        "access" "expired" "expires" 1})
  dir)

(defn resolve [dir]
  (auth/request-key (types/make-scope :cwd dir :env {}) (auth/auth-path dir) "acme"))

(defn served [token]
  {:key token :type "token_exchange" :headers {"Authorization" (string "Bearer " token)}})

(defn stored [dir] ((auth/load (auth/auth-path dir)) "acme"))

(deftest an-exchange-renders-its-templates-and-a-cache-hit-sends-nothing
  # The templates render into the token request only; the token and its
  # expiry land in the credential's cache; a cache hit sends nothing. The
  # session's end reports the strategy with its one exchange.
  (def [s url log] (token-server (fn [i _] (issued i))))
  (defer (:close s)
    (def dir (agent-dir url))
    (def baseline (auth/auth-metrics))
    (def before (now-ms))
    (def first-key (resolve dir))
    (def second-key (resolve dir))
    (def cached (stored dir))
    (is= [(served "short-1") (served "short-1")
          @[{:method "POST" :account "acc_1"
             :body {"refresh_token" "r-long" "account" "acc_1" "org" "wrk_1"}}]
          @{"type" "token_exchange" "refresh" "r-long" "accountId" "acc_1" "orgId" "wrk_1"
            "access" "short-1" "expires" true}
          {:auth_strategy "token_exchange" :auth_token_exchange_count 1 :auth_refresh_failed_count 0
           :auth_rejected_retry_count 0}]
         [first-key second-key
          (map |{:method ($ :method) :account (get-in $ [:headers "x-account"])
                 :body (json/decode ($ :body) :string)} log)
          (merge cached {"expires" (<= (+ before 3600000) (cached "expires") (+ (now-ms) 3600000))})
          (auth/auth-strategy-properties baseline)])))

(deftest a-hanging-token-endpoint-fails-within-its-deadline
  # The wait is the descriptor's bounded deadline, and the error names no
  # credential; the failure counts as a failed refresh.
  (def hold (ev/chan))
  (def [s url log] (token-server (fn [_ _] (ev/take hold) (issued 1))))
  (defer (do (ev/give hold true) (:close s))
    (def dir (agent-dir url "acme" {"timeoutMs" 300}))
    (def baseline (auth/auth-metrics))
    (def started (os/clock :monotonic))
    (def err (try (resolve dir) ([e] e)))
    (is (< (- (os/clock :monotonic) started) 5) "the wait is bounded")
    (is= ["Authentication failed for \"acme\": the token exchange failed (the token endpoint did not answer within 300ms).\n\nUpdate the provider's token_exchange credential in auth.json."
          1]
         [err ((auth/auth-strategy-properties baseline) :auth_refresh_failed_count)])))

(deftest concurrent-resolutions-single-flight-one-exchange
  # Every waiter re-reads under the flight and serves the winner's token.
  (def [s url log] (token-server (fn [i _] (issued i))))
  (defer (:close s)
    (def dir (agent-dir url))
    (def done (ev/chan 4))
    (for _ 0 4 (ev/go (fn [] (ev/give done (try (resolve dir) ([err] err))))))
    (is= [(array/new-filled 4 (served "short-1")) 1]
         [(seq [_ :range [0 4]] (ev/take done)) (length log)])))

(deftest a-rejected-token-is-dropped-and-the-rotated-refresh-is-sent-next
  # A rotating endpoint accepts only the refresh it issued last; the
  # provider's rejection drops the served token (a rejected retry), so the
  # next resolution exchanges with the rotated refresh.
  (def [s url log] (token-server (fn [i _] (issued i true))))
  (defer (:close s)
    (def dir (agent-dir url "acme" {"refreshPath" "/refresh_token"}))
    (def baseline (auth/auth-metrics))
    (def first-key (resolve dir))
    (auth/refresh-rejected (auth/auth-path dir) "acme")
    (def second-key (resolve dir))
    (is= [(served "short-1") (served "short-2") @["r-long" "r-1"] "r-2"
          {:auth_strategy "token_exchange" :auth_token_exchange_count 2 :auth_refresh_failed_count 0
           :auth_rejected_retry_count 1}]
         [first-key second-key (map |((json/decode ($ :body) :string) "refresh_token") log) ((stored dir) "refresh")
          (auth/auth-strategy-properties baseline)])))

(deftest a-probe-of-the-configured-providers-exchanges-and-counts-nothing
  # registry.rs `get_available` asks whether a provider has auth; only a
  # request resolves it. Listing the models a cycle may land on reaches no
  # token endpoint and reports no strategy for the session.
  (def [s url log] (token-server (fn [i _] (issued i))))
  (defer (:close s)
    (def dir (agent-dir url "anthropic"))
    (def baseline (auth/auth-metrics))
    (switch-commands/available-models (types/make-scope :cwd dir :env {}) (auth/auth-path dir))
    (is= [@[] {}] [log (auth/auth-strategy-properties baseline)])))

(deftest a-malformed-descriptor-is-a-provider-named-load-error
  (def errors
    (seq [block :in [{"strategy" "token-exchange" "tokenUrl" "http://auth.example.test" "tokenPath" "/t"}
                 {"strategy" "token-exchange" "tokenUrl" "https://a.test" "tokenPath" "/t" "requestBody" {"k" "{{HOME}}"}}
                 {"strategy" "token-exchange" "tokenUrl" "https://a.test" "tokenPath" "/t" "clientId" "cli"}
                 {"strategy" "token-exchange" "tokenUrl" "https://a.test"}]]
      (++ n)
      (def dir (string tmp "/m" n))
      (os/mkdir dir)
      (spit (string dir "/models.json") (json/encode-string {"providers" {"acme" {"auth" block}}}))
      (try (token-exchange/spec dir "acme") ([e] e))))
  (def prefix "Provider acme: invalid \"auth\": ")
  (is= (map |(string prefix $)
            ["\"tokenUrl\" must use https (plain http only for loopback hosts)"
             "unknown template placeholder \"{{HOME}}\" (use {{refresh}}, {{accountId}}, or {{orgId}})"
             "\"clientId\" applies only to the \"oauth\" strategy"
             "\"tokenPath\" is required for \"token-exchange\""])
       errors))

(deftest an-api-key-descriptor-reports-the-static-strategy
  # resolver.rs: a provider whose descriptor declares `api-key` keeps its
  # static key and counts a static descriptor resolve.
  (++ n)
  (def dir (string tmp "/k" n))
  (os/mkdir dir)
  (spit (string dir "/models.json") (json/encode-string {"providers" {"acme" {"auth" {"strategy" "api-key"}}}}))
  (auth/set-credential (auth/auth-path dir) "acme" {"type" "api_key" "key" "sk-static"})
  (def baseline (auth/auth-metrics))
  (is= [{:key "sk-static" :type "api_key"}
        {:auth_strategy "api_key" :auth_token_exchange_count 0 :auth_refresh_failed_count 0 :auth_rejected_retry_count 0}]
       [(resolve dir) (auth/auth-strategy-properties baseline)]))

(def- unauthorized
  {:status 401 :headers {"Content-Type" "application/json"}
   :body `{"type":"error","error":{"type":"authentication_error","message":"token expired"}}`})

(defn- reply [text]
  {:status 200 :headers {"Content-Type" "text/event-stream"}
   :body (string/join (map |(string "data: " $ "\n\n")
                           [`{"type":"message_start","message":{"usage":{"input_tokens":1}}}`
                            `{"type":"content_block_start","index":0,"content_block":{"type":"text"}}`
                            (string `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"` text `"}}`)
                            `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}`
                            `{"type":"message_stop"}`]))})

(defn- inference-session [replies]
  # A session on the built-in Anthropic provider whose models.json descriptor
  # exchanges its token at the same loopback server, which answers the
  # model's requests with `replies` in order.
  (def inference @[])
  (var exchanges 0)
  (def [s url log] (token-server (fn [i r]
                                   (if (= (r :path) "/token")
                                     (issued (++ exchanges))
                                     (do (array/push inference r)
                                       (get replies (dec (length inference)) unauthorized))))))
  (def dir (agent-dir url "anthropic"))
  (def session (agent/open-session {:scope (types/make-scope :cwd dir :env {"ANTHROPIC_BASE_URL" (url "")})
                                    :model "claude-haiku-5-5" :auth-file (auth/auth-path dir) :retry-base 0.01}))
  [session s log inference])

(deftest a-rejected-token-refreshes-once-and-the-retry-succeeds
  # A 401 drops the served token and the retry's resolution exchanges again;
  # the next turn reuses the refreshed token.
  (def [session s log inference] (inference-session [unauthorized (reply "one") (reply "two")]))
  (defer (do (agent/close-session session) (:close s))
    (def baseline (auth/auth-metrics))
    (def texts [((agent/run-turn session "hello") :text) ((agent/run-turn session "again") :text)])
    (is= [["one" "two"] 2 @["Bearer short-1" "Bearer short-2" "Bearer short-2"] 1]
         [texts (length (filter |(= ($ :path) "/token") log)) (map |(get-in $ [:headers "authorization"]) inference)
          ((auth/auth-strategy-properties baseline) :auth_rejected_retry_count)])))

(deftest a-second-rejection-surfaces-without-a-refresh-loop
  (def [session s log inference] (inference-session [unauthorized unauthorized (reply "never")]))
  (defer (do (agent/close-session session) (:close s))
    (def err (try (agent/run-turn session "hello") ([e] (string e))))
    (is (string/find "401" err) err)
    (is= [2 2] [(length (filter |(= ($ :path) "/token") log)) (length inference)])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
