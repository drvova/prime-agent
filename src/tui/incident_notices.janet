# The agents view's incident notice (pa-tui `incident_notices.rs`): the
# daemon's log (<agent dir>/logs/agent.jsonl, src/agent_log.janet) read
# incrementally, its last 24 hours classified (src/incident/), and the
# most severe recent notice of three kinds shown above the roster until
# the user dismisses it:
# - worker-crash: "<subject> crashed at <time>";
# - timeout-burst: a subject's command-timeout cluster (the anomaly's
#   summary), timed at its latest stall timeout;
# - update-restart: "daemon restarted for update at <time>" (a subject's
#   second successful start in the window).
# A dismissal holds a notice's key until a newer one of the same key.
#
# The read: the first one takes the last 512 KiB (a line cut by the tail's
# start is dropped) and the rotated agent.jsonl.old's when it is a
# different file; later ones read from the offset they reached, holding a
# partial last line back. A new file (another dev:inode) is a rotation:
# the rest of the old file is read from agent.jsonl.old, the new one from
# its start (or its tail when it grew past 512 KiB). At most 20,000
# entries in the window are kept.
#
# The run loop (src/tui.janet) refreshes it on a thread every 30 s, off
# the paint path.

(import ../incident/entries :as entries)
(import ../incident/classify :as classify)
(import ../incident/anomaly :as anomaly)

(def window-ms "How far back a notice reaches." (* 24 60 60 1000))
(def tail-bytes "The most of the log a read takes." (* 512 1024))
(def max-window-entries "The most entries kept." 20000)
(def poll-seconds "How often the run loop refreshes the notice." 30)
(def pointer "What the notice row points to." "— run prime-agent incident for the timeline")

(defn format-time
  ```A notice's time `time-ms` as seen at `now-ms` (UTC): `HH:MM` the same
  day, `M/D HH:MM` the same year, `YY/M/D HH:MM` otherwise.```
  [time-ms now-ms]
  (def t (entries/utc-parts time-ms))
  (def n (entries/utc-parts now-ms))
  (def clock (string/format "%02d:%02d" (t :hour) (t :minute)))
  (cond
    (and (= (t :year) (n :year)) (= (t :month) (n :month)) (= (t :day) (n :day))) clock
    (= (t :year) (n :year)) (string (t :month) "/" (t :day) " " clock)
    (string (mod (t :year) 100) "/" (t :month) "/" (t :day) " " clock)))

(defn- notice [kind severity subject time-ms text]
  {:kind kind :key (string kind "|" subject) :severity severity :subject subject :time-ms time-ms :text text})

(defn derive
  "The notices of `log-entries` in the 24 hours before `now-ms`, in the Rust order."
  [log-entries now-ms]
  (def windowed (filter |(<= (- now-ms window-ms) ($ :time-ms) now-ms) log-entries))
  (def events (classify/sort-stable |($ :time-ms) (classify/collect windowed (classify/worker-pid-map windowed))))
  (def out @[])
  (each e events
    (when (= (e :event-class) "worker-crash")
      (array/push out (notice "worker-crash" (e :severity) (e :subject) (e :time-ms)
                              (string (e :subject) " crashed at " (format-time (e :time-ms) now-ms))))))
  (def latest (anomaly/latest-stall-timeout events))
  (each a (anomaly/compute events)
    (when (string/find "command timeouts" (a :summary))
      (array/push out (notice "timeout-burst" (a :severity) (a :subject) (get latest (a :subject) (a :time-ms)) (a :summary)))))
  (def started @{})
  (each e events
    (when (and (= (e :event-class) "supervisor-start") (= (e :severity) :info))
      (if (started (e :subject))
        (array/push out (notice "update-restart" (e :severity) (e :subject) (e :time-ms)
                                (string "daemon restarted for update at " (format-time (e :time-ms) now-ms))))
        (put started (e :subject) true))))
  out)

(defn select
  "The notice to show of `notices`: the most severe, the most recent among equals (the first of a tie)."
  [notices]
  (var best nil)
  (each n notices
    (def r (classify/severity-rank (n :severity)))
    (when (or (nil? best)
              (> r (classify/severity-rank (best :severity)))
              (and (= r (classify/severity-rank (best :severity))) (> (n :time-ms) (best :time-ms))))
      (set best n)))
  best)

