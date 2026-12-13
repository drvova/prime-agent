# Prompt-cache warming (pa-core session_engine/cache_warming): the seam
# every real model request of a session passes through.
#
# - A request asks for the session's cache retention: the
#   `PI_CACHE_RETENTION` override (the provider reads it itself), else the
#   `cacheRetention` setting.
# - Each settled real round folds its cache saving (reads against writes)
#   into the session's counters (`:cache-savings` events).
# - A settled round whose payload carried cache markers arms the session's
#   one warmer: near the end of the cache entry's lifetime the warmer sends
#   that round again with one output token when the expected saving clears
#   five cents, and stops after a cap (`cacheWarming`: off, active, idle).
#
# The warmer runs on its own task and never sits on the request path: the
# next real request cancels it before it is sent (a refresh not yet sent is
# never sent, one on the wire is dropped), and never waits on it.
#
# The rule is adapted from Nodecode's cache-warming.lisp (MIT): refresh at
# nine tenths of the entry's lifetime, only when the expected saving (the
# write the next round avoids, weighted by the chance that round comes
# before the entry expires, less the refresh's own cache read and output
# token) is at least five cents, and stop after an age cap.

(def retention-env "The override the providers read themselves (a wire identifier)." "PI_CACHE_RETENTION")

(def- refresh-fraction "How far into the entry's lifetime a refresh is sent." 0.9)
(def- refresh-margin "The least time a refresh leaves before the entry would expire, in seconds." 10)
(def minimum-saving-usd "Dollars a refresh must be expected to save to be sent." 0.05)
(def max-refreshes "Refreshes one armed round may send, whatever its phase allows by age." 12)
(def- short-ttl "Anthropic's default cache-entry lifetime, in seconds." 300)
(def- long-ttl "Anthropic's extended (`ttl: \"1h\"`) lifetime, in seconds." 3600)

(defn request-retention
  ```The cache retention a request asks for: nil when the environment's
  `PI_CACHE_RETENTION` is set (the provider reads it itself), else the
  `cacheRetention` setting ("short" or "long"), short by default.```
  [env-value setting]
  (when (empty? (or env-value ""))
    (if (= setting "long") :long :short)))

(defn warm-shape
  ```The lifetime, in seconds, a sent request's payload asks the cache to
  keep it: the shortest among its markers (Anthropic `cache_control`,
  Bedrock `cachePoint`), which sit on the system blocks, the last tool and
  the last message only. nil when it placed none, or when it thinks on a
  token budget: such a request cannot be repeated with one output token.```
  [payload]
  (defn at [d k] (or (get d k) (get d (string k))))
  (def budget (some |(= "enabled" (at (or $ {}) :type))
                    [(at payload :thinking) (at (or (at payload :additionalModelRequestFields) {}) :thinking)]))
  (def ttls @[])
  (defn collect [v]
    (cond
      (dictionary? v) (do (each k [:cache_control :cachePoint]
                            (when-let [marker (at v k)]
                              (array/push ttls (if (= "1h" (at marker :ttl)) long-ttl short-ttl))))
                        (each child (values v) (collect child)))
      (indexed? v) (each item v (collect item))))
  (unless budget
    (each part [(at payload :system) (at payload :tools) (last (or (at payload :messages) []))] (collect part))
    (unless (empty? ttls) (min ;ttls))))

(defn refresh-delay
  ```How long after now the next refresh is due, `since` seconds after the
  start of the request that last read the entry (a read renews the entry
  from the start of its request).```
  [ttl since]
  (max 0 (- (min (* ttl refresh-fraction) (- ttl refresh-margin)) since)))

(def- continuation
  ```The chance the next round comes before the refreshed entry expires, by
  phase: a running tool's result, or work in flight that wakes the session,
  surely does; a subagent waiting on its parent is usually re-tasked or
  collected; an idle session waits on a person.```
  {:tool-running 1 :awaiting-work 1 :awaiting-parent 0.5 :idle 0.15})

(def- max-age "How long after the round that armed it a warmer keeps refreshing, by phase (seconds)."
  {:tool-running 3600 :awaiting-work 3600 :awaiting-parent 1800 :idle 1800})

