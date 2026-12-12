# What a read gives back for an HTML page beyond the default markdown
# (pa-core's web_read/shape.rs over spider_transformations): `:format`
# picks CommonMark, plain text, the html2text layout (./web_html2text), the
# HTML itself or the page as well-formed XML, and `:transform` runs its
# content filters first (the article only, no page chrome, no images, no
# SVG, no scripts, styles or attributes, a root selector, an exclude
# selector). The default (markdown, no transform) is ./web_read's own
# renderer, untouched.
#
# A page nested deeper than `web_select/max-nesting` elements is refused for shaping
# and extraction, as pa-core refuses it for spider's recursive parsers.

(import ./web_read :as wr)
(import ./web_select :as select)
(import ./web_html2text :as html2text)

(def max-selector-chars "The longest selector a transform takes." 1000)
(def formats "The renderings `:format` takes." ["markdown" "commonmark" "text" "html2text" "html" "xml"])
(def- filters
  "The transform's flags and what each keeps out."
  {"readability" :readability "main-content" :main-content "filter-images" :images
   "filter-svg" :svg "clean-html" :clean-html})

(defn language
  "The language a fenced (code) view of `format` is labelled with; nil for markdown and CommonMark, which read as markdown."
  [format]
  (case format "text" "text" "html2text" "text" "html" "html" "xml" "xml" nil))

(defn parse
  ```The shaping `format` (a name, or nil for markdown) and `transform` (a
  dictionary of options, or nil) ask of a `who` call ("web.read",
  "web.crawl"): {:format :transform {:filters {...} :root :exclude}}, or
  nil for the default. Raises with pa-core's words for a format there is no
  output for, an unknown transform key, or a selector that is not CSS.```
  [who format transform]
  (def format (when format (string format)))
  (when (and format (not (index-of format formats)))
    (errorf "%s format must be markdown, commonmark, text, html2text, html or xml; got %j" who format))
  (def t @{:filters @{}})
  (when transform
    (unless (dictionary? transform) (errorf "%s transform must be a hash of options" who))
    (eachp [k v] transform
      (def key (string k))
      (cond
        (filters key) (if (boolean? v)
                        (put (t :filters) (filters key) (when v true))
                        (errorf "%s transform %s must be #t or #f" who key))
        (index-of key ["root" "exclude"])
        (let [sel (when (string? v) (string/trim v))]
          (when (or (nil? sel) (empty? sel)) (errorf "%s transform %s must be a CSS selector" who key))
          (when (or (> (length sel) max-selector-chars) (nil? (select/parse sel)))
            (errorf "%s transform %s: %j is not a CSS selector" who key sel))
          (put t (keyword key) sel))
        (errorf "%s transform has no %j; it takes readability, main-content, filter-images, filter-svg, clean-html, root and exclude"
                who key))))
  (def transformed (or (t :root) (t :exclude) (not (empty? (t :filters)))))
  (when (or transformed (and format (not= format "markdown")))
    {:format (or format "markdown")
     :transform (when transformed {:filters (table/to-struct (t :filters)) :root (t :root) :exclude (t :exclude)})}))

# ------------------------------------------------------------------
# The tree back to HTML

(def- void-tags ["area" "base" "br" "col" "embed" "hr" "img" "input" "link" "meta" "param" "source" "track" "wbr"])

(defn to-html
  "The HTML of `node` (./web_read's tree): text as it was read, attribute values escaped."
  [node]
  (def out @"")
  (defn write [n]
    (cond
      (string? n) (buffer/push out n)
      (= (n :tag) "#comment") (buffer/push out "<!--" (n :text) "-->")
      (let [tag (n :tag)]
        (unless (= tag "#root")
          (buffer/push out "<" tag)
          (eachp [k v] (n :attrs)
            (buffer/push out " " k "=\"" (string/replace-all "\"" "&quot;" (string/replace-all "&" "&amp;" v)) "\""))
          (buffer/push out ">"))
        (each c (n :children) (write c))
        (unless (or (= tag "#root") (index-of tag void-tags)) (buffer/push out "</" tag ">")))))
  (write node)
  (string out))

# ------------------------------------------------------------------
# Transforms

(defn- strip
  "Drop from the tree under `node` every element `drop?` says to, and (with `clean`) comments' kin and attributes."
  [node drop? clean]
  (put node :children
       (seq [c :in (node :children) :unless (and (table? c) (drop? c))]
         (when (and clean (table? c))
           (put c :attrs (tabseq [[k v] :pairs (c :attrs) :when (index-of k ["href" "src" "alt" "title"])] k v)))
         (when (table? c) (strip c drop? clean))
         c))
  node)

