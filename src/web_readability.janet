# The `readability` transform of `web-read` and `web-crawl`: the page's
# article, as llm_readability (the Mozilla readability port spider runs)
# finds it.
#
# The page is first cleared of scripts, styles, links and the elements an
# id or class names as page chrome (comments, footers, menus, sidebars, ...
# unless it also names content), and text after two `br`s becomes a
# paragraph. Every paragraph and heading of four characters or more, and
# every div, article, section, center or header of block content, scores
# one plus its punctuation plus a point a hundred characters (at most
# three); its parent gains that twice, its grandparent one and a half
# times, each starting from its tag's and its id's and class's weight. The
# candidates' scores, less their links' share of their text, pick the
# article (the first best in path order); its forms, tables, lists and
# divs of low score, few paragraphs or many links, images or inputs are
# dropped, with its asides, footers, scripts, objects, comments, blank
# text, empty blocks and anchors and images without a target, and its
# relative targets resolved. Text is trimmed of Unicode whitespace, as
# Rust's `str::trim` trims it (a no-break space is blank).

(import ./unicode_width :as uw)

(def- unlikely-candidates
  ["combx" "comment" "community" "disqus" "extra" "foot" "header" "menu" "remark" "rss" "shoutbox"
   "sidebar" "sponsor" "ad-break" "agegate" "pagination" "pager" "popup" "tweet" "twitter" "ssba"])
(def- likely-candidates ["and" "article" "body" "column" "main" "shadow" "content" "hentry"])
(def- positive-candidates
  ["article" "body" "content" "entry" "hentry" "main" "page" "pagination" "post" "text" "blog" "story"])
(def- negative-candidates
  ["combx" "comment" "com" "contact" "foot" "footer" "footnote" "masthead" "media" "meta" "outbrain"
   "promo" "related" "scroll" "shoutbox" "sidebar" "sponsor" "shopping" "tags" "tool" "widget" "form"
   "textfield" "uiScale" "hidden"])
(def- block-child-tags
  ["article" "aside" "blockquote" "div" "dl" "dt" "dd" "figure" "footer" "header" "h1" "h2" "h3" "h4"
   "h5" "h6" "nav" "p" "pre" "section" "table" "ul" "ol" "li"])

(def- utf8-char ~(+ (range "\0\x7f") (* (range "\xc0\xff") (any (range "\x80\xbf")))))

(def- punctuation
  "One match per punctuation mark as llm_readability's PUNCTUATIONS counts them."
  (peg/compile
    ~(any (+ (/ (+ "、" "。" "，" "．" "！" "？"
                   (* "." (! (range "AZ" "az" "09")) ,utf8-char)
                   (* "," (! (range "09")) ,utf8-char)
                   "!" "?")
                1)
             1))))

(defn- element? [n] (and (table? n) (not (string/has-prefix? "#" (n :tag)))))

(defn- mentions? [words value] (some |(string/find $ value) words))

(defn- chars [s] (count |(not= 0x80 (band $ 0xC0)) s))

(defn- text-len
  "The characters of `n`'s text, each text trimmed."
  [n]
  (sum (seq [c :in (n :children)]
         (cond (string? c) (chars (uw/trim c))
               (element? c) (text-len c)
               0))))

(defn- all-text [n buf]
  (each c (n :children)
    (cond (string? c) (buffer/push buf c)
          (element? c) (all-text c buf)))
  buf)

(defn- descendants
  "The elements under `n` whose tag is in `tags`."
  [n tags out]
  (each c (n :children)
    (when (element? c)
      (when (index-of (c :tag) tags) (array/push out c))
      (descendants c tags out)))
  out)

(defn- link-density [n]
  (def len (text-len n))
  (if (zero? len) 0 (/ (sum (map text-len (descendants n ["a"] @[]))) len)))

(defn- class-weight [n]
  (sum (seq [k :in ["id" "class"] :let [v (get-in n [:attrs k])] :when v]
         (+ (if (mentions? positive-candidates v) 25 0) (if (mentions? negative-candidates v) -25 0)))))

(defn- preprocess
  "Clear `n`'s subtree of scripts, styles, links and unlikely chrome, and
  make text after two `br`s a paragraph; note the title and language in
  `page`. True when `n` itself goes."
  [n page]
  (def tag (when (element? n) (n :tag)))
  (when (= tag "title")
    (when (empty? (page :title)) (all-text n (page :title))))
  (when (= tag "html")
    (when-let [lang (get-in n [:attrs "lang"])] (when (empty? (page :lang)) (put page :lang lang))))
  (cond
    (index-of tag ["script" "link" "style"]) true
    (and tag (not= tag "body")
         (some |(when-let [v (get-in n [:attrs $])]
                  (and (mentions? unlikely-candidates v) (not (mentions? likely-candidates v))))
               ["id" "class"]))
    true
    (and (table? n) (n :children))
    (do
      (var brs 0)
      (put n :children
           (seq [c :in (n :children)
                 :let [useless (preprocess c page)
                       paragraph (cond
                                   (element? c) (do (if (= (c :tag) "br") (++ brs) (set brs 0)) false)
                                   (and (string? c) (>= brs 2) (not= "" (uw/trim c))) (do (set brs 0) true))]
                 :unless useless]
             (if paragraph @{:tag "p" :attrs @{} :attr-order @[] :children @[c]} c)))
      false)
    false))

