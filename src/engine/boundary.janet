# Turn boundaries: work a cell asks for that runs once the cells of a
# model turn have finished, never between a call and its result (pa-core
# session_engine/turn_boundary).
#
# A compaction a cell requests is scheduled: the request's instructions win,
# a request without any keeps what was already scheduled. The engine takes
# it after the step's cells, before its next model request; an aborted turn
# drops what it scheduled.

(import ../compaction :as compaction)

(defn schedule-compaction
  "Schedule a compaction for the next boundary of session `s`."
  [s instructions]
  (def current (s :pending-compaction))
  (put s :pending-compaction {:instructions (or instructions (get current :instructions))}))

(defn take-compaction
  "The scheduled compaction ({:instructions}), consumed; nil when none."
  [s]
  (def p (s :pending-compaction))
  (put s :pending-compaction nil)
  p)

(defn context-usage
  ```The estimated context use of session `s` on `model` (its images sized as
  that model's provider sizes them): {:tokens :context-window :percent}.```
  [s model]
  (def window (model :context))
  (def tokens (compaction/estimate-tokens (s :messages) (s :system)
                                          :request {:api (model :api) :max-in-context (s :images-max-in-context)}))
  {:tokens tokens :context-window window :percent (* 100 (/ tokens window))})
