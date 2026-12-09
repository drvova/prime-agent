# Scheduled jobs: their shape, their schedules (read and evaluated by
# src/schedule.janet), when one is due, and the `/heartbeat` command's
# grammar. The store that keeps them is src/cron/store.janet.
#
# A job is the Rust release's persisted wire shape, so a scheduled-jobs.json
# it wrote reads here:
#   {:id :status :source :runtimeKind :deliveryMode :activeSessionId
#    :sessionId :sessionFile :cwd :label :prompt
#    :schedule {:kind "once"|"interval"|"cron" :expression :intervalMs}
#    :createdAt :updatedAt :nextRunAt :lastRunAt :lastSkippedAt :lastError
#    :runCount}
# with :status "active" "paused" "completed" or "cancelled", :source "cron"
# (the user's), "heartbeat" (`/heartbeat`), "rlm_heartbeat" (the model's own
# heartbeats) or "repl_schedule" (a job the kernel scheduled), times as ISO
# text, and absent fields left out.

(import ../schedule :as schedule)

(def default-heartbeat-schedule "The schedule a heartbeat gets when none is named." "every 5m")
(def default-heartbeat-delivery-mode "How a heartbeat reaches a busy session by default." "steer")
(def min-job-interval-ms "The shortest interval a job's `every` schedule takes." 10000)

(def usage "The /heartbeat command's usage line."
  "Usage: /heartbeat [--every <interval>] [--steer|--follow-up] <instruction>")
(def- bad-delivery-mode "Heartbeat delivery mode must be \"steer\" or \"follow_up\"")

(defn now-ms "Wall-clock milliseconds." [] (math/floor (* 1000 (os/clock :realtime))))

(defn instant
  "An ISO time a job keeps as milliseconds, or nil (absent or unreadable)."
  [text]
  (when text (schedule/parse-instant text)))

(defn parse-job-schedule
  ```A job's schedule text read at `now`: [{:kind :expression :intervalMs}
  first-run-ms]. Raises when the text is empty or refused, or the schedule
  never runs.```
  [text now]
  (def parsed (schedule/parse text now min-job-interval-ms))
  (def s (parsed :schedule))
  (def [kind interval first]
    (case (s :kind)
      :at ["once" nil (s :unix-ms)]
      :every ["interval" (s :interval-ms) (schedule/next-after s now)]
      :cron ["cron" nil (schedule/next-after s now)]))
  (unless first (errorf "Schedule %j never runs" (parsed :expression)))
  [{:kind kind :expression (parsed :expression) :intervalMs interval} first])

(defn next-run-at
  "The next run of a job's schedule after `after` (ms), nil for a one-shot; raises on a bad schedule."
  [sched after]
  (case (sched :kind)
    "once" nil
    "interval" (let [i (sched :intervalMs)]
                 (unless (and i (pos? i)) (errorf "Invalid interval schedule: %s" (sched :expression)))
                 (+ after i))
    "cron" (schedule/next-after {:kind :cron :cron (schedule/parse-cron (sched :expression))} after)
    (errorf "Invalid schedule kind: %v" (sched :kind))))

(defn next-run-iso
  "next-run-at as ISO text, nil when there is none or the schedule does not read."
  [sched after]
  (def [ok t] (protect (next-run-at sched after)))
  (when (and ok t) (schedule/iso t)))

(defn live? "Whether a job is active or paused." [job] (truthy? (index-of (job :status) ["active" "paused"])))

(defn due?
  "Whether a job is active and its next run is at or before `now`."
  [job now]
  (and (= (job :status) "active")
       (when-let [t (instant (job :nextRunAt))] (<= t now))))

(defn heartbeat?
  "Whether a job is a heartbeat (the user's or the model's)."
  [job]
  (truthy? (index-of (job :source) ["heartbeat" "rlm_heartbeat"])))

