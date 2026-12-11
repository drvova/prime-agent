# The daemon-backed agent commands (pa-cli `daemon_command.rs`,
# `daemon_session_list.rs`, `sessions_table_format.rs`): `list`,
# `sessions`, `stop`, `rename`, `send` and `schedule`. Each speaks the
# daemon's wire and renders its answers the way the Rust release does:
#
# | command | wire |
# | --- | --- |
# | `list`, `sessions` | `sessions.summaries` (`{"open": true}` without `--all`) |
# | `stop` | `session.stop` |
# | `rename` | `session.rename` |
# | `send` | `session.send` (a saved session is woken for it) |
# | `schedule list` | `schedules.list` |
# | `schedule add` | `schedule.add` |
# | `schedule cancel` | `schedule.cancel` |
#
# A session selector names an open session by its id, name or an unambiguous
# hex suffix of its id, and, for `send` only, a saved one by its exact id or
# name.

(import ../transcript :as transcript)
(import ../runtime/daemon :as daemon)
(import ./report :as report)

# ------------------------------------------------------------------
# Arguments

(defn parse-daemon-command
  ```The options every agent command shares: --json and --help/-h (which makes
  the command do nothing, as the Rust release's fallthrough does); `--`
  ends option scanning and is kept as an operand for `send` and `cron`;
  --socket or --daemon-socket <path> names the daemon's endpoint (as
  given: the command routing resolves a global --daemon-socket).
  Returns {:json :positionals :help :socket}.```
  [command args]
  (def positionals @[])
  (var json false)
  (var passthrough false)
  (var help false)
  (var socket nil)
  (var i 0)
  (while (< i (length args))
    (def arg (args i))
    (++ i)
    (cond
      help nil
      passthrough (array/push positionals arg)
      (index-of arg ["--socket" "--daemon-socket"])
      (do (when (>= i (length args)) (errorf "%s requires a value" arg))
        (set socket (args i)) (++ i))
      (= arg "--") (do (when (index-of command ["cron" "send"]) (array/push positionals arg))
                     (set passthrough true))
      (index-of arg ["--help" "-h"]) (set help true)
      (= arg "--json") (set json true)
      (array/push positionals arg)))
  {:json json :positionals positionals :help help :socket socket})

(defn parse-send-args
  ```The send command's arguments: {:target :message :from :delivery}. Raises with the
  usage on a missing target or message.```
  [args]
  (def usage "Usage: prime-agent send [--from <agent>] <agent> [--message <message>|<message>]")
  (var from nil)
  (var delivery nil)
  (var target nil)
  (var explicit nil)
  (def parts @[])
  (var options true)
  (var i 0)
  (while (< i (length args))
    (def arg (args i))
    (++ i)
    (cond
      (and options (= arg "--")) (set options false)
      (and options (= arg "--from"))
      (do (when (>= i (length args)) (error "--from requires a session id or name"))
        (set from (args i)) (++ i))
      (and options (= arg "--steer")) (set delivery "steer")
      (and options (= arg "--follow-up")) (set delivery "follow_up")
      (and options (= arg "--message"))
      (do (unless target (error "--message must appear after the target session"))
        (when (>= i (length args)) (error "--message requires message text"))
        (set explicit (args i)) (++ i)
        (set options false))
      (and options (string/has-prefix? "--" arg))
      (errorf "Unknown option for send: %s (use -- before message text starting with --)" arg)
      (nil? target) (set target arg)
      (array/push parts arg)))
  (when (and explicit (not (empty? parts))) (error usage))
  (def message (string/trim (or explicit (string/join parts " "))))
  (when (or (nil? target) (empty? message)) (error usage))
  {:target target :message message :from from :delivery delivery})

# ------------------------------------------------------------------
# Session rows

(defn- normalize-id
  "An id without its kind prefix (`session_`) and dashes, lowercased."
  [id]
  (def cut (last (string/find-all "_" id)))
  (string/ascii-lower (string/replace-all "-" "" (if cut (string/slice id (inc cut)) id))))

(defn- hex? [s] (and (not (empty? s)) (truthy? (peg/match ~(* (some (range "09" "af" "AF")) -1) s))))

(defn display-id
  "The last 12 characters of an id (hex-normalized when it is hex)."
  [id]
  (def n (normalize-id id))
  (def shown (if (hex? n) n id))
  (string/slice shown (max 0 (- (length shown) 12))))

(defn matches-id-suffix?
  "Whether `suffix` is a hex suffix of `candidate`, both hex-normalized."
  [candidate suffix]
  (def [c s] [(normalize-id candidate) (normalize-id suffix)])
  (and (hex? c) (hex? s) (string/has-suffix? s c)))

(defn format-age
  "An ISO time's age at `now-ms`: <n>s|m|h|d|w|y, or \"\" without a time."
  [modified now-ms]
  (if-let [ms (transcript/iso-ms modified)]
    (do
      (var n (div (max 0 (- now-ms ms)) 1000))
      (var out nil)
      (each [unit size] [["s" 60] ["m" 60] ["h" 24] ["d" 7] ["w" 52]]
        (when (and (nil? out) (< n size)) (set out (string n unit)))
        (unless out (set n (div n size))))
      (or out (string n "y")))
    ""))

