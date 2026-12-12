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
# The head, scripts, styles and `hr` are left out. A table reads one line a
# row, its cells joined by `│`.

(import ./web_read :as wr)

(def- superscripts ["⁰" "¹" "²" "³" "⁴" "⁵" "⁶" "⁷" "⁸" "⁹"])
(def- ignored ["head" "title" "link" "meta" "hr" "script" "style" "noscript" "template"])

(defn- renderer [] @{:lines @[] :line @"" :word @"" :at-block-end false :pre 0})

(defn- flush-word [r]
  (unless (empty? (r :word))
    (unless (empty? (r :line)) (buffer/push (r :line) " "))
    (buffer/push (r :line) (r :word))
    (buffer/clear (r :word))))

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

(defn render
  ```The `html2text` text of `root` (./web_read's `parse-html` tree): every
  line ended by a newline, the links' targets listed last.```
  [root]
  (def links @[])
  (var walk nil)
  (defn children [r node] (each c (node :children) (walk r c)))
  (defn sub-render [node]
    (def sub (renderer))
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
               (let [sub (sub-render node) prefix (string (string/repeat "#" (scan-number (string/slice tag 1))) " ")]
                 (start-block r)
                 (append-prefixed r sub prefix prefix)
                 (put r :at-block-end true))
               (= tag "blockquote")
               (unless (empty-node? node)
                 (def sub (sub-render node))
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
                 (def start (if (= tag "ol") (or (scan-number (or (attr "start") "")) 1) 1))
                 (def width (if (= tag "ol")
                              (max (length (string start ". ")) (length (string (+ start (length items) -1) ". ")))
                              2))
                 (eachp [i li] (if (= tag "ol") items (filter table? (node :children)))
                   (def sub (renderer))
                   (walk sub li)
                   (def head (if (= tag "ol") (string (+ start i) ". ") "* "))
                   (append-prefixed r sub (string head (string/repeat " " (- width (length head))))
                                    (string/repeat " " width))))
               (= tag "dl")
               (do (start-block r)
                 (each c (filter table? (node :children))
                   (case (c :tag)
                     "dt" (do (new-line r) (add-text r "*") (children r c) (add-text r "*"))
                     "dd" (append-prefixed r (sub-render c) "  " "  "))))
               (= tag "div") (unless (empty-node? node) (new-line r) (children r node) (new-line r))
               (= tag "pre") (do (new-line r) (put r :pre (inc (r :pre))) (children r node) (new-line r)
                               (put r :pre (dec (r :pre))))
               (= tag "br") (if (and (empty? (r :line)) (empty? (r :word)))
                              (array/push (r :lines) "")
                              (new-line r))
               (= tag "table")
               (do (start-block r)
                 (each row (filter |(= ($ :tag) "tr") (let [rows @[]]
                                                         (defn rows-of [n]
                                                           (each c (n :children)
                                                             (when (table? c)
                                                               (if (= (c :tag) "tr") (array/push rows c)
                                                                 (unless (= (c :tag) "table") (rows-of c))))))
                                                         (rows-of node)
                                                         rows))
                   (def cells (seq [c :in (row :children) :when (and (table? c) (index-of (c :tag) ["td" "th"]))]
                                (string/join (lines-of (sub-render c)) " ")))
                   (new-line r)
                   (array/push (r :lines) (string/join cells "│")))
                 (put r :at-block-end true))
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
  (def top (renderer))
  (walk top root)
  (unless (empty? links)
    (start-block top)
    (eachp [i href] links (array/push (top :lines) (string "[" (inc i) "]: " href))))
  (string/join (map |(string $ "\n") (lines-of top))))
