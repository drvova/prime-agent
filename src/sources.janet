# Event sources: timers on a schedule, folder watches, loopback webhooks.
#
# A source is started with an `emit` function and returns a stop function;
# what happens to an event (the bus, a session's lane) is the caller's.
#
# A timer (pa-sources timer) fires on src/schedule.janet's grammar, the one
# the scheduled jobs read: its options are exactly one of :every ("30s",
# "10m", "1h30m", "2 hours"; at least 1 s), :cron (five fields or an
# @hourly-style alias, in UTC) and :at (an ISO time), with an optional :tz
# that is only "UTC". Catch-up is the scheduled-jobs store's rule: a start
# resumes from the last fire's time (`:last-fired-ms`); fires missed while
# the timer was stopped collapse into one, fired at once with
# :scheduled-for the latest missed time, and each next fire counts from
# when the last one fired. An `every` timer that never fired first fires one
# interval after its start, a cron timer at its next match, an `at` timer at
# its time (at once when that has passed) and never again.

(import ./std/http :as http)
(import ./schedule :as schedule)
(import ./ai/oauth :as oauth)

(def timer-min-interval-ms "The shortest interval a timer takes." 1000)

(defn timer-schedule
  ```A timer's schedule (src/schedule.janet's shape) from its options
  {:every | :cron | :at, :tz "UTC"}, or from the text a kept source records
  ("every 5m", "cron 0 9 * * 1-5", "at <ISO time>"). Raises naming what is
  wrong.```
  [options]
  (def o (if (string? options)
           (let [[word rest] (string/split " " (string/trim options) 0 2)]
             (unless (and rest (index-of word ["every" "cron" "at"]))
               (errorf "a timer is `every <interval>`, `cron <expression>` or `at <ISO time>`, got %j" options))
             {(keyword word) rest})
           options))
  (unless (dictionary? o) (error "a timer's options are {:every | :cron | :at}"))
  (eachk k o
    (unless (index-of k [:every :cron :at :tz]) (errorf "a timer takes :every, :cron, :at and :tz, not %v" k)))
  (when-let [zone (o :tz)]
    (unless (= zone "UTC")
      (errorf "a timer's :tz is only \"UTC\" (time zones are not supported), got %j" zone)))
  (def given (filter o [:every :cron :at]))
  (unless (= 1 (length given)) (error "a timer has exactly one of :every, :cron and :at"))
  (cond
    (o :every) (schedule/every (o :every) timer-min-interval-ms)
    (o :cron) {:kind :cron :cron (schedule/parse-cron (o :cron))}
    (schedule/at (o :at))))

(def system-clock
  ```The wall clock a timer reads and waits on: :now-ms, and :sleep-until,
  which reads the time again at least each minute so a clock that jumped
  (or a machine that slept) is noticed.```
  {:now-ms (fn [] (math/floor (* 1000 (os/clock :realtime))))
   :sleep-until (fn [ms]
                  (forever
                    (def left (- ms (math/floor (* 1000 (os/clock :realtime)))))
                    (when (<= left 0) (break))
                    (ev/sleep (/ (min left 60000) 1000))))})

(defn start-timer
  ```Call (emit {:source name :kind :timer :scheduled-for ms :fired-at ms}) at
  each time `sched` fires (a schedule, a timer's options or a kept source's
  text). `clock` is {:now-ms :sleep-until} (`system-clock` unless given);
  `last-fired-ms` is when it last fired, for catch-up. Returns a stop function.```
  [name sched emit &named clock last-fired-ms]
  (def spec (if (and (dictionary? sched) (sched :kind)) sched (timer-schedule sched)))
  (def clock (or clock system-clock))
  (def started ((clock :now-ms)))
  (def first-due
    (if last-fired-ms
      (schedule/next-after spec last-fired-ms)
      (case (spec :kind)
        :every (+ started (spec :interval-ms))
        :cron (schedule/next-after spec started)
        :at (spec :unix-ms))))
  (def f (ev/go (fn []
                  (var due first-due)
                  (while due
                    ((clock :sleep-until) due)
                    (def fired ((clock :now-ms)))
                    (emit {:source name :kind :timer :scheduled-for (schedule/latest-due spec due fired)
                           :fired-at fired})
                    (set due (schedule/next-after spec fired))))
                nil (ev/chan 1)))
  (fn stop [] (when (fiber/can-resume? f) (ev/cancel f "stopped"))))

