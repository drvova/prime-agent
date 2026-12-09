# The one schedule grammar and evaluator: when a scheduled job runs next
# (src/cron/), and the form a timer's options take.
#
# A schedule fires every interval, on a five-field cron expression, or once
# at a time:
#   {:kind :every :interval-ms n}  {:kind :cron :cron c}  {:kind :at :unix-ms n}
# It is read from a scheduled job's sentence (`parse`: `in 10m`, `every 5m`,
# `at <ISO time>`, or cron), or from a timer's options (`every`,
# `parse-cron`, `at`). The shortest interval is the caller's: the
# scheduled-jobs store takes 10 s. All times are Unix milliseconds, and cron
# fields are read in UTC. Errors are worded for whoever wrote the schedule.

(def- second-ms 1000)
(def- minute-ms 60000)
(def- day-minutes (* 24 60))
# How far ahead (and back) a cron search looks, in days: 28 years, the
# period after which dates fall on the same weekdays again, so any
# day-of-month and weekday pair that exists at all is found.
(def- cron-horizon-days (* 28 366))
# The largest whole number a double holds exactly; a duration past it is refused.
(def- max-exact 9007199254740991)

(defn- digits? [text]
  (and (not (empty? text)) (all |(<= 48 $ 57) text)))

(defn- number-of
  "A run of ASCII digits as a whole number, or nil."
  [text]
  (when (digits? text) (scan-number text)))

(def- units
  {"s" second-ms "sec" second-ms "secs" second-ms "second" second-ms "seconds" second-ms
   "m" minute-ms "min" minute-ms "mins" minute-ms "minute" minute-ms "minutes" minute-ms
   "h" 3600000 "hr" 3600000 "hrs" 3600000 "hour" 3600000 "hours" 3600000
   "d" 86400000 "day" 86400000 "days" 86400000})

(defn parse-duration
  ```A duration in milliseconds: one or more `<count><unit>` parts (`30s`,
  `10m`, `1h30m`, `2 hours`, `1h 30m`), a unit being s/sec/secs/second/seconds
  (only when `units` is :with-seconds), m/min/mins/minute/minutes,
  h/hr/hrs/hour/hours or d/day/days, in lower case. `units` is :with-seconds
  (an interval) or :from-minutes (the delay of a job's `in`). nil when `text`
  is not one, or overflows.```
  [text units-allowed]
  (def m (peg/match ~(* (any (* (<- (some (range "09"))) (any (set " \t\n\r"))
                                    (<- (any (+ (range "az") (range "AZ")))) (any (set " \t\n\r"))))
                        -1)
                    (string/trim text)))
  (when (and m (not (empty? m)))
    (var total 0)
    (var ok true)
    (each [count unit] (partition 2 m)
      (def ms (units unit))
      (if (or (nil? ms) (and (= ms second-ms) (= units-allowed :from-minutes)))
        (set ok false)
        (+= total (* (scan-number count) ms))))
    (when (and ok (<= total max-exact)) total)))

(defn- days-from-civil
  "Days since 1970-01-01 of a date (Howard Hinnant's days_from_civil)."
  [year month day]
  (def y (if (<= month 2) (dec year) year))
  (def era (div y 400))
  (def yoe (- y (* era 400)))
  (def doy (+ (div (+ (* 153 (mod (+ month 9) 12)) 2) 5) day -1))
  (def doe (+ (* yoe 365) (div yoe 4) (- (div yoe 100)) doy))
  (+ (* era 146097) doe -719468))

(defn parse-instant
  ```An ISO 8601 time, as Unix milliseconds: `<date>T<time>[<offset>]`, the
  date YYYY-MM-DD (a real date, not before 1970), the time HH, HH:MM or
  HH:MM:SS[.fraction], and the offset Z, +HH, +HH:MM or the same with -; no
  offset is UTC. T and Z may be lower case. nil when `text` is not one.```
  [text]
  (prompt :instant
    (defn fail [] (return :instant nil))
    (def text (string/trim text))
    (def t-at (or (find-index |(or (= $ (chr "T")) (= $ (chr "t"))) text) (fail)))
    (def date (string/split "-" (string/slice text 0 t-at)))
    (var time (string/slice text (inc t-at)))
    (unless (= 3 (length date)) (fail))
    (def [year month day] (map |(or (number-of $) (fail)) date))
    (def leap (and (zero? (mod year 4)) (or (not (zero? (mod year 100))) (zero? (mod year 400)))))
    (def month-days (case month 2 (if leap 29 28) 4 30 6 30 9 30 11 30 31))
    (when (or (< year 1970) (not (<= 1 month 12)) (not (<= 1 day month-days))) (fail))
    (var offset-ms 0)
    (var ahead true)
    (if (or (string/has-suffix? "Z" time) (string/has-suffix? "z" time))
      (set time (string/slice time 0 -2))
      (let [plus (last (string/find-all "+" time))
            minus (let [i (last (string/find-all "-" (string/slice time (min 1 (length time)))))]
                    (when i (inc i)))
            at (or plus minus)]
        (when at
          (def parts (string/split ":" (string/slice time (inc at))))
          (when (> (length parts) 2) (fail))
          (def hours (or (number-of (parts 0)) (fail)))
          (def minutes (if (= 2 (length parts)) (or (number-of (parts 1)) (fail)) 0))
          (when (or (> hours 23) (> minutes 59)) (fail))
          (set offset-ms (* (+ (* hours 60) minutes) minute-ms))
          (set ahead (= (time at) (chr "+")))
          (set time (string/slice time 0 at)))))
    (def clock (string/split ":" time))
    (when (> (length clock) 3) (fail))
    (def hour (or (number-of (clock 0)) (fail)))
    (def minute (if (> (length clock) 1) (or (number-of (clock 1)) (fail)) 0))
    (var second 0)
    (var millis 0)
    (when (= 3 (length clock))
      (def [s fraction] (let [p (string/split "." (clock 2) 0 2)] [(p 0) (get p 1)]))
      (set second (or (number-of s) (fail)))
      (when fraction
        (unless (digits? fraction) (fail))
        (set millis (scan-number (string/slice (string fraction "00") 0 3)))))
    (when (or (> hour 23) (> minute 59) (> second 59)) (fail))
    (def local (+ (* (+ (* (days-from-civil year month day) day-minutes) (* hour 60) minute) minute-ms)
                  (* second second-ms) millis))
    (def r (if ahead (- local offset-ms) (+ local offset-ms)))
    (when (>= r 0) r)))

