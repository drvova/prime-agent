# DEFLATE (RFC 1951) compression in its zlib wrapper (RFC 1950): what a
# PNG's image data is stored as (./png `encode`). One final block of fixed
# Huffman codes over an LZ77 pass: a 3-byte hash finds earlier matches in
# the 32 KiB window, at most `chain` candidates tried per position, the
# longest taken greedily. ./inflate reads it back.

(def- length-base [3 4 5 6 7 8 9 10 11 13 15 17 19 23 27 31 35 43 51 59 67 83 99 115 131 163 195 227 258])
(def- length-extra [0 0 0 0 0 0 0 0 1 1 1 1 2 2 2 2 3 3 3 3 4 4 4 4 5 5 5 5 0])
(def- dist-base [1 2 3 4 5 7 9 13 17 25 33 49 65 97 129 193 257 385 513 769 1025 1537 2049 3073
                 4097 6145 8193 12289 16385 24577])
(def- dist-extra [0 0 0 0 1 1 2 2 3 3 4 4 5 5 6 6 7 7 8 8 9 9 10 10 11 11 12 12 13 13])

(def- window 32768)
(def- chain "The most earlier positions a match is looked for at." 16)

(defn- reversed [code n]
  (var r 0)
  (for i 0 n (set r (bor (blshift r 1) (band 1 (brshift code i)))))
  r)

# The fixed literal/length code (RFC 1951 3.2.6), each [bits length] with
# the bits reversed, as they go out least significant first.
(def- fixed-lit
  (seq [s :range [0 288]]
    (def [code n] (cond (< s 144) [(+ 0x30 s) 8] (< s 256) [(+ 0x190 (- s 144)) 9]
                        (< s 280) [(- s 256) 7] [(+ 0xC0 (- s 280)) 8]))
    [(reversed code n) n]))
(def- fixed-dist (seq [s :range [0 30]] (reversed s 5)))

# The length symbol's index (0..28) of each match length 3..258.
(def- length-index
  (do (def t (array/new-filled 259 0))
    (for l 3 259
      (var i 28)
      (while (> (length-base i) l) (-- i))
      (put t l i))
    t))

(defn- dist-index [d]
  (var i 29)
  (while (> (dist-base i) d) (-- i))
  i)

(defn adler32
  "The Adler-32 checksum of `bytes`."
  [bytes]
  (var a 1)
  (var b 0)
  (var n 0)
  (each byte bytes
    (+= a byte)
    (+= b a)
    (when (= (++ n) 5552) (set a (% a 65521)) (set b (% b 65521)) (set n 0)))
  (+ (* 65536 (% b 65521)) (% a 65521)))

(defn zlib
  "`bytes` compressed as a zlib stream."
  [bytes]
  (def size (length bytes))
  (def out @"\x78\x01")
  (var acc 0)
  (var nacc 0)
  (defn put-bits [v n]
    (set acc (bor acc (blshift v nacc)))
    (+= nacc n)
    (while (>= nacc 8)
      (buffer/push-byte out (band acc 255))
      (set acc (brshift acc 8))
      (-= nacc 8)))
  (defn put-sym [s] (def [c n] (fixed-lit s)) (put-bits c n))
  (put-bits 1 1)
  (put-bits 1 2)
  (def head (array/new-filled 32768 -1))
  (def prev (array/new-filled window -1))
  (defn hash-at [i] (band 0x7FFF (bxor (blshift (bytes i) 10) (blshift (bytes (+ i 1)) 5) (bytes (+ i 2)))))
  (defn insert [i]
    (when (<= (+ i 3) size)
      (def h (hash-at i))
      (put prev (band i 0x7FFF) (head h))
      (put head h i)))
  (var i 0)
  (while (< i size)
    (var best 0)
    (var best-dist 0)
    (when (<= (+ i 3) size)
      (def limit (min 258 (- size i)))
      (var cand (head (hash-at i)))
      (var tries chain)
      (while (and (>= cand 0) (> tries 0) (<= (- i cand) window) (< best limit))
        (var l 0)
        (while (and (< l limit) (= (bytes (+ cand l)) (bytes (+ i l)))) (++ l))
        (when (> l best) (set best l) (set best-dist (- i cand)))
        (def next (prev (band cand 0x7FFF)))
        (set cand (if (< next cand) next -1))
        (-- tries)))
    (if (>= best 3)
      (do
        (def li (length-index best))
        (put-sym (+ 257 li))
        (put-bits (- best (length-base li)) (length-extra li))
        (def di (dist-index best-dist))
        (put-bits (fixed-dist di) 5)
        (put-bits (- best-dist (dist-base di)) (dist-extra di))
        (for k i (+ i best) (insert k))
        (+= i best))
      (do
        (put-sym (bytes i))
        (insert i)
        (++ i))))
  (put-sym 256)
  (when (pos? nacc) (buffer/push-byte out (band acc 255)))
  (def sum (adler32 bytes))
  (each shift [16777216 65536 256 1] (buffer/push-byte out (% (div sum shift) 256)))
  out)
