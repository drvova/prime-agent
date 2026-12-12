# The TS reference's `shortHash` (pa-ai utils_inner/hash.rs): stable short
# ids derived from longer ones, which the providers' replayed ids use.

(defn short-hash
  ```The TS reference's `shortHash` (cyrb53-style, two 32-bit lanes in base
  36): stable short ids derived from longer ones.```
  [input]
  (def mask (int/u64 0xffffffff))
  (defn mul [a b] (band (* a (int/u64 b)) mask))
  (var h1 (int/u64 0xdeadbeef))
  (var h2 (int/u64 0x41c6ce57))
  # UTF-16 code units, as JavaScript reads the string.
  (def units @[])
  (each cp (let [m (peg/match ~(any (+ (/ (capture (* (range "\xC0\xDF") 1)) ,|[$ 2])
                                           (/ (capture (* (range "\xE0\xEF") 2)) ,|[$ 3])
                                           (/ (capture (* (range "\xF0\xF7") 3)) ,|[$ 4])
                                           (/ (capture 1) ,|[$ 1])))
                                 input)]
                 (map (fn [[s n]]
                        (case n
                          1 (s 0)
                          2 (+ (blshift (band (s 0) 0x1f) 6) (band (s 1) 0x3f))
                          3 (+ (blshift (band (s 0) 0x0f) 12) (blshift (band (s 1) 0x3f) 6) (band (s 2) 0x3f))
                          (+ (blshift (band (s 0) 0x07) 18) (blshift (band (s 1) 0x3f) 12)
                             (blshift (band (s 2) 0x3f) 6) (band (s 3) 0x3f))))
                      m))
    (if (> cp 0xffff)
      (let [v (- cp 0x10000)] (array/push units (+ 0xd800 (brshift v 10)) (+ 0xdc00 (band v 0x3ff))))
      (array/push units cp)))
  (each ch units
    (set h1 (mul (bxor h1 (int/u64 ch)) 2654435761))
    (set h2 (mul (bxor h2 (int/u64 ch)) 1597334677)))
  (def a (bxor (mul (bxor h1 (brushift h1 16)) 2246822507) (mul (bxor h2 (brushift h2 13)) 3266489909)))
  (def b (bxor (mul (bxor h2 (brushift h2 16)) 2246822507) (mul (bxor a (brushift a 13)) 3266489909)))
  (defn radix36 [v]
    (def digits "0123456789abcdefghijklmnopqrstuvwxyz")
    (var x (int/to-number v))
    (def out @"")
    (forever
      (buffer/push-byte out (digits (% x 36)))
      (set x (math/floor (/ x 36)))
      (when (zero? x) (break)))
    (string/reverse out))
  (string (radix36 b) (radix36 a)))
