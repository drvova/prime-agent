# A host written as the url crate (2.5) writes one: idna 1.1's
# `domain_to_ascii_from_cow` with the URL deny list, hyphens allowed and DNS
# lengths not checked (UTS #46 ToASCII, nontransitional, with CheckBidi and
# CheckJoiners), failing at its first error. A label is mapped (UTS #46's
# mapping, then NFC), checked (a leading combining mark, ZWNJ and ZWJ in
# their contexts, the bidi rule when the name holds right-to-left text,
# forbidden ASCII), and written in punycode when it is not ASCII; a label
# already in punycode (`xn--`) must decode to text the mapping keeps as it
# is. ./unicode_idna holds the Unicode data.

(import ./unicode_idna :as ud)

# The ASCII the URL deny list refuses: the controls, space and DEL, and
# `%#/:<>?@[\]^|`. (Uppercase ASCII, also on the list, is lowercased.)
(def- denied
  (tabseq [c :in (array/concat (range 0 0x21) @[0x7F] (string/bytes "%#/:<>?@[\\]^|"))] c true))

(defn- mapped
  "The code points `cps` mapped by UTS #46 and put in NFC: `map_normalize`,
  or with `validate` `normalize_validate` (an ignored code point is U+FFFD
  there). A disallowed code point is U+FFFD."
  [cps &opt validate]
  (def m @[])
  (each c cps
    (def v (ud/mapping c))
    (cond (nil? v) (array/push m c)
          (= v :disallowed) (array/push m 0xFFFD)
          (= v :ignored) (when validate (array/push m 0xFFFD))
          (array/concat m v)))
  # Decompose, Hangul syllables by their formula.
  (def d @[])
  (each c m
    (if (<= 0xAC00 c 0xD7A3)
      (let [s (- c 0xAC00) t (% s 28)]
        (array/push d (+ 0x1100 (div s 588)) (+ 0x1161 (div (% s 588) 28)))
        (unless (zero? t) (array/push d (+ 0x11A7 t))))
      (if-let [x (ud/decomposition c)] (array/concat d x) (array/push d c))))
  # Put each run of combining marks in canonical order.
  (loop [i :range [1 (length d)]]
    (def c (d i))
    (def cc (ud/combining-class c))
    (var j i)
    (while (and (pos? cc) (> j 0) (> (ud/combining-class (d (dec j))) cc))
      (put d j (d (dec j)))
      (-- j))
    (put d j c))
  # Compose each mark not blocked from its starter.
  (def out @[])
  (var starter nil)
  (var last-cc 0)
  (each c d
    (def cc (ud/combining-class c))
    (def s (when starter (out starter)))
    (def composite
      (when (and s (or (zero? last-cc) (< last-cc cc)))
        (cond
          (and (<= 0x1100 s 0x1112) (<= 0x1161 c 0x1175)) (+ 0xAC00 (* 28 (+ (* 21 (- s 0x1100)) (- c 0x1161))))
          (and (<= 0xAC00 s 0xD7A3) (zero? (% (- s 0xAC00) 28)) (<= 0x11A8 c 0x11C2)) (+ s (- c 0x11A7))
          (ud/composite s c))))
    (if composite
      (put out starter composite)
      (do
        (when (zero? cc) (set starter (length out)))
        (set last-cc cc)
        (array/push out c))))
  out)

