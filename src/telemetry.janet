# Adoption telemetry (`pa-telemetry` `client`): a non-blocking `track`, and
# one background delivery worker per client that owns delivery end to end.
#
# `track` never waits and never fails: it stamps the event and offers it to
# the worker's bounded inbox (the oldest is dropped past the cap). The
# worker applies the live on/off switch, fans each event out to one queue
# per sink (each capped, dropping its oldest), and delivers in batches: when
# a queue reaches the batch size, every flush interval, on an explicit
# flush, and once more at shutdown. Before any sink sees a batch its events
# are sanitized against the catalog (`telemetry/catalog`) and the platform
# properties are merged under their own. A sink call is bounded by the
# sink timeout; a batch it failed, refused or ran out of time on goes back
# to the front of its queue and is retried after a backoff (the flush
# interval doubled per attempt, at most max-backoff), until it has had
# max-attempts tries or is older than max-age. Order within a sink's queue
# is kept. No user-facing path holds a flush: only shutdown and tests wait.
#
# Properties are primitives only (strings, numbers, booleans, :null; a
# dictionary of those where the catalog says map): a value of any other
# kind is dropped at `track`, so no prompt, session or file content can
# ride along.

(import ./std/deadline :as deadline)
(import ./telemetry/catalog :as catalog)
(import ./telemetry/platform :as platform)
(import ./telemetry/install_id :as install-id)
(import ./telemetry/switch :as switch)
(import ./telemetry/sinks :as sinks)
(import ./settings :as settings)

(def schema-version "Version of the event schema." catalog/schema-version)

(def defaults
  "The delivery contract's defaults (seconds and counts)."
  {:batch-size 20 :flush-interval 10 :queue-capacity 256 :max-batch-bytes 30000
   :max-age 86400 :max-attempts 5 :max-backoff 60 :sink-timeout 5})

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

(defn- wire-value
  # A primitive as it can be written: a number with no JSON form (NaN, an
  # infinity) is null, as serde_json makes it; the catalog then drops it
  # where the property is not nullable.
  [x]
  (if (and (number? x) (or (nan? x) (= x math/inf) (= x math/-inf))) :null x))

(defn- property-value
  "A property value as it may ride an event, or nil when it may not."
  [v]
  (cond (catalog/primitive? v) (wire-value v)
        (and (dictionary? v) (all catalog/primitive? (values v)))
        (table/to-struct (tabseq [[k x] :pairs v] (string k) (wire-value x)))))

(defn- wake [c] (unless (ev/full (c :wake)) (ev/give (c :wake) true)))

(defn track
  ```Record event `name` with `props` (a dictionary; keys may be keywords).
  Never waits: the event goes to the worker's inbox. Returns true when it
  was queued, false when it was dropped (the client is shut down).```
  [c name &opt props]
  (if (c :closed)
    (do (update c :dropped inc) false)
    (do
      (def out @{})
      (eachp [k v] (or props {})
        (def x (property-value v))
        (unless (nil? x) (put out (string k) x)))
      (def inbox (c :inbox))
      (array/push inbox {:id (install-id/uuid-v4) :name (string name) :timestamp-ms (now-ms)
                         :properties (table/to-struct out)})
      (when (> (length inbox) (get-in c [:config :queue-capacity]))
        (array/remove inbox 0)
        (update c :dropped inc))
      (wake c)
      true)))

(defn dropped "Events dropped so far (queue caps, the switch off, expiry, after shutdown)." [c] (c :dropped))

# ------------------------------------------------------------------
# The worker

(defn- wire-size [e] (length (string/format "%j" (sinks/wire-event e))))

(defn- backoff [config attempts]
  (min (config :max-backoff) (* (config :flush-interval) (math/pow 2 (min attempts 16)))))

(defn- ready? [ch now] (or (nil? (ch :retry-at)) (>= now (ch :retry-at))))

(defn- next-batch
  "The queue's next batch: at most batch-size entries and max-batch-bytes (the first always)."
  [config queue]
  (var bytes 0)
  (def out @[])
  (each entry queue
    (when (>= (length out) (config :batch-size)) (break))
    (def size (wire-size (entry :event)))
    (when (and (pos? (length out)) (> (+ bytes size) (config :max-batch-bytes))) (break))
    (+= bytes size)
    (array/push out entry))
  out)

