# The user's `!`/`!!` commands in the chat (pa-tui `bash_bang.rs`,
# `bash_card.rs`): `!command` runs on the session's shell with no model turn
# and its output joins the session's context (the daemon saves its
# `bashExecution` row); `!!command` runs the same way but stays out of the
# context. A bare `!` or `!!` is never sent as a prompt.
#
# The card: a `$ command` header, the last `preview-lines` rows of the
# output, and a status row (running, the exit code, cancelled, truncated),
# its border dim for `!!`. The live run (`bash_start`, its output as it
# comes in `bash_output`, `bash_end` on the
# stream) and the replayed `bashExecution` row render the same card. Ctrl+C
# (`app.clear`) stops a running command (`session.abort_bash`).

(import ./width :as width)
(import ./theme :as theme)

(def preview-lines "The output rows a card shows (the tail)." 20)
(def live-tail "Bytes of a running command's streamed output (`bash_output`) a card keeps." (* 64 1024))

(merge-into theme/roles {:bash "35" :bash-excluded "2;35"})

(defn parse-bang
  ```A submitted line read through the bash shortcut: nil when it does not
  start with `!`, :bare for a `!` or `!!` with nothing after it, else
  {:command :excluded}.```
  [text]
  (def t (string/trim text))
  (when (string/has-prefix? "!" t)
    (def excluded (string/has-prefix? "!!" t))
    (def command (string/trim (string/slice t (if excluded 2 1))))
    (if (empty? command) :bare {:command command :excluded excluded})))

(defn render
  ```A card's lines at `w` columns: `card` is {:command :excluded :running
  :output :exit-code :cancelled :truncated}.```
  [card w]
  (def edge (if (card :excluded) :bash-excluded :bash))
  (def body (string/trimr (width/clean (or (card :output) ""))))
  (def rows (if (empty? body) @[] (width/wrap-text body (max 1 (- w 2)) :text)))
  (def cut (- (length rows) preview-lines))
  (def status
    (cond
      (card :running) [["Running…" :dim]]
      (card :cancelled) [["cancelled" :warning]]
      (nil? (card :exit-code)) [["✖ failed to run" :error]]
      (= 0 (card :exit-code)) [["✓ exit 0" :success]]
      [[(string "✖ exit " (card :exit-code)) :error]]))
  @[(width/truncate-line @[[(if (card :excluded) "!! " "! ") edge] [(string "$ " (width/clean (card :command))) :md-bold]] w)
    ;(if (pos? cut) [@[["│ " edge] [(string "… " cut " earlier lines") :dim]]] [])
    ;(map |@[["│ " edge] ;$] (if (pos? cut) (array/slice rows cut) rows))
    @[["╰ " edge] ;status ;(if (card :truncated) [[" · output truncated" :dim]] [])
      ;(if (card :excluded) [[" · not in the context" :dim]] [])]])
