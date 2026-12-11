# Pixels for the terminal (pa-tui `inline_image/raster.rs`, `palette.rs`,
# `encode.rs`): decoded RGBA (src/std/png.janet) resampled to a cell box
# and turned into the half-block cells every terminal paints, or into one
# sixel string. Runs off the paint path only (the run loop's image thread).
#
# An image is {:width :height :pixels}, :pixels RGBA bytes row by row.

(def- upper-half "▀")
(def- lower-half "▄")

(defn resample
  ```Image `img` resampled to exactly `w` x `h`: each target pixel averages the
  source pixels its area covers (a box filter, so a downscale never
  aliases), alpha-weighted so transparent pixels never darken their
  neighbours; an upscale repeats the nearest source pixel.```
  [img w h]
  (def w (max 1 w))
  (def h (max 1 h))
  (def {:width sw :height sh :pixels src} img)
  (defn span [t tl sl]
    (def start (min (dec sl) (div (* t sl) tl)))
    [start (min sl (max (inc start) (div (* (inc t) sl) tl)))])
  (def xs (seq [x :range [0 w]] (span x w sw)))
  (def out (buffer/new (* w h 4)))
  (for y 0 h
    (def [y0 y1] (span y h sh))
    (each [x0 x1] xs
      (var r 0) (var g 0) (var b 0) (var a 0)
      (for sy y0 y1
        (var o (* 4 (+ (* sy sw) x0)))
        (for _ x0 x1
          (def al (src (+ o 3)))
          (+= r (* al (src o))) (+= g (* al (src (+ o 1)))) (+= b (* al (src (+ o 2)))) (+= a al)
          (+= o 4)))
      (def count (* (- x1 x0) (- y1 y0)))
      (if (zero? a)
        (buffer/push-byte out 0 0 0 0)
        (buffer/push-byte out (div r a) (div g a) (div b a) (div a count)))))
  {:width w :height h :pixels out})

(defn half-block-lines
  ```Image `img`'s half-block cells over `cols` x `rows` cells: the image
  resampled to `cols` x 2*`rows` pixels, a cell's upper half block painting
  its top pixel in the foreground and its bottom pixel in the background (a
  transparent pixel shows the terminal's background). Lines of [text sgr]
  spans; `mode` :256 paints in the 256-colour cube through `to-256`.```
  [img cols rows &opt mode to-256]
  (def s (resample img cols (* 2 rows)))
  (def px (s :pixels))
  (defn color [x y layer]
    (def o (* 4 (+ (* y cols) x)))
    (when (>= (px (+ o 3)) 128)
      (if (= mode :256)
        (string layer ";5;" (to-256 (px o) (px (+ o 1)) (px (+ o 2))))
        (string layer ";2;" (px o) ";" (px (+ o 1)) ";" (px (+ o 2))))))
  (seq [row :range [0 rows]]
    (def line @[])
    (for col 0 cols
      (def top (color col (* 2 row) 38))
      (def bottom (color col (inc (* 2 row)) 48))
      (def [glyph sgr]
        (cond
          (and top bottom) [upper-half (string top ";" bottom)]
          top [upper-half top]
          bottom [lower-half (color col (inc (* 2 row)) 38)]
          [" " nil]))
      # Adjacent cells of one style share a span.
      (if (and (not (empty? line)) (= (get (last line) 1) sgr) (string/has-suffix? glyph ((last line) 0)))
        (put line (dec (length line)) [(string ((last line) 0) glyph) sgr])
        (array/push line [glyph sgr])))
    line))

# ------------------------------------------------------------------
# The sixel palette: an image of at most 256 distinct opaque colours keeps
# them exactly; a richer one is reduced by median cut over a 5-bit-a-channel
# histogram, its pixels mapped with Floyd–Steinberg error diffusion.

(def max-colors "The registers a sixel terminal holds." 256)

(defn- opaque? [px o] (>= (px (+ o 3)) 128))
(defn- key5 [r g b] (+ (* 1024 (brshift r 3)) (* 32 (brshift g 3)) (brshift b 3)))

(defn- median-cut [img]
  (def px (img :pixels))
  (def hist @{})
  (loop [o :range [0 (length px) 4] :when (opaque? px o)]
    (def k (key5 (px o) (px (+ o 1)) (px (+ o 2))))
    (unless (hist k) (put hist k @[0 0 0 0]))
    (def slot (hist k))
    (+= (slot 0) 1) (+= (slot 1) (px o)) (+= (slot 2) (px (+ o 1))) (+= (slot 3) (px (+ o 2))))
  (defn channel [k c] (band 31 (brshift k (* 5 (- 2 c)))))
  # A box: its buckets, population, widest channel and split score (the
  # widest channel's range weighted by the pixels: a populous wide box costs
  # the most colour error).
  (defn box [members]
    (var best [0 -1])
    (for c 0 3
      (var lo 31) (var hi 0)
      (each k members (def v (channel k c)) (set lo (min lo v)) (set hi (max hi v)))
      (when (> (- hi lo) (best 1)) (set best [c (- hi lo)])))
    (def pop (sum (map |((hist $) 0) members)))
    {:members members :pop pop :channel (best 0) :score (if (> (length members) 1) (* (best 1) pop) 0)})
  (def boxes @[(box (sorted (keys hist)))])
  (forever
    (when (>= (length boxes) max-colors) (break))
    (var at nil)
    (eachp [i bx] boxes (when (and (pos? (bx :score)) (or (nil? at) (> (bx :score) ((boxes at) :score)))) (set at i)))
    (unless at (break))
    (def {:members members :channel c :pop total} (boxes at))
    (def split (sort-by |[(channel $ c) $] (array ;members)))
    (array/remove boxes at)
    (var running 0)
    (var cut 1)
    (eachp [i k] split
      (+= running ((hist k) 0))
      (when (>= (* 2 running) total) (set cut (max 1 (min (inc i) (dec (length split))))) (break)))
    (array/push boxes (box (array/slice split 0 cut)) (box (array/slice split cut))))
  (distinct (sorted (seq [{:members members :pop n} :in boxes]
                      (seq [c :range [1 4]] (div (sum (map |((hist $) c) members)) (max 1 n)))))))

