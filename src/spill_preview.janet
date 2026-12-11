# Surprise-weighted previews (pa-core's `kernel/spill/preview.rs`): when an
# older result is thinned from a request, its preview keeps the lines that
# carry information, not the lines that happen to sit at its ends.
#
# Within the same character budget as the head/tail cut it replaces, a
# preview always ends with the output's last lines as one unbroken block (up
# to 30 shown lines, in at most half the budget, a run of one line repeated
# shown once with its `×N` count): what a command printed last, a traceback
# or a compiler's final error, is read whole and in order. Of the lines
# before that block it keeps, in priority order: the first two lines,
# error/warning/failure lines, then the lines whose tokens are rarest in this
# output (a token seen once, especially a number, path or identifier, is
# surprising; one on every line is not). Each distinct line there appears
# once, its repeats collapsed into a `×N` count. The kept lines print in
# their original order, with a `[… N lines …]` gap marker where lines were
# left out. Selection is a pure function of the text (ties break by line
# position), so a request view built from it stays a pure function of
# history and the session's noise set. Lines whose shape (`line-shape`) the
# project learned as noise (src/preview_noise.janet) are no candidates: each
# run of them folds into one `[… N noise lines …]` marker.

(def- head-lines "Lines always kept from the start, when they fit." 2)
(def- tail-block-lines "The most lines of the block the preview ends with." 30)
(def- max-line-chars "Characters of one kept line." 200)
(def- gap-chars "Characters a gap marker is budgeted at." 16)

