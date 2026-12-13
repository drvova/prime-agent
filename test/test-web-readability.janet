# The readability transform finds the article llm_readability 0.0.17 finds:
# the same candidates scored, the same top path, the same cleaning. Each
# page of fixtures/web_readability/pages.html (pages split by a `#####`
# line: random documents of articles, sidebars, comments, lists, tables,
# forms, links and images under classes and ids that score up or down) is
# read from https://example.com/docs/page; expected.txt holds the Rust
# build's `extractor::extract` of the same pages, spider's reader page with
# the article in its body.

(use ./harness)
(import ../src/web_html5 :as html5)
(import ../src/web_readability :as readability)
(import ../src/web_url :as web-url)

(def- here (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/test-web-readability.janet"))))

(def- reader-page
  ~{:main (* "<html class=\"paper\"" (+ (* " lang=\"" (<- (to "\"")) "\"") (constant ""))
             "><head>\n" (thru "<base ") (thru "\n")
             (+ (* "<title>" (<- (to "</title>")) "</title>") (constant ""))
             "\n<script>window.isReaderPage = true;</script>\n</head><body>\n"
             (<- (to (* "</body></html>" -1))))})

(deftest every-page-reads-as-llm-readabilitys-article
  (def pages (string/split "\n#####\n" (slurp (string here "/fixtures/web_readability/pages.html"))))
  (def expected (string/split "\n#####\n" (slurp (string here "/fixtures/web_readability/expected.txt"))))
  (is= (length expected) (length pages))
  (def wrong (seq [[i page] :pairs pages
                   :let [[lang title body] (peg/match reader-page (expected i))
                         a (readability/article (html5/parse page) |(web-url/join "https://example.com/docs/page" $))]
                   :unless (= [title lang body] [(a :title) (a :lang) (html5/serialize (a :node))])]
               [i page]))
  (is= @[] wrong))

(report)
