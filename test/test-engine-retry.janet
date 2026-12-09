# Ported from pa-core session_engine/auto_retry/tests.rs and provider_retry.rs.
(use ./harness)
(import ../src/engine/retry :as retry)
(import ../src/ai/retry_after :as retry-after)
(import ../src/ai/providers :as providers)
(import ../src/ai/models :as models)
(import ../src/types :as types)
(import ../src/std/http :as http)

(def fast {:enabled true :max-retries 3 :base-delay 0.005 :max-retry-delay 0.05 :max-delay math/inf})

(defn failed [kind &opt status retry-after]
  {:stop :error :error "provider down" :failure {:kind kind :status status :retry-after retry-after}})

(def ok {:stop "end_turn" :message {:role :assistant :text "done" :calls []}})

(defn run
  "Run the loop over `replies` (taken in order, the last repeating); returns
  [reply attempts events kinds]."
  [policy replies &named wait aborted?]
  (def events @[])
  (def kinds @[])
  (var n 0)
  (def reply (retry/run-with-retry policy
                                   (fn [kind _] (array/push kinds kind)
                                     (def r (get replies n (last replies))) (++ n) r)
                                   |(array/push events $)
                                   (or wait (fn [_] true))
                                   :aborted? aborted? :rand01 (fn [] 0.5)))
  [reply n events kinds])

(deftest jitter-stays-inside-the-band-and-mid-is-identity
  (is= 1 (retry/jittered-delay 1 0.5))
  (is= 0.8 (retry/jittered-delay 1 0))
  (is= 1.2 (retry/jittered-delay 1 1))
  (is= 0.8 (retry/jittered-delay 1 -3)))

(deftest retry-delay-exponentially-backs-off
  (def p (merge retry/default-policy))
  (is= @[{:wait 2} {:wait 4} {:wait 8}] (map |(retry/retry-delay $ nil p) [1 2 3]))
  # A server-requested wait wins when it is longer, and fails at once past the cap.
  (is= {:wait 10} (retry/retry-delay 1 10 p))
  (is= {:exceeds-cap 90} (retry/retry-delay 1 90 p))
  (is= {:wait 90} (retry/retry-delay 1 90 (merge p {:max-retry-delay 0}))))

(deftest transient-failure-is-retried-until-success-with-events
  (def [reply n events] (run fast [(failed "server_error" 500) (failed "server_error" 500) ok]))
  (is= [ok 3] [reply n])
  (is= @[{:type :retry :attempt 1 :max-attempts 3 :delay 0.005 :error "provider down"}
         {:type :retry :attempt 2 :max-attempts 3 :delay 0.01 :error "provider down"}
         {:type :retry-end :success true :attempt 2}]
       events))

(deftest exhausted-retries-surface-the-final-error
  (def [reply n events] (run fast [(failed "server_error")]))
  (is= [:error 4 4] [(reply :stop) n (length events)])
  (is= {:type :retry-end :success false :attempt 3 :error "provider down"} (last events)))

(deftest a-retry-budget-above-the-ceiling-gives-up-at-the-ceiling
  (def [_ n events] (run (merge fast {:max-retries 30}) [(failed "server_error")]))
  (is= [(inc retry/max-total-retries) {:type :retry-end :success false :attempt retry/max-total-retries :error "provider down"}]
       [n (last events)]))

(deftest throttled-retries-do-not-grow-the-backoff
  (def [_ _ events] (run fast [(failed "rate_limit" 429) (failed "overloaded" 529) (failed "rate_limit" 429) ok]))
  (is= @[0.005 0.005 0.005] (map |($ :delay) (filter |(= ($ :type) :retry) events))))

(deftest permanent-failures-never-retry-but-disclose
  (each kind ["invalid_request" "refusal" "permission" "safety" "payment_required"]
    (def [reply n events] (run fast [(failed kind 400)]))
    (is= [:error 1 @[{:type :retry-end :success false :attempt 0 :error "provider down"}]]
         [(reply :stop) n events])))

(deftest a-404-is-a-routing-blip-and-retries
  (def [_ n] (run fast [(failed "invalid_request" 404) ok]))
  (is= 2 n))

(deftest auth-retries-once
  (def [_ n events] (run fast [(failed "auth" 401)]))
  (is= [2 {:type :retry-end :success false :attempt 1 :error "provider down"}] [n (last events)]))

(deftest context-overflow-never-enters-the-retry-loop
  (def [reply n events] (run fast [(failed "context_overflow" 413)]))
  (is= [:error 1 @[]] [(reply :stop) n events]))

