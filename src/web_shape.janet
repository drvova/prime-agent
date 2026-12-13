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
(import ./web_readability :as readability)
(import ./web_html5 :as html5)
(import ./web_url :as web-url)
(import ./web_html2md :as html2md)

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
  "The HTML of `node` (./web_read's tree): text as it was read, attributes in their order, values escaped."
  [node]
  (def out @"")
  (defn write [n]
    (cond
      (string? n) (buffer/push out n)
      (let [tag (n :tag)]
        (unless (= tag "#root")
          (buffer/push out "<" tag)
          (each k (or (n :attr-order) (sort (keys (n :attrs))))
            (when-let [v (get-in n [:attrs k])]
              (buffer/push out " " k "=\"" (string/replace-all "\"" "&quot;" (string/replace-all "&" "&amp;" v)) "\"")))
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

(defn- reader-page
  ```spider's reader page of the page `html` read from `url`: the article
  (./web_readability's, on html5ever's document) in its body, its title,
  language and `base` in its head, parsed again; its relative targets
  joined to `url` as the url crate joins them.```
  [html url]
  (def {:node node :title title :lang lang} (readability/article (html5/parse html) |(web-url/join url $)))
  (wr/parse-html
    (string "<html class=\"paper\"" (if (and lang (not (empty? lang))) (string " lang=\"" lang "\"") "") "><head>\n"
            "<meta name=\"disabled-adaptations\" content=\"watch\">\n"
            "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\">\n"
            "<meta name=\"viewport\" content=\"initial-scale=1\">\n"
            # As the url crate writes it: an origin alone ends in `/`.
            "<base href=\"" url (if (peg/match '(* (thru "://") (any (if-not (set "/?#") 1)) -1) url) "/" "") "\">\n"
            (if (empty? title) "" (string "<title>" title "</title>")) "\n"
            "<script>window.isReaderPage = true;</script>\n"
            "</head><body>\n"
            (html5/serialize node) "</body></html>")
    :depth (inc select/max-nesting)))

(defn- transformed
  "The tree `root` of the page `html` read from `url` after `transform` ({:filters :root :exclude}): a new tree."
  [root html url transform]
  (def on |(get-in transform [:filters $]))
  (var tree root)
  (when (on :readability) (set tree (reader-page html url)))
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

(def- namespaces {"svg" "http://www.w3.org/2000/svg" "math" "http://www.w3.org/1998/Math/MathML"
                  "xlink" "http://www.w3.org/1999/xlink" "xml" "http://www.w3.org/XML/1998/namespace"
                  "xmlns" "http://www.w3.org/2000/xmlns/"})

(defn- xml-escape [buf text]
  (each c text
    (case c
      38 (buffer/push buf "&amp;") 60 (buffer/push buf "&lt;") 62 (buffer/push buf "&gt;")
      34 (buffer/push buf "&quot;") 39 (buffer/push buf "&apos;")
      (buffer/push-byte buf c))))

(defn to-xml
  ```The page `html` as spider's XML (spider_transformations' html2xml over
  html5ever's document of the trimmed page): the document's nodes in
  order, the `html` element in the XHTML namespace, an element without
  children written `<name />`, a script's text in CDATA (escaped all the
  same, as spider writes it), comments escaped; an SVG or MathML element
  named by its namespace URI and local name, an attribute by its name
  without colons (an adjusted foreign one by its namespace URI's and local
  name's).```
  [html]
  (def out @"")
  (defn write [n]
    (cond
      (string? n) (xml-escape out n)
      (= (n :tag) "#comment") (do (buffer/push out "<!--") (xml-escape out (n :text)) (buffer/push out "-->"))
      (= (n :tag) "#doctype") (buffer/push out "<!DOCTYPE " (n :name) ">")
      (let [name (if-let [ns (n :ns)] (string (namespaces ns) ":" (n :tag)) (n :tag))]
        (buffer/push out "<" name)
        (when (= name "html") (buffer/push out " xmlns=\"http://www.w3.org/1999/xhtml\""))
        (each k (n :attr-order)
          (def qualified (if-let [ns (get-in n [:attr-ns k])]
                           (string (namespaces ns) ":" (if (= k "xmlns") k (last (string/split ":" k))))
                           k))
          (buffer/push out " " (string/replace-all ":" "" qualified) "=\"")
          (xml-escape out ((n :attrs) k))
          (buffer/push out "\""))
        (if (empty? (n :children))
          (buffer/push out " />")
          (let [cdata (= name "script")]
            (buffer/push out ">")
            (when cdata (buffer/push out "<![CDATA["))
            (each c (n :children) (write c))
            (buffer/push out (if cdata "]]>" "") "</" name ">"))))))
  (each n ((html5/parse (string/trim html)) :children) (write n))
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
  (markdown with links resolved by `resolve`, CommonMark as fast_html2md
  writes it). Raises when
  the page nests deeper than `web_select/max-nesting`. `url` is the page's
  (spider's example.net when it has none).```
  [html resolve shaping &named url]
  (def root (wr/parse-html html :depth (inc select/max-nesting)))
  (select/check-nesting root)
  (def tree (if-let [t (shaping :transform)] (transformed root html (or url "https://example.net/") t) root))
  (def page-html (if (shaping :transform) (to-html tree) html))
  (def title ((wr/html->markdown html resolve) :title))
  {:title title
   :text (case (shaping :format)
           "markdown" ((wr/html->markdown page-html resolve) :markdown)
           "commonmark" (html2md/convert page-html (or url "https://example.net/"))
           "text" (text-of tree)
           "html2text" (html2text/render (html5/parse page-html) (length page-html))
           "html" page-html
           "xml" (to-xml page-html))})
