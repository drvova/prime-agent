# Provider request admission (crates/pa-ai/src/admission/tests.rs and
# limits_tests.rs): the header families, the limiter against a provider
# that 429s above its window, foreground-first service, configured caps and
# key-pool rotation.
(use ./harness)
(import ../src/ai/admission :as admission)
(import ../src/ai/providers :as providers)
(import ../src/ai/providers/openai-chat :as openai-chat)
(import ../src/ai/retry_after :as retry-after)
(import ../src/std/http :as http)
(import ../src/compaction :as compaction)
(import ../src/branch_summary :as branch-summary)

(deftest each-header-family-reads-into-a-limit-report
  (def now 1700000000000)
  (def openai {"x-ratelimit-limit-requests" "500" "x-ratelimit-remaining-requests" "499"
               "x-ratelimit-reset-requests" "120ms" "x-ratelimit-limit-tokens" "30000"
               "x-ratelimit-remaining-tokens" "29000" "x-ratelimit-reset-tokens" "2s"})
  # The input-token window is the tightest Anthropic window (10%), so it paces.
  (def anthropic {"anthropic-ratelimit-requests-limit" "50" "anthropic-ratelimit-requests-remaining" "49"
                  "anthropic-ratelimit-requests-reset" "2999-01-01T00:00:00Z"
                  "anthropic-ratelimit-tokens-limit" "100000" "anthropic-ratelimit-tokens-remaining" "90000"
                  "anthropic-ratelimit-input-tokens-limit" "80000" "anthropic-ratelimit-input-tokens-remaining" "8000"
                  "anthropic-ratelimit-output-tokens-limit" "20000" "anthropic-ratelimit-output-tokens-remaining" "19000"})
  (is= [{:requests {:limit 500 :remaining 499 :reset-ms 120} :tokens {:limit 30000 :remaining 29000 :reset-ms 2000}}
        {:requests {} :tokens {}}
        {:requests {} :tokens {} :retry-after-ms 7000}
        {:requests {:limit 50 :remaining 49 :reset-ms (retry-after/reset-ms "2999-01-01T00:00:00Z" now)}
         :tokens {:limit 80000 :remaining 8000}}]
       (tuple ;(map |(admission/parse-limit-report $ now) [openai {} {"retry-after" "7"} anthropic]))))

(def window-limit 10)

(defn windowed-provider
  ```A loopback provider allowing `window-limit` requests per fixed 1 s
  window, reporting its window in OpenAI-style headers and answering 429
  above it. Returns [server rejected-count-table url].```
  []
  (def counts @{:rejected 0})
  (var window-start (os/clock :monotonic))
  (var in-window 0)
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (when (>= (- (os/clock :monotonic) window-start) 1)
                    (set window-start (os/clock :monotonic))
                    (set in-window 0))
                  (++ in-window)
                  (def reset (max 1 (math/floor (* 1000 (- 1 (- (os/clock :monotonic) window-start))))))
                  (def headers {"x-ratelimit-limit-requests" "600"
                                "x-ratelimit-remaining-requests" (string (max 0 (- window-limit in-window)))
                                "x-ratelimit-reset-requests" (string reset "ms")})
                  (def allowed (<= in-window window-limit))
                  # Hold the request a moment, so parallel requests overlap.
                  (ev/sleep 0.03)
                  (if allowed
                    {:status 200 :headers (merge headers {"Content-Type" "text/event-stream"})
                     :body (string "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"ok\"},\"finish_reason\":null}]}\n\n"
                                   "data: {\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
                                   "data: [DONE]\n\n")}
                    (do (put counts :rejected (inc (counts :rejected)))
                      {:status 429 :headers (merge headers {"Content-Type" "application/json"})
                       :body "{\"error\":{\"message\":\"Rate limit reached\",\"type\":\"rate_limit_exceeded\"}}"})))))
  [server counts (string "http://127.0.0.1:" (in (net/localname server) 1) "/v1")])

(defn windowed-target [provider url]
  {:model {:id "windowed-1" :provider provider :api "openai-completions" :context 128000 :max-output 256
           :input ["text"]}
   :key "sk-windowed" :base url :env {}})

(defn burst
  "Run `n` calls of (f) in parallel; their answers (or errors), in completion order."
  [n f]
  (def done (ev/chan n))
  (for _ 0 n (ev/go (fn [] (ev/give done (try (f) ([err] [:error err]))))))
  (seq [_ :range [0 n]] (ev/take done)))