(defn format-table
  "Rows of cells under `headers`, each column padded to its widest cell, two spaces apart."
  [headers rows]
  (def widths (map (fn [i] (max ;(map |(length ($ i)) [headers ;rows]))) (range (length headers))))
  (string/join (map (fn [row] (string/join (map (fn [i] (string (row i) (string/repeat " " (- (widths i) (length (row i))))))
                                                (range (length row)))
                                           "  "))
                    [headers ;rows])
               "\n"))

(defn- list-status [row]
  (cond (= (row :lifecycle) "archived") "archived" (= (row :activity) "working") "working" "idle"))

(defn format-list-table
  "The `list` table: name, id, status, age, model, messages, clients."
  [rows now-ms]
  (def order |(index-of (list-status $) ["working" "idle" "archived"]))
  (format-table ["name" "id" "status" "age" "model" "messages" "clients"]
                (map |[(or ($ :sessionName) "") (display-id ($ :id)) (list-status $)
                       (format-age ($ :modified) now-ms)
                       (if-let [m ($ :model)] (string (m :provider) "/" (m :id)) "")
                       (string ($ :messageCount)) (string ($ :attachedClients))]
                     (sort-by order (array/slice rows)))))

(defn- compact-text
  "A cell's free text with controls dropped and whitespace compacted; nil when nothing visible remains."
  [s]
  (when (string? s)
    (def words (filter |(not (empty? $))
                       (string/split " " (string/join (map |(if (or (< $ 32) (= $ 127)) " " (string/from-bytes $)) s)))))
    (unless (empty? words) (string/join words " "))))

(defn format-token-count
  "Tokens at k/m/b scale with one decimal."
  [n]
  (cond (< n 1000) (string n)
        (< n 1e6) (string/format "%.1fk" (/ n 1000))
        (< n 1e9) (string/format "%.1fm" (/ n 1e6))
        (string/format "%.1fb" (/ n 1e9))))

(defn format-sessions-table
  ```The `sessions` operator table: name, status, activity, last heard,
  error, usage; failed rows first, then running, then idle.```
  [rows now-ms]
  (defn status [r] (or (r :statusLabel) (cond (= (r :activity) "working") "running" (r :open) "idle" "inactive")))
  (defn order [r] (case (status r) "failed" 0 "running" 1 "idle" 2 3))
  (defn cut [s] (if (> (length s) 60) (string (string/slice s 0 59) "…") s))
  (format-table ["name" "status" "activity" "last heard" "error" "usage"]
                (map (fn [r]
                       (def queued (get-in r [:sessionActions :queuedCount] 0))
                       [(cut (or (compact-text (r :sessionName)) (display-id (r :id))))
                        (status r)
                        (cond (= (r :activity) "working") (if (pos? queued) (string "working, " queued " queued") "working")
                              (pos? queued) (string queued " queued")
                              "")
                        ""
                        (if (= (status r) "failed") "worker failed" "")
                        (if-let [u (r :usage)]
                          (string (format-token-count (get u :inputTokens 0)) "/"
                                  (format-token-count (get u :outputTokens 0)) " $"
                                  (string/format "%.2f" (get u :cost 0)))
                          "")])
                     (sort-by order (array/slice rows)))))

# ------------------------------------------------------------------
# Scheduled jobs

(defn- cron-datetime
  "An ISO time as en-US date and 12-hour clock in UTC (`9/16/2026, 6:36:59 PM`), or \"-\"."
  [v]
  (if-let [ms (transcript/iso-ms v)]
    (let [d (os/date (div ms 1000))
          h (d :hours)]
      (string/format "%d/%d/%d, %d:%02d:%02d %s" (inc (d :month)) (inc (d :month-day)) (d :year)
                     (if (zero? (% h 12)) 12 (% h 12)) (d :minutes) (d :seconds) (if (< h 12) "AM" "PM")))
    "-"))

(defn format-cron-job
  "One scheduled job as its `schedule list` line."
  [job]
  (def prompt (string/join (filter |(not (empty? $)) (string/split " " (string/join (string/split "\n" (get job :prompt "")) " "))) " "))
  (string (job :id) " " (job :status)
          (if-let [l (job :label)] (string " label=\"" l "\"") "")
          " next=" (cron-datetime (job :nextRunAt)) " last=" (cron-datetime (job :lastRunAt))
          (if (job :lastSkippedAt) (string " skipped=" (cron-datetime (job :lastSkippedAt))) "")
          " runs=" (get job :runCount 0)
          " schedule=\"" (get-in job [:schedule :expression] "") "\""
          " prompt=\"" (string/slice prompt 0 (min 80 (length prompt))) "\""
          (if-let [e (job :lastError)] (string " error=" e) "")))

# ------------------------------------------------------------------
# Running them

