# What a read gives back for an HTML page beyond the default markdown
# (pa-core's web_read/shape.rs over spider_transformations'
# transform_content_input): `:transform` runs spider's passes over the
# page's text in spider's order (the root and exclude selectors on
# html5ever's fragment of the page, the image, SVG and main-content
# filters on lol_html, readability on html5ever's document, clean_html on
# lol_html), then `:format` writes the result: CommonMark, plain text (on
# lol_html), the html2text layout (./web_html2text), the HTML itself or
# the page as well-formed XML. The default (markdown, no transform) is
# ./web_read's own renderer, untouched; markdown with a transform is that
# renderer over the transformed page, under the page's own title.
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
(import ./web_rewriter :as rw)
(import ./unicode_width :as uw)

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
  (each n ((html5/parse (uw/trim html)) :children) (write n))
  (string out))

(defn shape
  ```Shape the HTML page `html` as `shaping` (`parse`'s, non-nil) asks, as
  spider's transform_content_input does: {:title :text}, :title the
  page's own, :text the transformed page in the format (markdown, with
  links resolved by `resolve`, as ./web_read renders it; CommonMark as
  fast_html2md writes it). Raises when the page nests deeper than
  `web_select/max-nesting`. `url` is the page's (spider's example.net
  when it has none).```
  [html resolve shaping &named url]
  (select/check-nesting (wr/parse-html html :depth (inc select/max-nesting)))
  (def url (or url "https://example.net/"))
  (def t (or (shaping :transform) {:filters {}}))
  (def on |(get-in t [:filters $]))
  # The transforms, in spider's order (transform_content_input).
  (var page html)
  (when (or (t :root) (t :exclude))
    # Spider's selectors (get_html_with_selector_bytes, scraper over
    # html5ever's fragment parse of the page in a `body`): the first
    # element `root` matches as it was created (the whole page when none
    # does), then without what `exclude` matches under its `html` element.
    (set page
         (let [html page root (t :root) exclude (t :exclude)]
          (def outer |(html5/serialize @{:children @[$]} :scraper true))
          (var fragment (html5/parse html :fragment true))
          (var page nil)
          (when root
            # scraper's `Html::select` walks the node arena: creation order.
            (when-let [hit (first (sort-by |($ :created) (select/matching fragment (select/parse root))))]
              (if exclude
                (set fragment (html5/parse (outer hit) :fragment true))
                (set page (outer hit)))))
          (or page
              (let [top (find |(not (string/has-prefix? "#" ($ :tag))) (fragment :children))]
                (when exclude
                  (def hits (tabseq [el :in (select/matching top (select/parse exclude))] el true))
                  (defn prune [n]
                    (when-let [c (n :content)] (prune c))
                    (when (n :children)
                      (put n :children (filter |(not (hits $)) (n :children)))
                      (each c (n :children) (when (table? c) (prune c)))))
                  (prune top))
                (outer top))))))
  (when (or (on :images) (on :svg) (on :main-content))
    # Without the elements the filters drop (spider's clean_html_elements
    # on lol_html, unchanged when lol_html refuses the page): images and
    # pictures, SVG, and for the main content the nav, the first header of
    # its parent, the footer and each aside of the body after its first.
    (set page
         (let [html page filters (t :filters)]
          (def images (filters :images))
          (def svg (filters :svg))
          (def main (filters :main-content))
          (string (or (rw/rewrite html
                          :element (fn [el]
                                     (def name (el :name))
                                     (when (or (and images (index-of name ["img" "picture"]))
                                               (and svg (= name "svg"))
                                               (and main (or (index-of name ["nav" "footer"])
                                                             (and (= name "header") (el :first-of-type))
                                                             (and (= name "aside") (= (el :parent) "body")
                                                                  (not (el :first-of-type))))))
                                       (rw/remove-element el))))
              html)))))
  (when (on :readability)
    # llm_readability's reader page (`extractor::extract`): the article
    # (./web_readability's, on html5ever's document) in its body, its
    # title, language and `base` in its head; its relative targets joined
    # to `url` as the url crate joins them.
    (set page
         (let [html page]
          (def {:node node :title title :lang lang} (readability/article (html5/parse html) |(web-url/join url $)))
          (string "<html class=\"paper\"" (if (and lang (not (empty? lang))) (string " lang=\"" lang "\"") "") "><head>\n"
                  "<meta name=\"disabled-adaptations\" content=\"watch\">\n"
                  "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\">\n"
                  "<meta name=\"viewport\" content=\"initial-scale=1\">\n"
                  # As the url crate writes it: an origin alone ends in `/`.
                  "<base href=\"" url (if (peg/match '(* (thru "://") (any (if-not (set "/?#") 1)) -1) url) "/" "") "\">\n"
                  (if (empty? title) "" (string "<title>" title "</title>")) "\n"
                  "<script>window.isReaderPage = true;</script>\n"
                  "</head><body>\n"
                  (html5/serialize node) "</body></html>"))))
  (when (on :clean-html)
    # As spider's clean_html leaves it (on lol_html, unchanged when lol_html
    # refuses the page): no comments, scripts, styles, links or iframes, no
    # element whose style says `display:none` or whose id or class holds
    # `ad` or `tracking` (as written, case and all), and no meta but a
    # title or description.
    (set page
         (let [html page]
          (string (or (rw/rewrite html :comments :remove
                          :element (fn [el]
                                     (def has |(when-let [v (rw/attr el $0)] (string/find $1 v)))
                                     (when (or (index-of (el :name) ["script" "style" "link" "iframe"])
                                               (has "style" "display:none") (has "id" "ad") (has "class" "ad")
                                               (has "id" "tracking") (has "class" "tracking")
                                               (and (= (el :name) "meta")
                                                    (not (index-of (rw/attr el "name") ["title" "description"]))))
                                       (rw/remove-element el))))
              html)))))
  {:title ((wr/html->markdown html resolve) :title)
   :text (case (shaping :format)
           "markdown" ((wr/html->markdown page resolve) :markdown)
           "commonmark" (html2md/convert page url)
           "text"
           # Spider's extract_text on lol_html: each data or RCDATA chunk of
           # text while an element other than a script, style, SVG or noscript
           # is open, its leading whitespace dropped, joined by a space, an
           # RCDATA chunk (a title's, a textarea's) ended by a line break; then
           # fast_html2md's sift: leading ASCII whitespace dropped, each run of
           # it the first of the run (a CR LF a line break), U+00A0, U+202F and
           # U+2009 a space, a byte order mark dropped, trailing whitespace
           # dropped.
           (let [html page]
              (def words @"")
              (rw/rewrite html
                          :text-selectors [|(not (index-of $ ["script" "style" "svg" "noscript"]))]
                          :text (fn [chunk active]
                                  (when (and active (index-of (chunk :type) [:data :rcdata]))
                                    (def t (chunk :text))
                                    (var from 0)
                                    (while (and (< from (length t)) (uw/whitespace? ((uw/utf8-at t from) 0)))
                                      (+= from ((uw/utf8-at t from) 1)))
                                    (unless (= from (length t))
                                      (unless (or (empty? words) (string/has-suffix? " " words)) (buffer/push words " "))
                                      (buffer/push words (string/slice t from)))
                                    (when (= (chunk :type) :rcdata) (buffer/push words "\n")))))
              (def out @"")
              (def ascii-ws |(index-of $ [32 9 10 12 13]))
              (var i 0)
              (while (and (< i (length words)) (ascii-ws (words i))) (++ i))
              (var last-ws false)
              (var last-cr false)
              (while (< i (length words))
                (def b (words i))
                (if (< b 0x80)
                  (do
                    (++ i)
                    (cond
                      (not (ascii-ws b)) (do (set last-ws false) (set last-cr false) (buffer/push-byte out b))
                      (and (= b 10) last-cr) (do (buffer/push out "\n") (set last-cr false) (set last-ws false))
                      last-ws (set last-cr (= b 13))
                      (do (set last-ws true) (set last-cr (= b 13)) (buffer/push-byte out b))))
                  (let [len (cond (< b 0xE0) 2 (< b 0xF0) 3 4)
                        sequence (string/slice words i (min (length words) (+ i len)))]
                    (+= i len)
                    (set last-cr false)
                    (set last-ws (truthy? (index-of sequence ["\xC2\xA0" "\xE2\x80\xAF" "\xE2\x80\x89"])))
                    (buffer/push out (cond last-ws " " (= sequence "\xEF\xBB\xBF") "" sequence)))))
              (when last-ws (buffer/popn out 1))
              (string out))
           "html2text" (if (empty? page) "" (html2text/render (html5/parse page) (length page)))
           "html" page
           "xml" (to-xml page))})