(deftest the-limiter-keeps-a-parallel-burst-under-the-reported-window
  # 30 parallel requests against a window of 10: sent straight they draw
  # 429s; through admission the limiter paces to the reported window.
  (def request {:system "" :messages [{:role :user :text "hi"}] :max-tokens 16})
  (def [unpaced unpaced-counts unpaced-url] (windowed-provider))
  (def target (windowed-target :windowed-unpaced unpaced-url))
  (burst 30 |(openai-chat/stream-turn target request (fn [_] nil)))
  (:close unpaced)
  (def [paced paced-counts paced-url] (windowed-provider))
  (def target (windowed-target :windowed-paced paced-url))
  (def stops (burst 30 |(get (providers/stream-turn target request) :stop)))
  (:close paced)
  (is (pos? (unpaced-counts :rejected)) "the unpaced burst must exceed the window")
  (is= [0 (tuple ;(array/new-filled 30 :stop))] [(paced-counts :rejected) (tuple ;stops)]))

(defn success [] {:outcome :success :limits {}})

(deftest foreground-is-served-before-background-under-contention
  # The foreground waiter goes ahead of a background one that queued
  # earlier but has not waited out its aging offset.
  (def pool (admission/make-pool (merge admission/provider-config {:initial-concurrency 1 :max-concurrency 1})))
  (def key {:provider "contended" :credential "" :scope "m"})
  (def now (admission/now-ms))
  (def held (admission/acquire pool {:key key :priority :foreground :enqueued-at-ms now}))
  (def order @[])
  (def done (ev/chan 2))
  (each [name priority enqueued] [["background" :background (- now 1000)] ["foreground" :foreground now]]
    (ev/go (fn []
             (def g (admission/acquire pool {:key key :priority priority :enqueued-at-ms enqueued}))
             (array/push order name)
             (admission/finish-grant g (success))
             (ev/give done true))))
  # Both waiters are queued once the slot's waiter set holds them.
  (while (< (length (get-in pool [:slots key :waiters])) 2) (ev/sleep 0.001))
  (admission/finish-grant held (success))
  (ev/take done)
  (ev/take done)
  (is= @["foreground" "background"] order))

(deftest the-pacing-rows-read-what-each-controller-allows-now
  (def pool (admission/make-pool admission/provider-config))
  (def now (admission/now-ms))
  (def held (admission/acquire pool {:key {:provider "zeta" :credential "" :scope "m2"} :priority :foreground :enqueued-at-ms now}))
  (def g (admission/acquire pool {:key {:provider "alpha" :credential "" :scope "m1"} :priority :foreground :enqueued-at-ms now}))
  (admission/finish-grant g {:outcome :throttled :limits {}})
  (is= @[{:provider "alpha" :model "m1" :concurrency 2 :ratePerMin 300 :concurrencyCeiling 4 :rateCeiling 600
          :inFlight 0 :reason "throttled"}
         {:provider "zeta" :model "m2" :concurrency 4 :ratePerMin 600 :inFlight 1 :reason "initial"}]
       (admission/pacing pool))
  (admission/finish-grant held (success)))

(defn scripted
  ```A paced scripted provider answering per API key: `answers` maps a key
  to :ok, :hold (answer once its channel is given) or [status headers]. It
  records each request it starts as [label key].```
  [answers]
  (def sent @[])
  (def release (ev/chan 10))
  {:sent sent :release release
   :run (fn [target request on-event]
          (array/push sent [(request :label) (target :key)])
          (match (answers (target :key))
            :ok (do (when-let [h (request :on-response)] (h {:status 200 :headers {}}))
                  (on-event {:type :text :delta "ok"})
                  {:stop :stop :message {:role :assistant :text "ok"} :usage {}})
            :hold (do (ev/take release)
                    (when-let [h (request :on-response)] (h {:status 200 :headers {}}))
                    {:stop :stop :message {:role :assistant :text "ok"} :usage {}})
            [status headers] (do (when-let [h (request :on-response)] (h {:status status :headers headers}))
                               (errorf "provider: scripted returned %d: refused" status))))})

(defn model-target [provider key &opt pool]
  {:model {:id "m" :provider provider :api "scripted"} :key key :key-pool pool :env {}})

(defn send [provider target label &opt ring]
  (admission/admitted target {:label label} (fn [_] nil) (provider :run) :ring-state-table ring))

