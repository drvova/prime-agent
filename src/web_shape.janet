# What a read gives back for an HTML page beyond the default markdown
# (pa-core's web_read/shape.rs over spider_transformations): `:format`
# picks CommonMark, plain text, the html2text layout (./web_html2text), the
# HTML itself or the page as well-formed XML, and `:transform` runs its
# content filters first (the article only, no page chrome, no images, no
# SVG, no scripts, styles or attributes, a root selector, an exclude
# selector). The default (markdown, no transform) is ./web_read's own
# renderer, untouched.
#
# A page nested deeper than `max-nesting` elements is refused for shaping
# and extraction, as pa-core refuses it for spider's recursive parsers.

(import ./web_read :as wr)
(import ./web_select :as select)
(import ./web_html2text :as html2text)

(def max-nesting "The deepest element nesting a page may have to be shaped or extracted from." 2000)
(def max-selector-chars "The longest selector a transform takes." 1000)
(def formats "The renderings `:format` takes." ["markdown" "commonmark" "text" "html2text" "html" "xml"])
(def- filters
  "The transform's flags and what each keeps out."
  {"readability" :readability "main-content" :main-content "filter-images" :images
   "filter-svg" :svg "clean-html" :clean-html})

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

(defn check-nesting
  "Raise when the tree `root` (./web_read's) nests deeper than `max-nesting` elements."
  [root]
  (when (> (root :nesting) max-nesting)
    (errorf "the page nests %d elements deep, past the %d spider's parsers are given; read it without format:, transform: or extraction"
            (root :nesting) max-nesting)))

# ------------------------------------------------------------------
# The tree back to HTML

(def- void-tags ["area" "base" "br" "col" "embed" "hr" "img" "input" "link" "meta" "param" "source" "track" "wbr"])

(defn to-html
  "The HTML of `node` (./web_read's tree): text as it was read, attribute values escaped."
  [node]
  (def out @"")
  (defn write [n]
    (if (string? n)
      (buffer/push out n)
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

(defn text-of
  ```The words of the tree under `node` (spider_transformations'
  extract_text): each text run but those of scripts, styles, SVG and
  noscript, joined by one space, a title's ended by a line break, then
  every run of whitespace made one space (a newline where it held one).```
  [node]
  (def out @"")
  (defn walk [n raw-line]
    (if (string? n)
      (let [t (string/triml n)]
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
  the page nests deeper than `max-nesting`.```
  [html resolve shaping]
  (def root (wr/parse-html html (inc max-nesting)))
  (check-nesting root)
  (def tree (if-let [t (shaping :transform)] (transformed root t) root))
  (def page-html (if (shaping :transform) (to-html tree) html))
  (def title ((wr/html->markdown html resolve) :title))
  {:title title
   :text (case (shaping :format)
           "markdown" ((wr/html->markdown page-html resolve) :markdown)
           "commonmark" (wr/commonmark ((wr/html->markdown page-html resolve) :markdown))
           "text" (text-of tree)
           "html2text" (html2text/render tree)
           "html" page-html
           "xml" (wr/to-xml page-html))})
