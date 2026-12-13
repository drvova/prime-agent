# Shaping a page and extracting from it (pa-core's web_read/shape/tests.rs
# and web_crawl/extract/tests.rs): each format is the page's rendering, a
# transform runs on the HTML first, a page nested past the bound and an
# unknown option are refused by name; `web-read` fences a code view and
# notes a page it does not shape; selectors find CSS and XPath values on
# HTML given as text, and the values' bounds hold.

(use ./harness)
(import ../src/web :as web)
(import ../src/web_shape :as shape)
(import ../src/web_select :as select)
(import ../src/dsl :as dsl)
(import ../src/types :as types)
(import ../src/std/http :as http)

(def page "<!doctype html><html><head><title>Shaped</title></head><body><nav><a href=\"/\">Home</a></nav><article><h1>The article</h1><p>Its <b>first</b> paragraph.</p><aside class=\"ad\">Buy now</aside></article><footer>Footer text</footer></body></html>")

(defn- shaped [format transform]
  (shape/shape page |(string "https://example.org" $) (shape/parse "web.read" format transform)))

# Text, html2text and html are spider's renderings of the page.
(deftest each-format-is-spiders-rendering-of-the-page
  (is= [{:title "Shaped" :text "Shaped\nHome The article Its first paragraph. Buy now Footer text"}
        "[Home][1]\n\n# The article\n\nIts first paragraph.\n\nBuy nowFooter text\n\n[1]: /\n"
        page]
       [(shaped "text" nil) ((shaped "html2text" nil) :text) ((shaped "html" nil) :text)]))

# A table in html2text is drawn as spider's html2text draws it: each
# column as wide as its text, a cell that spans two shares their width,
# the rows ruled and the rules joined at the columns.
(deftest html2text-draws-a-table-with-ruled-rows-and-joined-columns
  (def html "<table><tr><th>Name</th><th>Size of it</th></tr><tr><td>alpha</td><td>1</td></tr><tr><td colspan=\"2\">both cols here</td></tr></table>")
  (is= (string "───────┬──────────\n"
               "Name   │Size of it\n"
               "───────┼──────────\n"
               "alpha  │1         \n"
               "───────┴──────────\n"
               "both cols here    \n"
               "──────────────────\n")
       ((shape/shape html identity (shape/parse "web.read" "html2text" nil)) :text)))

# Text is spider's extract_text: lol_html's text chunks as the page writes
# them, so a character reference stays as written (checked against the
# Rust build; html5ever's decoded text was used before).
(deftest text-keeps-the-pages-character-references-as-lol-html-reads-them
  (is= {:text "a &lt;b&gt; &amp; c"}
       (shape/shape "<html><body><p>a &lt;b&gt; &amp; c</p></body></html>" identity (shape/parse "web.read" "text" nil))))

# A root and an exclude selector leave the article without its aside, under
# the page's own title, and readability keeps the article's words only.
(deftest a-transform-runs-before-the-format
  (is= [{:title "Shaped" :text "# The article\n\nIts **first** paragraph."}
        "Shaped\nThe article Its first paragraph."]
       [(shaped nil {:root "article" :exclude ".ad"}) ((shaped "text" {:readability true}) :text)]))

