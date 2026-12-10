# IO-free adaptive capacity control (pa-types control.rs): a pure
# controller that turns observations of a shared resource into a capacity
# target, plus the pacing bucket and the fair service order around it.
#
# The controller keeps adjusting for as long as the resource is used:
# headroom (no throttling, steady latency, a high reported `remaining`)
# raises the target step by step toward the learned ceiling; throttling
# (429), overload (503 / 529) and a sustained latency rise cut it
# multiplicatively; a ceiling learned from a throttle decays after a quiet
# period so the controller probes again. Nothing here sleeps or reads a
# clock: every call takes `now` (epoch milliseconds) from the caller, so
# tests replay exact decision sequences.
#
# An observation is {:outcome :success|:throttled|:overloaded|:failed
# :latency-ms n :limits report}; a limit report is {:requests window
# :tokens window :retry-after-ms n} and a window {:limit :remaining
# :reset-ms} (each field optional). A target is {:concurrency
# :rate-per-min :blocked-until-ms :reason}.

(def aging-offset-ms
  ```The head start a priority class gives up to :foreground: a waiter of
  the class is served ahead of a foreground waiter that arrived more than
  this many milliseconds after it.```
  {:foreground 0 :subagent 2000 :helper 5000 :background 15000})

(defn service-deadline
  ```A waiter's service order (the smallest is served first): priority with
  aging, so a background waiter that waited out its offset outranks a
  foreground one that just arrived.```
  [priority enqueued-at-ms]
  (+ enqueued-at-ms (aging-offset-ms priority)))

(defn- scale [value keep-pct] (div (* value keep-pct) 100))

(defn- learned-state [config learned]
  @{:config config :learned learned :blocked-until nil :last-decrease nil
    :successes 0 :latency-baseline nil :rise-streak 0})

(defn controller
  "A controller at `config`'s starting point."
  [config now]
  (learned-state config @{:concurrency (config :initial-concurrency) :rate-per-min (config :initial-rate-per-min)
                          :reason :initial :updated-at-ms now}))

(defn restore
  ```A controller seeded from persisted learned state, clamped to `config`;
  an aged-out ceiling is dropped at the next observation.```
  [config learned now]
  (learned-state config
                 (merge learned
                        {:concurrency (min (config :max-concurrency) (max (config :min-concurrency) (learned :concurrency)))
                         :rate-per-min (min (config :max-rate-per-min) (max (config :min-rate-per-min) (learned :rate-per-min)))
                         :reason :restored :updated-at-ms now})))

(defn target
  "The target a controller applies now."
  [c]
  (def l (c :learned))
  {:concurrency (l :concurrency) :rate-per-min (l :rate-per-min)
   :blocked-until-ms (c :blocked-until) :reason (l :reason)})

(defn learned
  "What a controller learned, for persistence."
  [c]
  (table/to-struct (c :learned)))

(defn- age-ceilings
  # Ceilings learned longer ago than the TTL are dropped: limits change, so
  # the controller probes above them again.
  [c now]
  (def l (c :learned))
  (when-let [set-at (l :ceiling-set-at-ms)]
    (when (>= (- now set-at) (get-in c [:config :ceiling-ttl-ms]))
      (each k [:concurrency-ceiling :rate-ceiling :ceiling-set-at-ms] (put l k nil))
      (merge-into l {:reason :decay :updated-at-ms now}))))

(defn- follow-reported-limit
  # The resource stated its request limit: the rate ceiling follows it up or
  # down (a plan change). The rate moves to it, unless the resource pushed
  # back recently: then it only clamps, and recovery climbs back additively.
  [c limit now]
  (def config (c :config))
  (def l (c :learned))
  (def limit (min (config :max-rate-per-min) (max (config :min-rate-per-min) limit)))
  (def rate (if (l :ceiling-set-at-ms) (min (l :rate-per-min) limit) limit))
  (unless (and (= (l :rate-ceiling) limit) (= (l :rate-per-min) rate))
    (merge-into l {:rate-ceiling limit :rate-per-min rate :reason :limit-reported :updated-at-ms now})))

(defn- decrease [c reason now]
  (def config (c :config))
  (put c :successes 0)
  (put c :rise-streak 0)
  (unless (and (c :last-decrease) (< (- now (c :last-decrease)) (config :decrease-spacing-ms)))
    (put c :last-decrease now)
    (def l (c :learned))
    (def keep (config :decrease-keep-pct))
    (merge-into l {:concurrency-ceiling (l :concurrency)
                   :rate-ceiling (min (or (l :rate-ceiling) (l :rate-per-min)) (l :rate-per-min))
                   :ceiling-set-at-ms now
                   :concurrency (max (config :min-concurrency) (scale (l :concurrency) keep))
                   :rate-per-min (max (config :min-rate-per-min) (scale (l :rate-per-min) keep))
                   :reason reason :updated-at-ms now})))

