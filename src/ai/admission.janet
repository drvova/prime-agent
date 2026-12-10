# Provider request admission (pa-ai admission/): every model request waits
# for a permit before it is sent, so parallel work (subagents, many
# sessions) stays under each provider's real limits instead of sending into
# 429s.
#
# Limits are learned per key {:provider :credential :scope} (provider, a
# short one-way hash of the credential, model) by the controller in
# src/ai/control.janet: from the provider's own rate-limit headers when it
# sends them, and by AIMD from outcomes (429 / overload / latency rise) when
# it does not. Nothing is configured: the starting point is the
# conservative `provider-config`. A user may cap a provider's requests in
# flight across the process (`set-provider-limits`, the `providerLimits`
# setting), and a provider's key pool is served in rotation, a throttled key
# cooling until its reset and a rejected key skipped for the process's life.
#
# Admission sits on the provider request path only (providers/stream-turn):
# nothing on paint, startup or first render waits on it.

(import ../std/sha256 :as sha256)
(import ./control :as control)
(import ./retry_after :as retry-after)

(def provider-config
  ```The starting point for a provider nobody has measured yet: conservative
  concurrency, a rate a reported limit replaces at the first response, AIMD
  halving, and a 15-minute ceiling memory.```
  {:initial-concurrency 4 :min-concurrency 1 :max-concurrency 64
   :initial-rate-per-min 600 :min-rate-per-min 1 :max-rate-per-min 100000 :rate-step-per-min 60
   :decrease-keep-pct 50 :latency-keep-pct 75 :latency-rise-pct 300 :latency-rise-samples 3
   :headroom-pct 20 :decrease-spacing-ms 2000 :ceiling-ttl-ms (* 15 60000)})

(def- recheck-ms "The longest a waiter sleeps before re-checking its slot." 250)
(def- default-cooldown-ms "The cooldown of a throttled key whose response named no reset." 10000)
(def pacing-retry-after-cap-ms
  ```A server-requested wait longer than this is a quota reset, not pacing:
  the request fails with the provider's error, and the controller does not
  block the key for it.```
  60000)

(defn now-ms "Epoch milliseconds (the controller's clock)." []
  (math/floor (* 1000 (os/clock :realtime))))

(defn key-hash
  "The first 12 hex digits of a credential's SHA-256: an identity that carries no secret."
  [secret]
  (string/slice (sha256/digest (or secret "")) 0 12))

(defn credential-identity
  ```The stable admission identity of a named credential: it never changes
  when an OAuth refresh rotates the token, and it carries no secret.```
  [provider id]
  (key-hash (string provider ":" id)))

(defn request-key
  ```The independently limited unit a request to `target` counts against:
  its provider, its stable credential identity (a pinned named credential's
  :admission-credential) or else its key's short hash, and its model.```
  [target]
  {:provider (string (get-in target [:model :provider]))
   :credential (or (target :admission-credential) (key-hash (target :key)))
   :scope (get-in target [:model :id])})

# ------------------------------------------------------------------
# Statistics for the adoption telemetry: counts only, never a key or URL.

(def- stat-names [:waited-count :wait-ms :throttled-count :decrease-count :slot-queued-count
                  :cooldown-wait-count :key-rotation-count :bad-key-count])
(def- stats (tabseq [k :in stat-names] k 0))

(defn- count-stat [k &opt n] (put stats k (+ (stats k) (or n 1))))

(defn take-stats
  "The counts since the last take (and reset them)."
  []
  (def taken (table/to-struct stats))
  (each k stat-names (put stats k 0))
  taken)

# ------------------------------------------------------------------
# The rate-limit header families

