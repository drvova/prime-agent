# Event sources: timers on a schedule, folder watches, loopback webhooks.
#
# A source is started with an `emit` function and returns a stop function;
# what happens to an event (the bus, a session's lane) is the caller's. The
# schedule grammar is shared by timers and scheduled jobs:
#   "every 30s" "every 5m" "every 2h" "every 1d"
#   "daily 09:30"   "weekly mon 09:30"   (UTC)
#   "cron M H DOM MON DOW"  fields: * or n or a,b or */n or a-b
#   "at 2026-12-09T10:00"   once (UTC)

(import ./std/http :as http)

(def- days ["sun" "mon" "tue" "wed" "thu" "fri" "sat"])
(def- units {"s" 1 "m" 60 "h" 3600 "d" 86400})

(def- grammar
  (peg/compile
    ~{:num (/ (capture (some (range "09"))) ,scan-number)
      :ws (some " ")
      :hm (* :num ":" :num)
      :every (* "every" :ws (/ (* :num (capture (set "smhd")))
                               ,(fn [n u] {:kind :every :seconds (* n (units u))})))
      :daily (* "daily" :ws (/ :hm ,(fn [h m] {:kind :daily :hour h :minute m})))
      :weekly (* "weekly" :ws (/ (* (/ (capture (+ ,;days)) ,|(index-of $ days)) :ws :hm)
                                 ,(fn [d h m] {:kind :weekly :day d :hour h :minute m})))
      :field (capture (some (if-not " " 1)))
      :cron (* "cron" :ws (/ (* :field :ws :field :ws :field :ws :field :ws :field)
                             ,(fn [& fs] {:kind :cron :fields fs})))
      :at (* "at" :ws (/ (* :num "-" :num "-" :num "T" :num ":" :num)
                         ,(fn [y mo d h mi] {:kind :at :year y :month mo :day d :hour h :minute mi})))
      :main (* (+ :every :daily :weekly :cron :at) -1)}))

(def- cron-ranges [[0 59] [0 23] [1 31] [1 12] [0 6]])

(defn- cron-field [text [lo hi]]
  (def allowed @{})
  (each part (string/split "," text)
    (def [base step] (let [s (string/split "/" part)] [(s 0) (scan-number (get s 1 "1"))]))
    (def [a b] (cond (= base "*") [lo hi]
                     (string/find "-" base) (map scan-number (string/split "-" base))
                     (let [n (scan-number base)] [n (if (get (string/split "/" part) 1) hi n)])))
    (unless (and a b step (<= lo a) (<= b hi) (pos? step)) (errorf "schedule: bad cron field %v" text))
    (loop [v :range-to [a b] :when (zero? (mod (- v a) step))] (put allowed v true)))
  allowed)

(defn parse-schedule
  "Parse a schedule string into its spec; raises naming the text."
  [text]
  (def m (peg/match grammar (string/trim text)))
  (unless m (errorf "schedule: cannot read %v" text))
  (def spec (first m))
  (if (= (spec :kind) :cron)
    (merge spec {:sets (map cron-field (spec :fields) cron-ranges)})
    spec))

(defn next-time
  "The first time (epoch seconds, UTC) after `now` the schedule fires, or nil."
  [spec now]
  (def start (+ 1 (math/floor now)))
  (case (spec :kind)
    :every (* (spec :seconds) (+ 1 (math/floor (/ now (spec :seconds)))))
    :at (let [t (os/mktime {:year (spec :year) :month (dec (spec :month)) :month-day (dec (spec :day))
                            :hours (spec :hour) :minutes (spec :minute) :seconds 0})]
          (when (> t now) t))
    # Daily, weekly and cron: walk minute by minute (at most 8 days for
    # daily/weekly; cron may need longer, bounded at one leap year).
    (do
      (var t (* 60 (math/ceil (/ start 60))))
      (def limit (+ t (* 366 86400)))
      (var found nil)
      (while (and (not found) (< t limit))
        (def d (os/date t))
        (def hit
          (case (spec :kind)
            :daily (and (= (d :hours) (spec :hour)) (= (d :minutes) (spec :minute)))
            :weekly (and (= (d :week-day) (spec :day)) (= (d :hours) (spec :hour))
                         (= (d :minutes) (spec :minute)))
            :cron (let [[mi h dom mon dow] (spec :sets)]
                    (and (mi (d :minutes)) (h (d :hours)) (dom (inc (d :month-day)))
                         (mon (inc (d :month))) (dow (d :week-day))))))
        (if hit (set found t)
          # Skip whole hours when the hour cannot match.
          (if (and (not= (spec :kind) :cron) (not= (d :hours) (spec :hour)))
            (+= t (* 60 (- 60 (d :minutes))))
            (+= t 60))))
      found)))

# ------------------------------------------------------------------
# Sources

(defn start-timer
  "Call (emit {:source name :at t}) at each scheduled time. Returns a stop function."
  [name schedule emit &named clock]
  (def spec (if (string? schedule) (parse-schedule schedule) schedule))
  (def now-fn (or clock os/time))
  (def f (ev/go (fn []
                  (var t (next-time spec (now-fn)))
                  (while t
                    (ev/sleep (max 0 (- t (now-fn))))
                    (emit {:source name :kind :timer :at t})
                    (set t (next-time spec t))))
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
  `Authorization: Bearer <token>`; emit {:source :body :headers}. Returns
  {:port n :stop f}. Every event it emits is untrusted input.```
  [name route token emit &named port body-limit]
  (def server
    (http/serve "127.0.0.1" (or port 0)
                (fn [req]
                  (def auth (get-in req [:headers "authorization"] ""))
                  (cond
                    (not= (first (string/split "?" (req :target))) route) {:status 404 :body "not found"}
                    (not= (req :method) "POST") {:status 405 :body "POST only"}
                    (not (same-text? auth (string "Bearer " token))) {:status 401 :body "unauthorized"}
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
    :timer (start-timer (src :name) (if (spec :every) (string "every " (spec :every)) (spec :at))
                        emit :clock clock)
    :watch (start-watch (src :name) (spec :path) emit)
    :webhook (let [w (start-webhook (src :name) (or (spec :route) "/") token emit :port (spec :port))]
               (w :stop))))