# Readability is llm_readability's: the sidebar goes by its class, the
# story's paragraphs outscore it, the share list of links is dropped, the
# targets are resolved, and the page is spider's reader page around it.
(deftest readability-scores-the-article-as-mozillas-readability
  (def page (string "<html lang=\"en\"><head><title>Post</title></head><body>"
                    "<div class=\"sidebar\"><p>Sidebar text that is long, longer, and longer still, with commas, many commas, and more.</p></div>"
                    "<div id=\"story\"><p>First, the story begins here. It goes on, and on.</p>"
                    "<p>Then it ends, with <a href=\"/more\">a link</a> and <img src=\"pic.png\" alt=\"pic\">.</p>"
                    "<ul class=\"share\"><li><a href=\"https://x.test/\">Share</a></li></ul></div></body></html>"))
  (is= (string "<html class=\"paper\" lang=\"en\"><head>\n"
               "<meta name=\"disabled-adaptations\" content=\"watch\">\n"
               "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\">\n"
               "<meta name=\"viewport\" content=\"initial-scale=1\">\n"
               "<base href=\"https://example.org/post\">\n"
               "<title>Post</title>\n"
               "<script>window.isReaderPage = true;</script>\n"
               "</head><body>\n"
               "<p>First, the story begins here. It goes on, and on.</p>"
               "<p>Then it ends, with <a href=\"https://example.org/more\">a link</a> and <img src=\"https://example.org/pic.png\" alt=\"pic\">.</p>"
               "</body></html>")
       ((shape/shape page |(web/resolve-url "https://example.org/post" $) (shape/parse "web.read" "html" {"readability" true})
                     :url "https://example.org/post")
         :text)))

# The reader page's base is the page's URL as spider's url crate writes
# it, an origin ending in `/` (a regression: it was written as given).
(deftest the-reader-pages-base-is-the-url-as-spider-writes-it
  (is= @["<base href=\"https://example.org/\">" "<base href=\"https://example.org/a?b\">"]
       (seq [url :in ["https://example.org" "https://example.org/a?b"]]
         (def text ((shape/shape "<p>Some text, here.</p>" identity (shape/parse "web.read" "html" {"readability" true}) :url url) :text))
         (string/slice text (string/find "<base" text) (inc (string/find ">" text (string/find "<base" text)))))))

# spider's parsers recurse with the nesting, so a deeper page is refused,
# for shaping and for extraction alike.
(deftest a-page-nested-past-the-bound-is-refused
  (def deep (string "<html><body>" (string/repeat "<div>" (+ select/max-nesting 10)) "</body></html>"))
  (def says (string "the page nests " (+ select/max-nesting 12) " elements deep, past the " select/max-nesting
                    " spider's parsers are given; read it without format:, transform: or extraction"))
  (is= [[false says] [false says]]
       [(protect (shape/shape deep identity (shape/parse "web.read" "text" nil)))
        (protect (select/extract deep {"d" "div"}))]))

(deftest unknown-formats-and-transforms-are-refused
  (is= [[false "web.read format must be markdown, commonmark, text, html2text, html or xml; got \"pdf\""]
        [false "web.read transform has no \"main_content\"; it takes readability, main-content, filter-images, filter-svg, clean-html, root and exclude"]
        [false "web.read transform root: \"//div\" is not a CSS selector"]]
       [(protect (shape/parse "web.read" "pdf" nil))
        (protect (shape/parse "web.read" nil {"main_content" true}))
        (protect (shape/parse "web.read" nil {:root "//div"}))]))

# pa-core's a_read_shapes_html_and_notes_other_kinds: a shaped HTML page is
# html-transformed in a fenced code view (its section a line range), and a
# page that is not HTML is shown as usual with a note.
(deftest a-read-shapes-html-and-notes-other-kinds
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (case (req :target)
                         "/post" {:status 200 :headers {"Content-Type" "text/html"} :body page}
                         {:status 200 :headers {"Content-Type" "text/markdown"} :body "# Plain"}))))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  (def read (dsl/bind-tool web/web-read {:scope (types/make-scope :cwd "/" :env {}) :kernel @{}}))
  (defn seen [r] [(r :method) (r :text) (r :notes) (r :section)])
  (is= [["html-transformed" "```text\nShaped\nHome The article Its first paragraph. Buy now Footer text\n```" nil nil]
        [nil "# Plain" ["format: and transform: shape HTML pages; this text/markdown is shown as usual"] nil]
        ["html-transformed" "Lines 3-4 of 9\n\n```text\n# The article\n\n```" nil "L3-L4"]
        [false (string "web-read: " base "/post is a code view; its section takes a line range such as L10-L20")]]
       (defer (:close s)
         [(seen (read (string base "/post") :format "text"))
          (seen (read (string base "/plain") :format "text"))
          (seen (read (string base "/post") :format "html2text" :section "L3-L4"))
          (protect (read (string base "/post") :format "html" :section "intro"))])))

