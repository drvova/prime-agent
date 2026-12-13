# The queued-message strip above the editor (pa-tui `queued.rs`): what
# waits behind the running turn, from the session's queue view (the
# stream's `queue_update`, the snapshot's :queue: {:steering [text]
# :followUp [text]}), steers first. Each row is `⌎ Steering: text` or
# `⌎ Follow-up: text` on one line, dim; past `max-rows` the rest is counted.
# The first row names the key whose interrupt dispatches them at once
# (` — Esc dispatches now`).

(import ./width :as width)

(def max-rows "The most queued messages the strip lists; the rest are counted." 4)

(defn render
  ```The strip's lines for `queue` at `cols` (none for an empty or absent
  queue). While a message is browsed (`selected`, {:list :index}) its row is
  highlighted and kept in view, under `header` (src/tui/queue_browse.janet).```
  [queue cols &opt selected header dispatch-key]
  (def items [;(map |["Steering" "steering" $0 $1] (range (length (get queue :steering []))) (get queue :steering []))
              ;(map |["Follow-up" "followUp" $0 $1] (range (length (get queue :followUp []))) (get queue :followUp []))])
  (def at (when selected (find-index |(and (= ($ 1) (selected :list)) (= ($ 2) (selected :index))) items)))
  (def start (if (and at (>= at max-rows)) (- at (dec max-rows)) 0))
  (def shown (take max-rows (drop start items)))
  (def out @[])
  (when header (array/push out (width/truncate-line @[[header :accent]] cols)))
  (eachp [row [label list i text]] shown
    (def on (and at (= (items at) [label list i text])))
    (def clause (when (and dispatch-key (zero? (+ start row))) (string " — " dispatch-key " dispatches now")))
    (def preview (width/clean (first (string/split "\n" text))))
    # The clause stays whole: the preview gives way to it.
    (def room (max 1 (- cols 2 (length label) 2 (if clause (width/str-width clause) 0))))
    (array/push out (width/truncate-line @[[(if on "› " "⌎ ") (if on :accent :dim)] [(string label ": ") :dim]
                                           [(width/truncate preview room) (if on :accent-bold :dim)]
                                           ;(if clause [[clause :dim]] [])]
                                         cols)))
  (def rest (- (length items) start (length shown)))
  (when (pos? rest)
    (array/push out @[[(string "  +" rest " more queued") :dim]]))
  out)
