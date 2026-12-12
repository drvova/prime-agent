# The queued-message strip above the editor (pa-tui `queued.rs`): what
# waits behind the running turn, from the session's queue view (the
# stream's `queue_update`, the snapshot's :queue: {:steering [text]
# :followUp [text]}), steers first. Each row is `⌎ Steering: text` or
# `⌎ Follow-up: text` on one line, dim; past `max-rows` the rest is counted.

(import ./width :as width)

(def max-rows "The most queued messages the strip lists; the rest are counted." 4)

(defn render
  ```The strip's lines for `queue` at `cols` (none for an empty or absent
  queue). While a message is browsed (`selected`, {:list :index}) its row is
  highlighted and kept in view, under `header` (src/tui/queue_browse.janet).```
  [queue cols &opt selected header]
  (def items [;(map |["Steering" "steering" $0 $1] (range (length (get queue :steering []))) (get queue :steering []))
              ;(map |["Follow-up" "followUp" $0 $1] (range (length (get queue :followUp []))) (get queue :followUp []))])
  (def at (when selected (find-index |(and (= ($ 1) (selected :list)) (= ($ 2) (selected :index))) items)))
  (def start (if (and at (>= at max-rows)) (- at (dec max-rows)) 0))
  (def shown (take max-rows (drop start items)))
  (def out @[])
  (when header (array/push out (width/truncate-line @[[header :accent]] cols)))
  (each [label list i text] shown
    (def on (and at (= (items at) [label list i text])))
    (array/push out (width/truncate-line @[[(if on "› " "⌎ ") (if on :accent :dim)] [(string label ": ") :dim]
                                           [(width/clean (first (string/split "\n" text))) (if on :accent-bold :dim)]]
                                         cols)))
  (def rest (- (length items) start (length shown)))
  (when (pos? rest)
    (array/push out @[[(string "  +" rest " more queued") :dim]]))
  out)
