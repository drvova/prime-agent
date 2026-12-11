# DEFLATE (RFC 1951) and its zlib wrapper (RFC 1950), decompression only:
# what a PNG's image data is stored as. Bounded: an output past `max-out`
# bytes is an error, so a small payload cannot expand without end.

(def- length-base [3 4 5 6 7 8 9 10 11 13 15 17 19 23 27 31 35 43 51 59 67 83 99 115 131 163 195 227 258])
(def- length-extra [0 0 0 0 0 0 0 0 1 1 1 1 2 2 2 2 3 3 3 3 4 4 4 4 5 5 5 5 0])
(def- dist-base [1 2 3 4 5 7 9 13 17 25 33 49 65 97 129 193 257 385 513 769 1025 1537 2049 3073
                 4097 6145 8193 12289 16385 24577])
(def- dist-extra [0 0 0 0 1 1 2 2 3 3 4 4 5 5 6 6 7 7 8 8 9 9 10 10 11 11 12 12 13 13])
# The order the code-length code's lengths are stored in.
(def- clen-order [16 17 18 0 8 7 9 6 10 5 11 4 12 3 13 2 14 1 15])

(defn- huffman
  ```The decoding table of canonical code `lengths` (a length per symbol, 0
  for an unused one): [table bits], where `table` maps the next `bits`
  input bits (least significant first) to symbol * 16 + its code length,
  -1 where no code matches.```
  [lengths]
  (def bits (max 1 ;lengths))
  (def counts (array/new-filled 16 0))
  (each l lengths (when (pos? l) (++ (counts l))))
  (def next-code (array/new-filled 16 0))
  (var code 0)
  (for l 1 16
    (set code (blshift (+ code (counts (dec l))) 1))
    (put next-code l code))
  (def size (blshift 1 bits))
  (def table (array/new-filled size -1))
  (eachp [sym l] lengths
    (when (pos? l)
      (def c (next-code l))
      (put next-code l (inc c))
      # The code is read most significant bit first, the input least first.
      (var rev 0)
      (for i 0 l (set rev (bor (blshift rev 1) (band 1 (brshift c i)))))
      (var r rev)
      (while (< r size)
        (put table r (+ (* sym 16) l))
        (+= r (blshift 1 l)))))
  [table bits])

(def- fixed-lit (huffman (array/concat (array/new-filled 144 8) (array/new-filled 112 9)
                                       (array/new-filled 24 7) (array/new-filled 8 8))))
(def- fixed-dist (huffman (array/new-filled 30 5)))

(defn inflate
  ```The bytes raw DEFLATE stream `data` decompresses to, from byte `start`;
  an error past `max-out` bytes or on a malformed stream.```
  [data max-out &opt start]
  (def n (length data))
  (var pos (or start 0))
  (var bitbuf 0)
  (var bitcnt 0)
  (def out @"")
  (defn need [k]
    (while (< bitcnt k)
      # Past the end the stream reads zeros; a stream that needs them is cut short.
      (when (> pos (+ n 4)) (error "deflate stream ends early"))
      (set bitbuf (bor bitbuf (blshift (get data pos 0) bitcnt)))
      (++ pos)
      (+= bitcnt 8)))
  (defn bits [k]
    (if (zero? k) 0
      (do (need k)
        (def v (band bitbuf (dec (blshift 1 k))))
        (set bitbuf (brushift bitbuf k))
        (-= bitcnt k)
        v)))
  (defn decode [[table tbits]]
    (need tbits)
    (def e (table (band bitbuf (dec (blshift 1 tbits)))))
    (when (neg? e) (error "invalid deflate code"))
    (def l (band e 15))
    (set bitbuf (brushift bitbuf l))
    (-= bitcnt l)
    (brshift e 4))
  (var final false)
  (while (not final)
    (set final (= 1 (bits 1)))
    (def btype (bits 2))
    (cond
      (= btype 0)
      (do
        # A stored block: from the next byte boundary, LEN then its one's complement.
        (bits (band bitcnt 7))
        (def len (bits 16))
        (unless (= (bits 16) (band 0xFFFF (bnot len))) (error "invalid stored block length"))
        (when (> (+ (length out) len) max-out) (error "image data too large"))
        (var k len)
        (while (and (pos? k) (pos? bitcnt)) (buffer/push-byte out (bits 8)) (-- k))
        (when (> (+ pos k) n) (error "deflate stream ends early"))
        (buffer/push-string out (string/slice data pos (+ pos k)))
        (+= pos k))
      (= btype 3) (error "invalid deflate block type")
      (let [[lit dist]
            (if (= btype 1)
              [fixed-lit fixed-dist]
              # A dynamic block: the code lengths, themselves Huffman coded.
              (let [hlit (+ 257 (bits 5))
                    hdist (+ 1 (bits 5))
                    hclen (+ 4 (bits 4))
                    clens (array/new-filled 19 0)]
                (for i 0 hclen (put clens (clen-order i) (bits 3)))
                (def ctable (huffman clens))
                (def lens @[])
                (while (< (length lens) (+ hlit hdist))
                  (def sym (decode ctable))
                  (cond
                    (< sym 16) (array/push lens sym)
                    (= sym 16) (do (when (empty? lens) (error "invalid code length repeat"))
                                 (def prev (last lens))
                                 (repeat (+ 3 (bits 2)) (array/push lens prev)))
                    (= sym 17) (repeat (+ 3 (bits 3)) (array/push lens 0))
                    (repeat (+ 11 (bits 7)) (array/push lens 0))))
                (when (> (length lens) (+ hlit hdist)) (error "invalid code lengths"))
                [(huffman (array/slice lens 0 hlit)) (huffman (array/slice lens hlit))]))]
        (forever
          (def sym (decode lit))
          (cond
            (< sym 256) (do (buffer/push-byte out sym)
                          (when (> (length out) max-out) (error "image data too large")))
            (= sym 256) (break)
            (> sym 285) (error "invalid deflate length code")
            (let [li (- sym 257)
                  len (+ (length-base li) (bits (length-extra li)))
                  di (decode dist)
                  _ (when (> di 29) (error "invalid deflate distance code"))
                  d (+ (dist-base di) (bits (dist-extra di)))
                  from (- (length out) d)]
              (when (neg? from) (error "deflate distance too far back"))
              (when (> (+ (length out) len) max-out) (error "image data too large"))
              (for i 0 len (buffer/push-byte out (out (+ from i))))))))))
  out)

(defn zlib
  ```The bytes zlib stream `data` (RFC 1950) decompresses to, at most
  `max-out`; an error on a header that is not deflate's or names a preset
  dictionary.```
  [data max-out]
  (when (< (length data) 2) (error "zlib stream too short"))
  (def cmf (data 0))
  (def flg (data 1))
  (unless (and (= 8 (band cmf 15)) (zero? (% (+ (* 256 cmf) flg) 31)) (zero? (band flg 0x20)))
    (error "invalid zlib header"))
  (inflate data max-out 2))
