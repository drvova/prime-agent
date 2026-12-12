# `web-crawl`'s reach and result budget and the user's proxies (pa-core's
# web_crawl/mod.rs and options.rs over spider): a followed link must match
# an include and no exclude, a budget caps the pages under a path, other
# hosts named as the site's are crawled, the sitemap's pages join the
# frontier, a page past the result's 400,000-char budget is paged out under
# a handle, and a crawl's requests go through the user's `web.crawl.proxies`
# in turn (an HTTP proxy and a SOCKS5 one). Loopback servers only.

(use ./harness)
(import ../src/web :as web)
(import ../src/web_identity :as web-identity)
(import ../src/dsl :as dsl)
(import ../src/types :as types)
(import ../src/std/json :as json)
(import ../src/std/http :as http)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-web-crawl-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each n (os/dir p) (remove-tree (string p "/" n))))
  (os/rm p))

(def kept @[])
(defn- crawler
  ```The `web-crawl` bound for a session whose agent dir's global settings are
  `settings`; its paged-out output is kept in `kept`.```
  [settings]
  (def agent-dir (string tmp "/agent-" (length (os/dir tmp))))
  (os/mkdir agent-dir)
  (spit (string agent-dir "/settings.json") (json/encode settings))
  (def scope (types/make-scope :cwd tmp :env {}))
  (dsl/bind-tool web/web-crawl
                 {:scope scope :kernel @{} :output-store true
                  :host-call (fn [call payload]
                               (case call
                                 "web.crawl" (web-identity/serve agent-dir scope payload)
                                 "output.keep" (do (array/push kept (payload :text)) (string "out:" (length kept)))))}))

(defn- html [title & links]
  {:status 200 :headers {"Content-Type" "text/html"}
   :body (string "<title>" title "</title><h1>" title "</h1>"
                 ;(map |(string "<a href=\"" $ "\">" $ "</a> ") links))})

(defn- site
  ```A loopback site serving `pages` (target -> response); every target it
  is asked for is pushed on `heard`. [server base].```
  [pages heard]
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (array/push heard (req :target))
                       (or (pages (req :target)) {:status 404 :body "no"}))))
  [s (string "http://127.0.0.1:" (in (net/localname s) 1))])

