# Markdown to styled lines (pa-tui `markdown.rs`, `markdown/inline.rs`,
# `markdown_table.rs`): the block and inline subset agent replies use.
# Headings, paragraphs, fenced code (highlighted by src/tui/highlight.janet),
# ordered and unordered lists with nesting, block quotes, rules and tables;
# inline bold, italic, strike-through, code and links. An unclosed fence (a
# reply still streaming) renders as code to the end.

(import ./width :as width)
(import ./highlight :as highlight)

# ------------------------------------------------------------------
# Inline

(defn- word-byte? [b] (and b (or (<= 97 b 122) (<= 65 b 90) (<= 48 b 57))))

(defn inline
  ```The spans of one line of inline markdown, in role `base` (default body
  text). Code spans are :md-code; link labels :md-link with the URL after
  them in :md-link-url unless the label is the URL.```
  [text &opt base flags]
  (default flags {})
  (def out @[])
  (def plain @"")
  (defn flush []
    (unless (empty? plain)
      (array/push out [(string plain) (cond (flags :strike) :md-strike
                                            (and (flags :bold) (flags :italic)) :md-bold-italic
                                            (flags :bold) :md-bold
                                            (flags :italic) :md-italic
                                            base)])
      (buffer/clear plain)))
  (def n (length text))
  (var i 0)
  (while (< i n)
    (def b (text i))
    (def two (string/slice text i (min n (+ i 2))))
    (cond
      (and (= b 92) (< (inc i) n) (index-of (text (inc i)) (string/bytes "\\`*_~[]()#+-.!>|")))
      (do (buffer/push plain (string/slice text (inc i) (+ i 2))) (+= i 2))
      (= b 96)
      (let [ticks (do (var j i) (while (and (< j n) (= (text j) 96)) (++ j)) (- j i))
            fence (string/repeat "`" ticks)
            end (string/find fence text (+ i ticks))]
        (if end
          (do (flush) (array/push out [(string/trim (string/slice text (+ i ticks) end)) :md-code]) (set i (+ end ticks)))
          (do (buffer/push plain fence) (+= i ticks))))
      (or (= two "**") (= two "__") (= two "~~"))
      (let [end (string/find two text (+ i 2))]
        (if (and end (> end (+ i 2)) (not (and (= b 95) (word-byte? (get text (dec i))))))
          (do (flush)
            (array/concat out (inline (string/slice text (+ i 2) end) base
                                      (merge flags (if (= two "~~") {:strike true} {:bold true}))))
            (set i (+ end 2)))
          (do (buffer/push plain two) (+= i 2))))
      (and (or (= b 42) (= b 95)) (not= (get text (inc i)) 32)
           (not (and (= b 95) (word-byte? (get text (dec i))))))
      (let [mark (string/from-bytes b)
            end (do (var j (inc i)) (var found nil)
                  (while (and (nil? found) (< j n))
                    (def e (string/find mark text j))
                    (cond (nil? e) (set j n)
                          (and (> e (inc i)) (not= (text (dec e)) 32)
                               (not (and (= b 95) (word-byte? (get text (inc e))))))
                          (set found e)
                          (set j (inc e))))
                  found)]
        (if end
          (do (flush)
            (array/concat out (inline (string/slice text (inc i) end) base (merge flags {:italic true})))
            (set i (inc end)))
          (do (buffer/push plain mark) (++ i))))
      (= b 91)
      (let [close (string/find "](" text i)
            rparen (when close (string/find ")" text close))]
        (if (and close rparen (not (string/find "\n" (string/slice text i rparen))))
          (let [label (string/slice text (inc i) close)
                url (string/slice text (+ close 2) rparen)]
            (flush)
            (array/concat out (inline label :md-link flags))
            (unless (or (= label url) (empty? url)) (array/push out [(string " (" url ")") :md-link-url]))
            (set i (inc rparen)))
          (do (buffer/push plain "[") (++ i))))
      (and (= b 60) (peg/match '(* "<" (+ "http://" "https://")) text i))
      (if-let [end (string/find ">" text i)]
        (do (flush) (array/push out [(string/slice text (inc i) end) :md-link]) (set i (inc end)))
        (do (buffer/push plain "<") (++ i)))
      (do (buffer/push plain (string/from-bytes b)) (++ i))))
  (flush)
  out)

# ------------------------------------------------------------------
# Blocks

(def- fence-peg '(* (<- (+ "```" "~~~")) (any "`") (any " ") (<- (any (if-not (set " `\n") 1)))))
(def- heading-peg '(* (<- (between 1 6 "#")) (+ (some " ") -1) (<- (any 1))))
(def- hr-peg '(* (any " ") (+ (* "*" (any " ") "*" (any " ") "*" (any (set "* ")))
                              (* "-" (any " ") "-" (any " ") "-" (any (set "- ")))
                              (* "_" (any " ") "_" (any " ") "_" (any (set "_ ")))) -1))
(def- item-peg '(* (<- (any " ")) (+ (* (<- (set "-*+")) (+ (some " ") -1))
                                     (* (<- (between 1 9 (range "09"))) (set ".)") (+ (some " ") -1)))
                   (<- (any 1))))