(defn- text-length [node]
  (if (string? node) (length (string/trim node)) (sum (map text-length (node :children)))))

(defn- elements-of [node tags out]
  (each c (node :children)
    (when (table? c)
      (when (index-of (c :tag) tags) (array/push out c))
      (elements-of c tags out)))
  out)

(defn- readable
  ```The article of the page `root`: its title and the one element holding
  the most paragraph text (an only article or a main first), without the
  chrome inside it (Mozilla readability's choice, in short).```
  [root]
  (def title (first (elements-of root ["title"] @[])))
  (def articles (elements-of root ["article"] @[]))
  (def mains (elements-of root ["main"] @[]))
  (def body (or (first (elements-of root ["body"] @[])) root))
  (def chosen
    (cond
      (= 1 (length articles)) (first articles)
      (not (empty? mains)) (first mains)
      (do
        (def candidates (elements-of body ["div" "section" "td"] @[body]))
        (var best body)
        (var score -1)
        (each c candidates
          (def s (sum (map text-length (filter |(and (table? $) (= ($ :tag) "p")) (c :children)))))
          (when (> s score) (set best c) (set score s)))
        best)))
  (strip chosen |(index-of ($ :tag) ["nav" "aside" "footer" "header" "form" "script" "style" "noscript"]) false)
  @{:tag "#root" :attrs @{} :nesting 0
    :children @[@{:tag "html" :attrs @{}
                  :children @[@{:tag "head" :attrs @{} :children (if title @[title] @[])}
                              @{:tag "body" :attrs @{} :children @[chosen]}]}]})

(defn- transformed
  "The tree `root` after `transform` ({:filters :root :exclude}): a new tree."
  [root transform]
  (def on |(get-in transform [:filters $]))
  (var tree root)
  (when (on :readability) (set tree (readable tree)))
  (when (on :clean-html)
    (set tree (strip tree |(index-of ($ :tag) ["script" "style" "noscript" "template"]) true)))
  (when (on :main-content)
    (set tree (strip tree |(or (index-of ($ :tag) ["nav" "header" "footer" "aside"])
                               (index-of (get-in $ [:attrs "role"]) ["navigation" "banner" "contentinfo" "complementary"]))
                     false)))
  (when (on :images) (set tree (strip tree |(index-of ($ :tag) ["img" "picture"]) false)))
  (when (on :svg) (set tree (strip tree |(= ($ :tag) "svg") false)))
  (when-let [sel (transform :root)]
    (def parsed (select/parse sel))
    (set tree @{:tag "#root" :attrs @{} :nesting 0
                :children (if-let [hit (first (select/matching tree parsed))] @[hit] @[])}))
  (when-let [sel (transform :exclude)]
    (def hits (select/matching tree (select/parse sel)))
    (set tree (strip tree |(index-of $ hits) false)))
  tree)

# ------------------------------------------------------------------
# Formats

(def- head-tags "Elements HTML puts in the head while the body has not begun."
  ["base" "basefont" "bgsound" "link" "meta" "noscript" "script" "style" "template" "title"])
(def- foreign {"svg" "http://www.w3.org/2000/svg" "math" "http://www.w3.org/1998/Math/MathML"})
(def- foreign-attributes
  {"xlink" "http://www.w3.org/1999/xlink" "xml" "http://www.w3.org/XML/1998/namespace"})

(defn- xml-escape [buf text]
  (each c text
    (case c
      38 (buffer/push buf "&amp;") 60 (buffer/push buf "&lt;") 62 (buffer/push buf "&gt;")
      34 (buffer/push buf "&quot;") 39 (buffer/push buf "&apos;")
      (buffer/push-byte buf c))))