(defn- latency-rose
  # Track the latency baseline (an EWMA over non-rising samples) and say
  # whether this sample completes a sustained rise.
  [c sample]
  (def baseline (c :latency-baseline))
  (cond
    (nil? baseline) (do (put c :latency-baseline sample) false)
    (> (* sample 100) (* baseline (get-in c [:config :latency-rise-pct])))
    (do (put c :rise-streak (inc (c :rise-streak)))
      (>= (c :rise-streak) (get-in c [:config :latency-rise-samples])))
    (do (put c :rise-streak 0)
      (put c :latency-baseline (div (+ (* baseline 7) sample) 8))
      false)))

(defn- has-headroom
  # No reported window is below `pct` of its limit.
  [limits pct]
  (all (fn [w]
         (def [limit remaining] [(get w :limit) (get w :remaining)])
         (if (and limit remaining (pos? limit)) (>= (* remaining 100) (* limit pct)) true))
       [(get limits :requests {}) (get limits :tokens {})]))

(defn- on-success [c observation now]
  (def config (c :config))
  (def l (c :learned))
  (def sample (observation :latency-ms))
  (cond
    (and sample (latency-rose c sample))
    (do (put c :rise-streak 0)
      (put c :successes 0)
      (def lowered (max (config :min-concurrency) (scale (l :concurrency) (config :latency-keep-pct))))
      (when (< lowered (l :concurrency))
        (merge-into l {:concurrency-ceiling (l :concurrency) :ceiling-set-at-ms now
                       :concurrency lowered :reason :latency-rise :updated-at-ms now})))
    (not (has-headroom (get observation :limits {}) (config :headroom-pct))) nil
    (do
      (put c :successes (inc (c :successes)))
      # One full window of successes at the current concurrency earns a step.
      (when (>= (c :successes) (l :concurrency))
        (put c :successes 0)
        (def concurrency-cap (min (config :max-concurrency) (or (l :concurrency-ceiling) math/inf)))
        (def rate-cap (min (config :max-rate-per-min) (or (l :rate-ceiling) math/inf)))
        (def concurrency (max (l :concurrency) (min concurrency-cap (inc (l :concurrency)))))
        (def rate (max (l :rate-per-min) (min rate-cap (+ (l :rate-per-min) (config :rate-step-per-min)))))
        (unless (and (= concurrency (l :concurrency)) (= rate (l :rate-per-min)))
          (merge-into l {:concurrency concurrency :rate-per-min rate :reason :headroom :updated-at-ms now}))))))

(defn observe
  "Fold one observation into controller `c` at `now`; returns the new target."
  [c observation now]
  (age-ceilings c now)
  (def limits (get observation :limits {}))
  (when-let [wait (limits :retry-after-ms)]
    (def until (+ now wait))
    (put c :blocked-until (max until (or (c :blocked-until) until))))
  (when-let [limit (get-in limits [:requests :limit])]
    (follow-reported-limit c limit now))
  (case (observation :outcome)
    :throttled (decrease c :throttled now)
    :overloaded (decrease c :overloaded now)
    :success (on-success c observation now)
    :failed nil)
  (target c))

# ------------------------------------------------------------------
# The pacing bucket

(defn- capacity-milli [rate] (* 1000 (max 1 (div rate 10))))

(defn bucket
  ```A full token bucket at `rate` per minute: refilled continuously, its
  burst a tenth of a minute's budget (at least one request).```
  [rate now]
  @{:milli (capacity-milli rate) :rate rate :refilled-at now :paused-until nil})

(defn- refill [b now]
  (def from (max (b :refilled-at) (or (b :paused-until) 0)))
  (when (> now from)
    (put b :milli (min (capacity-milli (b :rate)) (+ (b :milli) (div (* (- now from) (b :rate)) 60))))
    (put b :paused-until nil))
  (put b :refilled-at (max now (b :refilled-at))))

(defn set-rate
  "Move bucket `b` to a new rate, keeping the tokens it earned."
  [b rate now]
  (refill b now)
  (put b :rate rate)
  (put b :milli (min (b :milli) (capacity-milli rate))))

(defn sync-window
  ```Sync bucket `b` to a reported window: never hold more than `available`
  tokens, and when the window ran out, refill nothing until it resets.```
  [b available reset-ms now]
  (refill b now)
  (put b :milli (min (b :milli) (* 1000 available)))
  (when (and (zero? available) reset-ms)
    (put b :paused-until (+ now reset-ms))))

(defn try-take
  "Take one token from bucket `b`: 0 when taken, else the wait in milliseconds."
  [b now]
  (refill b now)
  (if (>= (b :milli) 1000)
    (do (put b :milli (- (b :milli) 1000)) 0)
    (let [missing (- 1000 (b :milli))
          rate (max 1 (b :rate))
          refill-wait (div (+ (* missing 60) rate -1) rate)
          paused (if-let [until (b :paused-until)] (max 0 (- until now)) 0)]
      (+ paused refill-wait))))