(defn- prepared
  "A batch's events as a sink sees them: sanitized, over the platform properties."
  [c entries]
  (map (fn [{:event e}]
         (def merged (merge (c :base) (e :properties)))
         (merge e {:properties ((catalog/sanitize (e :name) merged) 0)}))
       entries))

(defn- send
  "Offer a batch to a sink, bounded by the sink timeout. True when the sink took it."
  [c ch events]
  (def outcome (try (deadline/within (get-in c [:config :sink-timeout])
                                     (fn [] ((get-in ch [:sink :send]) (c :install-id) events)))
                 ([_] :failed)))
  (= outcome :sent))

(defn- enabled? [c]
  (def f (c :enabled))
  (or (nil? f) (try (truthy? (f)) ([_] false))))

(defn- drop-all [c]
  (each ch (c :channels)
    (update c :dropped + (length (ch :queue)))
    (array/clear (ch :queue))
    (put ch :retry-at nil)))

(defn- expire [c ch now]
  (def config (c :config))
  (def keep (filter |(and (< ($ :attempts) (config :max-attempts))
                          (< (- now (get-in $ [:event :timestamp-ms])) (* 1000 (config :max-age))))
                    (ch :queue)))
  (update c :dropped + (- (length (ch :queue)) (length keep)))
  (array/clear (ch :queue))
  (array/concat (ch :queue) keep))

(defn- flush-pass
  "Deliver what every ready queue holds; a failed batch goes back to its queue's front."
  [c &opt final]
  (def config (c :config))
  (each ch (c :channels)
    (unless final (expire c ch (now-ms)))
    (when (or final (ready? ch (os/clock :monotonic)))
      (put ch :retry-at nil)
      (def q (ch :queue))
      (while (not (empty? q))
        (def batch (next-batch config q))
        (array/remove q 0 (length batch))
        (unless (or (send c ch (prepared c batch)) final)
          (def attempts (inc (max ;(map |($ :attempts) batch))))
          (array/insert q 0 ;(map |(merge $ {:attempts (inc ($ :attempts))}) batch))
          (put ch :retry-at (+ (os/clock :monotonic) (backoff config attempts)))
          (break))))))

(defn- next-wait
  "Seconds until the next interval pass: the flush interval, longer while a batch waits for a retry."
  [c]
  (def config (c :config))
  (def attempts (max 0 ;(mapcat (fn [ch] (map |($ :attempts) (ch :queue))) (c :channels))))
  (if (pos? attempts)
    (max (config :flush-interval) (backoff config attempts))
    (config :flush-interval)))

(defn- start-worker [c]
  (def config (c :config))
  (ev/go
    (fn []
      # First the slow parts, here and never on a caller's path: the
      # installation id and the platform properties.
      (when-let [err (try (do ((c :setup) c) nil) ([err] (string err)))]
        (put c :failed err))
      (forever
        (def woke (deadline/within (next-wait c) (fn [] (ev/take (c :wake)))))
        (def inbox (c :inbox))
        (unless (empty? inbox)
          (def events (array/slice inbox))
          (array/clear inbox)
          (if (or (c :failed) (not (enabled? c)))
            (do (update c :dropped + (length events)) (drop-all c))
            (each e events
              (each ch (c :channels)
                (when (>= (length (ch :queue)) (config :queue-capacity))
                  (array/remove (ch :queue) 0)
                  (update c :dropped inc))
                (array/push (ch :queue) {:event e :attempts 0})))))
        (def waiters (c :flush-waiters))
        (def full (some |(and (>= (length ($ :queue)) (config :batch-size)) (ready? $ (os/clock :monotonic)))
                        (c :channels)))
        (when (or (= woke :timed-out) full (not (empty? waiters)) (c :closing) (c :flush-requested))
          (put c :flush-requested nil)
          (if (or (c :failed) (not (enabled? c)))
            (drop-all c)
            (flush-pass c (c :closing))))
        (each w waiters (ev/give w true))
        (array/clear waiters)
        (when (c :closing) (break))))
    nil (ev/chan 1)))