(defn- snapshot [root]
  (def out @{})
  (def stack @[root])
  (while (not (empty? stack))
    (def dir (array/pop stack))
    (each name (or (try (os/dir dir) ([_] nil)) [])
      (unless (index-of name [".git"])
        (def p (string dir "/" name))
        (when-let [st (os/stat p)]
          (if (= (st :mode) :directory)
            (array/push stack p)
            (put out p [(st :modified) (st :size)]))))))
  out)

(defn start-watch
  ```Poll `root` every `interval` seconds; emit {:source :changed [paths]
  :removed [paths]} when files change. Returns a stop function.```
  [name root emit &named interval]
  (var before (snapshot root))
  (def f (ev/go (fn []
                  (forever
                    (ev/sleep (or interval 1))
                    (def now (snapshot root))
                    (def changed (sort (filter |(not= (now $) (before $)) (keys now))))
                    (def removed (sort (filter |(nil? (now $)) (keys before))))
                    (set before now)
                    (unless (and (empty? changed) (empty? removed))
                      (emit {:source name :kind :watch :changed changed :removed removed}))))
                nil (ev/chan 1)))
  (fn stop [] (when (fiber/can-resume? f) (ev/cancel f "stopped"))))

(defn- same-text? [a b]
  # Compare without stopping at the first difference.
  (and (= (length a) (length b))
       (zero? (reduce (fn [acc i] (bor acc (bxor (a i) (b i)))) 0 (range (length a))))))

(defn start-webhook
  ```Listen on 127.0.0.1:`port` (0 picks one) for POSTs to `route` carrying
  `Authorization: Bearer <token>` (when `token` is set) and `X-Signature-256:
  sha256=<hex HMAC-SHA256 of the body>` (when :hmac-secret is set): every
  secret given must pass, and at least one is. Emits {:source :body
  :headers}. Returns {:port n :stop f}. Every event it emits is untrusted
  input.```
  [name route token emit &named port body-limit hmac-secret]
  (unless (or token hmac-secret) (errorf "webhook %v: needs a token, an HMAC secret, or both" name))
  # The signature is compared as the bytes its hex decodes to (either case,
  # as pa-sources' hex::decode reads it); text that is not hex fails.
  (def hex-grammar (peg/compile ~(* "sha256=" (any (/ (<- (2 (range "09" "af" "AF"))) ,|(scan-number $ 16))) -1)))
  (defn signed? [req]
    (when-let [given (peg/match hex-grammar (get-in req [:headers "x-signature-256"] ""))]
      (same-text? (string/from-bytes ;given) (oauth/hmac-sha256 hmac-secret (string (or (req :body) ""))))))
  (def server
    (http/serve "127.0.0.1" (or port 0)
                (fn [req]
                  (def auth (get-in req [:headers "authorization"] ""))
                  (cond
                    (not= (first (string/split "?" (req :target))) route) {:status 404 :body "not found"}
                    (not= (req :method) "POST") {:status 405 :body "POST only"}
                    (and token (not (same-text? auth (string "Bearer " token)))) {:status 401 :body "unauthorized"}
                    (and hmac-secret (not (signed? req))) {:status 401 :body "unauthorized"}
                    (do (emit {:source name :kind :webhook :trust :untrusted
                               :body (req :body) :headers (req :headers)})
                      {:status 202 :body "accepted"})))
                (or body-limit (* 1024 1024))))
  {:port (in (net/localname server) 1) :stop (fn [] (:close server))})

(defn start
  ```Start a def-source value; its handler receives each event. Returns a
  stop function (and, for a webhook, sets the port on the returned table).```
  [src &named token clock]
  (def spec (src :spec))
  (def emit (src :handler))
  (case (spec :kind)
    :timer (start-timer (src :name) (table/to-struct (put (merge spec) :kind nil)) emit :clock clock)
    :watch (start-watch (src :name) (spec :path) emit)
    :webhook (let [w (start-webhook (src :name) (or (spec :route) "/") token emit :port (spec :port))]
               (w :stop))))
