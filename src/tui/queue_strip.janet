# The queued-message strip above the editor (pa-tui `queued.rs`): what
# waits behind the running turn, from the session's queue view (the
# stream's `queue_update`, the snapshot's :queue: {:steering [text]
# :followUp [text]}), steers first. Each row is `⌎ Steering: text` or
# `⌎ Follow-up: text` on one line, dim; past `max-rows` the rest is counted.

(import ./width :as width)

(def max-rows "The most queued messages the strip lists; the rest are counted." 4)

(defn render
  "The strip's lines for `queue` at `cols` (none for an empty or absent queue)."
  [queue cols]
  (def items [;(map |["Steering" $] (get queue :steering [])) ;(map |["Follow-up" $] (get queue :followUp []))])
  (def shown (take max-rows items))
  (def out (seq [[label text] :in shown]
             (width/truncate-line @[["⌎ " :dim] [(string label ": ") :dim]
                                    [(width/clean (first (string/split "\n" text))) :dim]]
                                  cols)))
  (when (> (length items) max-rows)
    (array/push out @[[(string "  +" (- (length items) max-rows) " more queued") :dim]]))
  out)
