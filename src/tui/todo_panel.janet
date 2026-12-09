# The todo tray (pa-tui `todo_panel.rs`): the session's todo list (the
# stream's `todo_update`, the attach snapshot's `todos`) docked above the
# editor while it has items: a `Todos closed/total` header and one row per
# item with its status glyph, the item in progress lit.
#
# Folding: collapsed (the default), a list longer than `collapsed-rows`
# shows a window around the current item (the one before it, the current
# one, the ones after) and a `+N more` row; the header names the toggle key
# (`app.todos.toggle`). Expanded, every item shows up to `expanded-rows`. A
# finished list (every item closed) is one summary row.
#
# A phased list heads each phase with its own `closed/total`, its items
# indented below it. A done item is struck through and dim; a dropped one
# struck through in the error colour; both count as closed.
#
# Shrink order as the width runs out: notes drop (below `note-min-width`, or
# when they would not fit), item text truncates with an ellipsis, and below
# `item-rows-min-width` columns, or on a terminal shorter than
# `item-rows-min-height` rows, only the header remains, naming the current
# item.

(import ./width :as width)
(import ./theme :as theme)
(import ./keybindings :as kb)

(def collapsed-rows "The most item rows the collapsed tray shows." 5)
(def expanded-rows "The most item rows the expanded tray shows." 20)
(def note-min-width "Narrower than this, notes drop." 60)
(def item-rows-min-width "Narrower than this, only the header row shows." 24)
(def item-rows-min-height "On a terminal shorter than this, only the header row shows." 16)

(kb/define "app.todos.toggle" ["alt+t"] "Expand or collapse the todo list")

# The tray's struck-through tones.
(merge-into theme/roles {:todo-done "2;9" :todo-dropped "9;31" :todo-current "1"})

(defn- closed? [item] (not (index-of (item :status) ["pending" "in_progress"])))

(defn render
  ```The tray's lines for todo `items` at `w` columns on a terminal `rows`
  high (none for an empty list); `expanded` unfolds it, `toggle-key` is the
  key the header offers (nil: none).```
  [items expanded toggle-key w rows]
  (if (or (empty? (or items [])) (<= w 0))
    @[]
    (let [total (length items)
          done (count closed? items)]
      (if (= done total)
        @[(width/truncate-line @[["  " nil] ["✓ " :success] ["Todos" :success] [(string " " done "/" total) :success]
                                 [" · all done" :dim]] w)]
        (let [show-items (and (>= w item-rows-min-width) (>= rows item-rows-min-height))
              # The items grouped by phase, in first-seen order.
              groups (reduce (fn [out it]
                               (if-let [g (find |(= ($ 0) (it :phase)) out)]
                                 (array/push (g 1) it)
                                 (array/push out [(it :phase) @[it]]))
                               out)
                             @[] items)
              ordered (mapcat |($ 1) groups)
              budget (if expanded expanded-rows collapsed-rows)
              # The window: all the items when they fit, else `budget` of
              # them from one before the current item (the first in
              # progress, else the first pending), ending at the list's end
              # at most.
              focus (or (find-index |(= ($ :status) "in_progress") ordered)
                        (find-index |(= ($ :status) "pending") ordered) 0)
              start (if (<= total budget) 0 (min (max 0 (dec focus)) (- total budget)))
              end (min total (+ start budget))
              header @[["  " nil] ["Todos" :accent-bold] [(string " " done "/" total) :accent]]]
          (if (not show-items)
            (when-let [active (find |(= ($ :status) "in_progress") items)]
              (array/push header [" · " :dim] [(width/clean (active :text)) nil]))
            (when (and (> total collapsed-rows) toggle-key)
              (array/push header [(string " · " toggle-key (if expanded " collapse" " expand")) :dim])))
          (def lines @[(width/truncate-line header w)])
          (when show-items
            (def show-notes (>= w note-min-width))
            (var heading nil)
            (for i start end
              (def it (ordered i))
              (def phase (it :phase))
              (when (and phase (not= phase heading))
                (def group ((find |(= ($ 0) phase) groups) 1))
                (array/push lines (width/truncate-line @[["  " nil] [(width/clean phase) :md-bold]
                                                         [(string " " (count closed? group) "/" (length group)) :dim]]
                                                       w)))
              (set heading phase)
              (def [mark mark-role text-role]
                (case (it :status)
                  "done" ["✓" :success :todo-done]
                  "dropped" ["✕" :error :todo-dropped]
                  "in_progress" ["▸" :accent :todo-current]
                  ["○" :dim :muted]))
              (def row @[[(if phase "    " "  ") nil] [mark mark-role] [" " nil] [(width/clean (it :text)) text-role]])
              (when-let [note (and show-notes (it :note))]
                # A note shows only whole enough to read: never at the item text's expense.
                (when (<= (+ (width/line-width row) 3 (min 12 (width/str-width note))) w)
                  (array/push row [(string " · " (width/clean note)) :dim])))
              (array/push lines (width/truncate-line row w)))
            (def hidden (- total (- end start)))
            (when (pos? hidden)
              (array/push lines (width/truncate-line @[["  " nil] [(string "  +" hidden " more") :dim]] w))))
          lines)))))
