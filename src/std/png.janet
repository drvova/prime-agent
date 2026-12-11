# PNG decoding and encoding (ISO/IEC 15948). `decode`: a PNG's bytes to
# straight RGBA pixels, 8 bits a channel. Every colour type and bit depth, the palette's and the
# colour key's transparency (tRNS), and Adam7 interlacing. Chunk CRCs are
# not checked. Bounded as pa-tui's decoder is: a side past `max-side` or
# pixels past `max-bytes` of RGBA are refused before anything is inflated.
# `encode`: RGBA pixels to an 8-bit RGBA PNG, each row filtered by the
# filter whose output's bytes, read as signed, sum smallest in magnitude
# (the specification's suggested heuristic), compressed by ./deflate.

(import ./inflate :as inflate)
(import ./deflate :as deflate)
(import ../log :as log)

(def max-side "The longest side decoded." 16384)
(def max-bytes "The most RGBA bytes a decode builds." (* 64 1024 1024))

(def- signature "\x89PNG\r\n\x1a\n")
(def- channels {0 1 2 3 3 1 4 2 6 4})
# Adam7's passes: [x0 y0 dx dy].
(def- adam7 [[0 0 8 8] [4 0 8 8] [0 4 4 8] [2 0 4 4] [0 2 2 4] [1 0 2 2] [0 1 1 2]])

(defn- be32 [b i] (+ (* 16777216 (b i)) (* 65536 (b (+ i 1))) (* 256 (b (+ i 2))) (b (+ i 3))))

(defn decode
  ```PNG `bytes` as {:width :height :pixels}, :pixels a buffer of RGBA bytes
  row by row; an error naming what is wrong for anything else.```
  [bytes]
  (unless (and (>= (length bytes) 8) (= (string/slice bytes 0 8) signature)) (error "not a PNG image"))
  (var i 8)
  (var header nil)
  (var palette nil)
  (var trns nil)
  (def idat @"")
  (while (<= (+ i 12) (length bytes))
    (def len (be32 bytes i))
    (def kind (string/slice bytes (+ i 4) (+ i 8)))
    (def body-at (+ i 8))
    (when (> (+ body-at len 4) (length bytes)) (error "PNG chunk runs past the end"))
    (def body (string/slice bytes body-at (+ body-at len)))
    (case kind
      "IHDR" (set header {:width (be32 body 0) :height (be32 body 4) :depth (body 8) :type (body 9)
                          :interlace (body 12)})
      "PLTE" (set palette body)
      "tRNS" (set trns body)
      "IDAT" (buffer/push-string idat body))
    (set i (+ body-at len 4))
    (when (= kind "IEND") (break)))
  (unless header (error "PNG without a header"))
  (def {:width w :height h :depth depth :type ctype :interlace interlace} header)
  (def nch (channels ctype))
  (unless (and nch (index-of depth [1 2 4 8 16])) (error "unsupported PNG colour type or depth"))
  (when (or (zero? w) (zero? h) (> w max-side) (> h max-side) (> (* w h 4) max-bytes))
    (error (string "image too large to decode (" w "×" h ")")))
  (when (and (= ctype 3) (nil? palette)) (error "PNG palette missing"))
  (def bits-pp (* nch depth))
  # The filter's byte distance: one pixel, at least one byte.
  (def bpp (max 1 (div bits-pp 8)))
  (defn row-bytes [pw] (div (+ (* pw bits-pp) 7) 8))
  (def raw (inflate/zlib idat (* (+ h 7) (+ 1 (row-bytes w)) 2)))
  (def out (buffer/new-filled (* w h 4) 0))
  (def maxv (dec (blshift 1 depth)))
  # A sample of an unfiltered row: sample `s` (channel index over the row).
  (defn sample [row s]
    (case depth
      8 (row s)
      16 (row (* 2 s))
      (let [bit (* s depth)]
        (band maxv (brshift (row (div bit 8)) (- 8 depth (% bit 8)))))))
  (defn full-sample [row s]
    # Gray at depths under 8 scales to 0..255; RGB and palette indexes stay.
    (case depth 8 (row s) 16 (row (* 2 s)) (sample row s)))
  (def key (when (and trns (index-of ctype [0 2]))
             (seq [c :range [0 (if (= ctype 0) 1 3)]] (+ (* 256 (trns (* 2 c))) (trns (inc (* 2 c)))))))
  (defn raw-sample [row s] (if (= depth 16) (+ (* 256 (row (* 2 s))) (row (inc (* 2 s)))) (sample row s)))
  (defn put-pixel [row x at]
    (def s (* x nch))
    (def o (* at 4))
    (case ctype
      0 (let [g (if (< depth 8) (div (* 255 (sample row s)) maxv) (full-sample row s))]
          (put out o g) (put out (+ o 1) g) (put out (+ o 2) g)
          (put out (+ o 3) (if (and key (= (raw-sample row s) (key 0))) 0 255)))
      2 (do (for c 0 3 (put out (+ o c) (full-sample row (+ s c))))
          (put out (+ o 3) (if (and key (all |(= (raw-sample row (+ s $)) (key $)) [0 1 2])) 0 255)))
      3 (let [p (sample row s)]
          (when (>= (* 3 p) (length palette)) (error "PNG palette index out of range"))
          (for c 0 3 (put out (+ o c) (palette (+ (* 3 p) c))))
          (put out (+ o 3) (if (and trns (< p (length trns))) (trns p) 255)))
      4 (let [g (full-sample row s)]
          (put out o g) (put out (+ o 1) g) (put out (+ o 2) g) (put out (+ o 3) (full-sample row (inc s))))
      6 (for c 0 4 (put out (+ o c) (full-sample row (+ s c))))))
  (var at 0)
  # Unfilter one (sub)image of pw x ph pixels from `raw` at `at`, handing each row to `place`.
  (defn image [pw ph place]
    (def rb (row-bytes pw))
    (var prev (buffer/new-filled rb 0))
    (for y 0 ph
      (when (> (+ at 1 rb) (length raw)) (error "PNG image data ends early"))
      (def f (raw at))
      (def row (buffer/slice raw (inc at) (+ at 1 rb)))
      (+= at (inc rb))
      (case f
        0 nil
        1 (for k bpp rb (put row k (band 255 (+ (row k) (row (- k bpp))))))
        2 (for k 0 rb (put row k (band 255 (+ (row k) (prev k)))))
        3 (for k 0 rb (put row k (band 255 (+ (row k) (div (+ (if (>= k bpp) (row (- k bpp)) 0) (prev k)) 2)))))
        4 (for k 0 rb
            (def a (if (>= k bpp) (row (- k bpp)) 0))
            (def b (prev k))
            (def c (if (>= k bpp) (prev (- k bpp)) 0))
            (def p (- (+ a b) c))
            (def pa (math/abs (- p a)))
            (def pb (math/abs (- p b)))
            (def pc (math/abs (- p c)))
            (put row k (band 255 (+ (row k) (cond (and (<= pa pb) (<= pa pc)) a (<= pb pc) b c)))))
        (error (string "invalid PNG filter type " f)))
      (place row y)
      (set prev row)))
  (if (zero? interlace)
    (image w h (fn [row y] (for x 0 w (put-pixel row x (+ (* y w) x)))))
    (each [x0 y0 dx dy] adam7
      (def pw (div (+ (- w x0) (dec dx)) dx))
      (def ph (div (+ (- h y0) (dec dy)) dy))
      (when (and (pos? pw) (pos? ph))
        (image pw ph (fn [row y] (for x 0 pw (put-pixel row x (+ (* (+ y0 (* y dy)) w) x0 (* x dx)))))))))
  {:width w :height h :pixels out})

