# Inline images (pa-tui `inline_image/`, `terminal_image.rs`): an image a
# cell's result carries (`attach-image`) is drawn in the chat with the
# terminal's own image protocol where `terminal.showImages` is on and the
# terminal is known to draw one, else as a placeholder row naming it.
#
#   kitty   the kitty graphics protocol (kitty, Ghostty, WezTerm): a PNG is
#           transmitted once under an id, then placed wherever its rows are
#   iterm2  the iTerm2 inline image (iTerm2, mintty): re-sent whenever its
#           place on the screen changes
#
# A multiplexer (tmux, screen, zellij) owns the grid and forwards graphics
# only with explicit passthrough, so under one an image is a placeholder.
# `PRIME_AGENT_IMAGE_PROTOCOL` (kitty, iterm2, none) pins the choice.
#
# The chat reserves an image's rows as blank lines; the first carries a
# zero-width span whose style is the placement ({:image img :cols :rows}),
# which the layout collects (src/tui/layout.janet) and the run loop draws
# after the frame's cells (`draw`).

(def override-var "PRIME_AGENT_IMAGE_PROTOCOL")

(def max-rows "The most rows an image takes in the chat." 16)

(defn protocol
  ```The protocol terminal environment `env` draws images with: :kitty,
  :iterm2, or nil (placeholders).```
  [env]
  (defn has [k] (not (empty? (get env k ""))))
  (def term (get env "TERM" ""))
  (def program (get env "TERM_PROGRAM" ""))
  (case (get env override-var)
    "kitty" :kitty
    "iterm2" :iterm2
    "none" nil
    (cond
      (or (has "TMUX") (has "STY") (has "ZELLIJ") (string/has-prefix? "screen" term) (string/has-prefix? "tmux" term)) nil
      (or (has "KITTY_WINDOW_ID") (= term "xterm-kitty") (has "GHOSTTY_RESOURCES_DIR") (= term "xterm-ghostty")
          (has "WEZTERM_PANE")) :kitty
      (or (has "ITERM_SESSION_ID") (= (get env "LC_TERMINAL") "iTerm2") (= program "iTerm.app") (= program "mintty")) :iterm2
      nil)))

(def- alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
(def- digit (tabseq [i :range [0 64]] (alphabet i) i))

(defn decode-prefix
  "The first bytes (at most `n`) the base64 text `b64` encodes."
  [b64 n]
  (def out @"")
  (var acc 0)
  (var bits 0)
  (var i 0)
  (while (and (< i (length b64)) (< (length out) n))
    (when-let [v (digit (b64 i))]
      (set acc (band 0xFFFFFF (bor (blshift acc 6) v)))
      (+= bits 6)
      (when (>= bits 8)
        (-= bits 8)
        (buffer/push-byte out (band 0xFF (brshift acc bits)))))
    (++ i))
  out)

(defn dimensions
  ```An image's [width height] in pixels from its header (PNG, GIF, JPEG),
  read from the start of its base64 `data`; nil when the header does not
  say.```
  [data]
  (def b (decode-prefix data 65536))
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

(defn label
  "The placeholder text for image `img` ({:mimeType :data :widthPx :heightPx})."
  [img]
  (def [w h] (or (when (and (img :widthPx) (img :heightPx)) [(img :widthPx) (img :heightPx)])
                 (when (not (empty? (or (img :data) ""))) (dimensions (img :data)))
                 [nil nil]))
  (string "[image " (or (img :mimeType) "?") (if w (string " " w "×" h) "") "]"))

(defn lines
  ```Image `img`'s chat lines at `w` columns under protocol `proto` (nil:
  the placeholder): the reserved rows, the first carrying the placement.
  The kitty protocol takes PNG only; anything it cannot draw is the
  placeholder.```
  [img w proto]
  (def size (when (and proto (not (empty? (or (img :data) "")))
                       (or (= proto :iterm2) (= (img :mimeType) "image/png")))
              (dimensions (img :data))))
  (if (and size (pos? (size 0)) (pos? (size 1)))
    (let [[cols rows] (cells (size 0) (size 1) (max 1 w))]
      [@[["" {:image img :cols cols :rows rows}]] ;(seq [_ :range [1 rows]] @[])])
    [@[[(label img) :dim]]]))

(defn placement
  "The placement a chat line carries ({:image :cols :rows}), or nil."
  [line]
  (some |(when (dictionary? ($ 1)) ($ 1)) line))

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

(defn iterm2-inline
  "The iTerm2 inline image of `b64` over `cols` x `rows` cells at the cursor."
  [b64 cols rows]
  (string "\e]1337;File=inline=1;width=" cols ";height=" rows ";preserveAspectRatio=1:" b64 "\a"))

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
        :iterm2 (buffer/push out (iterm2-inline (img :data) (p :cols) (p :rows))))))
  (if (empty? out) "" (string "\e7" out "\e8")))
