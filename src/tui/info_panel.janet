# The read-only info panel (pa-tui `info_panel.rs`, `info_commands.rs`
# `render_client_text`): the client's info displays (`/session`, `/list`)
# open as a scrollable document over the editor instead of flooding the
# chat. Its content is rows of [text role] spans, each source row wrapped
# at the width less a one-column margin on each side.
#
# Keys: Up/Down scroll a row, PageUp/PageDown a window, Home/End go to the
# ends; Esc, Left (app.modal.back), the clear key and Ctrl+C close it, and
# every other key is the panel's (a read-only view). The frame: a rule, the
# title, a blank, the window, `  (k/N)` when it does not show every row,
# and the key hint.
#
#   (screens/open app "info" {:title "Sessions" :rows [[["text" :dim] ...] ...]})

(import ./width :as width)
(import ./keybindings :as kb)
(import ./screens :as screens)

(defn layout
  "Content rows `rows` laid out at `w` columns: each wrapped at w-2 behind a one-column margin."
  [rows w]
  (def inner (max 1 (- w 2)))
  (seq [row :in rows
        line :in (width/wrap-line row inner)]
    @[[" " nil] ;line]))

(defn frame
  ```The panel's lines at `w` x `h` for content `laid` (laid-out rows),
  `title` (or nil) and the window's first row `wanted` (clamped so the
  window never rides past the end): [lines visible scroll].```
  [app laid title wanted w h]
  # The rule, the title, the blank under it and the key hint.
  (def fixed (if title 4 3))
  (def total (length laid))
  (def visible (max 1 (- h fixed (if (> total (max 1 (- h fixed))) 1 0))))
  (def scroll (max 0 (min wanted (- total visible))))
  (def end (min total (+ scroll visible)))
  (def out @[@[[(string/repeat "─" (max 1 w)) :border]]])
  (when title (array/push out (width/truncate-line @[["  " nil] [title :accent]] w)))
  (array/push out @[])
  (array/concat out (array/slice laid scroll end))
  (when (zero? total) (array/push out @[["  Nothing to show" :muted]]))
  (when (or (< end total) (pos? scroll))
    (array/push out @[[(string "  (" (inc scroll) "/" total ")") :muted]]))
  (def km (app :keymap))
  (def scroll-keys (string/join (keep |(kb/hint km $) ["tui.select.up" "tui.select.down"]) "/"))
  (array/push out (screens/footer app w [;(if (empty? scroll-keys) [] [(string scroll-keys " scroll")])
                                         ["close" "tui.select.cancel"]]))
  [(if (> (length out) h) (array/slice out 0 h) out) visible scroll])

(defn scroll-key
  ```The panel's scroll after key `k` from `scroll` over `total` rows with a
  window of `visible`: a number, :close, or nil when the key is inert.```
  [km k scroll total visible]
  (def most (max 0 (- total (max 1 visible))))
  (defn to [n] (max 0 (min most n)))
  (cond
    (or (= k "ctrl+c") (kb/bound? km "tui.select.cancel" k) (kb/bound? km "app.modal.back" k)
        (kb/bound? km "app.clear" k)) :close
    (kb/bound? km "tui.select.up" k) (to (dec scroll))
    (kb/bound? km "tui.select.down" k) (to (inc scroll))
    (kb/bound? km "tui.select.pageUp" k) (to (- scroll (max 1 visible)))
    (kb/bound? km "tui.select.pageDown" k) (to (+ scroll (max 1 visible)))
    (kb/bound? km "tui.select.top" k) 0
    (kb/bound? km "tui.select.bottom" k) most))

(screens/register "info"
  (fn [app spec]
    @{:title (spec :title) :rows (spec :rows) :scroll 0 :visible 1 :laid nil :laid-w nil
      :render (fn info-render [self app w h]
                (unless (= w (self :laid-w))
                  (put self :laid (layout (self :rows) w))
                  (put self :laid-w w))
                (def [lines visible scroll] (frame app (self :laid) (self :title) (self :scroll) w h))
                (put self :visible visible)
                (put self :scroll scroll)
                lines)
      :key (fn info-key [self app k]
             (def r (scroll-key (app :keymap) k (self :scroll) (length (or (self :laid) [])) (self :visible)))
             (cond (= r :close) :close
                   (number? r) (do (put self :scroll r) nil)
                   nil))}))