(defn parse-limit-report
  ```Read every rate-limit header family a response carried (lower-case
  names) into a limit report: OpenAI-style `x-ratelimit-{limit,remaining,
  reset}-{requests,tokens}`, Anthropic `anthropic-ratelimit-{requests,
  tokens,input-tokens,output-tokens}-{limit,remaining,reset}`, and
  `retry-after` / `retry-after-ms`. Of Anthropic's token windows the
  tightest paces. A response without them is the empty report.```
  [headers now]
  (defn window [name-of]
    (defn number [part]
      (when-let [raw (get headers (name-of part))]
        (def n (scan-number (string/trim raw)))
        (when (and (int? n) (>= n 0)) n)))
    (def reset (when-let [raw (get headers (name-of "reset"))] (retry-after/reset-ms raw now)))
    {:limit (number "limit") :remaining (number "remaining") :reset-ms reset})
  (def requests (find |(not (empty? $))
                      [(window |(string "x-ratelimit-" $ "-requests"))
                       (window |(string "anthropic-ratelimit-requests-" $))]))
  (def tokens (filter |(not (empty? $))
                      [(window |(string "x-ratelimit-" $ "-tokens"))
                       (window |(string "anthropic-ratelimit-tokens-" $))
                       (window |(string "anthropic-ratelimit-input-tokens-" $))
                       (window |(string "anthropic-ratelimit-output-tokens-" $))]))
  (defn tightness [w]
    (if (and (w :limit) (w :remaining) (pos? (w :limit))) (div (* (w :remaining) 10000) (w :limit)) math/inf))
  (def tightest (reduce (fn [best w] (if (< (tightness w) (tightness best)) w best)) (first tokens) tokens))
  {:requests (or requests {}) :tokens (or tightest {})
   :retry-after-ms (retry-after/wait-ms headers 200 now)})

# ------------------------------------------------------------------
# The permit pool: one controller, rate bucket and deadline-ordered waiter
# set per key.

(defn make-pool
  ```A permit pool on `config` (a controller config) and `clock` (epoch
  milliseconds by default; a request's :enqueued-at-ms reads the same).```
  [config &opt clock]
  @{:config config :clock (or clock now-ms) :slots @{}})

(def local-pool "This process's pool: every provider request admits through it." (make-pool provider-config))

(defn- slot-of [pool key]
  (or (get-in pool [:slots key])
      (let [now ((pool :clock))
            c (control/controller (pool :config) now)
            slot @{:controller c :bucket (control/bucket ((control/target c) :rate-per-min) now)
                   :in-flight 0 :waiters @[] :next-ticket 0 :wakers @[]}]
        (put (pool :slots) key slot)
        slot)))

(defn- wake [slot]
  (each ch (slot :wakers) (when (zero? (ev/count ch)) (ev/give ch :wake)))
  (array/clear (slot :wakers)))

(defn- finish [pool key observation]
  # Return a permit and fold its observation in: true when the controller
  # cut capacity.
  (def slot (slot-of pool key))
  (def now ((pool :clock)))
  (put slot :in-flight (max 0 (dec (slot :in-flight))))
  (def before (control/target (slot :controller)))
  (def after (control/observe (slot :controller) observation now))
  (unless (= (after :rate-per-min) (before :rate-per-min))
    (control/set-rate (slot :bucket) (after :rate-per-min) now))
  (def requests (get-in observation [:limits :requests] {}))
  (when-let [remaining (requests :remaining)]
    (control/sync-window (slot :bucket) (max 0 (- remaining (slot :in-flight))) (requests :reset-ms) now))
  (def tokens (get-in observation [:limits :tokens] {}))
  (when (= 0 (tokens :remaining))
    (control/sync-window (slot :bucket) 0 (tokens :reset-ms) now))
  (wake slot)
  (and (truthy? (index-of (after :reason) [:throttled :overloaded :latency-rise]))
       (or (< (after :concurrency) (before :concurrency)) (< (after :rate-per-min) (before :rate-per-min)))))

(defn- grant [pool key waited-ms]
  @{:pool pool :key key :waited-ms waited-ms :done false})

(defn finish-grant
  ```Return a held permit with what its request observed; true when the
  controller cut capacity in response. A grant finishes once: a later
  finish does nothing.```
  [g observation]
  (unless (g :done)
    (put g :done true)
    (finish (g :pool) (g :key) observation)))

