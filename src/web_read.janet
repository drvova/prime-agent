# HTML to readable markdown for `web-read`, and the markdown side: the
# outline of headings with their anchors, one heading's span (a section),
# and truncation at a line boundary that keeps a code fence closed.
#
# Ported from pa-core's `web_read/html.rs` and `web_read/markdown.rs`. A
# tolerant tag-soup tree builder (void and raw-text elements, the implied
# end tags of p/li/dt/dd/tr/td/th/option, stray end tags ignored) feeds a
# renderer that keeps what a reader cites: headings with their anchors
# (`## Usage {#usage}`: the heading's own id, else the id of the section
# that opens with it), code blocks with their language, tables, lists,
# quotes, inline code and links. It drops page chrome: nav, aside, scripts
# and styles, forms, dialogs, hidden and ARIA chrome regions, and, when the
# page has no main or article, its header and footer. It reads the page's
# `main` (or its only `article`) when it has one. Not ported: the site
# routes (arXiv, GitHub, Stack Exchange) and PDF bodies.

(def max-depth "Elements nested deeper than this are flattened into their parent." 256)

(def- void-tags ["area" "base" "br" "col" "embed" "hr" "img" "input" "link" "meta" "param" "source" "track" "wbr"])
(def- raw-tags ["script" "style" "textarea" "title" "xmp"])
(def- skipped-tags ["script" "style" "noscript" "template" "svg" "canvas" "iframe" "object" "embed" "form"
                    "button" "select" "input" "textarea" "nav" "aside" "dialog" "head" "link" "meta" "title"])
(def- chrome-roles ["navigation" "banner" "contentinfo" "complementary" "search" "dialog"])
(def- chrome-classes ["sidebar" "navbar" "breadcrumb" "breadcrumbs" "skip-link" "sr-only" "visually-hidden"
                      "headerlink" "vector-dropdown" "mw-editsection" "navbox" "header-anchor" "anchorjs-link"])
(def- block-tags ["address" "article" "blockquote" "body" "dd" "details" "div" "dl" "dt" "fieldset"
                  "figcaption" "figure" "footer" "h1" "h2" "h3" "h4" "h5" "h6" "header" "hr" "html" "li"
                  "main" "ol" "p" "pre" "section" "summary" "table" "ul"])
# A new element of the key's kind closes the open elements of these kinds
# at the top of the stack, innermost first, as HTML's tree construction
# does: a row closes the open cell and then the open row, and a block
# (HTML's list, a table aside: quirks mode keeps that in its paragraph)
# closes the open paragraph.
(def- implied-ends
  (merge (tabseq [t :in ["address" "article" "aside" "blockquote" "details" "dialog" "div" "dl" "fieldset"
                         "figcaption" "figure" "footer" "form" "h1" "h2" "h3" "h4" "h5" "h6" "header" "hgroup"
                         "hr" "main" "menu" "nav" "ol" "pre" "section" "ul"]]
           t ["p"])
         {"p" ["p"] "li" ["li"] "dt" ["dt" "dd"] "dd" ["dt" "dd"] "tr" ["td" "th" "tr"]
          "td" ["td" "th"] "th" ["td" "th"] "option" ["option"]}))

# ------------------------------------------------------------------
# Entities

(def- entities {"amp" "&" "lt" "<" "gt" ">" "quot" "\"" "apos" "'" "nbsp" " " "mdash" "—"
                "ndash" "–" "hellip" "…" "copy" "©" "rsquo" "’" "lsquo" "‘" "rdquo" "”" "ldquo" "“"
                "larr" "←" "rarr" "→" "times" "×" "middot" "·" "laquo" "«" "raquo" "»"})