(def- table-sep-peg '(* (any " ") (opt "|") (some (* (any " ") (opt ":") (some "-") (opt ":") (any " ") (opt "|"))) -1))

(defn- table-cells [line]
  (def t (string/trim line))
  (def t (if (string/has-prefix? "|" t) (string/slice t 1) t))
  (def t (if (and (string/has-suffix? "|" t) (not (string/has-suffix? "\\|" t))) (string/slice t 0 -2) t))
  (map string/trim (string/split "|" t)))

(defn- starts-block? [line next]
  (or (peg/match fence-peg line) (peg/match heading-peg line) (peg/match hr-peg line)
      (string/has-prefix? ">" (string/triml line)) (peg/match item-peg line)
      (and next (string/find "|" line) (peg/match table-sep-peg next))))

(defn parse-blocks
  ```Markdown text as blocks: {:kind :heading :depth :text}, {:kind :code
  :lang :lines}, {:kind :paragraph :lines}, {:kind :quote :lines}, {:kind :hr},
  {:kind :list :items [{:indent :ordered :number :text :lines}]} and
  {:kind :table :header :rows}.```
  [text]
  (def lines (string/split "\n" text))
  (def n (length lines))
  (def blocks @[])
  (var i 0)
  (while (< i n)
    (def line (lines i))
    (def next (get lines (inc i)))
    (cond
      (empty? (string/trim line)) (++ i)
      (peg/match fence-peg (string/triml line))
      (let [[fence lang] (peg/match fence-peg (string/triml line))
            body @[]]
        (++ i)
        (while (and (< i n) (not (string/has-prefix? fence (string/triml (lines i)))))
          (array/push body (lines i)) (++ i))
        (++ i)
        (array/push blocks {:kind :code :lang (when (not (empty? lang)) lang) :lines body}))
      (peg/match heading-peg line)
      (let [[hashes t] (peg/match heading-peg line)]
        (array/push blocks {:kind :heading :depth (length hashes) :text (string/trimr (string/trimr t) "#")})
        (++ i))
      (peg/match hr-peg line) (do (array/push blocks {:kind :hr}) (++ i))
      (string/has-prefix? ">" (string/triml line))
      (let [body @[]]
        (while (and (< i n) (string/has-prefix? ">" (string/triml (lines i))))
          (def l (string/slice (string/triml (lines i)) 1))
          (array/push body (if (string/has-prefix? " " l) (string/slice l 1) l))
          (++ i))
        (array/push blocks {:kind :quote :lines body}))
      (and next (string/find "|" line) (peg/match table-sep-peg next))
      (let [header (table-cells line) rows @[]]
        (+= i 2)
        (while (and (< i n) (string/find "|" (lines i)) (not (empty? (string/trim (lines i)))))
          (array/push rows (table-cells (lines i))) (++ i))
        (array/push blocks {:kind :table :header header :rows rows}))
      (peg/match item-peg line)
      (let [items @[]]
        (var going true)
        (while (and going (< i n))
          (def l (lines i))
          (if-let [[indent marker t] (peg/match item-peg l)]
            (do (array/push items @{:indent (length indent) :ordered (not (index-of marker ["-" "*" "+"]))
                                    :number (scan-number marker) :lines @[t]})
              (++ i))
            (cond
              (empty? (string/trim l))
              # A blank line ends the list unless an indented item or continuation follows.
              (let [after (get lines (inc i))]
                (if (and after (or (peg/match item-peg after) (string/has-prefix? "  " after)))
                  (++ i)
                  (set going false)))
              (and (string/has-prefix? " " l) (not (empty? items)))
              (do (array/push ((last items) :lines) (string/trim l)) (++ i))
              (and (not (empty? items)) (not (starts-block? l (get lines (inc i)))))
              (do (array/push ((last items) :lines) (string/trim l)) (++ i))
              (set going false))))
        (array/push blocks {:kind :list :items items}))
      (let [body @[]]
        (while (and (< i n) (not (empty? (string/trim (lines i))))
                    (or (empty? body) (not (starts-block? (lines i) (get lines (inc i))))))
          (array/push body (string/trim (lines i))) (++ i))
        (array/push blocks {:kind :paragraph :lines body}))))
  blocks)

# ------------------------------------------------------------------
# Rendering

(defn render
  ```Markdown `text` as styled lines at `w` columns (roles from
  src/tui/theme.janet). Blocks are separated by one blank line.```
  [text w]
  (def w (max 4 w))
  (def out @[])
  (eachp [bi b] (parse-blocks (width/clean text))
    (when (pos? bi) (array/push out @[]))
    (case (b :kind)
      :heading (array/concat out (width/wrap-line (map |(if (= ($ 1) :md-code) $
                                                              [($ 0) (case (b :depth) 1 :md-heading-1 2 :md-heading 3 :md-heading
                                                                       4 :md-heading-4 :md-heading-5)])
                                                       (inline (b :text)))
                                                  w))
      :paragraph (each l (b :lines) (array/concat out (width/wrap-line (inline l) w)))
      :code (do
              (when (b :lang) (array/push out [["▌ " :md-code-border] [(b :lang) :md-link-url]]))
              (each l (highlight/highlight (string/join (b :lines) "\n") (b :lang))
                (array/concat out (map |[["▌ " :md-code-border] ;$] (width/wrap-line l (- w 2))))))
      :quote (each l (b :lines)
               (array/concat out (map |[["│ " :md-quote-border] ;$]
                                      (width/wrap-line (map |(if (= ($ 1) :md-code) $ [($ 0) :md-quote]) (inline l))
                                                       (- w 2)))))
      :hr [(array/push out [[(string/repeat "─" (min w 80)) :md-hr]])]
      :list (do
              # Nesting from each item's indent; bullets `- ` or `N. `; wrapped
              # text under its bullet.
              (def levels @[])
              (def counters @{})
              (each it (b :items)
                (while (and (not (empty? levels)) (< (it :indent) (last levels))) (array/pop levels))
                (when (or (empty? levels) (> (it :indent) (last levels))) (array/push levels (it :indent)))
                (def depth (dec (length levels)))
                # A level's numbering starts at its first ordered item's own number.
                (each k (keys counters) (when (> k depth) (put counters k nil)))
                (def prev (counters depth))
                (def number (if (and prev (= (prev 0) (it :ordered))) (inc (prev 1)) (or (it :number) 1)))
                (put counters depth [(it :ordered) number])
                (def bullet (if (it :ordered) (string number ". ") "- "))
                (def pad (string/repeat " " (* 2 depth)))
                (def bw (length bullet))
                (eachp [k t] (it :lines)
                  (def rows (width/wrap-line (inline t) (max 1 (- w (length pad) bw))))
                  (eachp [j r] rows
                    (array/push out [[pad nil] (if (and (zero? k) (zero? j)) [bullet :md-bullet] [(string/repeat " " bw) nil]) ;r])))))
      :table (let [header (b :header)
                   rows (b :rows)
                   ncols (max (length header) ;(map length rows))
                   cell (fn [r c] (width/clean (get r c "")))
                   widths (seq [c :range [0 ncols]] (max 1 ;(map |(width/str-width (cell $ c)) [header ;rows])))]
               # Shrink the widest columns until a row fits: (ncols - 1) separators of 3 cells.
               (def room (- w (* 3 (dec ncols))))
               (while (and (> (sum widths) room) (> (max ;widths) 3))
                 (def i (index-of (max ;widths) widths))
                 (put widths i (dec (widths i))))
               (defn row-line [r role]
                 (def spans @[])
                 (for c 0 ncols
                   (when (pos? c) (array/push spans [" │ " :md-hr]))
                   (def t (width/truncate (cell r c) (widths c)))
                   (array/push spans [t role])
                   (array/push spans [(string/repeat " " (- (widths c) (width/str-width t))) nil]))
                 spans)
               (array/push out (row-line header :md-bold))
               (array/push out [[(string/join (map |(string/repeat "─" $) widths) "─┼─") :md-hr]])
               (each r rows (array/push out (row-line r nil))))))
  out)
