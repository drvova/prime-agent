# Terminal input decoding (pa-tui `keys.rs`, `enhanced_keys.rs`): the bytes a
# terminal sends become keys.
#
# A key is one of:
#   - a typed character: a string of one cluster ("a", "é", " ")
#   - a named key: a string with its modifiers first, in the order ctrl,
#     alt, shift, super ("enter", "ctrl+c", "alt+b", "ctrl+left",
#     "shift+tab", "pageup", "f2"); keybinding specs name keys the same way
#   - a paste: {:paste text}, from the bracketed-paste markers
#   - a mouse report: {:mouse :wheel-up|:wheel-down|:press|:release|:drag|:move
#     :x :y :button} (0-based cell; :button the base SGR code; :shift :alt
#     :ctrl when held)
#   - a focus report: {:focus true|false}
#   - the terminal's cell size, its answer to `CSI 16 t`: {:cell-pixels [w h]}
#
# Decoding is incremental: a sequence cut between two reads waits for the
# rest, except a lone ESC at the end of a read, which is the escape key.

(import ./width :as width)

(def paste-limit "The most bytes one paste keeps; the rest is dropped." (* 4 1024 1024))

(defn decoder "A fresh decoder." [] @{:pending @"" :paste nil})

(def- modifier-names [[4 "ctrl"] [2 "alt"] [1 "shift"] [8 "super"]])

(defn- with-mods
  "The key `base` with the xterm modifier parameter `m` (1 + shift 1, alt 2, ctrl 4, super 8)."
  [base m]
  (def bits (if m (- m 1) 0))
  (string ;(seq [[bit name] :in modifier-names :when (pos? (band bits bit))] (string name "+")) base))

(def- tilde-keys {1 "home" 2 "insert" 3 "delete" 4 "end" 5 "pageup" 6 "pagedown" 7 "home" 8 "end"
                  11 "f1" 12 "f2" 13 "f3" 14 "f4" 15 "f5" 17 "f6" 18 "f7" 19 "f8" 20 "f9" 21 "f10"
                  23 "f11" 24 "f12"})
(def- letter-keys {"A" "up" "B" "down" "C" "right" "D" "left" "H" "home" "F" "end"
                   "P" "f1" "Q" "f2" "R" "f3" "S" "f4"})

(defn- codepoint-key
  "The key a codepoint names with modifier parameter `m` (CSI u and modifyOtherKeys)."
  [cp m]
  (def base (case cp 13 "enter" 9 "tab" 27 "escape" 127 "backspace" 8 "backspace" 32 "space" nil))
  (def bits (if m (- m 1) 0))
  (cond
    base (if (and (= base "space") (zero? bits)) " " (with-mods base m))
    (and (>= cp 32) (or (zero? bits) (= bits 1)))
    (width/utf8-encode cp)
    (with-mods (string/ascii-lower (string/from-bytes cp)) m)))

(defn- ctrl-key [b]
  (case b
    0 "ctrl+space" 9 "tab" 10 "ctrl+j" 13 "enter" 27 "escape" 127 "backspace" 8 "backspace"
    28 "ctrl+\\" 29 "ctrl+]" 31 "ctrl+-"
    (string "ctrl+" (string/from-bytes (+ b 96)))))

