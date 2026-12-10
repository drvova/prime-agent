# Anomalies computed from classified incident events (pa_types::incident
# `anomaly.rs`): per subject, a stall (command timeouts close together), an
# error burst (warnings and errors close together), and a session's event
# gap. Only events within a window of each other form a stall or burst, so
# isolated failures days apart never merge.

(import ./classify :as classify)

(def timeout-stall-window-ms "Timeouts further apart than this never form one stall." (* 30 60 1000))
(def stall-gap-ms "A session's events this far apart are an event gap." (* 10 60 1000))
(def burst-threshold "Events that form an error burst." 3)
(def burst-window-ms "Only events within this window of each other form a burst." (* 10 60 1000))
(def burst-classes "Event classes whose repeats form an error burst." {"command-failure" true "auth" true "diagnostic" true})

(defn format-duration
  ```A span of `ms` as `3s`, `19m18s`, `1h1m` or `24h`: seconds rounded, at
  least one.```
  [ms]
  (def total (max 1 (math/floor (/ (+ ms 500) 1000))))
  (def seconds (mod total 60))
  (def minutes (mod (math/floor (/ total 60)) 60))
  (def hours (math/floor (/ total 3600)))
  (cond
    (pos? hours) (string hours "h" (if (pos? minutes) (string minutes "m") ""))
    (pos? minutes) (string minutes "m" (if (pos? seconds) (string seconds "s") ""))
    (string seconds "s")))

(defn- densest-run
  "The densest run of time-sorted `items` within `window-ms` of each other: [start count]."
  [items window-ms]
  (var best-start 0)
  (var best-count 0)
  (var start 0)
  (for end 0 (length items)
    (while (> (- ((items end) :time-ms) ((items start) :time-ms)) window-ms) (++ start))
    (def n (- end start -1))
    (when (> n best-count) (set best-count n) (set best-start start)))
  [best-start best-count])

(defn- by-subject
  "`events` grouped by subject, in first-seen order: [[subject events] ...]."
  [events]
  (def groups @{})
  (def order @[])
  (each e events
    (unless (groups (e :subject)) (array/push order (e :subject)) (put groups (e :subject) @[]))
    (array/push (groups (e :subject)) e))
  (map |[$ (groups $)] order))

(defn- anomaly [time-ms severity subject summary]
  {:time-ms time-ms :severity severity :category :anomaly :event-class "anomaly"
   :subject subject :summary summary :tokens []})

(defn compute
  "The stall, burst and event-gap anomalies of `events` (anomaly events left out), oldest first."
  [events]
  (def out @[])
  (each [subject group] (by-subject (filter |(not= ($ :category) :anomaly) events))
    (def group (classify/sort-stable |($ :time-ms) group))
    (def timeouts (filter |(= ($ :event-class) "timeout") group))
    (when (>= (length timeouts) 2)
      (def [start n] (densest-run timeouts timeout-stall-window-ms))
      (when (>= n 2)
        (def first-t ((timeouts start) :time-ms))
        (array/push out (anomaly first-t :error subject
                                 (string subject ": " n " command timeouts over "
                                         (format-duration (- ((timeouts (+ start n -1)) :time-ms) first-t)))))))
    (def burst (filter |(burst-classes ($ :event-class)) group))
    (when (>= (length burst) burst-threshold)
      (def [start n] (densest-run burst burst-window-ms))
      (when (>= n burst-threshold)
        (def cluster (array/slice burst start (+ start n)))
        (def first-t ((first cluster) :time-ms))
        (array/push out (anomaly first-t
                                 (reduce (fn [best e] (if (> (classify/severity-rank (e :severity)) (classify/severity-rank best)) (e :severity) best))
                                         :info cluster)
                                 subject
                                 (string subject ": " n " warnings/errors over "
                                         (format-duration (- ((last cluster) :time-ms) first-t)))))))
    (when (string/has-prefix? "session " subject)
      (for i 1 (length group)
        (def gap (- ((group i) :time-ms) ((group (dec i)) :time-ms)))
        (when (>= gap stall-gap-ms)
          (array/push out (anomaly ((group (dec i)) :time-ms) :warn subject
                                   (string subject ": " (format-duration gap) " event gap (no logged events)")))))))
  (classify/sort-stable |($ :time-ms) out))

(defn latest-stall-timeout
  ```Per subject, the latest timeout of its densest stall: the time a notice
  of that stall anchors its dismissal at, so the notice and the reported
  stall are one incident. {subject time-ms}.```
  [events]
  (tabseq [[subject timeouts] :in (by-subject (filter |(= ($ :event-class) "timeout") events))
           :let [sorted (classify/sort-stable |($ :time-ms) timeouts)
                 [start n] (densest-run sorted timeout-stall-window-ms)]
           :when (>= n 2)]
    subject ((sorted (+ start n -1)) :time-ms)))