(def extracted "<!doctype html><html><head><title>Extracted</title><meta name=\"description\" content=\"A page to extract from\"></head><body><h1>The heading</h1><svg xmlns=\"http://www.w3.org/2000/svg\"><use xlink:href=\"#icon\"></use></svg><ul><li><a href=\"/one\">One</a></li><li><a href=\"/two\">Two</a></li></ul><img src=\"/cat.png\" alt=\"A cat\"><p>Unclosed<br>paragraph &amp; more</ul></body></html>")

# CSS gives each match's text (a meta's content, an image's source and alt);
# XPath answers on a page that is not XML; a name nothing matched is empty.
# `web-read :select` reads HTML given as text, and a selector that is
# neither CSS nor XPath is refused naming it.
(deftest css-and-xpath-find-their-values-on-html-given-to-web-read
  (def facts @[])
  (def read (dsl/bind-tool web/web-read {:scope (types/make-scope :cwd "/" :env {}) :kernel @{}
                                         :fact (fn [n p] (array/push facts [n p]))}))
  (is= [{"heading" ["The heading"] "links" ["One" "Two"] "description" ["A page to extract from"]
         "image" ["[/cat.png](\"A cat\")"] "first-href" ["/one"] "items" ["2"]
         "both" ["The heading" "Extracted"] "missing" []}
        [false "web.extract selectors \"title\": \"h1[[\" is neither a CSS selector nor an XPath expression"]
        @[["web.extract" {:ok true}] ["web.extract" {:ok false}]]]
       [(read extracted :select {"heading" "h1" "links" "a" "description" "meta[name=description]" "image" "img"
                                 "first-href" "//a/@href" "items" "count(//li)" "both" ["h1" "string(//title)"]
                                 "missing" ".nothing-has-this"})
        (protect (read extracted :select {"title" ["h1" "h1[["]}))
        facts]))

# A value is cut at its bound with an ellipsis, and values past the page's
# total are refused naming where they passed it.
(deftest extracted-values-keep-their-bounds
  (def long (string "<p>" (string/repeat "x" (+ select/max-value-chars 5)) "</p>"))
  (def many (string/repeat (string "<p>" (string/repeat "y" 9000) "</p>") 50))
  (is= [[(string (string/repeat "x" select/max-value-chars) "…")]
        [false "the selectors found more than 400000 chars on the page; narrow them (at \"p\")"]]
       [((select/extract long {"p" "p"}) "p") (protect (select/extract many {"p" "p"}))]))

# The bounds count characters, as pa-core counts them (a regression: they
# counted bytes, so a value of two-byte characters was cut at half its
# bound, and the page's total passed at half of its own).
(deftest a-values-bounds-count-characters-not-bytes
  (def whole (string/repeat "é" select/max-value-chars))
  (def many (string/repeat (string "<p>" (string/repeat "é" 9000) "</p>") 44))
  (is= [[whole] [(string "a" (string/repeat "é" (dec select/max-value-chars)) "…")] 44]
       [((select/extract (string "<p>" whole "</p>") {"p" "p"}) "p")
        ((select/extract (string "<p>a" whole "</p>") {"p" "p"}) "p")
        (length ((select/extract many {"p" "p"}) "p"))]))