(defn format-job
  "One job as one line (the `schedule list` row)."
  [job]
  (def words (string/join (peg/match ~(any (+ (some (set " \t\r\n")) (<- (some (if-not (set " \t\r\n") 1)))))
                                     (job :prompt))
                          " "))
  (def preview (string/slice words 0 (min 80 (length words))))
  (string (job :id) " " (job :status)
          (if (job :label) (string " label=\"" (job :label) "\"") "")
          " next=" (or (job :nextRunAt) "-") " last=" (or (job :lastRunAt) "-")
          (if (job :lastSkippedAt) (string " skipped=" (job :lastSkippedAt)) "")
          " runs=" (job :runCount) " schedule=\"" (get-in job [:schedule :expression]) "\""
          " prompt=\"" preview "\""
          (if (job :lastError) (string " error=" (job :lastError)) "")))

# ------------------------------------------------------------------
# Heartbeats

(defn normalize-heartbeat-schedule
  "A heartbeat's schedule text: the default when blank, `every <d>` for a bare duration."
  [text]
  (def t (string/trim (or text "")))
  (cond
    (empty? t) default-heartbeat-schedule
    (schedule/parse-duration t :with-seconds) (string "every " t)
    t))

(defn normalize-delivery-mode
  "A delivery mode named by a command: nil, \"steer\" or \"follow_up\"; raises on any other."
  [value]
  (case value
    nil nil
    "steer" "steer"
    "follow_up" "follow_up"
    (error bad-delivery-mode)))

(defn streaming-behavior
  "How a heartbeat with `mode` enters a busy session: \"steer\" or \"followUp\"."
  [mode]
  (if (= (or mode default-heartbeat-delivery-mode) "follow_up") "followUp" "steer"))

(defn should-defer?
  ```Whether a due heartbeat waits for a busy session (`activity`:
  {:streaming :compacting :retrying :bash-running :pending-work
  :unfinished-actions}). A plain job never waits; a heartbeat waits for
  anything but a streaming turn, and for that too unless it steers.```
  [job activity]
  (cond
    (not (heartbeat? job)) false
    (or (activity :compacting) (activity :retrying) (activity :bash-running) (activity :pending-work)
        (and (not (activity :streaming)) (pos? (get activity :unfinished-actions 0)))) true
    (= (streaming-behavior (job :deliveryMode)) "steer") false
    (truthy? (activity :streaming))))

# /heartbeat [--every <interval>] [--steer|--follow-up|--deliver <mode>] <instruction>

(defn- ws? [c] (truthy? (index-of c [32 9 10 13])))

(defn- split-first-token [text]
  (if-let [i (find-index ws? text)]
    [(string/slice text 0 i) (string/triml (string/slice text i))]
    [text ""]))

(defn- delivery-token [token]
  (case (string/replace-all "-" "_" (string/ascii-lower token))
    "steer" "steer"
    "follow_up" "follow_up"
    (error bad-delivery-mode)))

(defn- leading-delivery-flag [text]
  (def t (string/triml text))
  (when (string/has-prefix? "--" t)
    (def after (string/slice t 2))
    (if (string/has-prefix? "deliver" after)
      (let [v (string/slice after 7)
            value (cond (string/has-prefix? "=" v) (string/slice v 1)
                        (and (not (empty? v)) (ws? (first v))) (string/slice v 1)
                        "")]
        (when (empty? value) (error bad-delivery-mode))
        (def [token remainder] (split-first-token value))
        [(delivery-token token) remainder])
      (prompt :flag
        (each [token mode] [["steer" "steer"] ["follow-up" "follow_up"] ["follow_up" "follow_up"]]
          (when (string/has-prefix? token after)
            (def rest (string/slice after (length token)))
            (unless (or (empty? rest) (ws? (first rest))) (error bad-delivery-mode))
            (return :flag [mode rest])))
        nil))))

