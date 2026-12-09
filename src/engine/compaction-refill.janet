# Stop when compaction keeps refilling the context (pa-core
# session_engine/compaction_refill). A compaction keeps the recent tail, the
# user's own messages and the files read last; when those alone are at or
# over the threshold, the next request is due again at once and automatic
# compaction after every request summarizes almost nothing. Two readings
# catch it, each only the second time in a row: right after a compaction
# the context is still at or over its threshold, or a compaction comes due
# within `rapid-refill-requests` model requests of the one before it. Either
# stops automatic compaction for the run, and the turn ends with one
# `compaction_outcome` row saying what to do.

(def rapid-refill-requests "A compaction due again within this many requests of the previous one refilled rapidly." 3)
(def stops-at-in-a-row "Times in a row a reading must recur before automatic compaction stops." 2)
(def custom-type "The custom type of the row a stop ends the turn with." "compaction_outcome")

(def messages
  "The row's text by why compaction stopped."
  {:still-over-threshold "Auto-compaction stopped: the context was still over its compaction threshold right after compacting, twice in a row, so compacting again cannot reduce it. What a compaction keeps (the recent messages, your own messages and the files read again) does not fit. Start a new session with /new, or lower `compaction.keepRecentTokens` in settings, then continue."
   :rapid-refill (string "Auto-compaction stopped: compaction came due again within " rapid-refill-requests
                         " model requests of the previous one " stops-at-in-a-row
                         " times in a row, so the context refills faster than compaction can reduce it. Start a new session with /new, or ask for smaller reads and command output, then continue.")})

(defn make-guard "One run's guard: a run starts with a fresh one." [] @{:rapid 0 :over 0})

(defn before-compaction
  ```Called when an automatic compaction is due, with the model requests since
  the newest compaction (nil without one): :rapid-refill when this one would
  be the second rapid refill in a row and must not run.```
  [guard requests]
  (if (and requests (<= requests rapid-refill-requests))
    (do (update guard :rapid inc)
      (when (>= (guard :rapid) stops-at-in-a-row) :rapid-refill))
    (do (put guard :rapid 0) nil)))

(defn after-compaction
  ```Called after an automatic compaction, with whether the context is still
  at or over its threshold: :still-over-threshold the second time in a row.```
  [guard over]
  (if over
    (do (update guard :over inc)
      (when (>= (guard :over) stops-at-in-a-row) :still-over-threshold))
    (do (put guard :over 0) nil)))

(defn requests-since-compaction
  "Assistant messages after the newest compaction summary in `messages`, or nil without one."
  [messages]
  (when-let [at (find-index |($ :compaction) (reverse messages))]
    (count |(= ($ :role) :assistant) (slice messages (- (length messages) at)))))
