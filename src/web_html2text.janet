# HTML laid out as a terminal browser shows it: the `html2text` format of
# `web-read` and `web-crawl` (spider_transformations' html2text with its
# plain decorator, as pa-core's web_read/shape.rs calls it: one line as
# wide as the page, so nothing is wrapped).
#
# Blocks (paragraphs, headings, lists, quotes) are set apart by an empty
# line, a div by a line break; words are separated by one space where the
# source had whitespace, and run together where it had none. A link reads
# `[text][n]` with its target listed as `[n]: href` at the end; `em` is
# `*x*`, `strong` `**x**`, `code` `` `x` ``, an image with alt text and a
# source `[alt]`, a heading `# `, a quote `> `, a list item `* ` or `N. `.
# The head, scripts, styles and `hr` are left out. A table is drawn as
# spider draws it: each column as wide as its estimated text (its share of
# the line when the line is narrower), its cells' words wrapped there, the
# cells joined by `│` and the rows ruled by `─` lines joined `┬`, `┴` and
# `┼` at the columns; a table too narrow for its columns lists each row's
# cells one under the other, set apart by `/` lines.

(import ./web_read :as wr)

(def- superscripts ["⁰" "¹" "²" "³" "⁴" "⁵" "⁶" "⁷" "⁸" "⁹"])
(def- ignored ["head" "title" "link" "meta" "hr" "script" "style" "noscript" "template"])

(defn- renderer [width] @{:lines @[] :line @"" :word @"" :at-block-end false :pre 0 :width width})

(defn- char-starts
  "The byte offsets at which `s`'s UTF-8 characters start, and its length last."
  [s]
  (array/push (seq [i :range [0 (length s)] :when (not= 0x80 (band (s i) 0xC0))] i) (length s)))

(defn- width-of [s] (dec (length (char-starts s))))

(defn- flush-word [r]
  (def word (string (r :word)))
  (buffer/clear (r :word))
  (def width (r :width))
  (unless (empty? word)
    (when (and (pos? width) (not (empty? (r :line)))
               (> (+ (width-of (r :line)) 1 (width-of word)) width))
      (array/push (r :lines) (string (r :line)))
      (buffer/clear (r :line)))
    (unless (empty? (r :line)) (buffer/push (r :line) " "))
    (def starts (char-starts word))
    (var at 0)
    (while (and (pos? width) (> (- (length starts) 1 at) width))
      (array/push (r :lines) (string/slice word (starts at) (starts (+ at width))))
      (+= at width))
    (buffer/push (r :line) (string/slice word (starts at)))))

(defn- new-line [r]
  (flush-word r)
  (unless (empty? (r :line))
    (array/push (r :lines) (string (r :line)))
    (buffer/clear (r :line))))

(defn- start-block [r]
  (new-line r)
  (when (some |(not (empty? $)) (r :lines)) (array/push (r :lines) ""))
  (put r :at-block-end false))

(defn- add-text [r text]
  (unless (and (zero? (r :pre)) (r :at-block-end) (all |(index-of $ [32 9 10 13 12]) text))
    (when (r :at-block-end) (start-block r))
    (if (pos? (r :pre))
      (do (flush-word r)
        (each c text
          (if (= c 10)
            (do (array/push (r :lines) (string (r :line))) (buffer/clear (r :line)))
            (buffer/push-byte (r :line) c))))
      (each c text
        (if (index-of c [32 9 10 13 12]) (flush-word r) (buffer/push-byte (r :word) c))))))

(defn- lines-of
  "What `r` holds once its last line is ended."
  [r]
  (new-line r)
  (r :lines))

(defn- append-prefixed
  "End `r`'s line and add `sub`'s lines, the first after `first-prefix`, the rest after `rest-prefix`."
  [r sub first-prefix rest-prefix]
  (new-line r)
  (eachp [i line] (lines-of sub)
    (array/push (r :lines) (string (if (zero? i) first-prefix rest-prefix) line))))

(defn- empty-node?
  "Whether `node` renders nothing: whitespace or elements of nothing but that."
  [node]
  (if (string? node)
    (= "" (string/trim node))
    (and (not (index-of (node :tag) ["img" "br"])) (all empty-node? (node :children)))))

(defn- colspan [cell] (max 1 (or (scan-number (or (get-in cell [:attrs "colspan"]) "")) 1)))

(defn- table-rows
  "`table`'s rows, each its `td` and `th` cells, outside the tables nested in it."
  [table]
  (def rows @[])
  (defn rows-of [n]
    (each c (n :children)
      (when (table? c)
        (cond
          (= (c :tag) "tr")
          (array/push rows (seq [cell :in (c :children) :when (and (table? cell) (index-of (cell :tag) ["td" "th"]))]
                             cell))
          (not= (c :tag) "table") (rows-of c)))))
  (rows-of table)
  rows)

