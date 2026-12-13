# The CommonMark is what fast_html2md 0.0.66 writes
# (`rewrite_html_custom_with_url`, commonmark on, the page's URL
# https://example.com/docs/page). Each case of fixtures/web_html2md/cases.html
# (cases split by a `#####` line) is converted; expected.md holds the Rust
# build's output for the same cases. The cases: headings, emphasis, links
# (relative, permalinks and anchors dropped), lists, tables, quotes, pre and
# code, entities and markdown characters escaped, images, iframe embeds,
# head, nav, footer, script and the cookie banners removed, sub and sup,
# SVG and MathML with CDATA, unclosed tags and attributes, script data's
# escapes, a text tag in a select (refused: ""), 300 random documents,
# then embeds whose ids hold non-ASCII (the regex crate's `\w` and `\d`
# are Unicode's; a regression: any non-ASCII byte was a word character)
# and a link target that is no UTF-8 once decoded.

(use ./harness)
(import ../src/web_html2md :as html2md)

(def- here (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/test-web-html2md.janet"))))

(deftest every-case-converts-as-fast-html2md-does
  (def cases (string/split "\n#####\n" (slurp (string here "/fixtures/web_html2md/cases.html"))))
  (def expected (string/split "\n#####\n" (slurp (string here "/fixtures/web_html2md/expected.md"))))
  (is= (length expected) (length cases))
  (def wrong (seq [[i c] :pairs cases
                   :unless (= (expected i) (html2md/convert c "https://example.com/docs/page"))]
               [i c]))
  (is= @[] wrong))

(report)