# XPath 1.0's rest, on the page as pa-core's to_xml makes it for spider:
# the following and preceding axes in document order (preceding counted
# nearest first), id by the `id` attribute, lang by the nearest `lang`,
# the namespace axis and namespace-uri from an `xmlns` default declaration
# (no attribute then, and an unprefixed name test does not match an
# element in it), comment() and processing-instruction() reading nothing
# (to_xml keeps none), script content dropped and a prefixed element left
# out with its text kept.
(deftest xpath-reads-every-axis-and-core-function-on-the-page-as-xml
  (def html (string `<html><body><div id="a" lang="en-GB"><p>one</p><p id="b">two</p></div><section><p>three</p></section>`
                    `<!-- a note --><svg xmlns="http://www.w3.org/2000/svg"><rect/></svg><script>var x=1</script><x:y>kept</x:y></body></html>`))
  (is= {"following" ["three"] "preceding" ["two"] "precount" ["3"] "folcount" ["7"] "id" ["onetwo"] "idn" ["2"]
        "lang" ["2"] "langgb" ["0"] "ns" ["http://www.w3.org/2000/svg"] "nsplain" [] "nscount" ["2"]
        "nsprefix" ["xml"] "svgname" ["0"] "svgany" ["1"] "xmlns" ["0"] "comment" ["0"] "pi" ["0"] "script" ["0"]
        "prefixed" ["kept"]}
       (select/extract html {"following" "string(//p[@id='b']/following::p)"
                             "preceding" "string(//section/preceding::p[1])"
                             "precount" "count(//section/preceding::*)"
                             "folcount" "count(//div/following::node())"
                             "id" "string(id('b a')[1])"
                             "idn" "count(id('b  a nope'))"
                             "lang" "count(//p[lang('en')])"
                             "langgb" "count(//p[lang('en-US')])"
                             "ns" "namespace-uri(//*[local-name()='svg'])"
                             "nsplain" "namespace-uri(//div)"
                             "nscount" "count(//*[local-name()='rect']/namespace::*)"
                             "nsprefix" "name(//div/namespace::*)"
                             "svgname" "count(//svg)"
                             "svgany" "count(//*[local-name()='svg'])"
                             "xmlns" "count(//*/@xmlns)"
                             "comment" "count(//comment())"
                             "pi" "count(//processing-instruction('x'))"
                             "script" "string-length(//script)"
                             "prefixed" "string(//body/text())"})))


# :format "xml" is spider's html2xml over html5ever's document: spider's
# own test_xml_transformations page byte for byte (the DOCTYPE, the XHTML
# namespace, `<meta ... />`, the script's text in CDATA and escaped), and
# a page without html, head or body tags given the head and body HTML's
# tree construction gives it, a comment before it kept beside it, and
# SVG's names written with their namespaces as spider writes html5ever's.
(deftest xml-is-spiders-html2xml-of-the-html5-document
  (defn xml [page] ((shape/shape page identity (shape/parse "web.read" "xml" nil)) :text))
  (is= [`<!DOCTYPE html><html xmlns="http://www.w3.org/1999/xhtml"><head><meta charset="utf-8" /><title>Transform Test</title></head><body><h1>Fun is fun</h1><a href="https://spider.cloud">Spider Cloud</a><pre>The content is ready</pre><script><![CDATA[document.querySelector(&amp;quot;pre&amp;quot;)]]></script></body></html>`
        (string `<!-- top --><html xmlns="http://www.w3.org/1999/xhtml"><head><title>T &amp; t</title>` "\n"
                `</head><body><p class="a" id="b">x<br />y</p><http://www.w3.org/2000/svg:svg http//www.w3.org/2000/xmlns/xmlns="http://www.w3.org/2000/svg">`
                `<http://www.w3.org/2000/svg:use http//www.w3.org/1999/xlinkhref="#i" /></http://www.w3.org/2000/svg:svg></body></html>`)]
       [(xml `<!DOCTYPE html><html><head><meta charset="utf-8"><title>Transform Test</title></head><body><h1>Fun is fun</h1><a href="https://spider.cloud">Spider Cloud</a><pre>The content is ready</pre><script>document.querySelector(&quot;pre&quot;)</script></body></html>`)
        (xml "<!-- top --><title>T &amp; t</title>\n<p class=\"a\" id=b>x<br>y</p><svg xmlns=\"http://www.w3.org/2000/svg\"><use xlink:href=\"#i\"></use></svg>")]))