(defn- column-sizes
  "Each column's [size min-width] in `rows` (`table-rows`'), a cell's own
  (`estimate`'s) shared out among the columns it spans."
  [rows estimate]
  (def sizes (seq [_ :range [0 (max 0 ;(map |(sum (map colspan $)) rows))]] @[0 0]))
  (each cells rows
    (var col 0)
    (each cell cells
      (def span (colspan cell))
      (def [size min-width] (estimate cell))
      (for i col (min (length sizes) (+ col span))
        (put (sizes i) 0 (max ((sizes i) 0) (div size span)))
        (put (sizes i) 1 (max ((sizes i) 1) (div min-width span))))
      (+= col span)))
  sizes)

(defn- ol-start [node] (or (scan-number (or (get-in node [:attrs "start"]) "")) 1))

(defn- ol-prefix-width
  "The width of an ordered list's item numbers, `N. ` padded to the widest."
  [start items]
  (max (length (string start ". ")) (length (string (+ start items -1) ". "))))

(defn- estimate
  ```spider's size estimate of `node`: [size min-width], the length of its
  text on one line (whitespace runs counted as one) and its longest
  unbreakable part, at most 3 for text.```
  [node]
  (defn add [parts] [(sum (map first parts)) (max 0 ;(map last parts))])
  (defn beside [[s m] prefix] [(+ s prefix) (+ m prefix)])
  (if (string? node)
    (let [t (wr/decode-entities node)
          words (filter |(not (empty? $)) (peg/match ~(any (+ (some (set " \t\r\n\f")) (<- (some (if-not (set " \t\r\n\f") 1))))) t))
          len (+ (sum (map width-of words)) (max 0 (dec (length words)))
                 (if (and (not (empty? t)) (index-of (t 0) [32 9 10 13 12])) 1 0))]
      [len (min len 3)])
    (let [tag (node :tag) kids |(add (map estimate (node :children)))]
      (cond
        (index-of tag ignored) [0 0]
        (index-of tag ["h1" "h2" "h3" "h4"]) (beside (kids) (inc (scan-number (string/slice tag 1))))
        (index-of tag ["blockquote" "ul" "dd"]) (beside (kids) 2)
        (= tag "ol") (beside (kids) (ol-prefix-width (ol-start node)
                                                     (count |(and (table? $) (= ($ :tag) "li")) (node :children))))
        (and (= tag "a") (get-in node [:attrs "href"])) (add [(kids) [5 5]])
        (= tag "br") [1 1]
        (= tag "img") (let [alt (or (get-in node [:attrs "alt"]) "") len (+ 2 (width-of alt))] [len (min len 3)])
        (= tag "table") (let [sizes (column-sizes (table-rows node) estimate)]
                          [(sum (map first sizes)) (+ (sum (map last sizes)) (max 0 (dec (length sizes))))])
        (kids)))))

(defn- border-string
  "A border line of `width` `─`, joined `┴` at `above`'s columns, `┬` at `below`'s and `┼` at both."
  [width above below]
  (string/join (seq [x :range [0 width]]
                 (case [(truthy? (index-of x above)) (truthy? (index-of x below))]
                   [true true] "┼" [true false] "┴" [false true] "┬" "─"))))

(defn render
  ```The `html2text` text of `root` (./web_read's `parse-html` tree) laid out
  `width` wide (spider takes the page's HTML length): every line ended by a
  newline, the links' targets listed last.```
  [root width]
  (def links @[])
  (var walk nil)
  (defn children [r node] (each c (node :children) (walk r c)))
  (defn sub-render [node width]
    (def sub (renderer (max 0 width)))
    (children sub node)
    sub)
  (set walk
       (fn [r node]
         (if (string? node)
           (add-text r (wr/decode-entities node))
           (let [tag (node :tag) attr |(get-in node [:attrs $])]
             (cond
               (index-of tag ignored) nil
               (index-of tag ["h1" "h2" "h3" "h4"])
               (let [sub (sub-render node (- (r :width) (inc (scan-number (string/slice tag 1))))) prefix (string (string/repeat "#" (scan-number (string/slice tag 1))) " ")]
                 (start-block r)
                 (append-prefixed r sub prefix prefix)
                 (put r :at-block-end true))
               (= tag "blockquote")
               (unless (empty-node? node)
                 (def sub (sub-render node (- (r :width) 2)))
                 (start-block r)
                 (append-prefixed r sub "> " "> ")
                 (put r :at-block-end true))
               (index-of tag ["p" "li"])
               (unless (and (= tag "p") (empty-node? node))
                 (start-block r) (children r node) (put r :at-block-end true))
               (index-of tag ["ul" "ol"])
               (unless (empty-node? node)
                 (start-block r)
                 (def items (filter |(and (table? $) (= ($ :tag) "li")) (node :children)))
                 (def start (if (= tag "ol") (ol-start node) 1))
                 (def width (if (= tag "ol") (ol-prefix-width start (length items)) 2))
                 (eachp [i li] (if (= tag "ol") items (filter table? (node :children)))
                   (def sub (renderer (max 0 (- (r :width) width))))
                   (walk sub li)
                   (def head (if (= tag "ol") (string (+ start i) ". ") "* "))
                   (append-prefixed r sub (string head (string/repeat " " (- width (length head))))
                                    (string/repeat " " width))))
               (= tag "dl")
               (do (start-block r)
                 (each c (filter table? (node :children))
                   (case (c :tag)
                     "dt" (do (new-line r) (add-text r "*") (children r c) (add-text r "*"))
                     "dd" (append-prefixed r (sub-render c (- (r :width) 2)) "  " "  "))))
               (= tag "div") (unless (empty-node? node) (new-line r) (children r node) (new-line r))
               (= tag "pre") (do (new-line r) (put r :pre (inc (r :pre))) (children r node) (new-line r)
                               (put r :pre (dec (r :pre))))
               (= tag "br") (if (and (empty? (r :line)) (empty? (r :word)))
                              (array/push (r :lines) "")
                              (new-line r))
               (= tag "table")
               (let [rows (table-rows node)
                     sizes (column-sizes rows estimate)
                     width (r :width)
                     total (sum (map first sizes))
                     vertical (or (zero? width) (> (+ (sum (map last sizes)) (max 0 (dec (length sizes)))) width))
                     widths (cond
                              vertical (map (fn [_] width) sizes)
                              (pos? total) (map (fn [[size min-width]]
                                                  (if (zero? size) 0 (min size (max (div (* size width) total) min-width))))
                                                sizes)
                              (map last sizes))]
                 (unless vertical
                   (while (> (+ (sum widths) (max 0 (dec (length widths)))) width)
                     (var widest nil)
                     (eachp [i w] widths
                       (when (or (nil? widest)
                                 (> [(max 0 (- w ((sizes i) 1))) w] [(max 0 (- (widths widest) ((sizes widest) 1))) (widths widest)]))
                         (set widest i)))
                     (when (zero? (widths widest)) (break))
                     (put widths widest (dec (widths widest)))))
                 (def table-width (if vertical width (+ (sum widths) (max 0 (dec (count pos? widths))))))
                 (unless (zero? table-width)
                   (start-block r)
                   (def out @[])
                   (var border-at (length out))
                   (var above @[])
                   (var below @[])
                   (array/push out [table-width])
                   (each cells rows
                     (var col 0)
                     (def subs @[])
                     (each cell cells
                       (def span (colspan cell))
                       (def w (cond
                                (>= col (length widths)) 0
                                vertical (widths col)
                                (sum (array/slice widths col (min (length widths) (+ col span))))))
                       (when (pos? w)
                         (def cw (if vertical w (+ w span -1)))
                         (array/push subs [cw (lines-of (sub-render cell cw))]))
                       (+= col span))
                     (if vertical
                       (do (eachp [i [_ lines]] subs
                             (when (pos? i) (array/push out (string/repeat "/" width)))
                             (array/concat out lines))
                         (array/push out [width]))
                       (when (some |(not (empty? ($ 1))) subs)
                         (def row-width (+ (sum (map first subs)) (max 0 (dec (length subs)))))
                         (def joins (let [at @[]]
                                      (var pos 0)
                                      (each [w _] (array/slice subs 0 (max 0 (dec (length subs))))
                                        (array/push at (+ pos w)) (+= pos (inc w)))
                                      at))
                         (array/concat below joins)
                         (put out border-at (border-string ((out border-at) 0) above below))
                         (for i 0 (max 0 ;(map |(length ($ 1)) subs))
                           (array/push out (string/join (seq [[w lines] :in subs]
                                                          (def line (get lines i ""))
                                                          (string line (string/repeat " " (max 0 (- w (width-of line))))))
                                                        "│")))
                         (set above joins)
                         (set below @[])
                         (set border-at (length out))
                         (array/push out [row-width]))))
                   (put out border-at (border-string ((out border-at) 0) above below))
                   (each line out (array/push (r :lines) (if (tuple? line) (string/repeat "─" (line 0)) line)))
                   (put r :at-block-end true)))
               (= tag "a")
               (if-let [href (attr "href")]
                 (unless (empty-node? node)
                   (array/push links href)
                   (def n (length links))
                   (add-text r "[") (children r node) (add-text r (string "][" n "]")))
                 (children r node))
               (index-of tag ["em" "i" "ins"]) (do (add-text r "*") (children r node) (add-text r "*"))
               (= tag "strong") (do (add-text r "**") (children r node) (add-text r "**"))
               (= tag "code") (do (add-text r "`") (children r node) (add-text r "`"))
               (= tag "img") (let [alt (attr "alt") src (attr "src")]
                               (when (and alt src (not (empty? alt)) (not (empty? src))) (add-text r (string "[" alt "]"))))
               (= tag "sup")
               (let [kids (node :children)]
                 (if (and (= 1 (length kids)) (string? (first kids)) (not (empty? (first kids)))
                          (all |(<= 48 $ 57) (first kids)))
                   (add-text r (string/join (map |(superscripts (- $ 48)) (first kids))))
                   (children r node)))
               (children r node))))))
  (def top (renderer width))
  (walk top root)
  (unless (empty? links)
    (start-block top)
    (eachp [i href] links (array/push (top :lines) (string "[" (inc i) "]: " href))))
  (string/join (map |(string $ "\n") (lines-of top))))