(defn client
  ```A telemetry client and its background worker. Options:
  :sinks          [sink ...] (see `telemetry/sinks`)
  :install-id     the installation id, or :setup resolves it on the worker
  :setup          (fn [client]) run first on the worker: sets :install-id,
                  :base and :channels' sinks there; a string it raises
                  disables the client (every event is dropped)
  :base           the platform properties, merged under each event's
  :enabled        (fn [] bool), the live switch, read before each pass
  and any of `defaults`.```
  [&named sinks install-id setup base enabled
   batch-size flush-interval queue-capacity max-batch-bytes max-age max-attempts max-backoff sink-timeout]
  (def config (merge defaults
                     (table/to-struct (tabseq [[k v] :pairs {:batch-size batch-size :flush-interval flush-interval
                                                              :queue-capacity queue-capacity :max-batch-bytes max-batch-bytes
                                                              :max-age max-age :max-attempts max-attempts
                                                              :max-backoff max-backoff :sink-timeout sink-timeout}]
                                               k v))))
  (def c @{:config config :inbox @[] :wake (ev/chan 1) :dropped 0 :flush-waiters @[]
           :install-id (or install-id "unset") :base (or base {}) :enabled enabled
           :setup (or setup (fn [_] nil))
           :channels (map (fn [s] @{:sink s :queue @[] :retry-at nil}) (or sinks []))})
  (put c :worker (start-worker c))
  c)

(defn flush-now
  ```Ask the worker for a delivery pass now (the launch paths' startup
  flush). Never waits: the pass runs on the worker.```
  [c]
  (put c :flush-requested true)
  (wake c))

(defn flush
  ```Wait (at most `timeout` seconds, default 10) for the worker to deliver
  what it holds. For shutdown paths and tests only: no user-facing path
  may wait on delivery. Returns true when the pass finished in time.```
  [c &opt timeout]
  (if (c :closed)
    false
    (do
      (def w (ev/chan 1))
      (array/push (c :flush-waiters) w)
      (wake c)
      (not= :timed-out (deadline/within (or timeout 10) (fn [] (ev/take w)))))))

(defn shutdown
  ```Stop the client: later events are dropped; what the worker holds gets
  one last delivery (no retries), waited for at most `timeout` seconds
  (default 2), after which the worker is cancelled and the rest dropped.```
  [c &opt timeout]
  (unless (c :closed)
    (put c :closed true)
    (put c :closing true)
    (def w (ev/chan 1))
    (array/push (c :flush-waiters) w)
    (wake c)
    (when (= :timed-out (deadline/within (or timeout 2) (fn [] (ev/take w))))
      (def worker (c :worker))
      (unless (index-of (fiber/status worker) [:dead :error]) (ev/cancel worker "telemetry shut down"))))
  c)

# ------------------------------------------------------------------
# The product client

(defn build-client
  ```The product telemetry client for agent dir `dir` under launch
  environment `env`, for `execution-mode` ("interactive", "daemon",
  "print", ...): the analytics sink when the environment names an endpoint
  (`switch/endpoint`), the local mirror <dir>/telemetry.jsonl unless the
  settings' telemetry.localMirror is false, behind the live switch. Returns
  at once: the installation id, the settings and the platform are read on
  the worker. Options: :sinks replaces the sinks (tests); :cwd the
  session's directory for project settings.```
  [dir env execution-mode &named sinks cwd]
  (def endpoint (switch/endpoint env))
  # PRIME_AGENT_TELEMETRY_TIMEOUT (seconds) stretches the analytics request
  # and the worker's bound on it together, beside the endpoint override: the
  # launch guards make a hanging delivery last far longer than any noise.
  (def timeout (let [t (scan-number (string/trim (get env "PRIME_AGENT_TELEMETRY_TIMEOUT" "")))]
                  (when (and t (> t 0)) t)))
  (client
    :sink-timeout (when timeout (+ timeout 1))
    :sinks (or sinks
               [;(if endpoint [(sinks/analytics-sink endpoint :env env :timeout timeout)] [])
                (sinks/file-sink (string dir "/" sinks/mirror-file))])
    # The settings are read again at most once a second.
    :enabled (let [seen @{:at -1}]
               (fn []
                 (def now (os/clock :monotonic))
                 (when (> (- now (seen :at)) 1)
                   (put seen :at now)
                   (put seen :enabled ((switch/live dir env cwd) :enabled)))
                 (seen :enabled)))
    :setup (fn [c]
             (put c :install-id (install-id/install-id dir))
             (put c :base (platform/base-properties execution-mode env))
             # telemetry.localMirror false turns the mirror off.
             (when (= false (get-in (settings/open dir :cwd cwd) [:merged :telemetry :localMirror]))
               (put c :channels (filter |(not= "mirror" (get-in $ [:sink :name])) (c :channels)))))))