(defn- utf8 [cp]
  (cond
    (< cp 0x80) (string/from-bytes cp)
    (< cp 0x800) (string/from-bytes (bor 0xC0 (brshift cp 6)) (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (string/from-bytes (bor 0xE0 (brshift cp 12)) (bor 0x80 (band (brshift cp 6) 0x3F))
                                      (bor 0x80 (band cp 0x3F)))
    (< cp 0x110000) (string/from-bytes (bor 0xF0 (brshift cp 18)) (bor 0x80 (band (brshift cp 12) 0x3F))
                                       (bor 0x80 (band (brshift cp 6) 0x3F)) (bor 0x80 (band cp 0x3F)))
    "\xEF\xBF\xBD"))

(def- entity-peg
  (peg/compile
    ~(% (any (+ (* "&#" (+ (* (set "xX") (/ (<- (between 1 6 :h)) ,|(utf8 (scan-number $ 16))))
                           (/ (<- (between 1 7 :d)) ,|(utf8 (scan-number $))))
                   ";")
                (* "&" (/ (<- (* :a (any :w))) ,|(get entities $ (string "&" $ ";"))) ";")
                (<- 1))))))

(defn decode-entities "Decode HTML character references." [s]
  (first (peg/match entity-peg s)))

# ------------------------------------------------------------------
# Tokens and the tree

(def- token-peg
  (peg/compile
    ~{:ws (any (set " \t\r\n\f"))
      :name (<- (* (range "az" "AZ") (any (+ (range "az" "AZ" "09") (set "-:_.")))))
      :aval (+ (* "\"" (<- (any (if-not "\"" 1))) "\"") (* "'" (<- (any (if-not "'" 1))) "'")
               (<- (some (if-not (+ (set " \t\r\n\f>") "/>") 1))))
      :attr (group (* :ws (<- (some (if-not (set " \t\r\n\f=>/") 1))) (? (* :ws "=" :ws :aval))))
      :open (/ (* "<" :name (group (any :attr)) :ws (any "/") (<- (? "")) ">")
               ,(fn [n a _] [:open (string/ascii-lower n) a]))
      :close (/ (* "</" :name (any (if-not ">" 1)) ">") ,|[:close (string/ascii-lower $)])
      :comment (/ (* "<!--" (<- (+ (to "-->") (any 1))) (? "-->")) ,|[:comment $])
      :doctype (/ (* "<!" (set "dD") (set "oO") (set "cC") (set "tT") (set "yY") (set "pP") (set "eE")
                     :ws (<- (any (if-not (set " \t\r\n\f>") 1))) (thru ">"))
                  ,|[:doctype (string/ascii-lower $)])
      # Any other <!...> or <?...> is a bogus comment, as HTML reads it.
      :skip (/ (+ (* "<!" (<- (to ">")) ">") (* "<" (<- (* "?" (to ">"))) ">")) ,|[:comment $])
      :text (/ (<- (some (if-not "<" 1))) ,|[:text $])
      :main (* (+ :comment :doctype :skip :close :open :text (/ (<- "<") ,|[:text $])) (position))}))

(defn- attrs-of [groups]
  (def t @{})
  (each g groups
    (def k (string/ascii-lower (g 0)))
    (unless (t k) (put t k (decode-entities (get g 1 "")))))
  t)

(defn parse-html
  ```The tree of `html`: the root element @{:tag :attrs :children :nesting},
  children elements (each with :attr-order, its attributes' names as
  written) and text strings; the root's :doctype is the name of the
  page's DOCTYPE when one comes before the document begins, and
  :doctype-at how many comments come before it. Elements nested deeper than `depth` (default
  `max-depth`) are flattened into their parent; :nesting is how deep the
  page nests, those included. With `comments`, a comment is a node
  @{:tag "#comment" :text :attrs :children} too; otherwise it is dropped.```
  [html &named depth comments]
  (default depth max-depth)
  (def lower (string/ascii-lower html))
  (def root @{:tag "#root" :attrs @{} :children @[] :nesting 0})
  (def stack @[root])
  # Elements opened past the bound and not yet closed.
  (var beyond 0)
  (var pos 0)
  (def n (length html))
  (defn top [] (last stack))
  (while (< pos n)
    (def m (peg/match token-peg html pos))
    (def tok (if (= (length m) 2) (m 0) nil))
    (def next-pos (last m))
    (set pos (if (> next-pos pos) next-pos (inc pos)))
    (when tok
      (case (tok 0)
        :text (array/push ((top) :children) (tok 1))
        :comment (when comments (array/push ((top) :children) @{:tag "#comment" :text (tok 1) :attrs @{} :children @[]}))
        # A DOCTYPE counts only before the document begins (HTML's initial
        # mode: nothing but comments and whitespace before it); its place
        # among those comments is :doctype-at.
        :doctype (when (and (nil? (root :doctype)) (= 1 (length stack))
                            (all |(if (string? $) (= "" (string/trim $ " \t\r\n\f")) (= ($ :tag) "#comment"))
                                 (root :children)))
                   (put root :doctype (tok 1))
                   (put root :doctype-at (count table? (root :children))))
        :open
        (let [[_ tag groups] tok]
          (when-let [ends (implied-ends tag)]
            (while (index-of ((top) :tag) ends) (array/pop stack)))
          (def el @{:tag tag :attrs (attrs-of groups) :children @[]
                    :attr-order (distinct (map |(string/ascii-lower ($ 0)) groups))})
          (array/push ((top) :children) el)
          (cond
            (index-of tag raw-tags)
            # Raw text runs to the element's end tag.
            (let [end (or (string/find (string "</" tag) lower pos) n)]
              (array/push (el :children) (string/slice html pos end))
              (set pos (if (< end n) (+ 1 (or (string/find ">" html end) (dec n))) n)))
            (index-of tag void-tags) nil
            # Past the depth bound an element's content goes to its parent.
            (< (length stack) depth) (array/push stack el)
            (++ beyond))
          (put root :nesting (max (root :nesting) (+ (length stack) beyond -1))))
        :close
        (let [tag (tok 1)
              at (find-index |(= ($ :tag) tag) (reverse stack))]
          # A stray end tag is ignored (or closes one opened past the bound).
          (cond
            (and at (< at (dec (length stack)))) (array/remove stack (- (length stack) at 1) (inc at))
            (and (nil? at) (pos? beyond)) (-- beyond))))))
  root)

(defn- find-all-tag [node tag out]
  (when (table? node)
    (if (= (node :tag) tag)
      (array/push out node)
      (each c (node :children) (find-all-tag c tag out))))
  out)

(defn- text-of [node]
  (if (string? node)
    node
    (if (index-of (node :tag) ["script" "style"]) ""
      (string/join (map text-of (node :children))))))

# ------------------------------------------------------------------
# Rendering

(defn- has-class? [el c] (index-of c (string/split " " (get-in el [:attrs "class"] ""))))

(defn- skipped? [el drop-chrome]
  (def a (el :attrs))
  (or (index-of (el :tag) skipped-tags)
      (not (nil? (a "hidden")))
      (= (a "aria-hidden") "true")
      (index-of (a "role") chrome-roles)
      (some |(has-class? el $) chrome-classes)
      (and drop-chrome (index-of (el :tag) ["header" "footer"]))))

(defn- collapse [s]
  (string/join (filter |(not= $ "") (string/split " " (string/replace-all "\n" " " (string/replace-all "\t" " " (string/replace-all "\r" "" s))))) " "))

(defn- render
  ```Render `root` (an element) as markdown, resolving link targets with
  `resolve` (fn [href] -> url or nil).```
  [root resolve drop-chrome]
  (var inline nil)
  (var blocks-of nil)
  (set inline
       (fn [node in-heading]
         (if (string? node)
           # Source line breaks are spaces; only <br> breaks a line.
           (string/replace-all "\n" " " (decode-entities node))
           (if (skipped? node drop-chrome) ""
             (let [kids (string/join (map |(inline $ in-heading) (node :children)))
                   t (string/trim (collapse kids))]
               (case (node :tag)
                 "a" (let [href (get-in node [:attrs "href"])
                           url (when href (if (string/has-prefix? "#" href) href (resolve href)))]
                       (if (and url (not in-heading) (not= t "")) (string "[" t "](" url ")") kids))
                 "code" (if (= t "") "" (string "`" (string/trim (decode-entities (text-of node))) "`"))
                 "kbd" (if (= t "") "" (string "`" t "`"))
                 "strong" (if (= t "") "" (string "**" t "**"))
                 "b" (if (= t "") "" (string "**" t "**"))
                 "em" (if (= t "") "" (string "*" t "*"))
                 "i" (if (= t "") "" (string "*" t "*"))
                 "br" "\n"
                 "img" (let [alt (get-in node [:attrs "alt"] "")] (if (= alt "") "" (string "![" alt "]")))
                 kids))))))
  (defn inline-text [nodes in-heading]
    (string/join (map |(string/trim (collapse $)) (string/split "\n" (string/join (map |(inline $ in-heading) nodes)))) "\n"))
  (defn code-block [el]
    (def code (find |(and (table? $) (= ($ :tag) "code")) (el :children)))
    (def lang (when code
                (when-let [c (find |(string/has-prefix? "language-" $) (string/split " " (get-in code [:attrs "class"] "")))]
                  (string/slice c 9))))
    (def body (string/trimr (decode-entities (text-of el)) "\n"))
    (string "```" (or lang "") "\n" body "\n```"))
  (defn table-block [el]
    (def rows (find-all-tag el "tr" @[]))
    (def cells (seq [r :in rows]
                 (seq [c :in (r :children) :when (and (table? c) (index-of (c :tag) ["td" "th"]))]
                   (string/replace-all "|" "\\|" (inline-text (c :children) false)))))
    (def cells (filter |(not (empty? $)) cells))
    (unless (empty? cells)
      (def width (max ;(map length cells)))
      (def line |(string "| " (string/join (array/concat (array ;$) (array/new-filled (- width (length $)) "")) " | ") " |"))
      (string/join [(line (first cells)) (line (array/new-filled width "---")) ;(map line (slice cells 1))] "\n")))
  (defn list-block [node marker out]
    (def items (seq [[i li] :pairs (filter |(and (table? $) (= ($ :tag) "li")) (node :children))
                     :let [m (marker i)
                           body (string/join (blocks-of (li :children) @[] nil) "\n")]
                     :unless (= body "")]
                 (string m (string/replace-all "\n" (string "\n" (string/repeat " " (length m))) body))))
    (unless (empty? items) (array/push out (string/join items "\n"))))
  (set blocks-of
       (fn [nodes out section-id]
         (def buf @"")
         (defn flush []
           (def t (inline-text [(string buf)] false))
           (unless (= (string/trim t) "") (array/push out (string/trim t)))
           (buffer/clear buf))
         (var opened-section section-id)
         (each node nodes
           (cond
             (string? node) (buffer/push buf (inline node false))
             (skipped? node drop-chrome) nil
             (not (index-of (node :tag) block-tags)) (buffer/push buf (inline node false))
             (do
               (flush)
               (def tag (node :tag))
               (case tag
                 "pre" (array/push out (code-block node))
                 "table" (when-let [t (table-block node)] (array/push out t))
                 "hr" (array/push out "---")
                 "p" (let [t (inline-text (node :children) false)] (unless (= t "") (array/push out t)))
                 "blockquote" (let [inner (blocks-of (node :children) @[] nil)]
                                (unless (empty? inner)
                                  (array/push out (string/join (map |(string "> " $) (string/split "\n" (string/join inner "\n\n"))) "\n"))))
                 "ul" (list-block node (fn [_] "- ") out)
                 "ol" (list-block node |(string (inc $) ". ") out)
                 (if-let [level (and (= 2 (length tag)) (= (tag 0) 104) (scan-number (string/slice tag 1)))]
                   (let [t (inline-text (node :children) true)
                         id (or (get-in node [:attrs "id"]) opened-section)]
                     (set opened-section nil)
                     (unless (= t "")
                       (array/push out (string (string/repeat "#" level) " " t (if id (string " {#" id "}") "")))))
                   # A section's id anchors the heading it opens with.
                   (blocks-of (node :children) out (when (= tag "section") (get-in node [:attrs "id"]))))))))
         (flush)
         out))
  (string/join (blocks-of (root :children) @[] nil) "\n\n"))

(defn html->markdown
  ```Read HTML as {:title :markdown}: the page's main (or only article)
  rendered, its chrome dropped; links resolved by `resolve`.```
  [html resolve]
  (def root (parse-html html))
  (def title (when-let [t (first (find-all-tag root "title" @[]))] (string/trim (collapse (decode-entities (text-of t))))))
  (def mains (find-all-tag root "main" @[]))
  (def articles (find-all-tag root "article" @[]))
  (def [body drop-chrome]
    (cond (not (empty? mains)) [(first mains) false]
          (= 1 (length articles)) [(first articles) false]
          [(or (first (find-all-tag root "body" @[])) root) true]))
  {:title (when (and title (not= title "")) title) :markdown (render body resolve drop-chrome)})

(defn commonmark
  "`markdown` (html->markdown's) as plain CommonMark: its headings' `{#id}` anchors dropped."
  [markdown]
  (string/join (seq [line :in (string/split "\n" markdown)]
                 (if-let [[head] (and (string/has-prefix? "#" line)
                                      (peg/match '(* (<- (to (* " {#" (some (if-not "}" 1)) "}" -1)))) line))]
                   head
                   line))
               "\n"))

# ------------------------------------------------------------------
# Markdown: outline, sections, truncation

(defn- fence? [line] (string/has-prefix? "```" (string/triml line)))

(defn- slug [text]
  (def out @"")
  (each c (string/ascii-lower text)
    (cond (or (<= 97 c 122) (<= 48 c 57) (= c 95) (= c 45) (>= c 128)) (buffer/push-byte out c)
          (= c 32) (buffer/push-byte out 45)))
  (string out))

(defn outline
  ```The headings of `markdown` outside code fences: [{:level :text :anchor
  :line}], the anchor being a heading's `{#id}` or else its GitHub slug
  (repeats numbered -1, -2, ...).```
  [markdown]
  (def seen @{})
  (var in-fence false)
  (def out @[])
  (eachp [i line] (string/split "\n" markdown)
    (if (fence? line)
      (set in-fence (not in-fence))
      (unless in-fence
        (when-let [m (peg/match ~(* (<- (between 1 6 "#")) " " (<- (any 1))) line)]
          (def [hashes rest] m)
          (def explicit (peg/match ~(* (<- (any (if-not (* " {#" (some (if-not "}" 1)) "}" -1) 1))) " {#" (<- (some (if-not "}" 1))) "}" -1) rest))
          (def text (if explicit (explicit 0) rest))
          (def anchor
            (or (when explicit (explicit 1))
                (let [base (slug text) n (get seen base 0)]
                  (put seen base (inc n))
                  (if (zero? n) base (string base "-" n)))))
          (array/push out {:level (length hashes) :text text :anchor anchor :line i})))))
  out)

(defn select-section
  ```The span of the heading anchored `anchor` (a leading # is dropped): from
  its line to the next heading at its level or above; nil when no heading
  has that anchor.```
  [markdown heads anchor]
  (def anchor (string/triml anchor "#"))
  (when-let [at (find-index |(= ($ :anchor) anchor) heads)]
    (def h (heads at))
    (def next (find |(<= ($ :level) (h :level)) (slice heads (inc at))))
    (def lines (string/split "\n" markdown))
    (string/trimr (string/join (slice lines (h :line) (if next (next :line) (length lines))) "\n"))))

(defn truncate
  "The markdown cut to at most `max-chars` at a line boundary, closing a code fence the cut leaves open: [text truncated?]."
  [markdown max-chars]
  (if (<= (length markdown) max-chars)
    [markdown false]
    (do
      (def kept @[])
      (var size 0)
      (var in-fence false)
      (var done false)
      (each line (string/split "\n" markdown)
        (unless done
          (def grown (if (empty? kept) (length line) (+ size 1 (length line))))
          (if (> grown max-chars)
            (set done true)
            (do (array/push kept line)
              (set size grown)
              (when (fence? line) (set in-fence (not in-fence)))))))
      (when in-fence (array/push kept "```"))
      [(string/join kept "\n") true])))

(def- head-tags "Elements HTML puts in the head while the body has not begun."
  ["base" "basefont" "bgsound" "link" "meta" "noscript" "script" "style" "template" "title"])

(defn html5-document
  ```The page `root` as html5ever's tree construction builds its document:
  [before html], the comments before the document's element and one `html`
  element holding a `head` and a `body` (head elements before the body
  begins in the head, whitespace between them in `html`, the rest in the
  body), and the rows a table holds directly in a `tbody` (a cell outside
  a row in a `tr`). The page's elements are moved, not copied.```
  [root]
  (def html-el (find |(and (table? $) (= ($ :tag) "html")) (root :children)))
  (def head @{:tag "head" :attrs @{} :children @[]})
  (def body @{:tag "body" :attrs @{} :children @[]})
  (def html @{:tag "html" :attrs (if html-el (html-el :attrs) @{}) :attr-order (get html-el :attr-order)
              :children @[]})
  (def before @[])
  (var mode :before-head)
  (defn blank? [n] (and (string? n) (= "" (string/trim n " \t\r\n\f"))))
  (defn take-attrs [from to]
    (eachp [k v] (from :attrs) (unless (get-in to [:attrs k]) (put (to :attrs) k v)))
    (put to :attr-order (distinct [;(or (to :attr-order) []) ;(or (from :attr-order) [])])))
  (defn place [n]
    (def tag (when (table? n) (n :tag)))
    (cond
      (= tag "html") (each c (n :children) (place c))
      (= tag "head")
      (if (= mode :before-head)
        (do (set mode :in-head) (take-attrs n head)
          (each c (n :children) (place c))
          (when (= mode :in-head) (set mode :after-head)))
        (each c (n :children) (place c)))
      (= tag "body") (do (set mode :in-body) (take-attrs n body) (each c (n :children) (place c)))
      (= mode :in-body) (array/push (body :children) n)
      (blank? n) (case mode
                   :in-head (array/push (head :children) n)
                   :after-head (array/push (html :children) n))
      (= tag "#comment") (array/push (if (= mode :in-head) (head :children) (html :children)) n)
      (index-of tag head-tags) (do (when (= mode :before-head) (set mode :in-head)) (array/push (head :children) n))
      # Text's leading whitespace stays where whitespace goes; the rest begins the body.
      (and (string? n) (not= n (string/triml n " \t\r\n\f")))
      (let [rest (string/triml n " \t\r\n\f")]
        (place (string/slice n 0 (- (length n) (length rest))))
        (place rest))
      (do (set mode :in-body) (array/push (body :children) n))))
  # html5ever's "in table" mode: a table's own rows (whitespace and comments
  # among them) go in an implied tbody, and a cell outside a row in an
  # implied tr there. Foreign (SVG, MathML) content has no tables.
  (defn rows-in-tbody [n]
    (when (and (table? n) (not (index-of (n :tag) ["svg" "math"])))
      (each c (n :children) (rows-in-tbody c))
      (when (= (n :tag) "table")
        (var tbody nil)
        (var row nil)
        (def kept @[])
        (each c (n :children)
          (def tag (when (table? c) (c :tag)))
          (cond
            (index-of tag ["tr" "td" "th"])
            (do
              (unless tbody
                (set tbody @{:tag "tbody" :attrs @{} :attr-order @[] :children @[]})
                (array/push kept tbody))
              (if (= tag "tr")
                (do (set row nil) (array/push (tbody :children) c))
                (do
                  (unless row
                    (set row @{:tag "tr" :attrs @{} :attr-order @[] :children @[]})
                    (array/push (tbody :children) row))
                  (array/push (row :children) c))))
            (and tbody (or (= tag "#comment") (and (string? c) (= "" (string/trim c " \t\r\n\f")))))
            (array/push ((or row tbody) :children) c)
            (do (set tbody nil) (set row nil) (array/push kept c))))
        (put n :children kept))))
  # Before the document's element starts, a comment stays beside it and
  # whitespace is dropped, as html5ever's "before html" mode does.
  (var started false)
  (each c (root :children)
    (cond
      (and (not started) (blank? c)) nil
      (and (not started) (table? c) (= (c :tag) "#comment")) (array/push before c)
      (do (set started true) (place c))))
  (rows-in-tbody body)
  (array/insert (html :children) 0 head)
  (array/push (html :children) body)
  [before html])