(defn iso
  "Unix milliseconds as ISO-8601 UTC with milliseconds (2026-11-25T09:30:00.000Z)."
  [ms]
  (def d (os/date (div ms 1000)))
  (string/format "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ" (d :year) (inc (d :month)) (inc (d :month-day))
                 (d :hours) (d :minutes) (d :seconds) (mod ms 1000)))

# ------------------------------------------------------------------
# Cron

(defn- parse-field
  "One cron field as a table of the values in min..max it allows."
  [field lo hi]
  (defn invalid [] (errorf "cron field %j is not values in %d-%d" field lo hi))
  (defn num [text] (or (number-of text) (invalid)))
  (def allowed @{})
  (each part (string/split "," field)
    (def [range-text step] (if-let [i (string/find "/" part)]
                             [(string/slice part 0 i) (num (string/slice part (inc i)))]
                             [part 1]))
    (def [start end] (cond
                       (= range-text "*") [lo hi]
                       (string/find "-" range-text)
                       (let [i (string/find "-" range-text)]
                         [(num (string/slice range-text 0 i)) (num (string/slice range-text (inc i)))])
                       (let [v (num range-text)] [v v])))
    (when (or (zero? step) (> step hi) (< start lo) (> start end) (> end hi)) (invalid))
    (loop [v :range-to [start end] :when (zero? (mod (- v start) step))] (put allowed v true)))
  allowed)

(def- aliases {"@hourly" "0 * * * *" "@daily" "0 0 * * *" "@midnight" "0 0 * * *"
               "@weekly" "0 0 * * 0" "@monthly" "0 0 1 * *" "@yearly" "0 0 1 1 *" "@annually" "0 0 1 1 *"})

(defn- day-matches? [cron day]
  # The month and day of month (Howard Hinnant's civil_from_days).
  (def doe (mod (+ day 719468) 146097))
  (def yoe (div (+ doe (- (div doe 1460)) (div doe 36524) (- (div doe 146096))) 365))
  (def doy (- doe (+ (* 365 yoe) (div yoe 4) (- (div yoe 100)))))
  (def mp (div (+ (* 5 doy) 2) 153))
  (def dom (+ (- doy (div (+ (* 153 mp) 2) 5)) 1))
  (def month (+ (mod (+ mp 2) 12) 1))
  (def weekday (mod (+ day 4) 7)) # 1970-01-01 was a Thursday.
  (and ((cron :months) month) ((cron :days-of-month) dom) ((cron :days-of-week) weekday)))

(defn- cron-next-after [cron after]
  (def first-minute (inc (div after minute-ms)))
  (def first-day (div first-minute day-minutes))
  (prompt :found
    (loop [day :range [first-day (+ first-day cron-horizon-days)] :when (day-matches? cron day)]
      (each m (cron :day-minutes)
        (def at (+ (* day day-minutes) m))
        (when (>= at first-minute) (return :found (* at minute-ms)))))
    nil))

(defn- cron-latest-at-or-before [cron at]
  (def last-minute (div at minute-ms))
  (def last-day (div last-minute day-minutes))
  (prompt :found
    (loop [day :down-to [last-day (max 0 (- last-day cron-horizon-days))] :when (day-matches? cron day)]
      (loop [i :down-to [(dec (length (cron :day-minutes))) 0]]
        (def m (+ (* day day-minutes) ((cron :day-minutes) i)))
        (when (<= m last-minute) (return :found (* m minute-ms)))))
    nil))