(defn decode
  ```Feed bytes to decoder `d`; returns the keys they complete, in order.```
  [d bytes]
  (def out @[])
  (def buf (d :pending))
  (buffer/push buf bytes)
  (var i 0)
  (def n (length buf))
  (var stop false)
  (while (and (not stop) (< i n))
    (if-let [p (d :paste)]
      # Inside a bracketed paste: everything up to the end marker is text.
      (if-let [end (string/find "\e[201~" buf i)]
        (do (when (< (length p) paste-limit) (buffer/push p (string/slice buf i (min end (+ i (- paste-limit (length p)))))))
          (array/push out {:paste (string p)})
          (put d :paste nil)
          (set i (+ end 6)))
        # Keep a possible partial end marker for the next read.
        (let [keep (max i (- n 5))]
          (when (< (length p) paste-limit) (buffer/push p (string/slice buf i (min keep (+ i (- paste-limit (length p)))))))
          (set i keep)
          (set stop true)))
      (let [b (buf i)]
        (cond
          (= b 27)
          (let [nb (get buf (inc i))]
            (cond
              (nil? nb) (do (array/push out "escape") (++ i))
              (= nb 91)
              (do
                # CSI: parameters then a final byte in @-~.
                (var j (+ i 2))
                (while (and (< j n) (not (<= 0x40 (buf j) 0x7E))) (++ j))
                (if (>= j n)
                  (set stop true)
                  (let [params (string/slice buf (+ i 2) j)
                        final (string/from-bytes (buf j))]
                    (cond
                      (= params "200") (if (= final "~") (put d :paste @"") nil)
                      # An SGR mouse report: ESC [ < button ; x ; y M (press) or m (release).
                      (string/has-prefix? "<" params)
                      # The low bits carry shift (4), alt (8), ctrl (16) and motion (32).
                      (when (or (= final "M") (= final "m"))
                        (def [raw x y] (map |(or (scan-number $) 0) (string/split ";" (string/slice params 1))))
                        (def b (band raw (bnot 0x3C)))
                        (def motion (pos? (band raw 32)))
                        (def m @{:mouse (cond (= b 64) :wheel-up (= b 65) :wheel-down
                                              (and motion (= b 3)) :move motion :drag
                                              (= final "m") :release :press)
                                 :x (max 0 (dec (or x 1))) :y (max 0 (dec (or y 1))) :button b})
                        (each [bit name] [[4 :shift] [8 :alt] [16 :ctrl]]
                          (when (pos? (band raw bit)) (put m name true)))
                        (array/push out (table/to-struct m)))
                      (and (= final "t") (string/has-prefix? "6;" params))
                      (when-let [[h w] (let [n (map scan-number (string/split ";" (string/slice params 2)))]
                                         (when (and (= 2 (length n)) (all |(and $ (pos? $)) n)) n))]
                        (array/push out {:cell-pixels [w h]}))
                      (let [nums (map |(or (scan-number $) 1) (string/split ";" (if (empty? params) "1" params)))
                            k (case final
                                "~" (if (= (nums 0) 27)
                                      (codepoint-key (get nums 2 0) (get nums 1))
                                      (when-let [k (tilde-keys (nums 0))] (with-mods k (get nums 1))))
                                "u" (codepoint-key (nums 0) (get nums 1))
                                "Z" (with-mods "tab" 2)
                                # Focus reports (mode ?1004).
                                "I" {:focus true}
                                "O" {:focus false}
                                (when-let [k (letter-keys final)] (with-mods k (get nums 1))))]
                        (when k (array/push out k))))
                    (set i (inc j)))))
              (= nb 79)
              (if-let [f (get buf (+ i 2))]
                (do (when-let [k (letter-keys (string/from-bytes f))] (array/push out k)) (+= i 3))
                (set stop true))
              (= nb 27) (do (array/push out "escape") (++ i))
              # Alt with a control byte: the key's own modifiers in the
              # keymap's order ("ctrl+alt+]", "alt+enter").
              (< nb 32) (do (def ck (ctrl-key nb))
                          (array/push out (if (string/has-prefix? "ctrl+" ck)
                                            (string "ctrl+alt+" (string/slice ck 5))
                                            (string "alt+" ck)))
                          (+= i 2))
              (= nb 127) (do (array/push out "alt+backspace") (+= i 2))
              (let [[cp len] (width/utf8-at buf (inc i))]
                (if (> (+ i 1 len) n)
                  (set stop true)
                  (do (array/push out (string "alt+" (if (= cp 32) "space" (string/slice buf (inc i) (+ i 1 len)))))
                    (+= i (+ 1 len)))))))
          (or (< b 32) (= b 127)) (do (array/push out (ctrl-key b)) (++ i))
          (let [[cp len] (width/utf8-at buf i)]
            (if (and (= cp 0xFFFD) (>= b 0xC2) (> (+ i (case (band b 0xF0) 0xE0 3 0xF0 4 2)) n))
              # A sequence cut by the read: wait for the rest.
              (set stop true)
              (do
                # Combining marks join the character before them.
                (def prev (last out))
                (def s (string/slice buf i (+ i len)))
                (if (and (width/zero-width? cp) (string? prev) (= 1 (length (width/graphemes prev))))
                  (put out (dec (length out)) (string prev s))
                  (array/push out s))
                (+= i len))))))))
  (put d :pending (buffer/slice buf i))
  out)