(defn- resolve-session
  ```The id of the session `selector` names among the summaries: an open one
  by id, name or unambiguous id suffix, then (with `saved`) a saved one by
  exact id or name.```
  [c selector saved]
  (def rows (((c :call) "sessions.summaries" {:open (not saved)}) :sessions))
  (def open (filter |($ :open) rows))
  (def exact (filter |(or (= ($ :id) selector) (= ($ :sessionName) selector)) open))
  (def matched (if (empty? exact) (filter |(matches-id-suffix? ($ :id) selector) open) exact))
  (when (> (length matched) 1) (errorf "Ambiguous active session \"%s\"" selector))
  (if-let [m (first matched)]
    (m :id)
    (let [named (if saved (filter |(and (not ($ :open)) (or (= ($ :id) selector) (= ($ :sessionName) selector))) rows) [])]
      (case (length named)
        0 (errorf "Unknown active session: %s" selector)
        1 ((first named) :id)
        (errorf "Ambiguous active session \"%s\"" selector)))))

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

(defn- list-like [c command args json]
  (var all false)
  (each a args
    (if (index-of a ["-a" "--all"]) (set all true) (errorf "Unknown %s option: %s" command a)))
  (def data ((c :call) "sessions.summaries" {:open (not all)}))
  (cond
    json (report/print-json data)
    (empty? (data :sessions)) (print (if all "No agents." "No active agents."))
    (print ((if (= command "list") format-list-table format-sessions-table) (data :sessions) (now-ms)))))

(defn- cron [c args json]
  (case (get args 0 "list")
    "list"
    (let [all (some |(index-of $ ["--all" "-a"]) (slice args 1))
          selector (find |(not (string/has-prefix? "-" $)) (slice args 1))
          id (when selector (resolve-session c selector false))
          jobs ((c :call) "schedules.list" (if id {:id id} {}))
          shown (if all jobs (filter |(= ($ :status) "active") jobs))]
      (cond json (report/print-json {:jobs shown})
            (empty? shown) (print "No scheduled prompts.")
            (each j shown (print (format-cron-job j)))))
    "add"
    (let [usage "Usage: prime-agent schedule add <agent> <schedule> -- <message>"
          sep (or (index-of "--" args) (error usage))
          _ (when (< sep 2) (error usage))
          schedule (string/trim (string/join (slice args 2 sep) " "))
          message (string/trim (string/join (slice args (inc sep)) " "))]
      (when (or (empty? schedule) (empty? message)) (error usage))
      (def job ((c :call) "schedule.add" {:id (resolve-session c (args 1) false) :schedule schedule :prompt message}))
      (if json (report/print-json {:job job})
        (print "Scheduled " (job :id) " next=" (or (job :nextRunAt) "-"))))
    "cancel"
    (let [id (or (get args 1) (error "Usage: prime-agent schedule cancel <job-id>"))
          job ((c :call) "schedule.cancel" {:job id})]
      (if json (report/print-json {:job job}) (print "Cancelled " (job :id))))
    (errorf "Unknown schedule command: %s" (args 0))))

(defn run
  ```Run agent command `command` ("list" "sessions" "kill" "rename" "send"
  "cron") with `args` against the daemon of agent dir `dir` (at `endpoint`,
  daemon/endpoint-files; a --socket in `args` names another). Returns the
  exit code; errors are reported as the Rust release reports them.```
  [command args dir &opt endpoint]
  (def [parsed-ok parsed] (protect (parse-daemon-command command args)))
  (unless parsed-ok (break (report/fail parsed)))
  (when (parsed :help) (break 0))
  (def c (try (daemon/connect dir (or (parsed :socket) endpoint))
           ([err] (break (report/fail (string "Failed to connect to the Prime Agent daemon: " err))))))
  (def pos (parsed :positionals))
  (def json (parsed :json))
  (defer ((c :close))
    (try
      (do
        (case command
          "list" (list-like c "list" pos json)
          "sessions" (list-like c "sessions" pos json)
          "kill" (let [id (resolve-session c (or (first pos) (error "Missing agent id or name")) false)
                       r ((c :call) "session.stop" {:id id})]
                   (if json (report/print-json r) (print "ok")))
          "rename" (let [selector (or (first pos) (error "Missing agent id or name"))
                         name (string/trim (string/join (slice pos 1) " "))]
                     (when (empty? name) (error "Usage: prime-agent rename <agent> <name>"))
                     (def id (resolve-session c selector false))
                     (def r ((c :call) "session.rename" {:id id :name name}))
                     (if json (report/print-json r) (print "Renamed " id " to " name)))
          "send" (let [req (parse-send-args pos)
                       call @{:id (resolve-session c (req :target) true) :message (req :message)}]
                   (when (req :from) (put call :from (resolve-session c (req :from) false)))
                   (when (req :delivery) (put call :delivery (req :delivery)))
                   (def r ((c :call) "session.send" call))
                   (def target (get-in r [:target :activeSessionId]))
                   (cond json (report/print-json r)
                         (nil? target) (print "ok")
                         (print (if (= (r :deliveryStatus) "queued") "Queued for " "Sent to ")
                                (or (get-in r [:target :sessionName]) target))))
          "cron" (cron c pos json))
        0)
      ([err] (report/fail err)))))