(def- word-char '(range "az" "AZ" "09" "__"))
(def- before-word ~(+ (not (look -1 1)) (look -1 (if-not ,word-char 1))))
(def- after-word ~(not ,word-char))
(defn- words [ws] ~(+ ,;(map (fn [w] ~(* ,w ,after-word)) ws)))
(def- location
  ~(* (look -1 (if-not :s 1)) "." (some ,word-char) ":" (some :d)
      (+ (* ":" (some :d) (+ (set ": \t\n\r\f\v") -1)) (+ (set ": \t\n\r\f\v") -1))))
(def- line-start-e ~(* (not (look -1 1)) "e" (at-least 2 :s)))
(def- failure-peg
  "An error, warning or failure word, an `E  ` line, or a file location (on the lowercased line)."
  (peg/compile ~(+ (* ,before-word (+ ,(words ["errors" "error" "warning" "failures" "failure" "failed" "fail"
                                               "panicked" "panic" "exception" "traceback" "fatal" "denied"
                                               "not found" "undefined" "cannot" "unexpected"])
                                      (* "assert" (any ,word-char))))
                   ,line-start-e ,location)))
(def- severe-peg
  "The failure lines that outrank the rest: errors (on the lowercased line)."
  (peg/compile ~(+ (* ,before-word (+ ,(words ["errors" "error" "failures" "failure" "failed" "fail" "panicked" "panic"
                                               "exception" "traceback" "fatal"])
                                      (* "assert" (any ,word-char))))
                   ,line-start-e)))
(def- location-peg (peg/compile location))
(def- token-peg
  (peg/compile ~(any (+ (<- (+ (* (range "az" "AZ" "__") (any (+ ,word-char (set "./:-"))))
                               (* :d (any (+ ,word-char (set ".:-"))))))
                        1))))

(defn- found? [peg line] (truthy? (peg/find peg (string/ascii-lower line))))

(defn failure-line?
  "Whether `line` reads as an error, warning or failure line, or a file location."
  [line]
  (found? failure-peg line))

(def- shape-peg
  "Numbers and hashes as `#` (Rust's `0x[0-9a-fA-F]+|[0-9a-f]{7,}|\\d+(?:[.:]\\d+)*`)."
  (peg/compile ~(% (any (+ (/ (+ (* "0x" (some (range "09" "af" "AF"))) (at-least 7 (range "09" "af"))
                                  (* (some :d) (any (* (set ".:") (some :d)))))
                               "#")
                            (<- 1))))))

(defn line-shape
  "A line's shape: numbers and hashes as `#`, spacing collapsed, at most 80 characters."
  [line]
  (def collapsed (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\t" " " (first (peg/match shape-peg (string/trim line)))))) " "))
  (var end 0)
  (var n 0)
  (while (and (< end (length collapsed)) (< n 80))
    (++ end)
    (while (and (< end (length collapsed)) (= 0x80 (band (collapsed end) 0xC0))) (++ end))
    (++ n))
  (string/slice collapsed 0 end))

(defn- code-points
  "`text`'s characters as [byte-offset code-point] pairs."
  [text]
  (def out @[])
  (var at 0)
  (while (< at (length text))
    (def b (text at))
    (def n (cond (< b 0x80) 1 (= 0xC0 (band b 0xE0)) 2 (= 0xE0 (band b 0xF0)) 3 (= 0xF0 (band b 0xF8)) 4 1))
    (var cp (case n 1 b 2 (band b 0x1F) 3 (band b 0x0F) (band b 0x07)))
    (for k 1 n
      (set cp (bor (blshift cp 6) (band (get text (+ at k) 0) 0x3F))))
    (array/push out [at cp])
    (+= at n))
  out)

(defn- chars [text] (count |(not= 0x80 (band $ 0xC0)) text))

(defn- joins?
  "Whether code point `c` belongs to the character before it: a combining
  mark, a joiner, a variation selector, a skin tone or a tag."
  [c]
  (or (<= 0x0300 c 0x036F) (<= 0x1AB0 c 0x1AFF) (<= 0x1DC0 c 0x1DFF) (<= 0x20D0 c 0x20FF) (<= 0xFE20 c 0xFE2F)
      (= c 0x200D) (<= 0xFE00 c 0xFE0F) (<= 0x1F3FB c 0x1F3FF) (<= 0xE0020 c 0xE007F)))

(defn- clip
  "The line cut to at most `cap` characters, the cut marked with … (which counts), never between a character and what joins or marks it."
  [line cap]
  (if (<= (chars line) cap)
    line
    (let [letters (code-points line)]
      (var end (max 0 (dec cap)))
      (while (and (> end 0) (or (joins? ((letters end) 1)) (= 0x200D ((letters (dec end)) 1))))
        (-- end))
      (string (string/slice line 0 ((letters end) 0)) "…"))))

(defn lines-of
  "`text`'s lines as Rust's `str::lines` reads them: no last empty line after a final newline, \\r\\n ends a line."
  [text]
  (def parts (string/split "\n" text))
  (when (= "" (last parts)) (array/pop parts))
  (map |(if (string/has-suffix? "\r" $) (string/slice $ 0 -2) $) parts))

(defn- with-count [shown n] (if (> n 1) (string shown "  ×" n) shown))

(defn build
  ```The preview of `text` within `budget` characters, or nil when the text
  fits whole; `noise` is the session's noise set (a table of shapes) for the
  text's family.```
  [text budget &opt noise]
  (default noise {})
  (when (> (chars text) budget)
    (def all (lines-of text))
    # The block the preview ends with: the last runs of lines that fit in
    # half the budget, each shown line with its newline.
    (def half (div budget 2))
    (def tail-cap (min (inc max-line-chars) (max 0 (dec half))))
    (def tail @[])
    (var tail-chars 0)
    (var start (length all))
    (label done
      (while (and (> start 0) (< (length tail) tail-block-lines))
        (def line (all (dec start)))
        (var run 0)
        (while (and (< run start) (= line (all (- start run 1)))) (++ run))
        (def shown (with-count (clip line tail-cap) run))
        (def cost (inc (chars shown)))
        (when (> (+ tail-chars cost) half) (return done))
        (+= tail-chars cost)
        (array/push tail shown)
        (-= start run)))
    (reverse! tail)
    (def lines (array/slice all 0 start))
    (def budget (- budget tail-chars))
    # Distinct lines: each kept once, at its first position, with its count.
    (def first-at @{})
    (def counts (array/new-filled (length lines) 0))
    (eachp [at line] lines
      (unless (first-at line) (put first-at line at))
      (update counts (first-at line) inc))
    (def firsts (filter |(pos? (counts $)) (range (length lines))))
    (def noisy (map |(and (not (empty? noise)) (not (failure-line? $)) (truthy? (noise (line-shape $)))) lines))
    # Token rarity over the whole output (each line counted once per token).
    (def token-lines @{})
    (each at firsts
      (each t (distinct (peg/match token-peg (lines at))) (update token-lines t |(inc (or $ 0)))))
    (defn rank [at]
      (def line (lines at))
      (cond
        (< at head-lines) [0 0 at]
        (found? failure-peg line)
        (let [located (found? location-peg line)]
          [1 (cond (or (found? severe-peg line) (and located (found? severe-peg (lines (dec at))))) 0
                   located 1
                   2)
           at])
        (let [tokens (peg/match token-peg line)]
          (if (empty? tokens)
            [2 0 at]
            (let [score (/ (sum (map (fn [t]
                                       (/ (if (or (peg/find (quote (set "/.:")) t) (<= 48 (t 0) 57)) 2 1)
                                          (get token-lines t 1)))
                                     tokens))
                           (math/sqrt (length tokens)))]
              [2 (- (math/round (* score 1000))) at])))))
    (def candidates (sort (map rank (filter |(not (noisy $)) firsts))))
    (defn shown [at] (with-count (clip (lines at) (inc max-line-chars)) (counts at)))
    # Greedy by rank under an estimate (each kept line plus one marker), then
    # drop the lowest-ranked kept lines until the rendered text fits.
    (def keep @{})
    (def chosen @[])
    (var used gap-chars)
    (each [_ _ at] candidates
      (def cost (+ (chars (shown at)) 1 gap-chars))
      (unless (> (+ used cost) budget)
        (+= used cost)
        (put keep at true)
        (array/push chosen at)))
    (defn render []
      # Each run of left-out lines, and each of noise lines, is one marker.
      (def out @[])
      (var gap 0)
      (var gap-noise false)
      (defn marker []
        (when (pos? gap)
          (array/push out (string "[… " gap (if gap-noise " noise" "") " line" (if (= 1 gap) "" "s") " …]"))
          (set gap 0)))
      (each at firsts
        (cond
          (keep at) (do (marker) (array/push out (shown at)))
          (do (unless (= gap-noise (noisy at)) (marker))
            (set gap-noise (noisy at))
            (+= gap (counts at)))))
      (marker)
      (string/join out "\n"))
    (var text (render))
    (while (and (> (chars text) budget) (not (empty? chosen)))
      (put keep (array/pop chosen) nil)
      (set text (render)))
    (string text (if (empty? text) "" "\n") (string/join tail "\n"))))