(defn try-acquire
  ```A permit for `request` ({:key :priority :enqueued-at-ms}) right now, or
  nil: only when nobody is queued, no server-requested wait holds the key,
  the concurrency cap has room and the bucket has a token.```
  [pool request]
  (def slot (slot-of pool (request :key)))
  (def now ((pool :clock)))
  (def t (control/target (slot :controller)))
  (when (and (empty? (slot :waiters))
             (<= (or (t :blocked-until-ms) 0) now)
             (< (slot :in-flight) (t :concurrency))
             (zero? (control/try-take (slot :bucket) now)))
    (put slot :in-flight (inc (slot :in-flight)))
    (grant pool (request :key) 0)))

(defn acquire
  ```Wait for a permit for `request` ({:key :priority :enqueued-at-ms}):
  waiters are served in service-deadline order, each once the key's
  server-requested wait has passed, its concurrency cap has room and its
  bucket has a token. A waiter cancelled while it waits leaves the queue.```
  [pool request]
  (def key (request :key))
  (def slot (slot-of pool key))
  (def started ((pool :clock)))
  (def entry [(control/service-deadline (request :priority) (request :enqueued-at-ms)) (slot :next-ticket)])
  (put slot :next-ticket (inc (slot :next-ticket)))
  (array/push (slot :waiters) entry)
  (sort (slot :waiters))
  (var granted nil)
  (defer (when-let [i (index-of entry (slot :waiters))]
           (array/remove (slot :waiters) i)
           (wake slot))
    (while (nil? granted)
      (def now ((pool :clock)))
      (def t (control/target (slot :controller)))
      (def wait
        (cond
          (> (or (t :blocked-until-ms) 0) now) (- (t :blocked-until-ms) now)
          (or (not= entry (first (slot :waiters))) (>= (slot :in-flight) (t :concurrency))) recheck-ms
          (control/try-take (slot :bucket) now)))
      (if (zero? wait)
        (do (array/remove (slot :waiters) 0)
          (put slot :in-flight (inc (slot :in-flight)))
          (set granted (grant pool key (- ((pool :clock)) started))))
        # Woken by a finished permit or a waiter leaving, else re-checked.
        (let [ch (ev/chan 2)]
          (array/push (slot :wakers) ch)
          (ev/go (fn [] (ev/sleep (/ (min wait recheck-ms) 1000)) (ev/give ch :recheck)))
          (ev/take ch)))))
  granted)

(defn pacing
  ```The read-only controller view per key (the `/usage` page's pacing
  rows), sorted by provider and model.```
  [pool]
  (sort-by |[($ :provider) ($ :model)]
           (seq [[key slot] :pairs (pool :slots)]
             (def l (control/learned (slot :controller)))
             {:provider (key :provider) :model (key :scope) :concurrency (l :concurrency)
              :rate-per-min (l :rate-per-min) :concurrency-ceiling (l :concurrency-ceiling)
              :rate-ceiling (l :rate-ceiling) :in-flight (slot :in-flight) :reason (l :reason)})))

# ------------------------------------------------------------------
# Configured per-provider caps (`providerLimits.<provider>.maxConcurrent`):
# a hard ceiling on one provider's requests in flight across the process,
# above the adaptive controller. Waiters are served first come, first
# served; a waiter whose request is aborted leaves the queue, and a held
# slot returns when its request settles.

(def- caps @{})

(defn set-provider-limits
  ```Replace the process's provider caps with `limits` (provider id ->
  most requests in flight; zero is no cap). A provider whose cap is
  unchanged keeps its slots and queue; a changed cap starts a fresh one,
  and requests holding the old cap's slots finish against it.```
  [limits]
  (def kept-caps @{})
  (eachp [provider most] limits
    (when (pos? most)
      (def kept (caps (string provider)))
      (put kept-caps (string provider) (if (and kept (= (kept :max) most)) kept @{:max most :held 0 :queue @[]}))))
  (table/clear caps)
  (merge-into caps kept-caps))

(defn- release-slot
  # A settled request's slot goes straight to the next waiter.
  [cap]
  (if (empty? (cap :queue))
    (put cap :held (max 0 (dec (cap :held))))
    (let [waiter (first (cap :queue))]
      (array/remove (cap :queue) 0)
      (ev/give waiter :slot))))

