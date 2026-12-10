# `prime-agent incident` (pa-cli `incident/mod.rs`, `time.rs`): the
# options, the window (default the last 24 hours), the log sources under
# `<agent dir>/logs` (agent.jsonl.old then agent.jsonl; when they yield no
# entry, the newest per-daemon `<name>.<8 hex>.log` an earlier release
# left) and the report printed.

(import ../incident/entries :as entries)
(import ../incident/report :as incident-report)
(import ./report :as report)

(def default-window-ms (* 24 60 60 1000))

(defn parse-options
  ```The options of `args` as {:since :until :session} (each a string when
  given), or [:error message]. A value comes after the flag or after
  `=`, and must not be blank.```
  [args]
  (def options @{})
  (var i 0)
  (var failure nil)
  (while (and (nil? failure) (< i (length args)))
    (def arg (args i))
    (def eq (when (string/has-prefix? "--" arg) (string/find "=" arg)))
    (def name (if eq (string/slice arg 0 eq) arg))
    (cond
      (not (index-of name ["--since" "--until" "--session"]))
      (set failure (string "Unknown option for incident: " arg))
      (let [value (if eq (string/slice arg (inc eq)) (get args (inc i)))]
        (unless eq (++ i))
        (if (or (nil? value) (empty? (string/trim value)))
          (set failure (string "Option " name " requires a value."))
          (put options (keyword (string/slice name 2)) value))))
    (++ i))
  (if failure [:error failure] (table/to-struct options)))

(def- clock-grammar (peg/compile ~(* (<- (repeat 2 (range "09"))) ":" (<- (repeat 2 (range "09"))) -1)))

(defn parse-time-bound
  ```Epoch milliseconds of a --since/--until `value` (named `flag` in its
  error), or [:error message]: an ISO date and time, a date (UTC
  midnight), or `HH:MM` (today, UTC); a time without a zone is UTC.```
  [value now-ms flag]
  (def raw (string/trim value))
  (def invalid [:error (string "Invalid time for " flag ": \"" value "\". Use \"2026-09-16T20:02\", \"2026-09-16\", or \"20:02\" (today, UTC).")])
  (if (empty? raw)
    [:error (string flag " requires a time.")]
    (if-let [[h m] (peg/match clock-grammar raw)]
      (let [hour (scan-number h) minute (scan-number m)]
        (if (or (> hour 23) (> minute 59))
          invalid
          (+ (* (math/floor (/ now-ms 86400000)) 86400000) (* hour 3600000) (* minute 60000))))
      (or (entries/timestamp-ms raw) invalid))))

(defn resolve-window
  "The window {:since-ms :until-ms} of `options` at `now-ms`, or [:error message]."
  [options now-ms]
  (def since (if-let [s (options :since)] (parse-time-bound s now-ms "--since") (- now-ms default-window-ms)))
  (def until (if-let [u (options :until)] (parse-time-bound u now-ms "--until") now-ms))
  (cond
    (tuple? since) since
    (tuple? until) until
    (<= until since) [:error "--until must be after --since."]
    {:since-ms since :until-ms until}))

(defn daemon-log-name?
  "Whether `name` is a per-daemon log's: `.` and 8 lowercase hex digits before `.log`."
  [name]
  (def n (length name))
  (and (>= n 13) (string/has-suffix? ".log" name)
       (truthy? (peg/match ~(* "." (repeat 8 (range "09" "af")) ".log" -1) (string/slice name (- n 13))))))

(defn- scan
  ```The entries of `files` ([path parse] pairs, missing files skipped) as
  {:entries :scanned :skipped :source}: every non-blank line counts as
  scanned, one that does not parse as skipped.```
  [files]
  (def found @[])
  (var scanned 0)
  (each [path parse] files
    (when-let [text (try (slurp path) ([_] nil))]
      (each line (string/split "\n" text)
        (unless (empty? (string/trim line))
          (++ scanned)
          (when-let [e (parse line)] (array/push found e))))))
  {:entries found :scanned scanned :skipped (- scanned (length found))
   :source (string/join (map first files) ", ")})

(defn read-log-entries
  ```The log source of `logs-dir`: agent.jsonl.old and agent.jsonl when
  they yield entries, else the newest per-daemon log when it does, else
  the (empty) structured scan.```
  [logs-dir]
  (def structured
    (scan (seq [name :in ["agent.jsonl.old" "agent.jsonl"]
                :let [path (string logs-dir "/" name)]
                :when (os/stat path :mode)]
            [path entries/parse-log-line])))
  (def newest
    (when (= :directory (os/stat logs-dir :mode))
      (last (sort-by |($ 1)
                     (seq [name :in (os/dir logs-dir)
                           :when (daemon-log-name? name)
                           :let [st (os/stat (string logs-dir "/" name))]
                           :when (and st (= (st :mode) :file))]
                       [(string logs-dir "/" name) (st :modified)])))))
  (if-let [fallback (and (empty? (structured :entries)) newest
                         (scan [[(newest 0) entries/parse-daemon-log-line]]))
           _ (not (empty? (fallback :entries)))]
    fallback
    structured))

(defn run
  ```The `prime-agent incident` command for agent dir `dir` at `now-ms`: prints
  the timeline (or that no log was found) and returns the exit code.```
  [args dir now-ms env]
  (def hint "Run \"prime-agent help incident\" for usage.")
  (def options (parse-options args))
  (def window (if (tuple? options) options (resolve-window options now-ms)))
  (if (tuple? window)
    (report/fail (window 1) hint)
    (let [logs-dir (string dir "/logs")
          source (read-log-entries logs-dir)]
      (if (and (empty? (source :entries)) (zero? (source :scanned)))
        (print "No daemon logs found under " logs-dir ".")
        (print (incident-report/build (source :entries)
                                      (merge window {:session (options :session) :source (source :source)
                                                     :scanned (source :scanned) :skipped (source :skipped)
                                                     :color (and (nil? (get env "NO_COLOR")) (os/isatty stdout))}))))
      0)))
