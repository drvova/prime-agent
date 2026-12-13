# HTML laid out as a terminal browser shows it: the `html2text` format of
# `web-read` and `web-crawl`. This is spider_transformations 2.39.13's
# vendored html2text with its plain decorator, as pa-core's
# web_read/shape.rs calls it: `from_read(html, html.len())`, one line as wide
# as the page.
#
# The page is parsed as html5ever parses it (./web_html5), turned into
# html2text's render tree (its process_dom_node), sized (its size estimates)
# and rendered as its SubRenderer does: words wrapped by terminal cells
# (./unicode_width, unicode-width 0.2), a link `[text][n]` with `[n]: href`
# listed last, `em` `*x*`, `strong` `**x**`, `code` `` `x` ``, struck text
# with U+0336 after each character, `sup` of digits as superscript digits,
# headings `# `, quotes `> `, list items `* ` or `N. `. A table is drawn with
# `│` between its columns and `─` rules joined `┬`, `┴` and `┼`, a nested
# table's top and bottom rules merged into the rules around its cell; a
# table too narrow for its columns lists each row's cells one under the
# other, set apart by `/` lines. Where html2text gives up (a block too
# narrow for its content), the result is empty, as `from_read` returns.

(import ./unicode_width :as uw)

(def- superscripts ["⁰" "¹" "²" "³" "⁴" "⁵" "⁶" "⁷" "⁸" "⁹"])
(def- min-wrap-width "html2text's MIN_WIDTH." 3)
(def- max-colspan
  "The most columns a cell spans: the HTML standard's clamp, which bounds the
  columns a hostile page can make html2text lay out."
  1000)

(defn- too-narrow [] (error :too-narrow))

# The render tree (html2text's RenderNodeInfo): tables keyed :k.

(defn- shallow-empty?
  "html2text's is_shallow_empty: text that trims to nothing, a node without children."
  [n]
  (case (n :k)
    :text (empty? (uw/trim (n :t)))
    :img (empty? (uw/trim (n :title)))
    :break true
    :frag true
    :table false
    :body false
    :row false
    :cell false
    (empty? (n :kids))))