(defn prices
  ```Per-million-token prices of `model` as the cache is billed for an entry
  living `ttl` seconds: the catalog's read and write prices, with
  Anthropic's multipliers (reads 0.1x, writes 1.25x, one-hour writes 2x)
  where the catalog leaves them out and the one-hour write rate for a
  one-hour entry.```
  [model ttl]
  (def input (get model :input-price 0))
  (def long (>= ttl long-ttl))
  (def write (get model :cache-write-price 0))
  (def read (get model :cache-read-price 0))
  {:input input :output (get model :output-price 0)
   :cache-read (if (pos? read) read (* input 0.1))
   :cache-write (if (or long (<= write 0)) (* input (if long 2 1.25)) write)})

(defn request-savings
  ```The dollars one request saved through the cache: its cache reads
  against the same tokens uncached, less what its cache writes cost above
  uncached input.```
  [p usage]
  (/ (- (* (get usage :cache-read 0) (- (p :input) (p :cache-read)))
        (* (get usage :cache-write 0) (- (p :cache-write) (p :input))))
     1e6))

(defn expected-saving
  ```The dollars one refresh of a `tokens` prompt is expected to save in
  `phase`: the write the next round avoids, weighted by the chance it comes
  in time, less the refresh's own read and one output token.```
  [p tokens phase]
  (/ (- (* (continuation phase) (max 0 (- (p :cache-write) (p :cache-read))) tokens)
        (+ (* (p :cache-read) tokens) (p :output)))
     1e6))

(defn verdict
  ```What a due warmer does: [:refresh expected-saving-usd], or [:stop
  reason] with reason :disabled (`cacheWarming: off`), :idle-not-warmed
  (`active` never warms an idle session), :capped (the phase's age cap or
  the refresh cap) or :unprofitable (under five cents). `due` is {:mode
  :phase :age (seconds since the arming round) :refreshes :tokens
  :prices}.```
  [due]
  (def saving (expected-saving (due :prices) (due :tokens) (due :phase)))
  (cond
    (= (due :mode) "off") [:stop :disabled]
    (and (= (due :mode) "active") (= (due :phase) :idle)) [:stop :idle-not-warmed]
    (or (> (due :age) (max-age (due :phase))) (>= (due :refreshes) max-refreshes)) [:stop :capped]
    (< saving minimum-saving-usd) [:stop :unprofitable]
    [:refresh saving]))

# ------------------------------------------------------------------
# The session's warmer

(defn make-warmer
  ```A session's cache seam. `mode` is the `cacheWarming` setting ("off",
  "active" or "idle"; nil is off), `retention` the `cacheRetention`
  setting, `role` :root or :subagent (a subagent whose turn settled waits
  on its parent), `pending-work` (fn [] bool) whether a background job or
  a child still runs, `send` (fn [target request] result) the refresh's
  provider call, `on-event` where the counters' events go ({:type
  :cache-savings :usd} and {:type :cache-warm :sent bool :cost usd}).
  `clock` (seconds) and `sleep` default to the monotonic clock and
  ev/sleep.```
  [&named mode retention role pending-work send on-event clock sleep]
  @{:mode (or mode "off") :retention retention :role (or role :root)
    :pending-work (or pending-work (fn [] false)) :send send :on-event (or on-event (fn [_] nil))
    :clock (or clock |(os/clock :monotonic)) :sleep (or sleep ev/sleep)
    :generation 0 :armed nil :horizon nil})

(defn hinted
  ```The request with the session's cache retention, unless it names one
  or the environment's override is set (the provider reads it then).```
  [w env request]
  (if-let [r (and (nil? (request :cache-retention))
                  (request-retention (get env retention-env) (w :retention)))]
    (merge request {:cache-retention r})
    request))

(defn begin-request
  ```A real request starts: take down the armed warmer (unscheduling it, or
  dropping its refresh mid-flight) and open a new generation, returned.
  Only a cancel: nothing here waits on the warmer.```
  [w]
  (when-let [f (w :armed)]
    (put w :armed nil)
    (unless (= :dead (fiber/status f)) (ev/cancel f "a real request started")))
  (put w :generation (inc (w :generation)))
  (w :generation))