# Every case of the page parser's corpus (fixtures/web_html5/trees.html)
# is written as spider's html2xml writes html5ever's document of it;
# fixtures/web_shape/xml.txt holds the Rust build's XML of the same cases.
(def- dir (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/test-web-shape.janet"))))
(deftest every-parser-case-writes-spiders-xml
  (def cases (string/split "\n#####\n" (slurp (string dir "/fixtures/web_html5/trees.html"))))
  (def expected (string/split "\n#####\n" (slurp (string dir "/fixtures/web_shape/xml.txt"))))
  (is= (length expected) (length cases))
  (is= @[] (seq [[i c] :pairs cases :unless (= (expected i) (shape/to-xml c))] [i c])))

# Every case of fixtures/web_shape/transforms.txt (a line
# `format|flags|root|exclude`, then the page) shapes as the Rust build of
# spider's transform_content_input shapes it (transforms-expected.txt):
# the selectors, then the filters, readability and clean-html, in spider's
# order. Cases whose Rust output varies between runs (scraper keeps the
# attributes in a hash map) are left out.
(deftest every-transform-case-shapes-as-spider
  (def flag {"readability" "readability" "images" "filter-images" "svg" "filter-svg"
             "main" "main-content" "clean" "clean-html"})
  (def cases (string/split "\n#####\n" (slurp (string dir "/fixtures/web_shape/transforms.txt"))))
  (def expected (string/split "\n#####\n" (slurp (string dir "/fixtures/web_shape/transforms-expected.txt"))))
  (is= (length expected) (length cases))
  (is= @[]
       (seq [[i c] :pairs cases
             :let [nl (or (string/find "\n" c) (length c))
                   [fmt flags root exclude] (string/split "|" (string/slice c 0 nl))
                   t (tabseq [f :in (string/split "," flags) :unless (empty? f)] (flag f) true)
                   _ (unless (empty? root) (put t "root" root))
                   _ (unless (empty? exclude) (put t "exclude" exclude))
                   got ((shape/shape (string/slice c (min (length c) (inc nl))) identity
                                     (shape/parse "web.read" fmt (if (empty? t) nil t))
                                     :url "https://example.com/docs/page") :text)]
             :unless (= got (expected i))]
         i)))


# html5ever's tree construction, as spider's XML shows it (a regression:
# a DOCTYPE was written first wherever it stood, and kept after the
# document had begun, which HTML ignores; a table's rows had no tbody;
# text's leading whitespace began the body).
(deftest xml-places-the-doctype-the-tbody-and-leading-whitespace-as-html5ever
  (defn xml [page] ((shape/shape page identity (shape/parse "web.read" "xml" nil)) :text))
  (is= [`<!-- c --><!DOCTYPE html><html xmlns="http://www.w3.org/1999/xhtml"><head /><body><p>x</p><!-- d --></body></html>`
        `<html xmlns="http://www.w3.org/1999/xhtml"><head><title>t</title>  </head><body>a<table><thead><tr><th>h</th></tr></thead><tbody><tr><td>x</td><td>y</td></tr><tr><td>z</td></tr></tbody></table></body></html>`]
       [(xml "<!-- c --><!DOCTYPE html><p>x</p><!-- d --><!DOCTYPE html>")
        (xml "<title>t</title>  a<table><thead><tr><th>h</th></tr></thead><td>x</td><td>y</td><tr><td>z</td></tr></table>")]))


# A row closes the open cell and the open row, and a block the open
# paragraph, as HTML's tree construction does (a regression: a row left
# unclosed was nested in the one before, and html2text lost it; a div
# stayed inside the paragraph). Both as spider's html2text and html2xml.
(deftest a-row-closes-its-cell-and-row-and-a-block-its-paragraph
  (defn shaped [format page] ((shape/shape page identity (shape/parse "web.read" format nil)) :text))
  (is= ["─\na\n─\nb\n─\n"
        `<html xmlns="http://www.w3.org/1999/xhtml"><head /><body><p>one</p><div>two</div></body></html>`]
       [(shaped "html2text" "<table><tr><td>a<tr><td>b</table>") (shaped "xml" "<p>one<div>two</div>")]))

(report)