(defn dismissed?
  "Whether `n` is at or before its key's dismissal horizon in `horizons`."
  [n horizons]
  (truthy? (when-let [h (get horizons (n :key))] (<= (n :time-ms) h))))

(defn make-state
  "A fresh notice state: nothing read, nothing dismissed."
  []
  @{:entries @[] :offset nil :file-id nil :horizons @{} :notice nil})

(defn dismiss
  "Dismiss `state`'s notice (its key's horizon moves up to its time). Whether there was one."
  [state]
  (when-let [n (state :notice)]
    (put-in state [:horizons (n :key)] (max (get-in state [:horizons (n :key)] 0) (n :time-ms)))
    (put state :notice nil)
    true))

(defn read-lines
  ```The new complete lines of the log at `path` since `offset` of the file
  `file-id` (dev:inode), as {:lines :next-offset :file-id}, or nil when it
  cannot be read. `whole-tail` keeps a final partial line (a rotated file
  no longer grows).```
  [path offset file-id whole-tail]
  (when-let [st (os/stat path)
             _ (= (st :mode) :file)
             f (try (file/open path :rb) ([_] nil))]
    (with [f f]
      (def size (st :size))
      (def id (string (st :dev) ":" (st :inode)))
      (def retail (or (nil? offset) (and file-id (not= id file-id)) (> offset size) (> (- size offset) tail-bytes)))
      (def start (if retail (max 0 (- size tail-bytes)) offset))
      (if (>= start size)
        {:lines @[] :next-offset size :file-id id}
        (do
          (file/seek f :set start)
          (def buf (or (file/read f (- size start)) @""))
          (var from 0)
          # A tail that starts inside a line drops that fragment.
          (def mid-line (and retail (pos? start)
                             (do (file/seek f :set (dec start)) (not= (get (file/read f 1) 0) 10))))
          (def first-nl (when mid-line (string/find "\n" buf)))
          (cond
            (and mid-line (nil? first-nl)) {:lines @[] :next-offset start :file-id id}
            (do
              (when mid-line (set from (inc first-nl)))
              (def last-nl (last (string/find-all "\n" buf)))
              (def end (cond (or whole-tail (empty? buf) (= (last buf) 10)) (length buf)
                             (and last-nl (>= last-nl from)) (inc last-nl)
                             nil))
              (if (nil? end)
                {:lines @[] :next-offset start :file-id id}
                {:lines (filter |(not (empty? (string/trim $))) (string/split "\n" (string/slice buf from end)))
                 :next-offset (+ start end) :file-id id}))))))))

(defn refresh
  ```Read what `state`'s log at `path` gained by `now-ms` and choose the
  notice again. Whether the notice changed.```
  [state path now-ms]
  (def since (- now-ms window-ms))
  (def first-read (and (nil? (state :offset)) (nil? (state :file-id))))
  (defn parse [lines] (filter |(<= since ($ :time-ms) now-ms) (keep entries/parse-log-line lines)))
  (def parsed @[])
  (when-let [chunk (read-lines path (state :offset) (state :file-id) false)]
    (cond
      first-read
      (when-let [rotated (read-lines (string path ".old") nil nil true)
                 _ (not= (rotated :file-id) (chunk :file-id))]
        (array/concat parsed (parse (rotated :lines))))
      (and (state :file-id) (not= (chunk :file-id) (state :file-id)))
      (when-let [rest (read-lines (string path ".old") (state :offset) (state :file-id) true)]
        (array/concat parsed (parse (rest :lines)))))
    (array/concat parsed (parse (chunk :lines)))
    (put state :offset (chunk :next-offset))
    (put state :file-id (chunk :file-id)))
  (def previous (state :notice))
  (def kept (filter |(>= ($ :time-ms) since) (classify/sort-stable |($ :time-ms) [;(state :entries) ;parsed])))
  (put state :entries (if (> (length kept) max-window-entries) (array/slice kept (- (length kept) max-window-entries)) kept))
  (put state :notice (select (filter |(not (dismissed? $ (state :horizons))) (derive (state :entries) now-ms))))
  (not (and (= (get previous :key) (get-in state [:notice :key]))
            (= (get previous :time-ms) (get-in state [:notice :time-ms]))
            (= (get previous :text) (get-in state [:notice :text])))))