(deftest a-cap-of-one-serializes-requests-and-an-aborted-waiter-frees-its-place
  # The second request waits for the first; a waiter aborted in the queue
  # leaves it without ever being sent, and the request behind it gets the slot.
  (def p (scripted {"k" :hold}))
  (admission/set-provider-limits {"capped-provider" 1})
  (def target (model-target :capped-provider "k"))
  (def results (ev/chan 3))
  (def first-request (ev/go (fn [] (ev/give results [:first (get (send p target "first") :stop)]))))
  (def aborted (ev/go (fn [] (ev/give results [:aborted (try (send p target "aborted") ([err] :aborted))]))))
  (def third (ev/go (fn [] (ev/give results [:third (get (send p target "third") :stop)]))))
  # Two requests queue behind the held slot once the first is sent.
  (while (empty? (p :sent)) (ev/sleep 0.001))
  (ev/sleep 0)
  (ev/cancel aborted "aborted")
  (def got-aborted (ev/take results))
  (def sent-while-held (array/slice (p :sent)))
  (ev/give (p :release) true)
  (def got-first (ev/take results))
  (ev/give (p :release) true)
  (def got-third (ev/take results))
  (admission/set-provider-limits {})
  (is= [@[["first" "k"]] @[["first" "k"] ["third" "k"]] [:aborted :aborted] [:first :stop] [:third :stop]]
       [sent-while-held (p :sent) got-aborted got-first got-third]))

(deftest a-throttled-key-rotates-the-retry-and-cools-until-its-reset
  # A 429 on key A is not the caller's: the request goes again at once on
  # key B, and later requests skip A until its retry-after passes.
  (def p (scripted {"key-a" [429 {"retry-after" "30"}] "key-b" :ok}))
  (def target (model-target :rotating-provider "key-a" ["key-a" "key-b"]))
  (def events @[])
  (def first-stop (get (admission/admitted target {:label "first"} |(array/push events ($ :type)) (p :run)) :stop))
  (def second-stop (get (send p target "second") :stop))
  # The cooldown is shared and ends at the provider's reset.
  (def r (admission/key-ring))
  (def rotation (admission/rotation-for "rotating-provider" ["key-a" "key-b"] "key-a" nil))
  (admission/cool r rotation 0 1000)
  (is= [@[:text] :stop :stop @[["first" "key-a"] ["first" "key-b"] ["second" "key-b"]] [[:key 1] [:key 0]]]
       [events first-stop second-stop (p :sent) [(admission/pick r rotation 999) (admission/pick r rotation 1000)]]))

(deftest a-rejected-key-is-skipped-from-then-on
  (def p (scripted {"key-a" [401 {}] "key-b" :ok}))
  (def target (model-target :rejecting-provider "key-a" ["key-a" "key-b"]))
  (def stops (seq [label :in ["first" "second" "third"]] (get (send p target label) :stop)))
  (is= [@[:stop :stop :stop] @[["first" "key-a"] ["first" "key-b"] ["second" "key-b"] ["third" "key-b"]]]
       [stops (p :sent)]))

(deftest a-pinned-key-never-rotates
  # Only a request whose own key is one of the pool's rotates: a session's
  # own key (outside the pool) and a pinned named credential are sent alone.
  (def pool ["key-a" "key-b"])
  (is= [nil nil nil {:provider "p" :keys ["key-a" "key-b"] :original 1}]
       [(admission/rotation-for "p" pool "session-key" nil)
        (admission/rotation-for "p" pool "key-a" "named")
        (admission/rotation-for "p" ["key-b"] "key-b" nil)
        (admission/rotation-for "p" pool "key-b" nil)]))

(deftest a-summary-is-a-helper-call-queued-behind-the-users-turn
  # compaction_exec.rs and branch_summarization.rs send their summaries as
  # Priority::Helper: with the key's permits all held, each summary waits
  # with the helper's five-second aging offset, so a foreground turn that
  # arrives meanwhile is admitted first.
  (def target {:model {:id "m" :provider :helper-provider :api "openai-completions"} :key "k" :env {}
               :base "http://127.0.0.1:1/v1"})
  (def key (admission/request-key target))
  (def now (admission/now-ms))
  (def held (seq [_ :range [0 (admission/provider-config :initial-concurrency)]]
              (admission/acquire admission/local-pool {:key key :priority :foreground :enqueued-at-ms now})))
  # The cancelled summaries' ends go to this channel, not to stderr.
  (def quiet (ev/chan 2))
  (def summaries
    [(ev/go (fn [] (compaction/summarize target [{:role :user :text "hi"}])) nil quiet)
     (ev/go (fn [] (branch-summary/generate target [{:type "message" :message {:role "user" :content "hi"}}])) nil quiet)])
  (def waiters (get-in admission/local-pool [:slots key :waiters]))
  (while (< (length waiters) 2) (ev/sleep 0.001))
  (def helper-offsets (map |(>= (first $) (+ now 5000)) waiters))
  (each f summaries (ev/cancel f "done"))
  (ev/sleep 0)
  (each g held (admission/finish-grant g (success)))
  (is= [@[true true] 0] [helper-offsets (length waiters)]))

(report)
