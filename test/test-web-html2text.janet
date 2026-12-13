# The html2text text is what spider_transformations 2.39.13's vendored
# html2text writes. Each case of fixtures/web_html2text/cases.html (cases
# split by a `#####` line, each its width in cells on its first line) is
# parsed by the page parser and laid out that wide; expected.txt holds the
# Rust build's `html2text::from_read` of the same cases. The cases: inline
# decorations, links and their list, lists, definition lists, quotes,
# headers, pre and tabs, images, superscripts, fragments, tables (spans,
# nested tables' rules merged into the containing border, columns shrunk to
# fit, a table too wide laid out vertically), wide (CJK) and zero-width
# characters, a block too narrow for its words, and 100 random documents.

(use ./harness)
(import ../src/web_html5 :as html5)
(import ../src/web_html2text :as html2text)

(def- here (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/test-web-html2text.janet"))))

(deftest every-case-lays-out-as-html2text-does
  (def cases (string/split "\n#####\n" (slurp (string here "/fixtures/web_html2text/cases.html"))))
  (def expected (string/split "\n#####\n" (slurp (string here "/fixtures/web_html2text/expected.txt"))))
  (is= (length expected) (length cases))
  (def wrong (seq [[i c] :pairs cases
                   :let [j (string/find "\n" c)
                         width (scan-number (string/slice c 0 j))]
                   :unless (= (expected i) (html2text/render (html5/parse (string/slice c (inc j))) width))]
               [i c]))
  (is= @[] wrong))

(report)