(defn- candidate? [n]
  (and (element? n)
       (>= (text-len n) 4)
       (or (index-of (n :tag) ["p" "h1" "h2"])
           (and (index-of (n :tag) ["div" "article" "center" "section" "header"])
                (not (empty? (descendants n block-child-tags @[])))))))

(defn- initial-score [n]
  (+ (case (when (element? n) (n :tag))
       "article" 10 "h1" 10 "header" 10 "div" 5 "blockquote" 3 "form" -3 "th" 5 0)
     (class-weight n)))

(defn- content-score [n]
  (def text (string (all-text n @"")))
  (+ 1 (length (peg/match punctuation text)) (min 3 (math/floor (/ (chars text) 100)))))

(defn- parent-path [path]
  (unless (= path "/")
    (def at (last (string/find-all "/" path)))
    (if (zero? at) "/" (string/slice path 0 at))))

(defn- child-path [path i] (string (if (= path "/") "" path) "/" i))

(defn- useless?
  "Whether the form, table, list or div `n` at `path` is page chrome by its score and content."
  [path n candidates]
  (def weight (class-weight n))
  (def score (or (get-in candidates [path :score]) 0))
  (def texts (count |(and (string? $) (>= (length (uw/trim $)) 20)) (n :children)))
  (def counts (frequencies (map |($ :tag) (descendants n ["p" "img" "li" "input" "embed"] @[]))))
  (def tally |(get counts $ 0))
  (def paragraphs (+ texts (tally "p")))
  (def content-length (text-len n))
  (or (< (+ weight score) 0)
      (> (tally "img") (+ paragraphs texts))
      (and (> (- (tally "li") 100) paragraphs) (not (index-of (n :tag) ["ul" "ol"])))
      (> (tally "input") (math/floor (/ paragraphs 3)))
      (and (< content-length 25) (or (zero? (tally "img")) (> (tally "img") 2)))
      (and (< weight 25) (> (link-density n) 0.2))
      (and (= 1 (tally "embed")) (< content-length 35))
      (> (tally "embed") 1)))

(defn- empty-block? [n]
  (and (element? n)
       (all |(cond (string? $) (= "" (uw/trim $))
                   (element? $) (and (index-of ($ :tag) ["li" "dt" "dd" "p" "div"]) (empty-block? $))
                   true)
            (n :children))
       (truthy? (index-of (n :tag) ["li" "dt" "dd" "p" "div" "canvas"]))))

(defn- clean
  "Drop the chrome under `n` at `path`, its ids, classes and styles, and
  resolve its relative targets with `resolve`. True when `n` itself goes."
  [path n resolve candidates]
  (defn target? [attr]
    (when-let [v (get-in n [:attrs attr])]
      (unless (or (string/has-prefix? "//" v) (string/has-prefix? "http://" v) (string/has-prefix? "https://" v))
        (when-let [joined (resolve v)] (put (n :attrs) attr joined)))
      true))
  (def useless
    (cond
      (string? n) (= "" (uw/trim n))
      (= (n :tag) "#comment") true
      (element? n)
      (let [tag (n :tag)
            verdict (cond
                      (index-of tag ["script" "link" "style" "noscript" "meta" "object" "svg" "footer" "aside"]) true
                      (index-of tag ["form" "table" "ul" "div"]) (useless? path n candidates)
                      (index-of tag ["img" "picture"]) (not (target? "src"))
                      (= tag "a") (not (target? "href"))
                      false)]
        (each k ["id" "class" "style"] (put (n :attrs) k nil))
        (when (n :attr-order) (put n :attr-order (filter |(not (index-of $ ["id" "class" "style"])) (n :attr-order))))
        verdict)
      false))
  (when (and (table? n) (n :children))
    (put n :children (seq [[i c] :pairs (n :children) :unless (clean (child-path path i) c resolve candidates)] c)))
  (or useless (empty-block? n)))

(defn article
  ```llm_readability's article of the page `document` (./web_html5's
  document, changed in place): {:node :title :lang}, the element (or the
  document) whose contents are the article, the page's title text and its
  language. `resolve` joins a relative target to the page's URL.```
  [document resolve]
  (def page @{:title @"" :lang ""})
  (preprocess document page)
  (def nodes @{})
  (def candidates @{})
  (defn score [path n]
    (put nodes path n)
    (when (candidate? n)
      (def s (content-score n))
      (def parent (parent-path path))
      (def grandparent (when parent (parent-path parent)))
      (defn found [p]
        (when (and p (nil? (candidates p)) (nodes p))
          (put candidates p @{:node (nodes p) :score (initial-score (nodes p))}))
        (candidates p))
      (defn add [c by] (when c (put c :score (+ (c :score) by))))
      (add (found parent) s)
      (add (found grandparent) (/ s 2))
      (add (candidates path) s)
      (add (when parent (candidates parent)) s)
      (add (when grandparent (candidates grandparent)) s))
    (when (and (table? n) (n :children)) (eachp [i c] (n :children) (score (child-path path i) c))))
  (score "/" document)
  (var top-path "/")
  (var top document)
  (var top-score 0)
  (each path (sort (keys candidates))
    (def c (candidates path))
    (put c :score (* (c :score) (- 1 (link-density (c :node)))))
    (when (> (c :score) top-score)
      (set top-path path) (set top (c :node)) (set top-score (c :score))))
  (clean top-path top resolve candidates)
  {:node top :title (string (page :title)) :lang (page :lang)})
