# Inline images (pa-tui `inline_image/`, `terminal_image.rs`): an image a
# cell's result carries (`attach-image`) is drawn in the chat with the
# terminal's own image protocol where `terminal.showImages` is on, else as
# a placeholder row naming it.
#
#   kitty       the kitty graphics protocol (kitty, Ghostty, WezTerm, Warp):
#               a PNG is transmitted once under an id, then placed wherever
#               its rows are
#   iterm2      the iTerm2 inline image (iTerm2, mintty): re-sent whenever
#               its place on the screen changes
#   sixel       DEC sixel (Windows Terminal, foot, mlterm): the PNG decoded
#               and encoded at the terminal's cell size (`cell-size`),
#               re-sent whenever its place changes, over its half-blocks
#   half-block  every other terminal, and under a multiplexer (tmux, screen,
#               zellij own the grid and forward graphics only with explicit
#               passthrough): the PNG decoded into Unicode half-block cells
#
# `PRIME_AGENT_IMAGE_PROTOCOL` (kitty, iterm2, sixel; anything else the
# half-blocks) pins the choice. A sixel terminal whose cell size is unknown
# (no pty pixel size, no `CSI 16 t` answer) gets the half-blocks: a guessed
# size could overflow the image's rows.
#
# The chat reserves an image's rows as blank lines, each carrying a
# zero-width span whose style marks it ({:image img :cols :rows}, and :row
# past the first), which the layout collects (src/tui/layout.janet). The
# decode (src/std/png.janet, src/tui/raster.janet) runs on a thread of its
# own (`render`); the layout paints the half-block cells once they are
# there, and the run loop draws the pixel protocols after the frame's cells
# (`draw`). An image that does not decode keeps its placeholder text.

(import ../std/png :as png)
(import ./raster :as raster)

(def override-var "PRIME_AGENT_IMAGE_PROTOCOL")

(def max-rows "The most rows an image takes in the chat." 16)

(def default-cell-pixels "The cell size assumed where none is reported (VT340, Windows Terminal's sixel cell)." [10 20])

(def cell-size-query "The terminal's cell size request; its answer is `CSI 6 ; height ; width t`." "\e[16t")

(defn protocol
  ```The protocol terminal environment `env` draws images with: :kitty,
  :iterm2, :sixel or :half-block (pa-tui `select_protocol` on a Unix pty).```
  [env]
  (defn has [k] (not (nil? (get env k))))
  (def term (string/ascii-lower (get env "TERM" "")))
  (def program (string/ascii-lower (get env "TERM_PROGRAM" "")))
  (if-let [pinned (get env override-var)]
    (case (string/ascii-lower (string/trim pinned))
      "kitty" :kitty
      "iterm2" :iterm2
      "iterm" :iterm2
      "sixel" :sixel
      :half-block)
    (cond
      (or (has "TMUX") (has "STY") (has "ZELLIJ") (string/has-prefix? "screen" term) (string/has-prefix? "tmux" term))
      :half-block
      (= program "warpterminal") (if (has "WSL_DISTRO_NAME") :half-block :kitty)
      (or (has "KITTY_WINDOW_ID") (= program "kitty") (= term "xterm-kitty") (has "GHOSTTY_RESOURCES_DIR")
          (= program "ghostty") (string/find "ghostty" term) (has "WEZTERM_PANE") (= program "wezterm"))
      :kitty
      (or (has "ITERM_SESSION_ID") (= program "iterm.app") (= (string/ascii-lower (get env "LC_TERMINAL" "")) "iterm2")
          (= program "mintty"))
      :iterm2
      (or (has "WT_SESSION") (= term "foot") (string/has-prefix? "foot-" term) (has "MLTERM")
          (string/has-prefix? "mlterm" term))
      :sixel
      :half-block)))

