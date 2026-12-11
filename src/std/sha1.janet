# SHA-1 (FIPS 180-4) in pure Janet, for the one place a protocol still asks
# for it: a websocket handshake's Sec-WebSocket-Accept (RFC 6455). Words are
# int/u64 values masked to 32 bits, as in ./sha256. Meant for short inputs.

(def- mask (int/u64 0xFFFFFFFF))

(defn- rotl [x n] (band (bor (blshift x n) (brushift x (- 32 n))) mask))

(defn digest
  "The SHA-1 of a string or buffer, as its 20 raw bytes."
  [bytes]
  (def msg (buffer bytes))
  (def bit-len (* 8 (length bytes)))
  (buffer/push-byte msg 0x80)
  (while (not= 56 (% (length msg) 64)) (buffer/push-byte msg 0))
  (loop [i :down-to [7 0]]
    (buffer/push-byte msg (band 0xFF (math/floor (/ bit-len (math/pow 2 (* 8 i)))))))
  (def h (map int/u64 [0x67452301 0xEFCDAB89 0x98BADCFE 0x10325476 0xC3D2E1F0]))
  (def w (array/new 80))
  (loop [chunk :range [0 (length msg) 64]]
    (for i 0 16
      (def at (+ chunk (* 4 i)))
      (put w i (int/u64 (+ (* (msg at) 16777216) (* (msg (+ at 1)) 65536) (* (msg (+ at 2)) 256) (msg (+ at 3))))))
    (for i 16 80
      (put w i (rotl (bxor (w (- i 3)) (w (- i 8)) (w (- i 14)) (w (- i 16))) 1)))
    (var [a b c d e] h)
    (for i 0 80
      (def [f k] (cond
                   (< i 20) [(bor (band b c) (band (bxor b mask) d)) 0x5A827999]
                   (< i 40) [(bxor b c d) 0x6ED9EBA1]
                   (< i 60) [(bor (band b c) (band b d) (band c d)) 0x8F1BBCDC]
                   [(bxor b c d) 0xCA62C1D6]))
      (def t (band (+ (rotl a 5) f e (int/u64 k) (w i)) mask))
      (set e d) (set d c) (set c (rotl b 30)) (set b a) (set a t))
    (eachp [i x] [a b c d e] (put h i (band (+ (h i) x) mask))))
  (def out @"")
  (each x h
    (def n (int/to-number x))
    (each k [16777216 65536 256 1] (buffer/push-byte out (% (math/floor (/ n k)) 256))))
  (string out))
