# The frame renderer (pa-tui `frame_output.rs` over ratatui's buffer diff):
# a screen model of cells, drawn into by the layout and diffed against what
# the terminal last showed. One frame's bytes go out in one write, inside
# the synchronized-output bracket; a frame that changes nothing writes
# nothing; the cursor is re-sent only when it moved or changed visibility.
# A size change repaints everything.
#
# A cell is [text style]: the cluster's text (a wide cluster's second cell is
# "") and its SGR parameters (nil is the terminal default).

(import ./width :as width)
(import ./theme :as theme)

(def- blank [" " nil])

(defn make
  "A blank screen of `cols` x `rows` with its cursor hidden."
  [cols rows]
  @{:cols cols :rows rows
    :cells (seq [_ :range [0 rows]] (array/new-filled cols blank))
    :cursor nil})

(defn put-line
  ```Draw a line of spans at `row` from column `col` (default 0), clipped at
  the screen's edge; styles are theme roles or SGR strings. A wide cluster
  that would straddle the edge is drawn as a space. Returns the column after
  the last cell drawn.```
  [scr row line &opt col]
  (var c (or col 0))
  (def cols (scr :cols))
  (when (and (>= row 0) (< row (scr :rows)))
    (def cells ((scr :cells) row))
    (each [text style] line
      (def sgr (theme/style style))
      (each [g gw] (width/graphemes text)
        (when (>= c cols) (break))
        (cond
          (= gw 0) nil
          (and (= gw 2) (= (inc c) cols)) (do (put cells c [" " sgr]) (++ c))
          (= gw 2) (do (put cells c [g sgr]) (put cells (inc c) ["" sgr]) (+= c 2))
          (do (put cells c [g sgr]) (++ c))))))
  c)

(defn fill-row
  "Fill `row` from column `col` to the edge with spaces in `style`."
  [scr row col style]
  (when (and (>= row 0) (< row (scr :rows)))
    (def cells ((scr :cells) row))
    (def sgr (theme/style style))
    (for c (max 0 col) (scr :cols) (put cells c [" " sgr]))))

(defn row-text
  "The text of a screen row, trailing spaces cut (for tests)."
  [scr row]
  (string/trimr (string/join (map first ((scr :cells) row)))))

(defn text
  "The whole screen as text, one line per row (for tests)."
  [scr]
  (string/join (seq [r :range [0 (scr :rows)]] (row-text scr r)) "\n"))

(defn- sgr-switch [buf from to]
  (unless (= from to)
    (when from (buffer/push buf "\e[0m"))
    (when to (buffer/push buf "\e[" to "m"))))

(defn- changed-span
  "The first and last columns of row `r` that differ between the screens, widened to whole wide clusters; nil when equal."
  [prev next]
  (def n (length next))
  (var a nil)
  (var b nil)
  (for c 0 n
    (unless (= (get prev c) (next c))
      (when (nil? a) (set a c))
      (set b c)))
  (when a
    (defn continuation? [c] (or (= "" (get-in prev [c 0])) (= "" (get-in next [c 0]))))
    (while (and (> a 0) (continuation? a)) (-- a))
    (while (and (< (inc b) n) (continuation? (inc b))) (++ b))
    [a b]))

(defn diff
  ```The bytes that turn the terminal from screen `prev` (nil: unknown, so
  everything is drawn after a clear) to screen `next`, cursor included.
  Empty when nothing on screen changes.```
  [prev next]
  (def buf @"")
  (def full (or (nil? prev) (not= (prev :cols) (next :cols)) (not= (prev :rows) (next :rows))))
  (def body @"")
  (when full (buffer/push body "\e[0m\e[2J"))
  (for r 0 (next :rows)
    (def nrow ((next :cells) r))
    (def prow (if full (array/new-filled (next :cols) nil) ((prev :cells) r)))
    (when-let [[a b] (changed-span prow nrow)]
      (buffer/push body (string "\e[" (inc r) ";" (inc a) "H"))
      (var cur nil)
      (for c a (inc b)
        (def [t s] (nrow c))
        (unless (= t "")
          (sgr-switch body cur s)
          (set cur s)
          (buffer/push body t)))
      (sgr-switch body cur nil)))
  (def cursor (next :cursor))
  (def moved (or full (not= cursor (get prev :cursor))))
  (unless (empty? body)
    (buffer/push buf "\e[?2026h\e[?25l" body))
  (when (or moved (not (empty? body)))
    (if cursor
      (buffer/push buf (string "\e[" (inc (cursor 0)) ";" (inc (cursor 1)) "H\e[?25h"))
      (unless (and (not full) (empty? body) (nil? (get prev :cursor))) (buffer/push buf "\e[?25l"))))
  (unless (empty? body) (buffer/push buf "\e[?2026l"))
  (string buf))
