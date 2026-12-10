# The daemon's diagnostic log lines read as incident log entries
# (pa_types::incident `parse.rs`): one `logs/agent.jsonl` record a line
# ({"ts","level","component","msg","socketPath","pid",...}), or a per-daemon
# text log line (`[<ISO>] supervisor: <msg>` or `[<ISO>] <msg>`) an earlier
# release left. An entry is {:time-ms :level :component :msg :socket-path
# :pid :fields}, :fields the whole record (provider failures read their
# kind and status from it). A line that does not read is nil.

(import ../std/json :as json)
(import ../shell/timezone :as timezone)

(defn- digits
  "A grammar for exactly `n` ASCII digits, captured as a number."
  [n]
  ~(/ (<- (repeat ,n (range "09"))) ,scan-number))

(def- timestamp-grammar
  # `YYYY-MM-DD`, then optionally `[T ]HH:MM[:SS[.fff…]]` and a zone (`Z`,
  # `±HH:MM`, `±HHMM` or `±HH`): the `Date.parse` subset the daemons write.
  (peg/compile
    ~{:fraction (* "." (/ (<- (some (range "09"))) ,|(scan-number (string/slice (string $ "00") 0 3))))
      :zone (+ (* "Z" (constant 0))
               (/ (* (<- (set "+-")) ,(digits 2) (+ (* (? ":") ,(digits 2)) (constant 0)))
                  ,(fn [sign h m] (if (or (> h 23) (> m 59)) :bad (* (if (= sign "-") -1 1) (+ (* h 3600000) (* m 60000)))))))
      :time (* (set "T ") ,(digits 2) ":" ,(digits 2)
               (+ (* ":" ,(digits 2) (+ :fraction (constant 0))) (* (constant 0) (constant 0)))
               (+ :zone (constant 0)))
      :main (* ,(digits 4) "-" ,(digits 2) "-" ,(digits 2)
               (+ :time (* (constant 0) (constant 0) (constant 0) (constant 0) (constant 0)))
               -1)}))

(defn utc-ms
  ```Milliseconds of UTC date `year`-`month`-`day` (month and day from 1) at
  `hour`:`minute`:`second`, or nil when that is no such date and time (a
  31st of February, an hour 25).```
  [year month day hour minute second]
  (when (and (<= 1 month 12) (<= 1 day 31) (<= 0 hour 23) (<= 0 minute 59) (<= 0 second 59))
    (def t (+ (* 86400 (timezone/days-from-civil year month day)) (* 3600 hour) (* 60 minute) second))
    (def back (os/date t))
    # The date must come back as it was given: 2026-02-31 is not a day.
    (when (and (= (back :year) year) (= (back :month) (dec month)) (= (back :month-day) (dec day)))
      (* 1000 t))))

(defn timestamp-ms
  ```Milliseconds of a log timestamp: `2026-09-10` (UTC midnight),
  `2026-09-10T20:00:00.764Z`, `2026-09-10 22:02+02:00`; a time without a
  zone reads as UTC. nil for anything else (an impossible date included).```
  [ts]
  (when-let [m (peg/match timestamp-grammar (string/trim ts))
             [y mo d h mi s ms zone] m
             _ (not= zone :bad)
             base (utc-ms y mo d h mi s)]
    (- (+ base ms) zone)))

(defn utc-parts
  "The UTC {:year :month :day :hour :minute :second} (month and day from 1) of epoch milliseconds `ms`."
  [ms]
  (def d (os/date (math/floor (/ ms 1000))))
  {:year (d :year) :month (inc (d :month)) :day (inc (d :month-day))
   :hour (d :hours) :minute (d :minutes) :second (d :seconds)})

(defn iso-time
  "Epoch milliseconds `ms` as `YYYY-MM-DDTHH:MM:SS.mmmZ`."
  [ms]
  (def p (utc-parts ms))
  (string/format "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ" (p :year) (p :month) (p :day)
                 (p :hour) (p :minute) (p :second) (mod (math/floor ms) 1000)))

(defn parse-log-line
  ```One `agent.jsonl` line as an entry, or nil: it must be a JSON object
  with a string `ts` that reads as a time and a string `msg`. `level`
  defaults to "warn", `component` to "unknown"; `pid` is kept when it is a
  whole number.```
  [line]
  (def text (string/trim line))
  (unless (empty? text)
    (when-let [record (try (json/decode text) ([_] nil))
               _ (dictionary? record)
               ts (record :ts)
               _ (string? ts)
               msg (record :msg)
               _ (string? msg)
               time-ms (timestamp-ms ts)]
      (def pid (record :pid))
      {:time-ms time-ms
       :level (let [l (record :level)] (if (string? l) l "warn"))
       :component (let [c (record :component)] (if (string? c) c "unknown"))
       :msg msg
       :socket-path (let [s (record :socketPath)] (when (string? s) s))
       :pid (when (and (number? pid) (= pid (math/floor pid))) pid)
       :fields record})))

(def- daemon-line-grammar (peg/compile ~(* "[" (<- (to "]")) "]" (any (set " \t")) (<- (any 1)) -1)))

(defn parse-daemon-log-line
  ```One per-daemon log line (`[<ISO>] supervisor: <msg>` or `[<ISO>] <msg>`)
  as an entry at level "warn", or nil. A supervisor line's component is
  coding-agent.daemon-supervisor, any other coding-agent.daemon.```
  [line]
  (when-let [[ts rest] (peg/match daemon-line-grammar (string/trim line))
             _ (not (empty? ts))
             _ (not (empty? (string/trim rest)))
             time-ms (timestamp-ms ts)]
    (def supervisor (string/has-prefix? "supervisor:" rest))
    (def msg (if supervisor (string/trim (string/slice rest (length "supervisor:"))) rest))
    (unless (empty? msg)
      {:time-ms time-ms :level "warn"
       :component (if supervisor "coding-agent.daemon-supervisor" "coding-agent.daemon")
       :msg msg :socket-path nil :pid nil :fields {}})))