(defer (remove-tree tmp)

  (deftest a-crawls-reach-follows-include-exclude-budget-other-hosts-and-the-sitemap
    (def other-heard @[])
    (def [other other-base] (site {"/" (html "Other")} other-heard))
    (def other-url (string "http://localhost:" (in (net/localname other) 1) "/"))
    (def heard @[])
    (def [s base] (site {"/" (html "Home" "/blog/1" "/blog/2" "/blog/3" "/docs/a" other-url)
                         "/blog/1" (html "B1") "/blog/2" (html "B2") "/blog/3" (html "B3") "/docs/a" (html "Docs")
}
                        heard))
    (def pages-of |(map (fn [p] (p :title)) ($ :pages)))
    (def crawl (crawler {}))
    (def results
      (defer (do (:close s) (:close other))
        [(pages-of (crawl (string base "/") :include "/blog/" :exclude "3$"))
         (pages-of (crawl (string base "/") :budget {"/blog" 1}))
         (pages-of (crawl (string base "/") :budget {"*" 2}))
         (pages-of (crawl (string base "/") :include "/docs/" :external-domains "localhost"))]))
    (is= [@["Home" "B1" "B2"] @["Home" "B1" "Docs"] @["Home" "B1"] @["Home" "Docs"]] results)
    (is= [false "web.crawl: invalid pattern \"(\": regex: unmatched (" ]
         (protect (crawl "http://127.0.0.1:1/" :include "(")))
    (is= [false "web.crawl budget for \"/a\" must be 1 to 200 pages"]
         (protect (crawl "http://127.0.0.1:1/" :budget {"/a" 0}))))

  (deftest a-sitemap-adds-its-pages-once-the-links-are-done
    (def heard @[])
    (def pages @{"/" (html "Home" "/a") "/a" (html "A") "/hidden" (html "Hidden")})
    (def [s base] (site pages heard))
    (put pages "/sitemap.xml" {:status 200 :headers {"Content-Type" "application/xml"}
                               :body (string "<urlset><url><loc>" base "/hidden</loc></url>"
                                             "<url><loc>" base "/a</loc></url></urlset>")})
    (def crawl (crawler {}))
    (def results (defer (:close s)
                   [(map |($ :title) ((crawl (string base "/") :sitemap true) :pages))
                    (map |($ :title) ((crawl (string base "/")) :pages))]))
    (is= [@["Home" "A" "Hidden"] @["Home" "A"]] results))

  (deftest a-page-past-the-results-budget-is-paged-out-under-a-handle
    (def big (string/repeat "word " 30000))
    (def [s base] (site {"/" (html "Home" "/1" "/2" "/3") "/1" (html (string "One " big))
                         "/2" (html (string "Two " big)) "/3" (html (string "Three " big))}
                        @[]))
    (array/clear kept)
    (def result (defer (:close s) ((crawler {}) (string base "/") :max-chars 200000)))
    (def last-page (last (result :pages)))
    (def note "past the crawl's 400000-char output budget: the page is paged out as out:1 (150007 chars); read it with output-read")
    (is= [@[false false false true] "out:1" "" [note] 1 150007]
         [(map |(truthy? ($ :handle)) (result :pages)) (last-page :handle) (last-page :markdown)
          (last-page :notes) (length kept) (length (first kept))])
    (is (string/find "4. Three" (result :text)))
    (is (string/find "chars, paged out as out:1)" (result :text))))

  (deftest a-retry-asks-again-for-a-page-that-answered-5xx
    (var asked 0)
    (def s (http/serve "127.0.0.1" 0
                       (fn [req]
                         (if (= (req :target) "/flaky")
                           (if (= 1 (++ asked)) {:status 503 :body "busy"} (html "Flaky"))
                           (html "Home" "/flaky")))))
    (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
    (def crawl (crawler {}))
    (def results (defer (:close s)
                   [(map |($ :title) ((crawl (string base "/")) :pages))
                    (do (set asked 0) (map |($ :title) ((crawl (string base "/") :retry 1) :pages)))]))
    (is= [@["Home"] @["Home" "Flaky"]] results))

  (deftest a-page-shapes-as-commonmark-or-well-formed-xml
    (def [s base] (site {"/" {:status 200 :headers {"Content-Type" "text/html"}
                              :body "<title>T</title><h1 id=top>Top</h1><p class=a>x &lt; y<br>z</p>"}}
                        @[]))
    (def crawl (crawler {}))
    (def shaped (defer (:close s)
                  (seq [f :in ["markdown" "commonmark" "xml"]]
                    ((first ((crawl (string base "/") :format f) :pages)) :markdown))))
    (is= @["# Top {#top}\n\nx < y\nz" "# Top\n\nx < y\nz"
           "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>T</title></head><body><h1 id=\"top\">Top</h1><p class=\"a\">x &lt; y<br />z</p></body></html>"]
         shaped))

  (deftest a-crawl-goes-through-the-users-proxies-in-turn
    (def heard @[])
    (def [s base] (site {"/" (html "Home" "/a" "/b") "/a" (html "A") "/b" (html "B")} heard))
    # An HTTP proxy answers each absolute-form request itself.
    (def via-http @[])
    (def http-proxy (http/serve "127.0.0.1" 0
                                (fn [req]
                                  (array/push via-http [(req :target) (get-in req [:headers "proxy-authorization"])])
                                  (def path (string/slice (req :target) (length base)))
                                  (case path "/" (html "Home" "/a" "/b") "/a" (html "A") "/b" (html "B")
                                    {:status 404 :body "no"}))))
    # A SOCKS5 proxy asks for a user and password (RFC 1929) and relays to
    # the host and port it is asked for.
    (def via-socks @[])
    (def socks (net/listen "127.0.0.1" "0"))
    (ev/go (fn []
             (try
               (net/accept-loop socks
                 (fn [c]
                   (defn take-n [n] (def b @"") (while (< (length b) n) (ev/read c (- n (length b)) b)) b)
                   (def methods (take-n ((take-n 2) 1)))
                   (ev/write c (string/from-bytes 5 (if (index-of 2 methods) 2 0xff)))
                   (def user (string (take-n ((take-n 2) 1))))
                   (def password (string (take-n ((take-n 1) 0))))
                   (ev/write c (string/from-bytes 1 0))
                   (def head (take-n 5))
                   (def host (string (take-n (head 4))))
                   (def pb (take-n 2))
                   (def port (+ (* 256 (pb 0)) (pb 1)))
                   (array/push via-socks [user password host port])
                   (def up (net/connect host (string port) :stream))
                   (ev/write c (string/from-bytes 5 0 0 1 127 0 0 1 0 0))
                   (ev/go (fn [] (try (while (def b (ev/read c 4096)) (ev/write up b)) ([_] nil)) (try (ev/close up) ([_] nil))))
                   (try (while (def b (ev/read up 4096)) (ev/write c b)) ([_] nil))
                   (ev/close c)))
               ([_] nil))))
    (def port-of |(in (net/localname $) 1))
    (def crawl (crawler {:web {:crawl {:proxies [(string "http://user:pw@127.0.0.1:" (port-of http-proxy))
                                                 (string "socks5h://su:spw@127.0.0.1:" (port-of socks))]}}}))
    (def site-port (port-of s))
    (def result (defer (do (:close s) (:close http-proxy) (:close socks)) (crawl (string base "/"))))
    (is= [@["Home" "A" "B"]
          @[[(string base "/robots.txt") "Basic dXNlcjpwdw=="] [(string base "/a") "Basic dXNlcjpwdw=="]]
          @[["su" "spw" "127.0.0.1" site-port] ["su" "spw" "127.0.0.1" site-port]]
          @["/" "/b"]]
         [(map |($ :title) (result :pages)) via-http via-socks heard]))

  # The user's rotateUserAgent sends each plain request a real browser's
  # user agent from ua_generator's list, never the honest one.
  (deftest a-rotating-user-agent-is-a-real-browsers-on-each-request
    (def agents @[])
    (def s (http/serve "127.0.0.1" 0
                       (fn [req]
                         (array/push agents (get-in req [:headers "user-agent"]))
                         (case (req :target)
                           "/" (html "Home" "/a" "/b") "/a" (html "A") "/b" (html "B")
                           {:status 404 :body "no"}))))
    (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
    (def result (defer (:close s) ((crawler {:web {:crawl {:rotateUserAgent true}}}) (string base "/"))))
    (is= [3 true]
         [(length (result :pages)) (all |(index-of $ web-identity/plain-agents) agents)]))

  # pa-core's full_resources_keep_the_linked_documents: a crawl skips the
  # links that name a resource by their extension unless :full-resources,
  # which reads the stylesheet as text.
  (deftest full-resources-keep-the-linked-documents
    (def heard @[])
    (def [s base] (site {"/" (html "Home" "/style.css")
                         "/style.css" {:status 200 :headers {"Content-Type" "text/css"} :body "main { color: teal; }"}}
                        heard))
    (def crawl (crawler {}))
    (def urls |(map (fn [p] (string/slice (p :url) (length base))) ($ :pages)))
    (is= [@["/"] @["/" "/style.css"]]
         (defer (:close s)
           [(urls (crawl (string base "/"))) (urls (crawl (string base "/") :full-resources true))])))

  # :normalize counts URLs that differ only in a trailing slash or the
  # order of their query as one page.
  (deftest normalize-reads-a-page-once-under-its-spellings
    (def heard @[])
    (def [s base] (site {"/" (html "Home" "/a" "/a/" "/q?x=1&y=2" "/q?y=2&x=1")
                         "/a" (html "A") "/a/" (html "A") "/q?x=1&y=2" (html "Q") "/q?y=2&x=1" (html "Q")}
                        heard))
    (def crawl (crawler {}))
    (def titles |(map (fn [p] (p :title)) ($ :pages)))
    (is= [@["Home" "A" "A" "Q" "Q"] @["Home" "A" "Q"]]
         (defer (:close s)
           [(titles (crawl (string base "/"))) (titles (crawl (string base "/") :normalize true))])))

  # pa-core's browser_options_need_render and the block and throttle
  # parses: each is refused before anything is fetched.
  (deftest browser-options-need-render-and-are-checked-first
    (def crawl (crawler {}))
    (is= [[false "web-crawl: :block works with :render true or :mode :smart"]
          [false "web-crawl: :locale works with :render true or :mode :smart"]
          [false "web.crawl block: \"gifs\" is not a kind (images, stylesheets, scripts, analytics, ads) or a URL pattern"]
          [false "web.crawl throttle must be fixed or auto; got :fast"]
          [false "web.crawl viewport sides must be 1 to 8192 pixels"]]
         [(protect (crawl "http://127.0.0.1:1/" :block ["images"]))
          (protect (crawl "http://127.0.0.1:1/" :locale "de-DE"))
          (protect (crawl "http://127.0.0.1:1/" :mode :smart :block ["images" "gifs"]))
          (protect (crawl "http://127.0.0.1:1/" :throttle :fast))
          (protect (crawl "http://127.0.0.1:1/" :render true :viewport [9000 10]))]))

  # A Screenshot step writes a file, so a gate that admits the crawl but
  # no write (a read-only web worker's) refuses it before anything is fetched.
  (deftest a-screenshot-step-asks-the-call-policy-for-its-write
    (def asked @[])
    (def crawl (dsl/bind-tool web/web-crawl
                              {:scope (types/make-scope :cwd tmp :env {}) :kernel @{}
                               :policy (fn [call] (array/push asked [(call :tool) (call :effect)])
                                         (if (= (call :effect) :write) (string "refused for a read-only worker: " (call :call)) true))}))
    (is= [[false "refused for a read-only worker: (web-crawl \"http://127.0.0.1:1/\" :actions {\"/\" [{:Screenshot {:output \"/elsewhere/x.png\"}}]})"]
          @[["web-crawl" :net] ["web-crawl screenshot" :write]]]
         [(protect (crawl "http://127.0.0.1:1/" :render true :actions {"/" [{:Screenshot {:output "/elsewhere/x.png"}}]}))
          asked]))
  # The pause between pages (untested before): the fixed polite 250 ms,
  # and with :throttle :auto spider's auto_throttle, the start host's
  # average latency over its target concurrency of 2 (a regression: the
  # pause was the last page's whole latency). Each page answers after 2 s,
  # so a page is asked for 2.25 s after the one before it, or 3 s with
  # :throttle :auto (4 s with the regression).
  (deftest the-pause-between-pages-is-the-polite-one-or-spiders-auto-throttle
    (def arrivals @[])
    (def s (http/serve "127.0.0.1" 0
                       (fn [req]
                         (if (= (req :target) "/robots.txt")
                           {:status 404 :body "no"}
                           (do (array/push arrivals (os/clock :monotonic))
                             (ev/sleep 2)
                             (html "Slow" "/next"))))))
    (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
    (def crawl (crawler {}))
    (defn gap [& options]
      (array/clear arrivals)
      (crawl (string base "/") :max-pages 2 ;options)
      (- (arrivals 1) (arrivals 0)))
    (defn seen [g] (cond (<= 2.2 g 2.75) :fixed (<= 2.95 g 3.5) :auto g))
    (is= [:fixed :auto] (defer (:close s) [(seen (gap)) (seen (gap :throttle :auto))]))))

(report)