(defn expired?
  ```Whether warmer `w`'s prompt-cache entry is known to have expired (pa-core
  `CacheHorizon::has_expired`): the start of the last request that read it
  (a real round or a refresh) plus the lifetime its markers asked for has
  passed. False until a round with cache markers settled.```
  [w]
  (if-let [h (w :horizon)] (>= ((w :clock)) h) false))

(defn- run-warmer [w round]
  (def started (round :started))
  (var last-read started)
  (var refreshes 0)
  (var running true)
  (defn note [e] ((w :on-event) e))
  (while running
    ((w :sleep) (refresh-delay (round :ttl) (- ((w :clock)) last-read)))
    (def phase (cond
                 (= (round :stop) :tool-use) :tool-running
                 ((w :pending-work)) :awaiting-work
                 (= (w :role) :subagent) :awaiting-parent
                 :idle))
    (match (verdict {:mode (w :mode) :phase phase :age (- ((w :clock)) started) :refreshes refreshes
                     :tokens (round :tokens) :prices (round :prices)})
      [:stop _] (do (note {:type :cache-warm :sent false}) (set running false))
      [:refresh _]
      (let [refresh-start ((w :clock))
            [ok r] (protect ((w :send) (round :target) (round :request)))]
        (if (and ok (not= (get r :stop) :error))
          (do (note {:type :cache-warm :sent true :cost (get-in r [:cost :total] 0)})
            (put w :horizon (+ refresh-start (round :ttl)))
            (set last-read refresh-start)
            (++ refreshes))
          # A refresh that fails is not retried: the next real round arms
          # again. One the next real request dropped is not a skip.
          (do (when (= (w :armed) (fiber/current)) (note {:type :cache-warm :sent false}))
            (set running false)))))))

(defn settle
  ```A real round of generation `generation` settled with `result` ({:stop
  :usage}): its cache saving is noted, and when its payload carried cache
  markers (`ttl`, from `warm-shape`), the warmer is armed to repeat it
  (`target`, `request`) unless a later real request already started.
  `started` is when the round's request was sent, on the warmer's clock.```
  [w generation target request ttl result started]
  (def usage (get result :usage {}))
  (def p (prices (target :model) (or ttl 0)))
  (when (pos? (+ (get usage :cache-read 0) (get usage :cache-write 0)))
    ((w :on-event) {:type :cache-savings :usd (request-savings p usage)}))
  (def tokens (+ (get usage :input 0) (get usage :cache-read 0) (get usage :cache-write 0)))
  # The entry this round read (or wrote) lives `ttl` from its start.
  (when (and ttl (= generation (w :generation))) (put w :horizon (+ started ttl)))
  (when (and ttl (pos? tokens) (not= (w :mode) "off") (= generation (w :generation))
             (index-of (result :stop) [:tool-use :stop :length]))
    (def refresh (merge request {:max-tokens 1 :loop-guard :off}))
    # A refresh repeats a settled round: none of the real request's hooks.
    (each hook [:on-payload :on-response] (put refresh hook nil))
    (def round {:target target :request refresh :ttl ttl :stop (result :stop) :tokens tokens
                :prices p :started started})
    (put w :armed (ev/go (fn [] (run-warmer w round)) nil (ev/chan 1)))))

(defn fold
  ```Fold a warmer event into session totals `t` (the `agent session ended`
  properties). Sessions that never cached or warmed keep theirs unchanged;
  the catalog floors a session's savings at zero (writes that outweighed
  its reads saved nothing).```
  [t e]
  (when (index-of (e :type) [:cache-savings :cache-warm])
    (each k [:cache_warm_sent_count :cache_warm_skipped_count :cache_warm_cost_usd :cache_savings_usd]
      (unless (t k) (put t k 0))))
  (case (e :type)
    :cache-savings (update t :cache_savings_usd + (e :usd))
    :cache-warm (if (e :sent)
                  (do (update t :cache_warm_sent_count inc)
                    (update t :cache_warm_cost_usd + (max 0 (get e :cost 0))))
                  (update t :cache_warm_skipped_count inc)))
  t)
