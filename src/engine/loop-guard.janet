# The session's side of the loop guard (pa-core session_engine/loop_guard):
# a model that re-runs the same `eval` cell round after round, where the
# stream guard (ai/loop-guard) cannot see a loop because each round is a
# fresh, short stream. The retried request after a stream the guard cut
# carries `retry/repetition-nudge` (engine/turn).
#
# After each cell: when this round's cell repeats the previous rounds' with
# identical code `repeat-call-rounds` rounds in a row, its result gains a note
# and the model decides (polling can be legitimate). When this run has
# issued the same code `stop-identical-cells` times, each returning what this
# one returned, the result says the loop was cut and the turn ends.

(def repeat-call-rounds "Rounds in a row with an identical cell at which its result carries a nudge." 3)
(def stop-identical-cells "Identical cells with identical results in one run at which the turn ends." 6)
(def guard-tag "The start of every note the guard adds to a result." "[loop guard]")

(defn produced
  "A result row's text without the guard's own notes."
  [text]
  (if-let [i (string/find (string "\n\n" guard-tag) text)] (string/slice text 0 i) text))

(defn- harness-row? [m] (truthy? (m :custom)))

(defn after-cell
  ```The guard's verdict on a cell: `messages` is the conversation before the
  cell's result row (its model message included), `call` the cell and
  `text` its result. Returns nil, or {:text with-notes :stop bool}.```
  [messages call text]
  (var rounds 0)
  (var stop-rounds false)
  (loop [m :in (reverse messages) :until stop-rounds]
    (case (m :role)
      :assistant (if (find |(= ($ :code) (call :code)) (get m :calls []))
                   (++ rounds)
                   (set stop-rounds true))
      :tool nil
      (set stop-rounds true)))
  (def current (produced text))
  (var identical 1)
  (def results @[])
  (var stop-run false)
  (loop [m :in (reverse messages) :until stop-run]
    (case (m :role)
      :tool (array/push results m)
      :assistant (do
                   (each r results
                     (when (and (find |(and (= ($ :id) (r :id)) (= ($ :code) (call :code))) (get m :calls []))
                                (= (produced (get r :text "")) current))
                       (++ identical)))
                   (array/clear results))
      (unless (harness-row? m) (set stop-run true))))
  (def stop (>= identical stop-identical-cells))
  (when (or stop (>= rounds repeat-call-rounds))
    (def notes @[text])
    (when (>= rounds repeat-call-rounds)
      (array/push notes (string guard-tag " This is round " rounds
                                " in a row calling `eval` with identical arguments. If its result is not changing, do not run it again unchanged: change the input or take a different approach.")))
    (when stop
      (array/push notes (string guard-tag " Turn stopped: this run has issued this same cell " identical
                                " times and it returned the same result every time, so the loop was cut here. Do not run it again unchanged: say what is blocking you, or take a different approach.")))
    {:text (string/join notes "\n\n") :stop stop :nudged (>= rounds repeat-call-rounds)}))
