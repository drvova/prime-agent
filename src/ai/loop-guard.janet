# Stream loop guard: a model stuck repeating itself mid-generation streams
# until its output limit, and no idle watch fires on a lively stream. The
# guard reads what one stream emits and, on a loop, says so; the stream that
# runs it (turn/stream) then cuts the request and raises a repetition_loop
# failure.
#
# A detector runs over each of the stream's thinking and text: an exact-cycle
# check over the stream's tail and, at the semantic level, near-duplicate and
# stalled paragraph checks. Adapted from Nodecode's loop-guard.lisp (MIT), a
# port of oh-my-pi's thinking-loop guard (MIT); the thresholds are theirs,
# measured in UTF-8 bytes. Hex-literal cycles count as data like digits, and
# the paragraph checks drop list items, table rows and data lines, which
# repeat one skeleton by design. The level follows the model family unless
# the request names one: off for Claude, whose summarized thinking restates
# status lines while hidden work runs; semantic for the Gemini, DeepSeek and
# Grok families, which drift into paraphrased loops; exact for the rest.

(def- tail-window "Bytes of the stream's tail the exact-cycle check scans." 4096)
(def- max-unit "The longest exact cycle considered, in bytes." 1024)
(def- check-stride "New bytes between exact scans (the scan is linear in the window)." 128)
(def- short-unit "A cycle this short or shorter needs four repeats; a longer one, three." 60)
(def- short-repeated "What a short one-line cycle must cover to count as a loop." 180)
(def- long-repeated
  "What a long cycle, one spanning a line break, or one without letters must cover."
  1024)
(def- segment-cap "A paragraph with no blank line is cut here, so a wall of text still segments." 700)
(def- segment-floor "Normalized bytes below which a paragraph is too short to judge." 60)
(def- segment-window "Recent paragraphs a new one is compared against." 16)
(def- segment-warmup "Paragraphs judged before either paragraph check may fire." 8)
(def- segment-cluster "Near-duplicates (the new paragraph among them) that make a loop." 4)
(def- novelty-window "Recent paragraphs whose pooled words are the novelty baseline." 8)
(def- stall-run "Recycling paragraphs in a row, none naming anything new, that make a loop." 8)

(defn default-level
  "The level a model is guarded at when the request names none: :off, :exact or :semantic."
  [model-id]
  (def id (string/ascii-lower model-id))
  (cond
    (string/find "claude" id) :off
    (some |(string/find $ id) ["gemini" "deepseek" "grok"]) :semantic
    :exact))

(def- anchor-peg
  ```A concrete reference the model reasons about: a code span, a file name or
  dotted member, a path of three parts or more, a snake, camel or Pascal
  identifier. A paragraph naming a new one is progress.```
  (peg/compile
    ~{:w (+ (range "az" "AZ" "09") "_" (range "\x80\xff"))
      :code (* "`" (some (if-not "`" 1)) "`")
      :file (* (at-least 2 :w) "." (range "az" "AZ") (between 0 4 :w) (not :w))
      :path (* (some (+ :w "-")) (at-least 2 (* "/" (some (+ :w "-")))))
      :snake (cmt (<- (some :w)) ,|(when (string/find "_" $ 1) (when (< (string/find "_" $ 1) (dec (length $))) $)))
      :camel (* (some (range "az")) (range "AZ") (any :w) (not :w))
      :pascal (* (range "AZ") (some (range "az")) (range "AZ") (any :w) (not :w))
      :main (any (+ (<- :code) (<- :file) (<- :path) :snake (<- :camel) (<- :pascal) (some :w) 1))}))

(defn- list-item?
  "A `-`, `*` or `+` bullet, or a `1.` / `1)` number, then a space or tab."
  [body]
  (truthy? (peg/match ~(* (+ (set "-*+") (* (some (range "09")) (set ".)"))) (set " \t")) body)))