(defn quantize
  ```Image `img`'s sixel palette and each pixel's register: {:palette [[r g b]
  ...] :indices [register-or-nil ...]} (nil: transparent, unpainted).```
  [img]
  (def px (img :pixels))
  (def exact @{})
  (loop [o :range [0 (length px) 4] :when (opaque? px o)
         :until (> (length exact) max-colors)]
    (put exact [(px o) (px (+ o 1)) (px (+ o 2))] true))
  (if (<= (length exact) max-colors)
    (let [palette (sorted (keys exact))
          at (tabseq [[i c] :pairs palette] c i)]
      {:palette palette
       :indices (seq [o :range [0 (length px) 4]]
                  (when (opaque? px o) (at [(px o) (px (+ o 1)) (px (+ o 2))])))})
    (let [palette (median-cut img)
          w (img :width)
          cache @{}
          indices @[]]
      (defn nearest [rgb]
        (var best-d math/inf)
        (var best 0)
        (def [r g b] rgb)
        (eachp [i c] palette
          (def dr (- r (c 0)))
          (def dg (- g (c 1)))
          (def db (- b (c 2)))
          (def d (+ (* dr dr) (* dg dg) (* db db)))
          (when (< d best-d) (set best-d d) (set best i)))
        best)
      # The errors carried to this row and the next: three channels per
      # pixel, one pixel of slack on each side.
      (var current (array/new-filled (* 3 (+ w 2)) 0))
      (var next (array/new-filled (* 3 (+ w 2)) 0))
      (def v @[0 0 0])
      (loop [y :range [0 (img :height)]]
        (for x 0 w
          (def o (* 4 (+ (* y w) x)))
          (if (not (opaque? px o))
            (array/push indices nil)
            (do
              (for k 0 3 (put v k (max 0 (min 255 (+ (px (+ o k)) (current (+ (* 3 (inc x)) k)))))))
              (def slot (key5 (v 0) (v 1) (v 2)))
              (def reg (or (cache slot) (let [r (nearest v)] (put cache slot r) r)))
              (def chosen (palette reg))
              (array/push indices reg)
              (for k 0 3
                (def residual (- (v k) (chosen k)))
                # Integer division toward zero, as the Rust source's i32 arithmetic.
                (+= (current (+ (* 3 (+ x 2)) k)) (math/trunc (/ (* residual 7) 16)))
                (+= (next (+ (* 3 x) k)) (math/trunc (/ (* residual 3) 16)))
                (+= (next (+ (* 3 (inc x)) k)) (math/trunc (/ (* residual 5) 16)))
                (+= (next (+ (* 3 (+ x 2)) k)) (math/trunc (/ residual 16)))))))
        (def t current)
        (set current next)
        (set next t)
        (for i 0 (length next) (put next i 0)))
      {:palette palette :indices indices})))

(defn sixel
  ```Image `img` as one sixel DCS string at 1:1 pixel aspect in its own palette
  (`quantize`); transparent pixels are left unpainted (P2 = 1), so the
  cells beneath keep their colour. Each six-row band writes, per register
  it paints, the register's run-length coded row.```
  [img]
  (def {:width w :height h} img)
  (def {:palette palette :indices indices} (quantize img))
  (def out @"")
  (buffer/push out "\eP0;1;0q\"1;1;" (string w) ";" (string h))
  (defn percent [c] (div (+ (* c 100) 127) 255))
  (eachp [i [r g b]] palette
    (buffer/push out "#" (string i) ";2;" (string (percent r)) ";" (string (percent g)) ";" (string (percent b))))
  (loop [band :range [0 (div (+ h 5) 6)]]
    (def rows @{})
    (for bit 0 6
      (def y (+ (* band 6) bit))
      (when (< y h)
        (for x 0 w
          (when-let [reg (indices (+ (* y w) x))]
            (unless (rows reg) (put rows reg (buffer/new-filled w 0)))
            (def row (rows reg))
            (put row x (bor (row x) (blshift 1 bit)))))))
    (eachp [order reg] (sorted (keys rows))
      (when (pos? order) (buffer/push out "$"))
      (buffer/push out "#" (string reg))
      (def bits (rows reg))
      (var i 0)
      (while (< i w)
        (def v (bits i))
        (var run 1)
        (while (and (< (+ i run) w) (= (bits (+ i run)) v)) (++ run))
        (def glyph (string/from-bytes (+ 0x3f v)))
        (if (> run 3)
          (buffer/push out "!" (string run) glyph)
          (repeat run (buffer/push out glyph)))
        (+= i run)))
    (buffer/push out "-"))
  (buffer/push out "\e\\")
  (string out))