(defn cell-size
  ```The pixel size one cell of protocol `proto`'s picture is scaled to
  (pa-tui `cell_size`), from the size the terminal reported (`reported`,
  [w h] or nil) and environment `env`; nil when sixel has none it can
  trust (the half-blocks are drawn instead).```
  [proto env reported]
  (case proto
    :half-block [0 0]
    :sixel (cond (get env "WT_SESSION") default-cell-pixels
                 reported reported
                 (get env override-var) default-cell-pixels)
    (or reported default-cell-pixels)))

(def- alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
(def- digit (tabseq [i :range [0 64]] (alphabet i) i))

(defn base64-decode
  "The bytes base64 text `data` encodes (characters outside the alphabet skipped), at most `limit` of them."
  [data &opt limit]
  (def limit (or limit math/inf))
  (def b @"")
  (var acc 0)
  (var bits 0)
  (var i 0)
  (while (and (< i (length data)) (< (length b) limit))
    (when-let [v (digit (data i))]
      (set acc (band 0xFFFFFF (bor (blshift acc 6) v)))
      (+= bits 6)
      (when (>= bits 8)
        (-= bits 8)
        (buffer/push-byte b (band 0xFF (brshift acc bits)))))
    (++ i))
  b)

(defn dimensions
  ```An image's [width height] in pixels from its header (PNG, GIF, JPEG),
  read from the start of its base64 `data`; nil when the header does not
  say.```
  [data]
  # The header: the first 64 KiB the base64 text encodes.
  (def b (base64-decode data 65536))
  (defn be16 [i] (+ (* 256 (b i)) (b (inc i))))
  (defn be32 [i] (+ (* 65536 (be16 i)) (be16 (+ i 2))))
  (cond
    (and (>= (length b) 24) (= (string/slice b 1 4) "PNG") (= (string/slice b 12 16) "IHDR"))
    [(be32 16) (be32 20)]
    (and (>= (length b) 10) (string/has-prefix? "GIF8" b))
    [(+ (b 6) (* 256 (b 7))) (+ (b 8) (* 256 (b 9)))]
    (and (>= (length b) 4) (= (b 0) 0xFF) (= (b 1) 0xD8))
    # JPEG: walk the segments to the first start-of-frame marker.
    (do
      (var i 2)
      (var found nil)
      (while (and (nil? found) (< (+ i 9) (length b)) (= (b i) 0xFF))
        (def m (b (inc i)))
        (if (and (<= 0xC0 m 0xCF) (not (index-of m [0xC4 0xC8 0xCC])))
          (set found [(be16 (+ i 7)) (be16 (+ i 5))])
          (+= i (+ 2 (be16 (+ i 2))))))
      found)))

(defn cells
  ```The [cols rows] an image of `w` x `h` pixels takes at most `max-cols`
  wide: a terminal cell taken as 8 x 16 pixels, at most `max-rows` tall.```
  [w h max-cols]
  (def cols (max 1 (min max-cols (math/ceil (/ w 8)))))
  (def rows (max 1 (math/ceil (/ (* cols h) w 2))))
  (if (> rows max-rows)
    [(max 1 (math/floor (/ (* cols max-rows) rows))) max-rows]
    [cols rows]))

(defn placeholder
  "The text naming image `img` where it is not drawn: its type and, where it is known, its size."
  [img]
  (def [pw ph] (or (when (and (img :widthPx) (img :heightPx)) [(img :widthPx) (img :heightPx)])
                   (when (not (empty? (or (img :data) ""))) (dimensions (img :data)))
                   [nil nil]))
  (string "[image " (or (img :mimeType) "?") (if pw (string " " pw "×" ph) "") "]"))

(defn lines
  ```Image `img`'s chat lines at `w` columns under protocol `proto` (nil:
  the placeholder): the reserved rows, each marked with the placement
  ({:image :cols :rows}, :row past the first). kitty, sixel and the
  half-blocks take PNG only; anything not drawn is the placeholder.```
  [img w proto]
  (def size (when (and proto (not (empty? (or (img :data) "")))
                       (or (= proto :iterm2) (= (img :mimeType) "image/png")))
              (dimensions (img :data))))
  (if (and size (pos? (size 0)) (pos? (size 1)))
    (let [[cols rows] (cells (size 0) (size 1) (max 1 w))]
      [@[["" {:image img :cols cols :rows rows}]]
       ;(seq [k :range [1 rows]] @[["" {:image img :cols cols :rows rows :row k}]])])
    [@[[(placeholder img) :dim]]]))

(defn reserved
  "The placement mark a chat line carries ({:image :cols :rows}, with :row past an image's first row), or nil."
  [line]
  (some |(when (dictionary? ($ 1)) ($ 1)) line))

(defn placement
  "The placement an image's first chat line carries ({:image :cols :rows}), or nil."
  [line]
  (when-let [p (reserved line)] (unless (p :row) p)))

(defn render
  ```Decode image `img` (base64 PNG `data`) for `cols` x `rows` cells:
  {:lines half-block-lines} plus :sixel, the picture at `cell` pixels a
  cell, when `proto` is :sixel. `mode` :256 paints the cells in the
  256-colour cube through `to-256`. An error when it does not decode.```
  [data cols rows proto cell mode to-256]
  (def img (png/decode (base64-decode data)))
  {:lines (raster/half-block-lines img cols rows mode to-256)
   :sixel (when (= proto :sixel)
            (raster/sixel (raster/resample img (* cols (cell 0)) (* rows (cell 1)))))})

(defn kitty-transmit
  "Transmit PNG `b64` under image `id` without showing it, chunked; q=2 keeps the terminal from answering."
  [id b64]
  (def out @"")
  (def n (length b64))
  (loop [i :range [0 (max 1 n) 4096]]
    (def more (if (< (+ i 4096) n) 1 0))
    (def chunk (string/slice b64 i (min n (+ i 4096))))
    (if (zero? i)
      (buffer/push out "\e_Ga=t,f=100,t=d,i=" (string id) ",q=2,m=" (string more) ";" chunk "\e\\")
      (buffer/push out "\e_Gm=" (string more) ";" chunk "\e\\")))
  (string out))

(defn kitty-place
  "Place image `id` at the cursor over `cols` x `rows` cells, the cursor kept where it is."
  [id cols rows]
  (string "\e_Ga=p,i=" id ",p=1,c=" cols ",r=" rows ",C=1,q=2\e\\"))

(defn kitty-delete "Remove image `id`'s placement, keeping its data." [id]
  (string "\e_Ga=d,d=i,i=" id ",p=1,q=2\e\\"))

(defn draw
  ```The bytes that turn the drawn placements `prev` into `next` (each
  {:row :col :image :cols :rows}) under protocol `proto`; `state` keeps the
  kitty ids already transmitted and counts what was drawn (:drawn, image ->
  true). `full` when the screen was cleared (every placement is drawn
  again). The cursor is saved and restored around it.```
  [state proto prev next full]
  (def out @"")
  (defn same [a b] (all |(= (a $) (b $)) [:row :col :image :cols :rows]))
  (unless (and (not full) (= (length prev) (length next)) (all same prev next))
    (def ids (state :ids))
    (when (= proto :kitty)
      (each p prev (when-let [id (ids (p :image))] (buffer/push out (kitty-delete id)))))
    (each p next
      (def img (p :image))
      (put (state :drawn) img true)
      (buffer/push out "\e[" (string (inc (p :row))) ";" (string (inc (p :col))) "H")
      (case proto
        :kitty (do
                 (unless (ids img)
                   (put state :next-id (inc (state :next-id)))
                   (put ids img (state :next-id))
                   (buffer/push out (kitty-transmit (ids img) (img :data))))
                 (buffer/push out (kitty-place (ids img) (p :cols) (p :rows))))
        # iTerm2's inline image over cols x rows cells at the cursor.
        :sixel (buffer/push out (p :sixel))
        :iterm2 (buffer/push out "\e]1337;File=inline=1;width=" (string (p :cols)) ";height=" (string (p :rows))
                             ";preserveAspectRatio=1:" (img :data) "\a"))))
  (if (empty? out) "" (string "\e7" out "\e8")))