(defn- structured-line?
  ```A line the paragraph checks drop, because it repeats one skeleton with
  different content by design: code (a fence, an indented line that is not a
  list item, a line ending in a block, statement or markup delimiter), a
  markdown heading or a whole-line bold title, a list item or table row, or a
  data line (fewer than half of its tokens are digit-free words).```
  [line]
  (def body (string/triml line " \t"))
  (def indented (or (string/has-prefix? "  " line) (string/has-prefix? "\t" line)))
  (def trimmed (string/trimr body " \t"))
  (def last-char (last (string/trimr line " \t")))
  (def code (or (string/has-prefix? "```" body)
                (and indented (not (list-item? body)))
                (and last-char (truthy? (index-of last-char (string/bytes "{}[](;,>"))))))
  (def heading (truthy? (peg/match ~(* (between 1 6 "#") (set " \t")) body)))
  (def title (and (>= (length trimmed) 5) (string/has-prefix? "**" trimmed) (string/has-suffix? "**" trimmed)))
  (def tokens (peg/match ~(any (+ (<- (some (if-not (set " \t\r\n\f\v") 1))) 1)) body))
  (def words (count |(not (peg/find '(range "09") $)) tokens))
  (def data (and (>= (length tokens) 4) (< (* 2 words) (length tokens))))
  (or code heading title (list-item? body) (string/has-prefix? "|" body) data))

(defn- remember [window item limit]
  (array/push window item)
  (when (> (length window) limit) (array/remove window 0)))

(defn- char-boundary
  "The largest index at or below `i` that starts a UTF-8 character of `s`."
  [s i]
  (var cut i)
  (while (and (< cut (length s)) (= 0x80 (band (s cut) 0xc0))) (-- cut))
  cut)

(defn- exact-cycle
  ```The exact cycle the detector's tail ends in, in words, or nil. A Z-array
  over the tail reversed holds every suffix period in one linear pass: z[i]
  is how far the end agrees with itself shifted by i, so a unit of length i
  repeats 1 + z[i] / i times.```
  [d]
  (def tail (d :tail))
  (def text (if (> (length tail) tail-window) (string/slice tail (- (length tail) tail-window)) tail))
  (def n (length text))
  (when (>= n short-repeated)
    (def last-i (dec n))
    (def top (min max-unit (div n 3)))
    (def z (array/new-filled (inc top) 0))
    (var left 0)
    (var right 0)
    (for i 1 (inc top)
      (var zi (if (<= i right) (min (- (+ right 1) i) (z (- i left))) 0))
      (while (and (< (+ i zi) n) (= (text (- last-i zi)) (text (- last-i i zi)))) (++ zi))
      (put z i zi)
      (when (> (+ i zi) (+ right 1))
        (set left i)
        (set right (+ i zi -1))))
    (var hit nil)
    (var len 2)
    (while (and (nil? hit) (<= len top))
      (def repeats (+ 1 (div (z len) len)))
      (when (>= repeats (if (<= len short-unit) 4 3))
        (def unit (string/slice text (- n len)))
        # A unit of digits, hex and separators only is data (a hex dump, a table), not a loop.
        (unless (all |(or (<= 48 $ 57) (<= 97 $ 102) (<= 65 $ 70) (index-of $ (string/bytes " \t\n\r\f\vxX,;:.")))
                     unit)
          (def worded (some |(or (>= $ 128) (<= 65 $ 90) (<= 97 $ 122)) unit))
          (def floor (if (and worded (<= len short-unit) (not (string/find "\n" unit)))
                       short-repeated long-repeated))
          (when (>= (* len repeats) floor)
            (set hit (string/format "repeated a %d-byte passage %d times in a row" len repeats)))))
      (++ len))
    hit))

(defn- take-paragraph
  ```The next whole paragraph out of the pending text: what precedes a blank
  line, or the first segment-cap bytes of a wall of text. The break search
  resumes where it left off, so pending text is scanned once per byte.```
  [d]
  (def bytes (d :pending))
  (def n (length bytes))
  (var index (d :scan-from))
  (var resume n)
  (var found nil)
  (while (and (nil? found) (< index n))
    (if (not= (bytes index) 10)
      (++ index)
      (do
        (var cursor (inc index))
        (var last-newline nil)
        (while (and (< cursor n) (index-of (bytes cursor) [32 9 10 13 12 11]))
          (when (= (bytes cursor) 10) (set last-newline cursor))
          (++ cursor))
        (cond
          last-newline
          (do (set found (string/slice bytes 0 index))
              (put d :pending (buffer/slice bytes (inc last-newline)))
              (put d :scan-from 0))
          (= cursor n) (do (set resume index) (set index n))
          (set index cursor)))))
  (cond
    found found
    (do
      (put d :scan-from resume)
      (when (> (length (d :pending)) segment-cap)
        (def cut (char-boundary (d :pending) segment-cap))
        (def paragraph (string/slice (d :pending) 0 cut))
        (put d :pending (buffer/slice (d :pending) cut))
        (put d :scan-from 0)
        paragraph))))

(defn- judge-segment [d raw]
  (def segment (string/join (filter |(not (structured-line? $))
                                    (map |(string/trimr $ "\r") (string/split "\n" (string/trimr raw "\n"))))
                            "\n"))
  # Lowercase words of ASCII letters and digits, digit-only words dropped.
  (def words (filter |(peg/find '(range "az") $)
                     (peg/match ~(any (+ (/ (<- (some (range "az" "AZ" "09"))) ,string/ascii-lower) 1)) segment)))
  (def normalized (string/join words " "))
  (when (>= (length normalized) segment-floor)
    (def trigrams @{})
    (if (< (length words) 3)
      (put trigrams normalized true)
      (for i 0 (- (length words) 2)
        (put trigrams (string/join (array/slice words i (+ i 3)) " ") true)))
    # Near-duplicates: the same paragraph with cosmetic drift, at a
    # word-trigram Jaccard of 4/5 or more.
    (def cluster (+ 1 (count (fn [earlier]
                               (def shared (count |(earlier $) (keys trigrams)))
                               (def union (- (+ (length trigrams) (length earlier)) shared))
                               (and (not (empty? earlier)) (>= (* 5 shared) (* 4 union))))
                             (d :trigrams))))
    (def word-set (tabseq [w :in words] w true))
    # A stall: recent wording reshuffled, nothing new named.
    (def unseen (count (fn [w] (not (some |($ w) (d :words)))) (keys word-set)))
    (def recycles (and (not (empty? (d :words))) (<= (* 5 unseen) (length word-set))))
    (def anchors (tabseq [a :in (peg/match anchor-peg segment)]
                   (string/ascii-lower (string/replace-all "`" "" a)) true))
    (def new-anchor (some (fn [a] (not (some |($ a) (d :anchors)))) (keys anchors)))
    (put d :stall (if (and recycles (not new-anchor)) (inc (d :stall)) 0))
    (remember (d :trigrams) trigrams segment-window)
    (remember (d :words) word-set novelty-window)
    (remember (d :anchors) anchors novelty-window)
    (put d :judged (inc (d :judged)))
    (when (>= (d :judged) segment-warmup)
      (cond
        (>= cluster segment-cluster)
        (string/format "wrote %d near-identical paragraphs within its last %d" cluster segment-window)
        (>= (d :stall) stall-run)
        (string/format "wrote %d paragraphs in a row that only reshuffle its recent wording" (d :stall))))))

(defn- judge-paragraph
  "Judge one paragraph in pieces of at most segment-cap bytes, so each stays comparable."
  [d text]
  (var rest text)
  (var hit nil)
  (while (and (nil? hit) (not (empty? rest)))
    (def cut (if (> (length rest) segment-cap) (char-boundary rest segment-cap) (length rest)))
    (set hit (judge-segment d (string/slice rest 0 cut)))
    (set rest (string/slice rest cut)))
  hit)

(defn- detector [semantic]
  @{:semantic semantic :tail @"" :unscanned 0 :pending @"" :scan-from 0
    :trigrams @[] :words @[] :anchors @[] :judged 0 :stall 0})

(defn- feed
  "Feed a detector the next streamed text: the loop it completes, in words, or nil."
  [d delta]
  (unless (empty? delta)
    (buffer/push (d :tail) delta)
    (when (> (length (d :tail)) (* 2 tail-window))
      (put d :tail (buffer/slice (d :tail) (- (length (d :tail)) tail-window))))
    # At a bounded cadence: a scan per token-sized delta would be quadratic.
    (put d :unscanned (+ (d :unscanned) (length delta)))
    (or (when (>= (d :unscanned) check-stride)
          (put d :unscanned 0)
          (exact-cycle d))
        (when (d :semantic)
          (buffer/push (d :pending) delta)
          (var hit nil)
          (var paragraph (take-paragraph d))
          (while (and (nil? hit) paragraph)
            (set hit (judge-paragraph d paragraph))
            (set paragraph (when (nil? hit) (take-paragraph d))))
          hit))))

(defn- finish
  ```Judge what a detector holds at the end of its stream: the exact check
  once more, whatever its cadence, and the last paragraph.```
  [d]
  (or (exact-cycle d)
      (when (and (d :semantic) (not (empty? (d :pending))))
        (def rest (string (d :pending)))
        (put d :pending @"")
        (put d :scan-from 0)
        (judge-paragraph d rest))))

(defn guard
  ```A fresh guard over one stream at `level` (:off, :exact or :semantic), or
  nil when the level watches nothing. Feed it with `observe`.```
  [level]
  (unless (= level :off)
    @{:reasoning (detector (= level :semantic)) :text (detector (= level :semantic))
      :reasoning-watched true :answering false :text-watched true :thinking-open false
      :streamed 0}))

(defn- said [whose hit] (when hit (string "the " whose " " hit)))

(defn observe
  ```Feed the guard the stream's next event ({:type :thinking|:text :delta},
  {:type :call}, or {:type :done} at the stream's end): the loop it
  completes, in words, or nil. Thinking is watched until the answer's text
  starts; text until a tool call opens (what follows is arguments).```
  [g event]
  (def delta (get event :delta ""))
  (put g :streamed (+ (g :streamed) (length delta)))
  # The first event after thinking deltas ends the thinking block.
  (def ended (when (and (g :thinking-open) (not= (event :type) :thinking))
               (put g :thinking-open false)
               (when (g :reasoning-watched) (said "thinking" (finish (g :reasoning))))))
  (or ended
      (case (event :type)
        :thinking (unless (g :answering)
                    (put g :reasoning-watched true)
                    (put g :thinking-open true)
                    (said "thinking" (feed (g :reasoning) delta)))
        :text (do (unless (empty? delta)
                    (put g :reasoning-watched false)
                    (put g :answering true))
                  (when (g :text-watched) (said "answer" (feed (g :text) delta))))
        :call (do (put g :text-watched false) nil)
        :done (or (when (g :reasoning-watched) (said "thinking" (finish (g :reasoning))))
                  (when (g :text-watched) (said "answer" (finish (g :text)))))
        nil)))