(defn parse-cron
  ```A five-field cron expression `minute hour day-of-month month
  day-of-week`, each `*`, a number, a range a-b, a step */n or a-b/n (n at
  most the field's largest value), or a comma list of those; or one of
  @hourly, @daily (@midnight), @weekly, @monthly, @yearly (@annually). A
  minute fires when every field matches it, the day of month and the weekday
  included; a weekday of 7 is Sunday. Raises when the expression is not five
  valid fields or an alias, or matches no date.```
  [text]
  (def expression (get aliases (string/trim text) (string/trim text)))
  (def fields (filter |(not (empty? $)) (string/split " " (string/replace-all "\t" " " expression))))
  (unless (= 5 (length fields))
    (errorf "a cron expression has five fields (minute hour day-of-month month day-of-week) or is @hourly, @daily, @weekly, @monthly or @yearly, got %j" text))
  (def [minute hour monthday month weekday] fields)
  (def dow (parse-field weekday 0 7))
  (when (dow 7) (put dow 7 nil) (put dow 0 true))
  (def minutes (parse-field minute 0 59))
  (def hours (parse-field hour 0 23))
  (def cron {:expression expression :minutes minutes :hours hours
             :days-of-month (parse-field monthday 1 31) :months (parse-field month 1 12) :days-of-week dow
             :day-minutes (seq [h :range [0 24] :when (hours h) m :range [0 60] :when (minutes m)]
                            (+ (* h 60) m))})
  (unless (cron-next-after cron 0) (errorf "the cron expression %j matches no date" text))
  cron)

# ------------------------------------------------------------------
# Schedules

(defn every
  "An interval schedule of `text` (a duration with seconds) of at least `min-interval-ms`."
  [text min-interval-ms]
  (def interval (or (parse-duration text :with-seconds)
                    (errorf "an interval is like 30s, 10m, 1h30m or 2 hours, got %j" text)))
  (when (< interval min-interval-ms)
    (def seconds (div min-interval-ms 1000))
    (errorf "Recurring interval must be at least %d second%s" seconds (if (= seconds 1) "" "s")))
  {:kind :every :interval-ms interval})

(defn at
  "Once, at an ISO time, past or not."
  [text]
  {:kind :at :unix-ms (or (parse-instant text)
                          (errorf "`at` is an ISO time such as 2026-11-25T09:30:00Z, got %j" text))})

(defn parse
  ```A scheduled job's sentence, read at `now-ms`: {:schedule :expression},
  the expression being the sentence without its quotes, a cron alias spelled
  out.
  - `in <delay>`: once, the delay (minutes, hours or days) from now;
  - `every <interval>` or `each <interval>`: an interval of at least
    `min-interval-ms`;
  - `at <ISO time>`: once, at a time after now;
  - otherwise a cron expression.
  The keywords are read in any case, and the sentence may be wrapped in one
  pair of matching quotes. Raises when it is empty or its form refuses it.```
  [text now-ms min-interval-ms]
  (var text (string/trim text))
  (when (and (>= (length text) 2) (index-of (first text) [34 39]) (= (first text) (last text)))
    (set text (string/slice text 1 -2)))
  (when (empty? text) (error "A schedule cannot be empty"))
  (def lower (string/ascii-lower text))
  (cond
    (string/has-prefix? "in " lower)
    (let [delay (or (parse-duration (string/slice lower 3) :from-minutes)
                    (errorf "`in` takes a delay of minutes, hours or days (in 10m, in 2 hours), got %j" text))]
      {:schedule {:kind :at :unix-ms (+ now-ms delay)} :expression text})

    (or (string/has-prefix? "every " lower) (string/has-prefix? "each " lower))
    {:schedule (every (string/slice lower (inc (string/find " " lower))) min-interval-ms) :expression text}

    (string/has-prefix? "at " lower)
    (let [ms (or (parse-instant (string/slice text 3)) (error "Invalid one-shot schedule. Use: at <ISO date>"))]
      (when (<= ms now-ms) (error "One-shot schedule must be in the future"))
      {:schedule {:kind :at :unix-ms ms} :expression text})

    (let [[ok c] (protect (parse-cron text))]
      (unless ok
        (errorf "%s; a schedule is `in <delay>`, `every <interval>`, `at <ISO date>` or a cron expression" c))
      {:schedule {:kind :cron :cron c} :expression (c :expression)})))

(defn next-after
  "The first time the schedule fires strictly after `after`; nil when it never fires again."
  [schedule after]
  (case (schedule :kind)
    :every (+ after (schedule :interval-ms))
    :cron (cron-next-after (schedule :cron) after)
    :at (when (> (schedule :unix-ms) after) (schedule :unix-ms))))

(defn latest-due
  ```The latest time the schedule fires in due..now, given that it fires at
  `due` (so `due` itself when `now` is before the next fire): what a fire
  that catches up on missed ones is for.```
  [schedule due now]
  (if (<= now due)
    due
    (case (schedule :kind)
      :every (let [i (schedule :interval-ms)] (+ due (* i (div (- now due) i))))
      :cron (max due (or (cron-latest-at-or-before (schedule :cron) now) due))
      :at due)))