(defn- push-be32 [buf n]
  (each shift [16777216 65536 256 1] (buffer/push-byte buf (% (div n shift) 256))))

(defn- push-chunk [out kind body]
  (push-be32 out (length body))
  (def typed (buffer kind body))
  (buffer/push-string out typed)
  (push-be32 out (log/crc32 typed)))

(defn encode
  "RGBA `pixels` (row by row, 4 bytes a pixel) of `width` x `height` as PNG bytes."
  [width height pixels]
  (def rb (* 4 width))
  (assert (= (length pixels) (* rb height)) "pixel data does not match the size")
  (def raw (buffer/new (* height (inc rb))))
  (def rows (seq [f :range [0 5]] (buffer/new-filled rb 0)))
  (for y 0 height
    (def at (* y rb))
    (def up (- at rb))
    (def top (pos? y))
    (def [none sub upper average paeth] rows)
    (for k 0 rb
      (def x (pixels (+ at k)))
      (def a (if (>= k 4) (pixels (+ at k -4)) 0))
      (def b (if top (pixels (+ up k)) 0))
      (def c (if (and top (>= k 4)) (pixels (+ up k -4)) 0))
      (def p (- (+ a b) c))
      (def pa (math/abs (- p a)))
      (def pb (math/abs (- p b)))
      (def pc (math/abs (- p c)))
      (put none k x)
      (put sub k (band 255 (- x a)))
      (put upper k (band 255 (- x b)))
      (put average k (band 255 (- x (brshift (+ a b) 1))))
      (put paeth k (band 255 (- x (cond (and (<= pa pb) (<= pa pc)) a (<= pb pc) b c)))))
    (var best 0)
    (var best-sum math/inf)
    (for f 0 5
      (var sum 0)
      (each v (rows f) (+= sum (if (< v 128) v (- 256 v))))
      (when (< sum best-sum) (set best f) (set best-sum sum)))
    (buffer/push-byte raw best)
    (buffer/push-string raw (rows best)))
  (def out (buffer signature))
  (def header @"")
  (push-be32 header width)
  (push-be32 header height)
  (buffer/push-byte header 8 6 0 0 0)
  (push-chunk out "IHDR" header)
  (push-chunk out "IDAT" (deflate/zlib raw))
  (push-chunk out "IEND" "")
  out)