(defn to-xml
  ```The tree `root` as spider's XML (spider_transformations' html2xml over
  html5ever's document): the DOCTYPE, then one `html` element in the XHTML
  namespace holding a `head` and a `body` as HTML's tree construction
  places the page's nodes (head elements before the body begins in the
  head, whitespace between them in `html`, the rest in the body); an
  element without children written `<name />`, a script's text in CDATA
  (escaped all the same, as spider writes it), comments kept, an
  attribute's name without its colons. An SVG or MathML element is named
  by its namespace URI and local name, and a foreign xlink:, xml: or xmlns
  attribute by its namespace's, as spider writes html5ever's names.```
  [root]
  (def html-el (find |(and (table? $) (= ($ :tag) "html")) (root :children)))
  (def head @{:tag "head" :attrs @{} :children @[]})
  (def body @{:tag "body" :attrs @{} :children @[]})
  (def html @{:tag "html" :attrs (if html-el (html-el :attrs) @{}) :attr-order (get html-el :attr-order)
              :children @[]})
  (def before @[])
  (var mode :before-head)
  (defn blank? [n] (and (string? n) (= "" (string/trim n " \t\r\n\f"))))
  (defn into-body [n] (set mode :in-body) (array/push (body :children) n))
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
      (into-body n)))
  # Before the document's element starts, a comment stays beside it and
  # whitespace is dropped, as html5ever's "before html" mode does.
  (var started false)
  (each c (root :children)
    (cond
      (and (not started) (blank? c)) nil
      (and (not started) (table? c) (= (c :tag) "#comment")) (array/push before c)
      (do (set started true) (place c))))
  (array/insert (html :children) 0 head)
  (array/push (html :children) body)
  (def out @"")
  (defn write [n ns raw]
    (cond
      (string? n) (xml-escape out (if raw n (wr/decode-entities n)))
      (= (n :tag) "#comment") (do (buffer/push out "<!--") (xml-escape out (n :text)) (buffer/push out "-->"))
      (let [tag (n :tag)
            ns (or (foreign tag) ns)
            name (if ns (string ns ":" tag) tag)
            attrs (n :attrs)]
        (buffer/push out "<" name)
        (when (= n html) (buffer/push out " xmlns=\"http://www.w3.org/1999/xhtml\""))
        (each k (or (n :attr-order) (sort (keys attrs)))
          (when-let [v (attrs k)]
            (def [prefix local] (let [at (string/find ":" k)] (if at [(string/slice k 0 at) (string/slice k (inc at))] [nil k])))
            # html5ever's name in foreign content: xlink:, xml: and xmlns attributes namespaced.
            (def qualified (cond (nil? ns) k
                                 (= k "xmlns") "http://www.w3.org/2000/xmlns/:xmlns"
                                 (= prefix "xmlns") (string "http://www.w3.org/2000/xmlns/:" local)
                                 (foreign-attributes prefix) (string (foreign-attributes prefix) ":" local)
                                 k))
            (buffer/push out " " (string/replace-all ":" "" qualified) "=\"")
            (xml-escape out v)
            (buffer/push out "\"")))
        (if (empty? (n :children))
          (buffer/push out " />")
          (let [cdata (= tag "script")]
            (buffer/push out ">")
            (when cdata (buffer/push out "<![CDATA["))
            (each c (n :children) (write c ns (index-of tag ["script" "style" "xmp" "iframe" "noembed" "noframes"])))
            (buffer/push out (if cdata "]]>" "") "</" name ">"))))))
  (when-let [d (root :doctype)] (buffer/push out "<!DOCTYPE " d ">"))
  (each c before (write c nil false))
  (write html nil false)
  (string out))

(defn text-of
  ```The words of the tree under `node` (spider_transformations'
  extract_text): each text run but those of scripts, styles, SVG and
  noscript, joined by one space, a title's ended by a line break, then
  every run of whitespace made one space (a newline where it held one).```
  [node]
  (def out @"")
  (defn walk [n raw-line]
    (if (string? n)
      (let [t (string/triml (wr/decode-entities n))]
        (unless (empty? t)
          (unless (or (empty? out) (string/has-suffix? " " out)) (buffer/push out " "))
          (buffer/push out t))
        (when raw-line (buffer/push out "\n")))
      (unless (index-of (n :tag) ["script" "style" "svg" "noscript"])
        (each c (n :children) (walk c (index-of (n :tag) ["title" "textarea"]))))))
  (walk node false)
  # The whitespace sifter: a run with a newline is a newline, else a space.
  (string/trim
    (string/join
      (peg/match ~(any (+ (/ (<- (some (set " \t\r\n\f"))) ,|(if (string/find "\n" $) "\n" " ")) (<- 1))) out))))

(defn shape
  ```Shape the HTML page `html` as `shaping` (`parse`'s, non-nil) asks:
  {:title :text}, :title the page's own, :text the page in the format
  (markdown and CommonMark with links resolved by `resolve`). Raises when
  the page nests deeper than `web_select/max-nesting`.```
  [html resolve shaping]
  (def root (wr/parse-html html :depth (inc select/max-nesting) :comments (= (shaping :format) "xml")))
  (select/check-nesting root)
  (def tree (if-let [t (shaping :transform)] (transformed root t) root))
  (def page-html (if (shaping :transform) (to-html tree) html))
  (def title ((wr/html->markdown html resolve) :title))
  {:title title
   :text (case (shaping :format)
           "markdown" ((wr/html->markdown page-html resolve) :markdown)
           "commonmark" (wr/commonmark ((wr/html->markdown page-html resolve) :markdown))
           "text" (text-of tree)
           "html2text" (html2text/render tree (length page-html))
           "html" page-html
           "xml" (to-xml tree))})