(defn to-ascii
  "The host `domain` (bytes, percent-decoded) as the url crate writes it, nil when idna refuses it."
  [domain]
  (def labels @[])
  (def out @[])
  (prompt :refused
    (defn refuse [] (return :refused nil))
    (defn ascii? [cps] (all |(< $ 0x80) cps))
    (defn decoded
      # The label the punycode `digits` spell, which UTS #46 must keep as it is.
      [digits]
      (def cps (or (let [input digits]
                     # What the digits spell, as idna's decoder reads them (its
                     # basic code points lowercased), nil when nothing.
                     (def dash (find-index |(= $ 0x2D) (reverse input)))
                     (def at (when dash (- (length input) dash 1)))
                     (def out (map |(if (<= 0x41 $ 0x5A) (+ $ 0x20) $) (if at (array/slice input 0 at) @[])))
                     (def digits (if (and at (pos? at)) (array/slice input (inc at)) input))
                     (def u32 0xFFFFFFFF)
                     (var i 0) (var n 128) (var bias 72) (var k 0)
                     (prompt :bad
                       (while (< k (length digits))
                         (def prev i)
                         (var w 1)
                         (var base 36)
                         (var going true)
                         (while going
                           (when (>= k (length digits)) (return :bad nil))
                           (def c (digits k))
                           (++ k)
                           (def d (cond (<= 0x30 c 0x39) (- c 22) (<= 0x41 c 0x5A) (- c 0x41) (<= 0x61 c 0x7A) (- c 0x61)
                                        (return :bad nil)))
                           (when (> (* d w) u32) (return :bad nil))
                           (+= i (* d w))
                           (when (> i u32) (return :bad nil))
                           (def t (cond (<= base bias) 1 (>= base (+ bias 26)) 26 (- base bias)))
                           (if (< d t)
                             (set going false)
                             (do (set w (* w (- 36 t)))
                               (when (> w u32) (return :bad nil))
                               (+= base 36))))
                         (def len (inc (length out)))
                         (var delta (if (zero? prev) (div (- i prev) 700) (div (- i prev) 2)))
                         (+= delta (div delta len))
                         (var kk 0)
                         (while (> delta 455) (set delta (div delta 35)) (+= kk 36))
                         (set bias (+ kk (div (* 36 delta) (+ delta 38))))
                         (+= n (div i len))
                         (when (or (> n 0x10FFFF) (<= 0xD800 n 0xDFFF)) (return :bad nil))
                         (set i (% i len))
                         (array/insert out i n)
                         (++ i))
                       out))
                   (refuse)))
      (def norm (mapped cps true))
      (each c norm (when (or (= c 0xFFFD) (= c 0x2E) (denied c)) (refuse)))
      (loop [i :range [0 (min (length norm) (length cps))]] (unless (= (norm i) (cps i)) (refuse)))
      norm)
    (defn check [cps first-mark]
      (when (and first-mark (not (empty? cps)) (ud/mark? (cps 0))) (refuse))
      (eachp [i c] cps
        (when (<= 0x200C c 0x200D)
          (when (zero? i) (refuse))
          (unless (ud/virama? (cps (dec i)))
            (when (= c 0x200D) (refuse))
            (defn joins? [step types]
              (var j (+ i step))
              (var found nil)
              (while (and (nil? found) (<= 0 j) (< j (length cps)))
                (def jt (ud/joining-type (cps j)))
                (cond (index-of jt types) (set found true) (= jt 5) (+= j step) (set found false)))
              found)
            (unless (and (joins? -1 [2 3]) (joins? 1 [2 4])) (refuse)))))
      (when (and (not (ascii? cps)) (> (length cps) 1000)) (refuse)))
    (each raw (string/split "." domain)
      (def pos (find-index |(>= $ 0x80) raw))
      (def ascii (if pos (string/slice raw 0 (max 0 (dec pos))) raw))
      (def lower (map |(cond (<= 0x41 $ 0x5A) (+ $ 0x20) (denied $) (refuse) $) ascii))
      (cond
        (empty? raw) (do (array/push labels @[]) (array/push out ""))
        (and (nil? pos) (>= (length raw) 4) (= 0x58 (band (raw 0) 0xDF)) (= 0x4E (band (raw 1) 0xDF))
             (= (raw 2) 0x2D) (= (raw 3) 0x2D))
        (do
          (when (or (= (last raw) 0x2D) (> (- (length raw) 4) 2000)) (refuse))
          (def cps (decoded (array/slice (string/bytes raw) 4)))
          (check cps true)
          (array/push labels cps)
          (array/push out (string/ascii-lower raw)))
        (nil? pos) (do (array/push labels lower) (array/push out (string/from-bytes ;lower)))
        (let [rest (or (let [s (string/slice raw (length ascii))]
                         # Its code points, nil when it is not UTF-8.
                         (var out @[])
                         (var i 0)
                         (def n (length s))
                         (while (and out (< i n))
                           (def b (s i))
                           (def [len lo min] (cond (< b 0x80) [1 b 0]
                                                   (<= 0xC2 b 0xDF) [2 (band b 0x1F) 0x80]
                                                   (<= 0xE0 b 0xEF) [3 (band b 0x0F) 0x800]
                                                   (<= 0xF0 b 0xF4) [4 (band b 0x07) 0x10000]
                                                   [0 0 0]))
                           (var v lo)
                           (var ok (and (pos? len) (<= (+ i len) n)))
                           (when ok
                             (for k 1 len
                               (def c (s (+ i k)))
                               (if (= 0x80 (band c 0xC0)) (set v (bor (blshift v 6) (band c 0x3F))) (set ok false))))
                           (if (and ok (>= v min) (<= v 0x10FFFF) (not (<= 0xD800 v 0xDFFF)))
                             (do (array/push out v) (+= i len))
                             (set out nil)))
                         out)
                       (refuse))
              all (array/concat lower (mapped rest))]
          (each c all (when (or (= c 0xFFFD) (denied c)) (refuse)))
          (var first-mark (empty? ascii))
          (var start 0)
          (loop [i :range-to [0 (length all)] :when (or (= i (length all)) (= (all i) 0x2E))]
            (var piece (array/slice all start i))
            (when (and (>= (length piece) 4) (= [0x78 0x6E 0x2D 0x2D] (tuple ;(array/slice piece 0 4))))
              (def digits (array/slice piece 4))
              (when (or (not (ascii? digits)) (= (last piece) 0x2D) (> (length digits) 2000)) (refuse))
              (set piece (decoded digits))
              (set first-mark true))
            (check piece first-mark)
            (array/push labels piece)
            (array/push out (if (ascii? piece)
                              (string/from-bytes ;piece)
                              (let [cps piece]
                                # The punycode of the label.
                                (def out (buffer ;(map string/from-bytes (filter |(< $ 0x80) cps))))
                                (def basic (length out))
                                (when (pos? basic) (buffer/push out "-"))
                                (defn digit [d] (if (< d 26) (+ d 97) (+ d 22)))
                                (var n 128) (var delta 0) (var bias 72) (var h basic)
                                (while (< h (length cps))
                                  (def m (min ;(filter |(>= $ n) cps)))
                                  (+= delta (* (- m n) (inc h)))
                                  (set n m)
                                  (each c cps
                                    (when (< c n) (++ delta))
                                    (when (= c n)
                                      (var q delta)
                                      (var k 36)
                                      (var going true)
                                      (while going
                                        (def t (cond (<= k bias) 1 (>= k (+ bias 26)) 26 (- k bias)))
                                        (if (< q t)
                                          (set going false)
                                          (do (buffer/push-byte out (digit (+ t (% (- q t) (- 36 t)))))
                                              (set q (div (- q t) (- 36 t)))
                                              (+= k 36))))
                                      (buffer/push-byte out (digit q))
                                      (var d (if (= h basic) (div delta 700) (div delta 2)))
                                      (+= d (div d (inc h)))
                                      (var kk 0)
                                      (while (> d 455) (set d (div d 35)) (+= kk 36))
                                      (set bias (+ kk (div (* 36 d) (+ d 38))))
                                      (set delta 0)
                                      (++ h)))
                                  (++ delta)
                                  (++ n))
                                (string "xn--" out))))
            (set first-mark true)
            (set start (inc i))))))
    # The bidi rule, for a name that holds right-to-left text.
    (def rtl-text
      (some (fn [l] (some |(and (>= $ 0x590)
                                (not (or (<= 0x900 $ 0xFB1C) (<= 0x1F000 $ 0x3FFFF) (<= 0xFF00 $ 0x107FF) (<= 0x11000 $ 0x1E7FF)))
                                (index-of (ud/bidi-class $) [1 13 5]))
                          l))
            labels))
    (when rtl-text
      (each l labels
        (unless (empty? l)
          (def first-bc (ud/bidi-class (l 0)))
          (unless (index-of first-bc [0 1 13]) (refuse))
          (def ltr (zero? first-bc))
          (var end (length l))
          (while (and (> end 1) (= 17 (ud/bidi-class (l (dec end))))) (-- end))
          (when (> end 1)
            (def last-bc (ud/bidi-class (l (dec end))))
            (unless (index-of last-bc (if ltr [0 2] [1 13 2 5])) (refuse))
            (var numerals nil)
            (loop [c :in (array/slice l 1 (dec end))]
              (def bc (ud/bidi-class c))
              (unless (index-of bc (if ltr [0 2 3 6 4 10 18 17] [1 13 5 2 3 6 4 10 18 17])) (refuse))
              (unless ltr
                (cond (nil? numerals) (set numerals (case bc 2 :european 5 :arabic nil))
                      (and (= numerals :european) (= bc 5)) (refuse)
                      (and (= numerals :arabic) (= bc 2)) (refuse))))
            (when (or (and (= numerals :european) (= last-bc 5)) (and (= numerals :arabic) (= last-bc 2)))
              (refuse))))))
    (string/join out ".")))