(defn- trailing-delivery-flag [text]
  (def lower (string/ascii-lower text))
  (defn last-at [needle] (last (string/find-all needle lower)))
  (prompt :flag
    (each needle [" --deliver " " --deliver="]
      (when-let [i (last-at needle)]
        (def token (string/trim (string/slice text (+ i (length needle)))))
        (when (and (not (empty? token)) (not (find-index ws? token)))
          (return :flag [(delivery-token token) (string/slice text 0 i)]))))
    (each token ["--follow-up" "--follow_up" "--steer"]
      (when-let [i (last-at (string " " token))]
        (when (= (+ i (length token) 1) (length text))
          (return :flag [(delivery-token (string/slice token 2)) (string/slice text 0 i)]))))
    nil))

(defn- consume-delivery-options
  "[mode rest]: the delivery flags leading and trailing `text`, the rightmost trailing one winning."
  [text]
  (var rest (string/trim text))
  (def lower (string/ascii-lower rest))
  (when (or (= lower "--deliver") (string/has-suffix? " --deliver" lower)) (error bad-delivery-mode))
  (var mode nil)
  (while (def r (leading-delivery-flag rest))
    (set mode (r 0))
    (set rest (string/trim (r 1))))
  (var trailing nil)
  (while (def r (trailing-delivery-flag rest))
    (set trailing (or trailing (r 0)))
    (set rest (string/trim (r 1))))
  [(or trailing mode) rest])

(defn- every-option [text]
  (def t (string/triml text))
  (when (string/has-prefix? "--every" t)
    (def after (string/slice t 7))
    (def rest (cond (string/has-prefix? "=" after) (string/slice after 1)
                    (and (not (empty? after)) (ws? (first after))) (string/slice after 1)
                    (empty? after) ""
                    :not-an-option))
    (unless (= rest :not-an-option)
      (def [interval remainder]
        (if-let [q (and (not (empty? rest)) (index-of (first rest) [34 39]) (first rest))]
          (let [body (string/slice rest 1)
                close (string/find (string/from-bytes q) body)]
            (if close
              [(string/slice body 0 close) (string/slice body (inc close))]
              [body ""]))
          (split-first-token rest)))
      (when (empty? interval) (error usage))
      [interval (string/triml remainder)])))

(defn- leading-every-schedule [text]
  (def lower (string/ascii-lower text))
  (prompt :found
    (each prefix ["every " "each "]
      (when (string/has-prefix? prefix lower)
        (def token (first (filter |(not (empty? $)) (string/split " " (string/slice lower (length prefix))))))
        (when (and token (schedule/parse-duration token :with-seconds))
          (def consumed (min (length text) (+ (length prefix) (length token))))
          (var remainder (string/trim (string/slice text consumed)))
          # Strip a standalone "--" separator, never a flag.
          (when (and (string/has-prefix? "--" remainder)
                     (or (= 2 (length remainder)) (ws? (remainder 2))))
            (set remainder (string/trim (string/slice remainder 2))))
          (return :found [(string (string/trim prefix) " " token) remainder]))))
    nil))

(defn parse-heartbeat-command
  ```Parse a `/heartbeat ...` command body: {:action :status|:pause|:resume|:clear}
  or {:action :set :schedule :instruction :delivery-mode}. Raises with the
  usage line or the delivery-mode refusal when it is malformed.```
  [input]
  (def text (if (and (string/has-prefix? "/heartbeat" input)
                     (or (= (length input) 10) (ws? (input 10))))
              (string/trim (string/slice input 10))
              (string/trim input)))
  (case text
    "" {:action :status}
    "status" {:action :status}
    "pause" {:action :pause}
    "resume" {:action :resume}
    "clear" {:action :clear}
    "stop" {:action :clear}
    (do
      (def [leading-mode rest] (consume-delivery-options text))
      (def option (or (every-option rest) (leading-every-schedule rest)))
      (if option
        (let [[mode instruction] (consume-delivery-options (option 1))]
          (when (empty? instruction) (error usage))
          {:action :set :schedule (normalize-heartbeat-schedule (option 0)) :instruction instruction
           :delivery-mode (or mode leading-mode)})
        (let [instruction (string/trim rest)]
          (when (empty? instruction) (error usage))
          {:action :set :schedule default-heartbeat-schedule :instruction instruction
           :delivery-mode leading-mode})))))
