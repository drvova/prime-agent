# The incident timeline report (pa-cli `incident/report.rs`): the
# classified events of a window in three sections (Supervisor events,
# Session anomalies, Recovery), identical events collapsed to a count with
# their first and last time, and each subject's stalls, error bursts and
# event gaps added as anomalies. Times are UTC, `MM-DD HH:MM:SS`.

(import ./entries :as entries)
(import ./classify :as classify)
(import ./anomaly :as anomaly)

(defn format-time
  "Epoch milliseconds `ms` as `MM-DD HH:MM:SS`, UTC."
  [ms]
  (def p (entries/utc-parts ms))
  (string/format "%02d-%02d %02d:%02d:%02d" (p :month) (p :day) (p :hour) (p :minute) (p :second)))

(defn- paint
  "`text` in SGR `code` when `color` (chalk's resets: 22 after dim, 39 after a color)."
  [color code text]
  (if color (string "\e[" code "m" text "\e[" (if (= code "2") "22" "39") "m") text))

(defn- aggregate
  ```Identical events (category, subject and summary) as one row {:first
  :last :count}, ordered by their first time (arrival breaking ties).```
  [events]
  (def groups @{})
  (def order @[])
  (each e events
    (def k (string (e :category) "|" (e :subject) "|" (e :summary)))
    (if-let [g (groups k)]
      (do (update g :count inc)
        (when (> (e :time-ms) ((g :last) :time-ms)) (put g :last e))
        (when (< (e :time-ms) ((g :first) :time-ms)) (put g :first e)))
      (do (array/push order k) (put groups k @{:first e :last e :count 1}))))
  (classify/sort-stable |(($ :first) :time-ms) (map groups order)))

(defn- names-session?
  ```Whether event `e` names session filter `session`: a token (an id, a
  worker id, a quoted name) and the filter prefix one another. An empty
  token (a session without a name) names nothing.```
  [e session]
  (some |(and (not (empty? $)) (or (string/has-prefix? session $) (string/has-prefix? $ session))) (e :tokens)))

(defn build
  ```The timeline text of log entries `log-entries` for the window
  {:since-ms :until-ms} (inclusive), with :session (a filter), :source,
  :scanned and :skipped (the header's source line) and :color (severity
  colors).```
  [log-entries opts]
  (def {:since-ms since :until-ms until :session session :color color} opts)
  (def all-events (classify/collect log-entries (classify/worker-pid-map log-entries)))
  (def windowed (filter |(<= since ($ :time-ms) until) all-events))
  (def matching (if session (filter |(names-session? $ session) windowed) windowed))
  (if (and session (empty? matching) (not (empty? windowed)))
    (string "No daemon events between " (format-time since) " and " (format-time until)
            " UTC reference session \"" session "\".")
    (let [timeline [;matching ;(anomaly/compute (filter |(not= ($ :category) :anomaly) matching))]
          lines @["Prime Agent incident timeline"
                  (string "Window: " (format-time since) " → " (format-time until) " UTC ("
                          (anomaly/format-duration (- until since)) ")")]]
      (when-let [source (opts :source)]
        (def skipped (get opts :skipped 0))
        (array/push lines (string "Source: " source " (" (get opts :scanned (length log-entries)) " lines scanned, "
                                  (length windowed) " events in window"
                                  (if (pos? skipped) (string ", " skipped " unreadable skipped") "") ")")))
      (when session (array/push lines (string "Session filter: " session)))
      (array/push lines "")
      (each [title category] [["Supervisor events" :supervisor] ["Session anomalies" :anomaly] ["Recovery" :recovery]]
        (array/push lines title)
        (def rows (aggregate (filter |(= ($ :category) category) timeline)))
        (if (empty? rows)
          (array/push lines (string "  " (paint color "2" "(none)")))
          (each g rows
            (def e (g :first))
            (def sev (e :severity))
            (array/push lines (string "  " (format-time (e :time-ms)) "  "
                                      (paint color (case sev :critical "31" :error "31" :warn "33" "2")
                                             (string/format "%-8s" (string sev)))
                                      "  " (e :summary)
                                      (if (> (g :count) 1)
                                        (string " (x" (g :count) ", until " (format-time ((g :last) :time-ms)) ")")
                                        "")))))
        (array/push lines ""))
      (string/trimr (string/join lines "\n")))))