(defn- parse-int
  "Rust's `str::parse` of an integer (`-` only when `signed`), or nil."
  [s signed]
  (when (peg/match ~(* (? ,(if signed '(set "+-") "+")) (some (range "09")) -1) s)
    (def v (scan-number (string/trim s "+")))
    (when (< (math/abs v) 9e18) v)))

(defn- prepend-frag
  "html2text's prepend_marker: fragment marker `frag` put before `node`."
  [frag node]
  (defn into-first-cell [rows]
    (when-let [row (first rows) cell (first (row :cells))] (array/insert (cell :kids) 0 frag))
    node)
  (case (node :k)
    :table (into-first-cell (node :rows))
    :body (into-first-cell (node :rows))
    :row (into-first-cell [node])
    (if (index-of (node :k) [:cell :block :li :div :pre :quote :container])
      (do (array/insert (node :kids) 0 frag) node)
      @{:k :container :kids @[frag node]})))

(def- aliases
  "HTML elements html2text renders as another: emphasis, strikeout, cells, row groups."
  {"i" "em" "ins" "em" "del" "s" "td" "th" "tbody" "thead"})

(defn- render-tree
  "The render node of html5 document `document`."
  [document]
  (var build nil)
  (defn kids [n] (filter truthy? (map build (n :children))))
  (defn noempty [k n] (let [cs (kids n)] (unless (empty? cs) @{:k k :kids cs})))
  (defn element [n]
    (def attr |(get-in n [:attrs $]))
    (case (if (n :ns) "" (get aliases (n :tag) (n :tag)))
      "html" @{:k :container :kids (kids n)}
      "body" @{:k :container :kids (kids n)}
      "link" :nothing "meta" :nothing "hr" :nothing
      "script" :nothing "style" :nothing "head" :nothing
      "a" (let [cs (kids n)]
            (if-let [href (attr "href")]
              (when (some |(not (shallow-empty? $)) cs) @{:k :link :href href :kids cs})
              @{:k :container :kids cs}))
      "em" @{:k :em :kids (kids n)}
      "strong" @{:k :strong :kids (kids n)}
      "s" @{:k :strike :kids (kids n)}
      "code" @{:k :code :kids (kids n)}
      "img" (let [alt (attr "alt") src (attr "src")]
              (if (and alt src (not (empty? alt)) (not (empty? src))) @{:k :img :title alt} :nothing))
      "h1" @{:k :header :level 1 :kids (kids n)}
      "h2" @{:k :header :level 2 :kids (kids n)}
      "h3" @{:k :header :level 3 :kids (kids n)}
      "h4" @{:k :header :level 4 :kids (kids n)}
      "p" (noempty :block n)
      "li" @{:k :li :kids (kids n)}
      "sup" @{:k :sup :kids (kids n)}
      "div" (noempty :div n)
      "pre" @{:k :pre :kids (kids n)}
      "br" @{:k :break}
      "table" (let [rows (mapcat |(if (= ($ :k) :body) ($ :rows) []) (kids n))]
                (unless (empty? rows)
                  @{:k :table :rows rows
                    :columns (max ;(map (fn [r] (sum (map |(max 1 ($ :colspan)) (r :cells)))) rows))}))
      "thead" (let [cs (kids n)]
                (unless (empty? cs)
                  (def rows (filter |(= ($ :k) :row) cs))
                  (def counts (map (fn [r] [(some |(zero? ($ :colspan)) (r :cells))
                                           (sum (map |(max 1 ($ :colspan)) (r :cells)))])
                                   rows))
                  (def most (max 1 ;(map last counts)))
                  (eachp [i [zero columns]] counts
                    (when zero
                      (each c ((rows i) :cells)
                        (when (zero? (c :colspan)) (put c :colspan (- most columns -1))))))
                  @{:k :body :rows rows}))
      "tr" @{:k :row :cells (filter |(= ($ :k) :cell) (kids n))}
      "th" @{:k :cell :kids (kids n)
             :colspan (min max-colspan (or (parse-int (or (attr "colspan") "") false) 1))}
      "blockquote" (noempty :quote n)
      "ul" (noempty :ul n)
      "ol" (let [cs (kids n)]
             (unless (empty? cs)
               @{:k :ol :start (or (parse-int (or (attr "start") "") true) 1)
                 :kids (filter |(= ($ :k) :li) cs)}))
      "dl" @{:k :dl :kids (seq [c :in (n :children)
                                :when (and (table? c) (nil? (c :ns)) (index-of (c :tag) ["dt" "dd"]))]
                            @{:k (if (= (c :tag) "dt") :dt :dd) :kids (kids c)})}
      (noempty :container n)))
  (set build
       (fn [n]
         (cond
           (string? n) @{:k :text :t n}
           (= (n :tag) "#document") @{:k :container :kids (kids n)}
           (index-of (n :tag) ["#comment" "#doctype"]) nil
           (let [result (element n)
                 anchor (and (nil? (n :ns)) (= (n :tag) "a"))
                 frag (some |(when (or (= $ "id") (and anchor (= $ "name"))) $) (or (n :attr-order) []))]
             (cond
               (nil? frag) (if (= result :nothing) nil result)
               (or (nil? result) (= result :nothing)) @{:k :frag}
               (prepend-frag @{:k :frag} result))))))
  (build document))

# Size estimates (html2text's calc_size_estimate): [size min-width prefix-size].

(def- zero-est [0 0 0])
(defn- add-est [a b] [(+ (a 0) (b 0)) (max (a 1) (b 1)) 0])

(defn- estimate
  "`n`'s size estimate, kept on it."
  [n]
  (or (n :est)
      (let [sum-kids |(reduce add-est zero-est (map estimate (n :kids)))
            beside (fn [prefix] (let [[s m] (sum-kids)] [(+ s prefix) (+ m prefix) prefix]))
            k (n :k)
            est
            (cond
              (index-of k [:text :img])
              (let [t (if (= k :img) (n :title) (n :t))
                    # The cells the trimmed text takes on one line, each run
                    # of whitespace before a word counted as one.
                    len (+ (let [s (uw/trim t)]
                             (var total 0)
                             (var in-space false)
                             (var i 0)
                             (while (< i (length s))
                               (def [cp len] (uw/utf8-at s i))
                               (def space (uw/whitespace? cp))
                               (unless space
                                 (+= total (or (uw/char-width cp) 0))
                                 (when in-space (++ total)))
                               (set in-space space)
                               (+= i len))
                             total)
                           (if (uw/starts-with-whitespace? t) 1 0)
                           (if (= k :img) 2 0))]
                [len (min len min-wrap-width) 0])
              (= k :link) (add-est (sum-kids) [5 5 0])
              (index-of k [:dd :quote :ul]) (beside 2)
              (= k :ol) (beside (max (length (string (n :start) ". "))
                                     (length (string (+ (n :start) (length (n :kids)) -1) ". "))))
              (= k :header) (beside (inc (n :level)))
              (= k :break) [1 1 0]
              (= k :frag) zero-est
              (and (= k :table) (zero? (n :columns))) zero-est
              (= k :table)
              (let [sizes (seq [_ :range [0 (n :columns)]] @[0 0])]
                (each row (n :rows)
                  (var col 0)
                  (each cell (row :cells)
                    (def span (max 1 (cell :colspan)))
                    (def [size min-width] (estimate cell))
                    (for i col (min (length sizes) (+ col span))
                      (put (sizes i) 0 (+ ((sizes i) 0) (div size span)))
                      (put (sizes i) 1 (max ((sizes i) 1) (div min-width span))))
                    (+= col span)))
                [(sum (map first sizes)) (+ (sum (map last sizes)) (n :columns) -1) 0])
              (sum-kids))]
        (put n :est est)
        est)))

# Lines: text @{:s buffer :c has-content}, or a border @{:segs @[...]} of
# :straight :above :below :cross and :vert segments.

(defn- text-line [] @{:s @"" :c false})
(defn- push-str [line s] (buffer/push (line :s) s) (put line :c true))
(defn- border [width seg] @{:segs (array/new-filled width seg)})
(defn- content? [line] (truthy? (line :c)))

(defn- stretch [b width] (while (> width (length (b :segs))) (array/push (b :segs) :straight)))

(defn- join-above [b x]
  (stretch b (inc x))
  (put (b :segs) x (case ((b :segs) x) :straight :above :above :above :below :cross :cross :cross :vert :vert)))

(defn- join-below [b x]
  (stretch b (inc x))
  (put (b :segs) x (case ((b :segs) x) :straight :below :below :below :above :cross :cross :cross :vert :vert)))

(defn- joins "The positions of border `b`'s joins." [b]
  (seq [[i seg] :pairs (b :segs) :when (index-of seg [:above :below :cross])] i))

(defn- border-string [b]
  (string/join (map |(case $ :straight "─" :vert "/" :above "┴" :below "┬" :cross "┼") (b :segs))))

(defn- line-string [line] (if (line :segs) (border-string line) (string (line :s))))

# WrappedBlock: words wrapped to a width.

(defn- wrapped [width] @{:width width :text @[] :line (text-line) :linelen 0 :word @"" :wordlen 0})

(defn- force-flush-line [w]
  (array/push (w :text) (w :line))
  (put w :line (text-line))
  (put w :linelen 0))

(defn- flush-line [w] (when (content? (w :line)) (force-flush-line w)))

(defn- split-word
  "Lay a word wider than the line over as many lines as it takes, cut at cells."
  [w word]
  (def width (w :width))
  (var piece word)
  (var left width)
  (while piece
    (def pw (uw/str-width piece))
    (if (<= pw left)
      (do (push-str (w :line) piece) (put w :linelen (+ (w :linelen) pw)) (set piece nil))
      (do
        (var cut 0)
        (var i 0)
        (while (< i (length piece))
          (def [cp len] (uw/utf8-at piece i))
          (def cw (or (uw/char-width cp) 0))
          (if (<= cw left)
            (-= left cw)
            (do (when (and (zero? i) (zero? (uw/str-width ((w :line) :s)))) (too-narrow))
              (set cut i)
              (break)))
          (+= i len))
        (push-str (w :line) (string/slice piece 0 cut))
        (force-flush-line w)
        (set left width)
        (set piece (when (< cut (length piece)) (string/slice piece cut)))))))

(defn- flush-word [w]
  (def word (w :word))
  (unless (empty? word)
    (def width (w :width))
    (def linelen (w :linelen))
    (def wordlen (w :wordlen))
    # Rust's usize subtraction wraps: a line past its width has room for anything.
    (def room (if (> linelen width) math/inf (- width linelen)))
    (cond
      (<= (+ wordlen (if (pos? linelen) 1 0)) room)
      (do (when (pos? linelen) (push-str (w :line) " ") (put w :linelen (inc linelen)))
        (push-str (w :line) word)
        (put w :linelen (+ (w :linelen) wordlen)))
      (do (flush-line w)
        (if (<= wordlen width)
          (do (put w :line (text-line)) (push-str (w :line) word) (put w :linelen wordlen))
          (split-word w (string word)))))
    (put w :word @""))
  (put w :wordlen 0))

(defn- add-text [w text]
  (var i 0)
  (while (< i (length text))
    (def [cp len] (uw/utf8-at text i))
    (if (uw/whitespace? cp)
      (flush-word w)
      (when-let [cw (uw/char-width cp)]
        (buffer/push (w :word) (string/slice text i (+ i len)))
        (put w :wordlen (+ (w :wordlen) cw))))
    (+= i len)))

(defn- add-pre-text [w text]
  (flush-word w)
  (var i 0)
  (while (< i (length text))
    (def [cp len] (uw/utf8-at text i))
    (def cw (uw/char-width cp))
    (cond
      cw (do (when (> (+ (w :linelen) cw) (w :width)) (flush-line w))
           (push-str (w :line) (string/slice text i (+ i len)))
           (put w :linelen (+ (w :linelen) cw)))
      (= cp 10) (force-flush-line w)
      (= cp 9) (do (var spaced false)
                 # html2text loops forever on a tab in a block no cell wide.
                 (while (and (pos? (w :width)) (or (not= 0 (% (w :linelen) 8)) (not spaced)))
                   (if (>= (w :linelen) (w :width))
                     (flush-line w)
                     (do (push-str (w :line) " ") (put w :linelen (inc (w :linelen))) (set spaced true))))))
    (+= i len)))

# SubRenderer.

(defn- renderer [width] @{:width width :lines @[] :at-block-end false :wrapping nil :strike 0 :pre 0})

(defn- flush-wrapping [r]
  (when-let [w (r :wrapping)]
    (put r :wrapping nil)
    (flush-word w)
    (flush-line w)
    (array/concat (r :lines) (w :text))))

(defn- lines-of [r] (flush-wrapping r) (r :lines))

(defn- add-empty-line [r]
  (flush-wrapping r)
  (array/push (r :lines) (text-line))
  (put r :at-block-end false))

(defn- start-block [r]
  (flush-wrapping r)
  (when (some content? (r :lines)) (add-empty-line r))
  (put r :at-block-end false))

(defn- strike-through
  "`text` with U+0336 after each character that takes a cell."
  [text]
  (def out @"")
  (var i 0)
  (while (< i (length text))
    (def [cp len] (uw/utf8-at text i))
    (buffer/push out (string/slice text i (+ i len)))
    (when (pos? (or (uw/char-width cp) 0)) (buffer/push out "̶"))
    (+= i len))
  (string out))

(defn- add-inline-text [r text]
  (unless (and (zero? (r :pre)) (r :at-block-end) (uw/all-whitespace? text))
    (when (r :at-block-end) (start-block r))
    (unless (r :wrapping) (put r :wrapping (wrapped (r :width))))
    (var t text)
    (repeat (r :strike) (set t (strike-through t)))
    (if (zero? (r :pre)) (add-text (r :wrapping) t) (add-pre-text (r :wrapping) t))))

(defn- width-minus [r prefix min-width]
  (def width (max 0 (- (r :width) prefix)))
  (when (< width min-width) (too-narrow))
  (max width min-width))

(defn- append-subrender
  "Add `sub`'s lines to `r`, line i after (prefix i)."
  [r sub prefix]
  (flush-wrapping r)
  (eachp [i line] (lines-of sub)
    (def p (prefix i))
    (array/push (r :lines)
                (cond
                  (line :segs) (let [l (text-line)] (push-str l p) (push-str l (border-string line)) l)
                  (empty? p) line
                  @{:s (buffer p (line :s)) :c true}))))

(defn- empty-renderer? [r]
  (and (empty? (r :lines))
       (let [w (r :wrapping)] (or (nil? w) (zero? (+ (w :linelen) (w :wordlen)))))))

(defn- append-columns
  ```html2text's append_columns_with_borders (collapsing): the cells side by
  side between `│`, a nested table's top rule merged into the rule above the
  row and its bottom rule into the one below.```
  [r cols]
  (flush-wrapping r)
  (def sets (seq [sub :in cols]
              (def width (sub :width))
              [width (seq [line :in (lines-of sub)]
                       (if (line :segs)
                         (stretch line width)
                         (let [lw (uw/str-width (line :s))]
                           (when (> width lw) (push-str line (string/repeat " " (- width lw))))))
                       line)]))
  (def total (+ (sum (map first sets)) (max 0 (dec (length sets)))))
  (def next-border (border total :straight))
  (def above (last (r :lines)))
  (when (and above (above :segs))
    (var pos 0)
    (each [w _] (array/slice sets 0 (max 0 (dec (length sets))))
      (join-below above (+ pos w))
      (join-above next-border (+ pos w))
      (+= pos (inc w))))
  (var pos 0)
  (each [w sublines] sets
    (def prev (last (r :lines)))
    (def top (first sublines))
    (cond
      (not (and top (top :segs))) (+= pos (inc w))
      # html2text moves on to the next cell without counting this one's width.
      (nil? prev) nil
      (do (when (prev :segs)
            (each x (joins top) (join-below prev (+ x pos)))
            (array/remove sublines 0))
        (+= pos (inc w)))))
  (def padding (array/new-filled (length sets) nil))
  (set pos 0)
  (eachp [i [w sublines]] sets
    (def bottom (last sublines))
    (when (and bottom (bottom :segs))
      (each x (joins bottom) (join-above next-border (+ x pos)))
      (put padding i (string/join (map |(if (index-of $ [:above :cross]) "│" " ") (bottom :segs))))
      (array/pop sublines))
    (+= pos (inc w)))
  (for i 0 (max 0 ;(map |(length ($ 1)) sets))
    (def line (text-line))
    (eachp [n [w sublines]] sets
      (def l (get sublines i))
      (cond
        (nil? l) (push-str line (or (padding n) (string/repeat " " w)))
        (l :segs) (push-str line (border-string l))
        (do (buffer/push (line :s) (l :s)) (when (l :c) (put line :c true))))
      (when (< n (dec (length sets))) (push-str line "│")))
    (array/push (r :lines) line))
  (array/push (r :lines) next-border))

(defn- column-widths
  "html2text's table layout: each column's width in `width` cells, and whether
  the rows are listed vertically instead."
  [table width]
  (def columns (table :columns))
  (def sizes (seq [_ :range [0 columns]] @[0 0]))
  (each row (table :rows)
    (var col 0)
    (each cell (row :cells)
      (def span (max 1 (cell :colspan)))
      (def [size min-width] (estimate cell))
      (for i col (min columns (+ col span))
        (put (sizes i) 0 (max ((sizes i) 0) (div size span)))
        (put (sizes i) 1 (max ((sizes i) 1) (div min-width span))))
      (+= col span)))
  (def total (sum (map first sizes)))
  (def vertical (or (> (+ (sum (map last sizes)) (max 0 (dec columns))) width) (zero? width)))
  (def widths (cond
                vertical (map (fn [_] width) sizes)
                (pos? total) (map (fn [[size min-width]]
                                    (if (zero? size) 0 (min size (max (div (* size width) total) min-width))))
                                  sizes)
                (map last sizes)))
  (unless (or vertical (zero? columns))
    (defn slack [i] (max 0 (- (widths i) ((sizes i) 1))))
    (while (> (+ (sum widths) columns -1) width)
      (var widest 0)
      (for i 1 columns
        (when (or (> (slack i) (slack widest))
                  (and (= (slack i) (slack widest)) (> (widths i) (widths widest))))
          (set widest i)))
      (when (zero? (widths widest)) (break))
      (put widths widest (dec (widths widest)))))
  [widths vertical])

(defn- link-lines
  "The `[n]: href` lines of `links`, each cut where it passes `width` cells."
  [links width]
  (def out @[])
  (eachp [i href] links
    (def s (string/replace-all "\n" " " (string "[" (inc i) "]: " href)))
    (var line (text-line))
    (if (<= (uw/str-width s) width)
      (push-str line s)
      (let [buf @""]
        (var pos 0)
        (var j 0)
        (while (< j (length s))
          (def [cp len] (uw/utf8-at s j))
          (def cw (or (uw/char-width cp) 0))
          (when (> (+ pos cw) width)
            (unless (empty? buf) (push-str line (string buf)) (buffer/clear buf))
            (array/push out line)
            (set line (text-line))
            (set pos 0))
          (+= pos cw)
          (buffer/push buf (string/slice s j (+ j len)))
          (+= j len))
        (push-str line (string buf))))
    (array/push out line))
  out)

(defn- render-lines
  "Render `tree` `width` cells wide: the lines and the links' targets."
  [tree width]
  (def stack @[(renderer width)])
  (def links @[])
  (var nlinks 0)
  (defn top [] (last stack))
  (defn sub [w] (array/push stack (renderer w)))
  (var walk nil)
  (defn walk-kids [n] (each c (n :kids) (walk c)))
  (defn decorated [n open close]
    (add-inline-text (top) open) (walk-kids n) (add-inline-text (top) close))
  (defn prefixed-block [n prefix]
    (def [_ min-width prefix-size] (estimate n))
    (sub (width-minus (top) prefix-size (max 0 (- min-width prefix-size))))
    (walk-kids n)
    (def inner (array/pop stack))
    (start-block (top))
    (append-subrender (top) inner (fn [_] prefix))
    (put (top) :at-block-end true))
  (defn list-items [n prefix-width next-prefix]
    (def [_ min-width prefix-size] (estimate n))
    (start-block (top))
    (each item (n :kids)
      (sub (width-minus (top) prefix-width (- min-width prefix-size)))
      # A table that takes no cells leaves its item's renderer on the stack,
      # as html2text's does, and what follows renders into it.
      (unless (= :nothing (walk item))
        (def inner (array/pop stack))
        (def head (next-prefix))
        (def indent (string/repeat " " prefix-width))
        (append-subrender (top) inner
                          |(if (zero? $) (string head (string/slice indent (length head))) indent)))))
  (defn table [n]
    (def [widths vertical] (column-widths n ((top) :width)))
    (def columns (n :columns))
    (def table-width (if vertical ((top) :width) (+ (sum widths) (max 0 (dec (count pos? widths))))))
    (if (zero? table-width)
      :nothing
      (do
        (start-block (top))
        (array/push ((top) :lines) (border table-width :straight))
        (each row (n :rows)
          (var col 0)
          (def subs @[])
          (each cell (row :cells)
            (def span (max 1 (cell :colspan)))
            (def w (cond
                     (>= col columns) 0
                     vertical (widths col)
                     (sum (array/slice widths col (min columns (+ col span))))))
            (when (pos? w)
              (sub (+ w span -1))
              (walk-kids cell)
              (array/push subs (array/pop stack)))
            (+= col span))
          (cond
            vertical (let [r (top)]
                       (flush-wrapping r)
                       (eachp [i s] subs
                         (when (pos? i) (array/push (r :lines) (border (r :width) :vert)))
                         (append-subrender r s (fn [_] "")))
                       (array/push (r :lines) (border (r :width) :straight)))
            (some |(not (empty-renderer? $)) subs) (append-columns (top) subs)))
        nil)))
  (set walk
       (fn [n]
         (case (n :k)
           :text (add-inline-text (top) (n :t))
           :container (walk-kids n)
           :link (do (array/push links (n :href))
                   (++ nlinks)
                   (add-inline-text (top) "[")
                   (walk-kids n)
                   (add-inline-text (top) (string "][" nlinks "]")))
           :em (decorated n "*" "*")
           :strong (decorated n "**" "**")
           :strike (let [r (top)]
                     (add-inline-text r "")
                     (put r :strike (inc (r :strike)))
                     (walk-kids n)
                     (when (pos? ((top) :strike))
                       (put (top) :strike (dec ((top) :strike)))
                       (add-inline-text (top) "")))
           :code (decorated n "`" "`")
           :img (add-inline-text (top) (string "[" (n :title) "]"))
           :block (do (start-block (top)) (walk-kids n) (put (top) :at-block-end true))
           :li (do (start-block (top)) (walk-kids n) (put (top) :at-block-end true))
           :header (prefixed-block n (string (string/repeat "#" (n :level)) " "))
           :quote (prefixed-block n "> ")
           :div (do (flush-wrapping (top)) (walk-kids n) (flush-wrapping (top)))
           :pre (do (flush-wrapping (top))
                  (put (top) :pre (inc ((top) :pre)))
                  (walk-kids n)
                  (flush-wrapping (top))
                  (put (top) :pre (max 0 (dec ((top) :pre)))))
           :ul (list-items n 2 (fn [] "* "))
           :ol (let [start (n :start)
                     last-number (+ start (length (n :kids)) -1)]
                 (var i start)
                 (list-items n (max (length (string start ". ")) (length (string last-number ". ")))
                             (fn [] (def p (string i ". ")) (++ i) p)))
           :dl (do (start-block (top)) (walk-kids n))
           :dt (do (flush-wrapping (top)) (decorated n "*" "*"))
           :dd (let [[_ min-width] (estimate n)]
                 (sub (width-minus (top) 2 (- min-width 2)))
                 (walk-kids n)
                 (let [inner (array/pop stack)]
                   (append-subrender (top) inner (fn [_] "  "))))
           :break (let [r (top) w (r :wrapping)]
                    (if (or (nil? w) (and (zero? (w :linelen)) (zero? (w :wordlen))))
                      (add-empty-line r)
                      (flush-wrapping r)))
           :table (table n)
           :frag nil
           :sup (let [kids (n :kids) only (first kids)]
                  (if (and (= 1 (length kids)) (= :text (only :k)) (all |(<= 48 $ 57) (only :t)))
                    (add-inline-text (top) (string/join (map |(superscripts (- $ 48)) (only :t))))
                    (decorated n "^{" "}"))))))
  (walk tree)
  (def out (array/pop stack))
  (unless (empty? links)
    (start-block out)
    (array/concat (out :lines) (link-lines links (out :width))))
  (lines-of out))

(defn render
  ```The `html2text` text of html5 document `document` (./web_html5's
  `parse`) laid out `width` cells wide (spider takes the page's HTML
  length): every line ended by a newline, the links' targets listed last.
  Empty where html2text fails: a zero width, or a block narrower than its
  content needs.```
  [document width]
  (if (zero? width)
    ""
    (try
      (let [tree (render-tree document)]
        (estimate tree)
        (string/join (map |(string (line-string $) "\n") (render-lines tree width))))
      ([err fib] (if (= err :too-narrow) "" (propagate err fib))))))
