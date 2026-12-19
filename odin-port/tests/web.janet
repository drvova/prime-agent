# Web reading from eval sessions: public addresses only, readable text in Janet.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))

# Readable text and search results are plain Janet, checked without the network.
(assert (deep= {:title "T" :text "# Head\n\nOne two & three\n\n- a (http://x/y)" :links @[{:text "a" :url "http://x/y"}]}
           (html->text "<title>T</title><h1>Head</h1><p>One  <b>two</b> &amp; three<ul><li><a href='http://x/y'>a</a></ul>")))
(assert (= "http://h.com/a/c" (resolve-url "http://h.com/a/b?q" "c")))
(assert (= "http://h.com/c" (resolve-url "http://h.com/a/b" "/c")))
(assert (= "https://o.org/x" (resolve-url "http://h.com/a" "https://o.org/x")))
# One URL split (http-url-parts) for resolving and crawling: the scheme is lowercased, the
# fragment dropped, an empty path is "/".
(assert (= "http://h.com/c" (resolve-url "HTTP://h.com/a" "/c")))
(assert (deep= ["https" "h.com:8" "?q"] (http-url-parts "HTTPS://h.com:8?q#f")))
(assert (nil? (http-url-parts "ftp://h.com/x")))
(assert (nil? (http-url-parts 42)) "not text: no URL")
# It is MCP's OAuth URL split too: :origin gives the authority as the origin has it.
(assert (deep= ["https" "H.com:443" "/p?q"] (http-url-parts "https://H.com:443/p?q")))
(assert (deep= ["https" "h.com" "/p?q"] (http-url-parts "https://H.com:443/p?q#f" :origin true)))
(assert (deep= ["http" "h.com" "/"] (http-url-parts "HTTP://h.com:80" :origin true)))
(assert (deep= ["http" "h.com:443" "/"] (http-url-parts "http://h.com:443" :origin true)) "only the scheme's own port")
(assert (deep= ["https" "h.com:8443" "/"] (http-url-parts "https://h.com:8443" :origin true)))
(assert (deep= ["https" "[::1]" "/"] (http-url-parts "https://[::1]:443/" :origin true)))
# Entities decode with the JSON codec's UTF-8 encoder; past U+10FFFF is U+FFFD.
(assert (= "\u00e9\U01f600\ufffd" (decode-entities "&#xe9;&#128512;&#x110000;")))
(assert (= "a%20b%26c" (url-encode "a b&c")))
(assert (deep= @[{:title "Janet language" :url "https://janet-lang.org/" :snippet "A functional language"}]
               (duckduckgo-results
                 `<div><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fjanet%2Dlang.org%2F&amp;rut=1">Janet <b>language</b></a>
                  <a class="result__snippet" href="x">A functional <b>language</b></a></div>`)))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")

  (def web (open-eval-session :timeout 10 :limits {:web true}))
  (defn cell [code] (eval-cell web code))
  (def page (cell (string `(def p (web-read "` origin `/page")) [(p :title) (p :text) (p :links) (p :status) (p :truncated)]`)))
  (assert (= (string `("Fixture & page" "# Title\n\nBody text.\n\nNext page (/next)" @[{:text "Next page" :url "` origin `/next"}] 200 false)`)
             (page :value)) (page :error))
  (assert (= "\"[application/octet-stream content, 3 bytes, not shown]\""
             ((cell (string `(string/format "%j" ((web-read "` origin `/binary") :text))`)) :value)))
  (each url ["http://10.255.255.1/" "http://169.254.169.254/latest/meta-data" "http://[::ffff:10.0.0.1]/"
             "http://[::127.0.0.1]/" "http://[::ffff:0:127.0.0.1]/" "http://[2002:a00:1::1]/"
             "http://[fec0::1]/"
             "http://192.168.1.1/" "http://0.0.0.0/" (string origin "/to-private")]
    (def started (os/clock))
    (def reply (cell (string `(web-read "` url `")`)))
    (assert (string/find "not on the public internet" (reply :error)) (string url ": " (reply :error)))
    (assert (< (- (os/clock) started) 3) (string url " is refused before connecting")))
  (assert (string/find "only http and https" ((cell `(web-read "file:///etc/passwd")`) :error)))
  # Fetches share no connection with provider transfers (whose connections are reused,
  # tests/transport.janet): each fetch connects, so the address check sees every connection.
  (defn keep-conn [] (def body @"")
    (http-stream {:url (string origin "/keep/echo") :method "GET"} (fn [_ chunk] (buffer/push body chunk) nil))
    ((json-decode body) :conn))
  (def provider-conn (keep-conn))
  (defn fetched-conn [] (scan-number (last (peg/match ~(* (thru `"conn":`) (<- :d+))
                                                      ((cell (string `((web-read "` origin `/keep/echo") :text)`)) :value)))))
  (def fetches [(fetched-conn) (fetched-conn)])
  (assert (and (not= provider-conn (fetches 0)) (not= (fetches 0) (fetches 1))) (string/format "%q" fetches))
  (assert (= provider-conn (keep-conn)) "the provider connection survives, unused by fetches")

  # web-crawl: same site, robots.txt, depth/page/size/deadline limits, failures noted.
  (defn crawl [args]
    (def reply (cell (string `(def c (web-crawl "` origin `/site/" ` args `))
                              [(map |($ :title) (c :pages)) (c :failed) (c :truncated) (c :notes) (c :text)]`)))
    (assert (reply :ok) (reply :error))
    (parse (reply :value)))
  (def [titles failed truncated notes text] (crawl ""))
  (assert (deep= @["Home" "A" "B" "C"] titles) (string/format "%j" titles))
  (assert (deep= @[{:url (string origin "/site/missing") :status 404}] failed))
  (assert (not truncated))
  (assert (deep= @[(string origin "/site/away redirected off the site to http://localhost:" port "/page; not kept")] notes))
  (assert (string/has-prefix? (string "Crawled 4 pages from " origin "/site/ (http)\n1. Home - " origin "/site/") text) text)
  (assert (string/find "Failed: " text))
  (assert (deep= @["Home" "A" "B"] ((crawl ":max-depth 1") 0)) "max-depth bounds link hops")
  (def [titles _ truncated notes] (crawl ":max-pages 2"))
  (assert (and (deep= @["Home" "A"] titles) truncated (string/find "max-pages: 2" (last notes))))
  (assert (deep= @["Home" "B"] ((crawl `:include "/site/b"`) 0)) "include")
  (assert (deep= @["Home" "B"] ((crawl `:exclude "/site/a"`) 0)) "exclude: a and the pages only it links")
  (def short (cell (string `(def c (web-crawl "` origin `/site/" :max-chars 5)) [(length ((first (c :pages)) :text)) ((first (c :pages)) :truncated)]`)))
  (assert (= "(5 true)" (short :value)) (short :value))
  (def slow (cell (string `(def c (web-crawl "` origin `/slow/" :timeout 1)) [(length (c :pages)) (c :truncated) (last (c :notes))]`)))
  (assert (string/find "true \"stopped at the deadline" (slow :value)) (or (slow :value) (slow :error)))
  (assert (string/find "read no page" ((cell `(web-crawl "http://10.255.255.1/")`) :error)) "a private site is refused")
  (assert (string/find "crawls http(s) URLs" ((cell `(web-crawl "ftp://x/")`) :error)))
  (assert (string/find "max-pages must be a positive integer" ((cell (string `(web-crawl "` origin `/site/" :max-pages 0)`)) :error)))
  (close-eval-session web)

  (def offline (open-eval-session :timeout 5 :limits {:root "." :access :shell}))
  (assert (string/find "may not use the web" ((eval-cell offline (string `(web-read "` origin `/page")`)) :error)))
  (assert (string/find "may not use the web" ((eval-cell offline (string `(web-crawl "` origin `/site/")`)) :error)))
  (close-eval-session offline)
  (print "Web fixtures passed"))
