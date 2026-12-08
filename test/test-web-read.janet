# web-read's readable markdown, ported from pa-core's web_read tests (the
# Rust book's data-types page, the same fixture, served locally).

(use ./harness)
(import ../src/web_read :as wr)
(import ../src/web :as web)
(import ../src/dsl :as dsl)
(import ../src/types :as types)
(import ../src/std/http :as http)

(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def book (slurp (string (string/slice here 0 (- (length here) (length "test-web-read.janet")))
                         "fixtures/web_read/rust-book-data-types.html")))

(def hits @[])
(def server
  (http/serve "127.0.0.1" 0
              (fn [req]
                (array/push hits (req :target))
                (case (req :target)
                  "/book/data-types" {:status 301 :headers {"Location" "/book/ch03-02-data-types.html"}}
                  "/book/ch03-02-data-types.html" {:status 200 :headers {"Content-Type" "text/html; charset=utf-8"} :body book}
                  {:status 404 :body "no"}))))
(def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
(def ctx {:scope (types/make-scope :cwd "/tmp") :kernel @{}})
(defn read [& args] ((dsl/bind-tool web/web-read ctx) ;args))

(deftest an-html-page-reads-as-markdown-with-its-anchors-and-its-fragment
  (def whole (read (string base "/book/data-types") :max-chars 100000))
  (is= [(string base "/book/ch03-02-data-types.html") "Data Types - The Rust Programming Language"]
       [(whole :url) (whole :title)])
  (is= @[[2 "data-types"] [3 "scalar-types"] [4 "integer-types"] [5 "integer-overflow"]]
       (map |[($ :level) ($ :anchor)] (take 4 (whole :outline))))
  (each kept ["## Data Types {#data-types}"
              "| Length | Signed | Unsigned |\n| --- | --- | --- |\n| 8-bit | `i8` | `u8` |"
              "```rust\n#![allow(unused)]\nfn main() {\nlet guess: u32 = \"42\".parse().expect(\"Not a number!\");\n}\n```"]
    (is (string/find kept (whole :text)) kept))
  # The sidebar, the menu bar, the help dialog and the scripts are chrome.
  (each dropped ["mdbook-sidebar" "Keyboard shortcuts" "Previous chapter" "window.playground"]
    (is (not (string/find dropped (whole :text))) dropped))
  (is (find |(string/has-prefix? (string base "/book/") $) (whole :links)))
  (def section (read (string base "/book/data-types#integer-types")))
  (is= "integer-types" (section :section))
  (is (string/has-prefix? "#### Integer Types {#integer-types}" (section :text)))
  (is (string/find "##### Integer Overflow {#integer-overflow}" (section :text)))
  (is (not (string/find "Floating-Point Types" (section :text))))
  (throws (read (string base "/book/data-types") :section "missing") "web-read: no section \"missing\" in")
  (is= @["/book/data-types" "/book/ch03-02-data-types.html" "/book/data-types" "/book/ch03-02-data-types.html"
         "/book/data-types" "/book/ch03-02-data-types.html"]
       hits))

(deftest sections-and-truncation-keep-the-markdown-well-formed
  (def text "# Guide\n\n## Install\n\nrun it\n\n## Use\n\n```sh\nline one\nline two\n```\n\n## Install\n\nagain")
  (def heads (wr/outline text))
  (is= @["guide" "install" "use" "install-1"] (map |($ :anchor) heads))
  (is= "## Use\n\n```sh\nline one\nline two\n```" (wr/select-section text heads "#use"))
  (is= ["## Use\n\n```sh\nline one\n```" true] (wr/truncate "## Use\n\n```sh\nline one\nline two\n```" 22)))

(deftest an-ampersand-before-multibyte-text-decodes
  (is= "R&日本語のテキスト &" (wr/decode-entities "R&日本語のテキスト &amp;")))

(deftest a-page-nested-200k-deep-reads-without-overflowing-the-stack
  (def depth 200000)
  (def page (string "<html><head><title>Deep</title></head><body><p>top</p>" (string/repeat "<div>" depth)
                    "<p>bottom</p>" (string/repeat "</div>" depth) "</body></html>"))
  (is= {:title "Deep" :markdown "top\n\nbottom"} (wr/html->markdown page identity)))

(deftest without-a-main-the-header-and-footer-are-chrome
  (is= {:title nil :markdown "Body text with [a link](https://x.example/a) and `code`.\n\n- one\n- two\n\n> quoted"}
       (wr/html->markdown
         `<body><header>Site name</header><nav><a href="/">Home</a></nav>
          <div><p>Body text with <a href="/a">a link</a> and <code>code</code>.</p>
          <ul><li>one<li>two</ul><blockquote><p>quoted</p></blockquote>
          <div hidden>secret</div><div class="sr-only">skip</div></div>
          <footer>Copyright</footer><script>track()</script></body>`
         |(string "https://x.example" $))))

(:close server)
(report)