(defn- take-slot
  # Hold one of the cap's slots, waiting in line when they are all held.
  [cap]
  (if (< (cap :held) (cap :max))
    (put cap :held (inc (cap :held)))
    (let [ch (ev/chan 1)]
      (count-stat :slot-queued-count)
      (array/push (cap :queue) ch)
      (var got false)
      # A waiter that leaves hands back a slot passed to it meanwhile.
      (defer (unless got
               (if-let [i (index-of ch (cap :queue))]
                 (array/remove (cap :queue) i)
                 (when (pos? (ev/count ch)) (ev/take ch) (release-slot cap))))
        (ev/take ch)
        (set got true)))))

# ------------------------------------------------------------------
# API key rotation: a provider's key pool (its key variable's pool
# variable, e.g. OPENAI_API_KEYS) is served round-robin among the keys not
# cooling down. Key values never leave the request: the ring keys its state
# by the key's short hash.

(defn key-ring "A fresh key ring (the process keeps one, `ring`)." [] @{})

(def ring "This process's key state per provider." (key-ring))

(defn rotation-for
  ```The rotation a request to `provider` takes from `pool` (its env key
  pool): nil unless the pool holds two or more keys and the request's own
  `key` is one of them. A request pinned to its own credential (a named
  credential's `credential` identity, a key from outside the pool) is sent
  with its key alone.```
  [provider pool key credential]
  (when-let [original (and (nil? credential) key (index-of key (or pool [])))]
    (when (>= (length pool) 2)
      {:provider provider :keys (tuple ;pool) :original original})))

(defn- provider-ring [r provider]
  (or (r provider) (let [p @{:cursor 0 :keys @{}}] (put r provider p) p)))

(defn- key-state [r rotation index]
  (def states ((provider-ring r (rotation :provider)) :keys))
  (def hash (key-hash ((rotation :keys) index)))
  (or (states hash) (let [k @{:cooling-until 0 :bad false}] (put states hash k) k)))

(defn pick
  ```The key a request is sent with next, round-robin among the keys neither
  bad nor cooling at `now`: [:key i], [:wait i until] (every usable key is
  cooling; key i is free first, at `until`), or [:exhausted] (the provider
  rejected every key).```
  [r rotation now]
  (def n (length (rotation :keys)))
  (def provider (provider-ring r (rotation :provider)))
  (var soonest nil)
  (var chosen nil)
  (for offset 0 n
    (when (nil? chosen)
      (def i (% (+ (provider :cursor) offset) n))
      (def k (key-state r rotation i))
      (cond
        (k :bad) nil
        (<= (k :cooling-until) now) (do (put provider :cursor (inc i)) (set chosen [:key i]))
        (or (nil? soonest) (< (k :cooling-until) (soonest 2))) (set soonest [:wait i (k :cooling-until)]))))
  (or chosen soonest [:exhausted]))

(defn cool
  "Cool key `index` until `until` (a later cooldown already set stands)."
  [r rotation index until]
  (def k (key-state r rotation index))
  (put k :cooling-until (max (k :cooling-until) until)))

(defn mark-bad
  "Skip key `index` for the process's life; true the first time."
  [r rotation index]
  (def k (key-state r rotation index))
  (def first-time (not (k :bad)))
  (put k :bad true)
  first-time)

(defn cooldown-ms
  ```How long a throttled key cools: the provider's requested wait, else the
  reset of a window it reported exhausted, else ten seconds. A long quota
  reset is kept whole: the pool's other keys serve meanwhile.```
  [limits]
  (def exhausted (keep |(when (= 0 ($ :remaining)) ($ :reset-ms))
                       [(get limits :requests {}) (get limits :tokens {})]))
  (or (limits :retry-after-ms) (unless (empty? exhausted) (max ;exhausted)) default-cooldown-ms))

# ------------------------------------------------------------------
# The gate on the provider request path

(defn- classify
  # How one finished request ended, as far as capacity is concerned.
  [ok err status]
  (def text (if ok "" (string err)))
  (cond
    ok :success
    (or (= status 429) (string/find "rate_limit" text)) :throttled
    (or (= status 503) (= status 529) (string/find "overloaded" text)) :overloaded
    :failed))

