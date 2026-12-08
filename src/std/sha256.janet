# SHA-256 (FIPS 180-4) in pure Janet. Janet's bitwise operators work on
# signed 32-bit integers, so the words are kept as int/u64 values masked to
# 32 bits. Meant for short inputs (lease keys, ids): it is not fast.

(def- mask (int/u64 0xFFFFFFFF))

(def- k
  (map int/u64
       [0x428a2f98 0x71374491 0xb5c0fbcf 0xe9b5dba5 0x3956c25b 0x59f111f1 0x923f82a4 0xab1c5ed5
        0xd807aa98 0x12835b01 0x243185be 0x550c7dc3 0x72be5d74 0x80deb1fe 0x9bdc06a7 0xc19bf174
        0xe49b69c1 0xefbe4786 0x0fc19dc6 0x240ca1cc 0x2de92c6f 0x4a7484aa 0x5cb0a9dc 0x76f988da
        0x983e5152 0xa831c66d 0xb00327c8 0xbf597fc7 0xc6e00bf3 0xd5a79147 0x06ca6351 0x14292967
        0x27b70a85 0x2e1b2138 0x4d2c6dfc 0x53380d13 0x650a7354 0x766a0abb 0x81c2c92e 0x92722c85
        0xa2bfe8a1 0xa81a664b 0xc24b8b70 0xc76c51a3 0xd192e819 0xd6990624 0xf40e3585 0x106aa070
        0x19a4c116 0x1e376c08 0x2748774c 0x34b0bcb5 0x391c0cb3 0x4ed8aa4a 0x5b9cca4f 0x682e6ff3
        0x748f82ee 0x78a5636f 0x84c87814 0x8cc70208 0x90befffa 0xa4506ceb 0xbef9a3f7 0xc67178f2]))

(defn- rotr [x n] (band (bor (brshift x n) (blshift x (- 32 n))) mask))

(defn digest
  "The SHA-256 of a string or buffer, as 64 lowercase hex digits."
  [bytes]
  (def msg (buffer bytes))
  (def bit-len (* 8 (length bytes)))
  (buffer/push-byte msg 0x80)
  (while (not= 56 (% (length msg) 64)) (buffer/push-byte msg 0))
  (loop [i :down-to [7 0]]
    (buffer/push-byte msg (band 0xFF (math/floor (/ bit-len (math/pow 2 (* 8 i)))))))
  (def h (map int/u64 [0x6a09e667 0xbb67ae85 0x3c6ef372 0xa54ff53a 0x510e527f 0x9b05688c 0x1f83d9ab 0x5be0cd19]))
  (def w (array/new 64))
  (loop [chunk :range [0 (length msg) 64]]
    (array/clear w)
    (for i 0 16
      (def at (+ chunk (* 4 i)))
      (array/push w (int/u64 (+ (* 16777216 (msg at)) (* 65536 (msg (+ at 1))) (* 256 (msg (+ at 2))) (msg (+ at 3))))))
    (for i 16 64
      (def x (w (- i 15)))
      (def y (w (- i 2)))
      (def s0 (bxor (rotr x 7) (rotr x 18) (brshift x 3)))
      (def s1 (bxor (rotr y 17) (rotr y 19) (brshift y 10)))
      (array/push w (band (+ (w (- i 16)) s0 (w (- i 7)) s1) mask)))
    (var [a b c d e f g hh] h)
    (for i 0 64
      (def t1 (band (+ hh (bxor (rotr e 6) (rotr e 11) (rotr e 25))
                       (bxor (band e f) (band (bxor e mask) g)) (k i) (w i)) mask))
      (def t2 (band (+ (bxor (rotr a 2) (rotr a 13) (rotr a 22))
                       (bxor (band a b) (band a c) (band b c))) mask))
      (set hh g) (set g f) (set f e) (set e (band (+ d t1) mask))
      (set d c) (set c b) (set b a) (set a (band (+ t1 t2) mask)))
    (eachp [i v] [a b c d e f g hh]
      (put h i (band (+ (h i) v) mask))))
  (string/join (map |(string/format "%08x" (int/to-number $)) h)))