(deftest cancelled-wait-aborts-with-retry-cancelled
  (def [reply n events] (run fast [(failed "server_error")] :wait (fn [_] false)))
  (is= [:aborted 1 {:type :retry-end :success false :attempt 1 :error "Retry cancelled"}]
       [(reply :stop) n (last events)]))

(deftest an-aborted-signal-racing-a-failure-stops-aborted
  (def [reply n events] (run fast [(failed "server_error")] :aborted? (fn [] true)))
  (is= [:aborted 1 @[]] [(reply :stop) n events]))

(deftest a-retry-after-beyond-the-cap-fails-at-once
  (def [reply n events] (run fast [(failed "rate_limit" 429 3600)]))
  (is= [:error 1 @[{:type :retry-end :success false :attempt 0 :error "provider down"}]]
       [(reply :stop) n events]))

(deftest a-disabled-policy-never-retries-but-discloses
  (def [_ n events] (run (merge fast {:enabled false}) [(failed "server_error" 500)]))
  (is= [1 @[{:type :retry-end :success false :attempt 0 :error "provider down"}]] [n events]))

(deftest attempt-errors-propagate
  (throws (retry/run-with-retry fast (fn [_ _] (error "turn crashed")) (fn [_]) (fn [_] true)) "turn crashed"))

(deftest a-reply-cut-at-the-output-limit-is-continued-up-to-the-cap
  (def cut {:stop "max_tokens" :message {:role :assistant :text "part" :calls []}})
  (def [reply n events kinds] (run fast [cut cut ok]))
  (is= [ok 3 @[] @[:first :continue-after-output-limit :continue-after-output-limit]] [reply n events kinds])
  (def [reply2 n2 events2] (run fast [cut]))
  (is= [:error 3] [(reply2 :stop) n2])
  (is= "The model's reply was cut off at its output limit 3 times in a row" ((last events2) :error)))

(deftest provider-errors-map-to-failure-kinds
  (is= {:kind "overloaded" :status 529} (retry/failure-of "provider: http://127.0.0.1:443/v1 returned 529: overloaded"))
  (is= {:kind "invalid_request" :status 400} (retry/failure-of "provider: x returned 400: bad request"))
  (is= {:kind "payment_required" :status 402} (retry/failure-of "provider: x returned 402: no credits"))
  (is= {:kind "context_overflow"} (retry/failure-of "context_length_exceeded"))
  (is= {:kind "network"} (retry/failure-of "Connection error."))
  (is= nil (retry/failure-of "provider: the faux script is exhausted"))
  # The port's own transport errors are the connection family, and retried.
  (is= @[{:kind "network"} {:kind "network"} {:kind "timeout"} {:kind "overloaded"}]
       (map retry/failure-of ["http: connection closed before a response" "read: Connection reset by peer"
                              "deadline expired" "provider: Overloaded"])))

# pa-ai utils_inner/stream_failure tests (parses_retry_after_headers) and http_retry.
(deftest retry-after-headers-are-read
  (def now 1700000000000)
  (is= @[250 3000 2000 nil 90000 1500 30000 12000 nil]
       (map |(retry-after/wait-ms ;$)
            [[{"retry-after-ms" "250" "retry-after" "9"} 200 now]
             [{"retry-after" "3"} 429 now]
             # An HTTP date: the wait to it.
             [{"retry-after" "Tue, 14 Nov 2023 22:13:22 GMT"} 503 now]
             [{"retry-after" "soon"} 503 now]
             # A 429 without Retry-After: the latest x-ratelimit reset.
             [{"x-ratelimit-reset-requests" "1m30s" "x-ratelimit-reset-tokens" "250ms"} 429 now]
             [{"x-ratelimit-reset" "1.5"} 429 now]
             [{"x-ratelimit-reset" "1700000030"} 429 now]
             [{"x-ratelimit-reset" "2023-11-14T22:13:32Z"} 429 now]
             # Only a 429 falls back to the reset headers.
             [{"x-ratelimit-reset" "5"} 503 now]])))

(deftest a-providers-retry-after-reaches-the-retry-policy
  (def server (http/serve "127.0.0.1" 0 (fn [_] {:status 429 :headers {"Retry-After" "7"} :body "slow down"})))
  (defer (:close server)
    (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
    (def scope (types/make-scope :cwd "/" :env {"OPENAI_API_KEY" "k" "OPENAI_BASE_URL" base}))
    (def [ok err] (protect (providers/stream-turn (models/target scope "gpt-4.1") {:system "s" :messages []})))
    (is= {:kind "rate_limit" :status 429 :retry-after 7} (retry/failure-of (string err)))))

(report)