(defn admitted
  ```Run `(run target request on-event)` (a provider's turn) once the request
  holds a permit, and a slot under its provider's configured cap; the
  permit goes back with what the request observed (its outcome, the time to
  its first event, the provider's rate-limit headers, read through the
  request's :on-response hook that turn/stream calls). The request's class
  is `(request :priority)` (:foreground, :subagent, :helper or :background).

  A target with a key pool (:key-pool, its own :key among them) is sent with
  the pool's next usable key; one whose key was throttled or rejected
  (401/403) before any output is sent again at once with another usable
  key. A request cancelled while it waits holds nothing.```
  [target request on-event run &named pool ring-state-table]
  (def pool (or pool local-pool))
  (def r (or ring-state-table ring))
  (def provider (string (get-in target [:model :provider])))
  (def priority (get request :priority :foreground))
  (def enqueued (now-ms))
  (def rotation (rotation-for provider (target :key-pool) (target :key) (target :admission-credential)))
  (var rotations-left (if rotation (dec (length (rotation :keys))) 0))
  (var next-key nil)
  (var settled nil)
  (while (nil? settled)
    (def cap (caps provider))
    (when cap (take-slot cap))
    (defer (when cap (release-slot cap))
      (def index
        (when rotation
          (or (when-let [k next-key] (set next-key nil) k)
              (do
                (var chosen nil)
                (while (nil? chosen)
                  (def now (now-ms))
                  (match (pick r rotation now)
                    [:key i] (set chosen i)
                    # Every key was rejected: the request's own key sends, and its error is the turn's.
                    [:exhausted] (set chosen (rotation :original))
                    # A quota reset is not waited out: the soonest key sends.
                    [:wait i until] (if (> (- until now) pacing-retry-after-cap-ms)
                                      (set chosen i)
                                      (do (count-stat :cooldown-wait-count)
                                        (ev/sleep (/ (- until now) 1000))))))
                chosen))))
      (def sent (if index (merge target {:key ((rotation :keys) index)}) target))
      (def g (acquire pool {:key (request-key sent) :priority priority :enqueued-at-ms enqueued}))
      (when (pos? (g :waited-ms))
        (count-stat :waited-count)
        (count-stat :wait-ms (g :waited-ms)))
      (var response nil)
      (var first-output nil)
      (var observation {:outcome :failed :limits {}})
      (def started (os/clock :monotonic))
      (defer (when (finish-grant g observation) (count-stat :decrease-count))
        (def caller-hook (request :on-response))
        (def hooked (merge request {:on-response (fn [seen]
                                                   (set response seen)
                                                   (when caller-hook (caller-hook seen)))}))
        (def [ok value fib]
          (try [true (run sent hooked (fn [event]
                                        (unless first-output (set first-output (os/clock :monotonic)))
                                        (on-event event)))]
            ([err f] [false err f])))
        (def status (when response (response :status)))
        (def outcome (classify ok value (unless (= status 200) status)))
        (when (index-of outcome [:throttled :overloaded]) (count-stat :throttled-count))
        (def reported (if response (parse-limit-report (response :headers) (now-ms)) {}))
        (def wait (reported :retry-after-ms))
        (set observation
             {:outcome outcome
              :latency-ms (when (and (= outcome :success) first-output)
                            (math/round (* 1000 (- first-output started))))
              :limits (merge reported {:retry-after-ms (when (and wait (<= wait pacing-retry-after-cap-ms)) wait)})})
        (def given-up
          (when (and index (not ok) (nil? first-output))
            (cond
              (index-of outcome [:throttled :overloaded])
              (do (cool r rotation index (+ (now-ms) (cooldown-ms reported))) true)
              (or (= status 401) (= status 403))
              (do (when (mark-bad r rotation index) (count-stat :bad-key-count)) true))))
        (def following (when (and given-up (pos? rotations-left)) (pick r rotation (now-ms))))
        (if (= :key (get following 0))
          (do (-- rotations-left)
            (set next-key (following 1))
            (count-stat :key-rotation-count))
          (set settled (if ok [:value value] [:error value fib]))))))
  (match settled
    [:value v] v
    [:error err fib] (propagate err fib)))
