# `web-read :save` and `web-automate` (pa-core's web_crawl/capture.rs,
# browser.rs, automate.rs and kernel/scheme/host_api/web.scm's refusals)
# against a program standing in for Chrome (./fake_browser.janet): it
# prints a DevTools endpoint and answers the protocol over a loopback
# websocket, recording what it was asked, so no network or real browser is
# involved. A capture drives the page with the user's `web.crawl` identity
# and the session's cookie jar, saves what the browser handed over under the
# session's directory, and kills the browser; the options it cannot take are
# refused before anything starts; a write is asked of the call policy; a
# missing browser and an automation the user did not turn on are refused
# with pa-core's words; and each capture is a telemetry fact of counts.

(use ./harness)
(import ../src/web :as web)
(import ../src/web_browser :as browser)
(import ../src/web_identity :as web-identity)
(import ../src/dsl :as dsl)
(import ../src/types :as types)
(import ../src/std/json :as json)
(import ../src/web_stealth :as stealth)
(import ../src/web_chrome_versions :as chrome-versions)
(import ../src/kernel/facts :as facts)
(import ../src/std/http :as http)
(import ../src/std/png :as png)
(import ../src/web_capture :as capture)
(import ../src/web_select :as select)
(import ../src/web_crawl :as crawler)

# What the fake browser's screenshot is: a white 160x90 PNG.
(def white-shot (string (png/encode 160 90 (buffer/new-filled (* 160 90 4) 255))))

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-web-capture-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def work (string tmp "/work"))
(os/mkdir work)
(def agent-dir (string tmp "/agent"))
(os/mkdir agent-dir)
(spit (string agent-dir "/settings.json")
      (json/encode {:web {:crawl {:userAgent "Custom UA" :headers {"X-Team" "blue"} :cookies "pref=dark"
                                  :auth {:username "u" :password "p"}}}}))
(def log-file (string tmp "/browser.jsonl"))
(def journal (string tmp "/orphans.jsonl"))
(def program (string tmp "/chromium"))
(spit program (string "#!/bin/sh\nexec " (dyn *executable*) " "
                      (os/realpath (string (string/slice (dyn :current-file) 0 (last (string/find-all "/" (dyn :current-file))))
                                           "/fake_browser.janet"))
                      " \"$@\"\n"))
(os/chmod program 8r755)

(def asked @[])
(def facts @[])
(defn- context [env &named policy]
  (def scope (types/make-scope :cwd work :env env))
  {:scope scope :kernel @{}
   :orphan-journal journal
   :host-call (fn [_ payload] (web-identity/serve agent-dir scope payload))
   :fact (fn [name props] (array/push facts [name props]))
   :policy (or policy (fn [call] (array/push asked (call :tool)) true))})
(def with-browser (context {"CHROME_PATH" program "FAKE_BROWSER_LOG" log-file}))

(defn- browser-log []
  (def lines (string/split "\n" (string/trimr (slurp log-file))))
  (os/rm log-file)
  (map json/decode lines))

(deftest a-capture-drives-the-page-with-the-users-identity-and-saves-what-the-browser-handed-over
  (def read (dsl/bind-tool web/web-read with-browser))
  (def got (read "https://example.test/a" :save "shots/a.png" :viewport [320 200] :full-page true
                 :init-script "window.x = 1"))
  (is= {:url "https://example.test/a" :final-url "https://example.test/a" :title "Fake page"
        :path (string work "/shots/a.png") :bytes (length white-shot)}
       got)
  (is= white-shot (string (slurp (string work "/shots/a.png"))))
  (is= @["web-read" "web-read save"] asked)
  (def sent (browser-log))
  # Headless on a profile of its own, which is gone, and on loopback.
  (def argv ((first sent) :argv))
  (def profile (string/slice (find |(string/has-prefix? "--user-data-dir=" $) argv) (length "--user-data-dir=")))
  (is= nil (os/stat profile))
  (is= ["--headless=new" "--remote-debugging-address=127.0.0.1" "--remote-debugging-port=0" "about:blank"]
       (tuple/slice (filter |(index-of $ ["--headless=new" "--remote-debugging-address=127.0.0.1" "--remote-debugging-port=0" "about:blank"]) argv)))
  # What the page was set up with, in order: the identity's user agent,
  # cookies for the page's URL and headers (never the Basic credentials),
  # the viewport and the init script before the load; then the whole page.
  (is= [["Target.createTarget" {:url "about:blank"} :null]
        ["Target.attachToTarget" {:targetId "T1" :flatten true} :null]
        ["Page.enable" {} "S1"]
        ["Network.enable" {} "S1"]
        ["Network.setUserAgentOverride" {:userAgent "Custom UA" :userAgentMetadata "Unknown"} "S1"]
        ["Emulation.setUserAgentOverride" {:userAgent "Custom UA" :userAgentMetadata "Unknown"} "S1"]
        ["Network.setCookies" {:cookies [{:name "pref" :value "dark" :url "https://example.test/a" :path "/"}]} "S1"]
        ["Network.setExtraHTTPHeaders" {:headers {:X-Team "blue"}} "S1"]
        ["Emulation.setDeviceMetricsOverride" {:width 320 :height 200 :deviceScaleFactor 1 :mobile false} "S1"]
        ["Page.addScriptToEvaluateOnNewDocument" {:source "window.x = 1"} "S1"]
        ["Page.navigate" {:url "https://example.test/a"} "S1"]
        ["Page.getLayoutMetrics" {} "S1"]
        ["Page.captureScreenshot" {:format "png" :captureBeyondViewport true
                                   :clip {:x 0 :y 0 :width 800 :height 2400 :scale 1}} "S1"]
        ["Runtime.evaluate" "document.title" "S1"]
        ["Runtime.evaluate" "location.href" "S1"]
        ["Network.getCookies" {} "S1"]]
       (tuple/slice (map |[($ :method)
                           (cond (= ($ :method) "Runtime.evaluate") (get-in $ [:params :expression])
                                 # The client hints' versions are random: their platform stands for them.
                                 (string/has-suffix? "setUserAgentOverride" ($ :method))
                                 (table/to-struct (merge ($ :params) {:userAgentMetadata (get-in $ [:params :userAgentMetadata :platform])}))
                                 ($ :params))
                           ($ :session)]
                         (slice sent 1))))
  # The browser was journaled while it ran, and its end too.
  (is= [true false] (tuple/slice (map |((json/decode $) :active) (string/split "\n" (string/trimr (slurp journal))))))
  (os/rm journal))

(deftest the-next-capture-starts-with-the-cookies-the-last-left-unless-told-not-to
  (def read (dsl/bind-tool web/web-read with-browser))
  (array/clear facts)
  (read "https://example.test/b" :save "b.pdf" :format "pdf" :landscape true :background true)
  (browser-log)
  (read "https://example.test/c" :save "c.pdf" :format "pdf")
  (def jarred (find |(= ($ :method) "Network.setCookies") (browser-log)))
  (read "https://example.test/d" :save "d.pdf" :format "pdf" :cookies false)
  (def fresh (find |(= ($ :method) "Network.setCookies") (browser-log)))
  (is= [{:cookies [{:name "sid" :value "s1" :path "/" :secure false :httpOnly true :url "https://example.test/c" :sameSite "Lax"}
                   {:name "pref" :value "dark" :url "https://example.test/c" :path "/"}]}
        {:cookies [{:name "pref" :value "dark" :url "https://example.test/d" :path "/"}]}]
       [(jarred :params) (fresh :params)])
  # The jar holds the cookie the first test's page left.
  (is= @[["web.capture" {:kind "pdf" :marks false :ok true :session-cookies true}]
         ["web.capture" {:kind "pdf" :marks false :ok true :session-cookies true}]
         ["web.capture" {:kind "pdf" :marks false :ok true :session-cookies false}]]
       facts))

# A cell's par-map counts the events of its items' supervisor: the fibers
# that read the browser must not report there, or an item ends early.
(deftest a-captures-supervisor-hears-only-the-capture-end
  (def read (dsl/bind-tool web/web-read with-browser))
  (def heard (ev/chan 8))
  (def call (ev/go (fn [] (read "https://example.test/e" :save "e.png") :saved) nil heard))
  (def [signal fiber] (ev/take heard))
  (is= [:ok true :saved] [signal (= fiber call) (fiber/last-value fiber)])
  (browser-log)
  (array/clear facts))

(deftest a-pdf-prints-as-asked-and-marks-come-back-as-the-legend
  (def read (dsl/bind-tool web/web-read with-browser))
  (read "https://example.test/p" :save "p.pdf" :format "pdf" :landscape true :background true)
  (is= {:landscape true :printBackground true} ((find |(= ($ :method) "Page.printToPDF") (browser-log)) :params))
  (is= [{:mark 1 :tag "a" :name "Next" :href "https://example.test/next" :selector "#next" :x 25 :y 25}
        {:mark 2 :tag "input" :role "text" :name "Search" :selector "form > input:nth-of-type(1)" :x 121 :y 61}]
       ((read "https://example.test/m" :save "m.png" :marks true :cookies false) :marks))
  (def evaluated (map |(get-in $ [:params :expression]) (filter |(= ($ :method) "Runtime.evaluate") (browser-log))))
  (def saved (png/decode (slurp (string work "/m.png"))))
  (defn at [x y] (def o (* 4 (+ x (* y 160)))) (string/slice (saved :pixels) o (+ o 4)))
  # The page is asked for the marks only, and they are drawn on the PNG: mark
  # 1's outline at (10, 20).
  (is= [true 3 "\xE6\x19\x4B\xFF"]
       [(string/has-suffix? ")(false, 150)" (evaluated 0)) (length evaluated) (at 10 20)]))

(deftest marks-are-outlined-and-numbered-without-covering-labels
  # Each mark is outlined in its colour with its number on a label above
  # its box; a label that would cover an earlier one moves inside its box.
  (def mark |{:tag "a" :role :null :name "" :href :null :selector "" :left $0 :top $1 :width $2 :height $3})
  (def blank (png/encode 100 60 (buffer/new-filled (* 100 60 4) 255)))
  (def image (png/decode (capture/overlay blank [(mark 10 20 30 15) (mark 10 20 50 30)])))
  (defn at [x y] (def o (* 4 (+ x (* y 100)))) (string/slice (image :pixels) o (+ o 4)))
  (def [first second ink white] ["\xE6\x19\x4B\xFF" "\x00\x6E\xC8\xFF" "\xFF\xFF\xFF\xFF" "\xFF\xFF\xFF\xFF"])
  (is= [first first ink second white second ink ink]
       # Mark 1's label above its box, at (10, 6): its margin, then the top
       # row of "1" (010) from x 12; mark 2's bottom edge and the page below
       # it; mark 2's label inside its box, at (10, 20): the top row of "2".
       [(at 11 7) (at 12 8) (at 14 8) (at 40 49) (at 40 55) (at 11 21) (at 12 22) (at 16 22)]))

# Drawing the marks decodes and re-encodes the whole screenshot, seconds
# of work on a large page: it runs off the kernel's thread, so a stopped
# cell's cancel ends the capture at once (a regression: it held the thread
# until the drawing was done, past the stuck-cell grace on a long page).
(deftest drawing-the-marks-leaves-the-thread-free-for-a-cancel
  (def shot (png/encode 640 360 (buffer/new-filled (* 640 360 4) 255)))
  (def done (ev/chan 1))
  (def drawing (ev/go (fn [] (capture/overlay shot [{:left 10 :top 20 :width 30 :height 15}])) nil done))
  (ev/sleep 0)
  (ev/cancel drawing "stopped")
  (is= [:error "stopped"] [(first (ev/take done)) (let [v (fiber/last-value drawing)] (if (string? v) v (type v)))]))

(deftest the-options-a-capture-cannot-take-are-refused-before-it-starts
  (def read (dsl/bind-tool web/web-read with-browser))
  (def url "https://example.test/")
  (is= @["web-read: :max-chars does not apply with :save"
         "web-read: :format is \"png\" or \"pdf\""
         "web-read: :full-page does not apply to :format \"pdf\""
         "web-read: :landscape does not apply to :format \"png\""
         "web-read: :viewport sides must be 1 to 8192 pixels"
         "web-read: :cookies is :session or false"
         "web-read: :viewport applies with :save only"
         "web-read: :marks applies with :save only"
         "web-read: :format \"pdf\" applies with :save only"]
       (map |(get (protect ($)) 1)
            [|(read url :save "a.png" :max-chars 10)
             |(read url :save "a.png" :format "text")
             |(read url :save "a.pdf" :format "pdf" :full-page true)
             |(read url :save "a.png" :landscape true)
             |(read url :save "a.png" :viewport [0 100])
             |(read url :save "a.png" :cookies "all")
             |(read url :viewport [100 100])
             |(read url :marks true)
             |(read url :format "pdf")]))
  (is= nil (os/stat log-file)))

(deftest a-capture-the-call-policy-refuses-writes-nothing
  (def refusing (context {"CHROME_PATH" program "FAKE_BROWSER_LOG" log-file}
                         :policy |(if (= ($ :tool) "web-read save") (string "refused for a read-only worker: " ($ :call)) true)))
  (is= [false "refused for a read-only worker: (web-read \"https://example.test/\" :save \"r.png\")"]
       (protect ((dsl/bind-tool web/web-read refusing) "https://example.test/" :save "r.png")))
  (is= [nil nil] [(os/stat (string work "/r.png")) (os/stat log-file)]))

(deftest without-a-browser-or-the-users-setting-nothing-starts-and-the-words-say-why
  (array/clear facts)
  (def none (context {"CHROME_PATH" (string tmp "/no-such-browser")}))
  (def off-text (get (protect ((dsl/bind-tool web/web-automate with-browser) "https://example.test/" "find the price")) 1))
  (is= [[false browser/no-browser] true]
       [(protect ((dsl/bind-tool web/web-read none) "https://example.test/" :save "c.png"))
        (string/has-prefix? "web-automate and web-crawl automate: are off: they spend model tokens on the user's account, so only the user can turn them on" off-text)])
  (is= @[["web.automate" {:refused true}]
         ["web.capture" {:kind "png" :marks false :ok false :session-cookies false}]]
       facts)
  (is= nil (os/stat log-file)))

(deftest a-setting-a-site-or-a-model-must-not-have-is-refused-naming-it
  (is= [[false "the web.crawl.headers setting may not set cookie; cookies go in web.crawl.cookies"]
        [false "the web.crawl.proxies entry \"ftp://p:1\" must be one of http://, https://, socks5://, socks5h://"]
        [false "the web.crawl.ai endpoint must be https (or http to this machine); got http://"]
        [true {:endpoint "http://127.0.0.1:9/v1" :model "m"}]]
       [(protect (web-identity/identity {:headers {"Cookie" "a=1"}}))
        (protect (web-identity/identity {:proxies ["ftp://p:1"]}))
        (protect (web-identity/model {:endpoint "http://api.example/v1" :model "m"} (fn [_] nil)))
        (protect (web-identity/model {:endpoint "http://127.0.0.1:9/v1" :model "m"} (fn [_] nil)))]))

# pa-core's site_headers_never_follow_a_redirect_off_the_site: the user's
# headers, cookies and Basic credentials go to the crawled site only, never
# to another host it redirects to (nor to robots.txt); the user agent goes
# everywhere. A link to another host is not followed.
(deftest a-crawl-sends-the-users-site-headers-to-the-site-only
  (def heard @[])
  (defn- listen [answer]
    (def s (http/serve "127.0.0.1" 0
                       (fn [req]
                         (def h (req :headers))
                         (array/push heard [(req :target) (h "cookie") (h "authorization") (h "x-team") (h "user-agent")])
                         (answer (req :target)))))
    [s (in (net/localname s) 1)])
  (def [away away-port] (listen (fn [_] {:status 200 :headers {"Content-Type" "text/html"} :body "<p>away</p>"})))
  (def elsewhere (string "http://localhost:" away-port))
  (def [site site-port] (listen (fn [target]
                                  (if (= target "/moved")
                                    {:status 302 :headers {"Location" (string elsewhere "/landing")}}
                                    {:status 200 :headers {"Content-Type" "text/html"}
                                     :body (string "<a href=\"/moved\">m</a> <a href=\"" elsewhere "/linked\">l</a>")}))))
  (def crawl (dsl/bind-tool web/web-crawl with-browser))
  (def result (defer (do (:close site) (:close away))
                (crawl (string "http://127.0.0.1:" site-port "/"))))
  (is= [0 2] [(length (result :failed)) (length (result :pages))])
  (def on-site ["pref=dark" "Basic dTpw" "blue" "Custom UA"])
  (def off-site [nil nil nil "Custom UA"])
  (is= @[["/" ;on-site] ["/landing" ;off-site] ["/moved" ;on-site] ["/robots.txt" ;off-site]]
       (sort heard))
  (array/clear facts))

# pa-core's crawl_obeys_robots / crawl_shapes_and_extracts / crawl_writes_warc:
# robots.txt's Disallow keeps a page unread, :format and :extract shape each
# page, and every response the crawl read is a WARC record in the file.
(deftest a-crawl-obeys-robots-shapes-and-extracts-pages-and-archives-responses
  (def heard @[])
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (array/push heard (req :target))
                       (case (req :target)
                         "/robots.txt" {:status 200 :headers {"Content-Type" "text/plain"}
                                        :body "User-agent: *\nDisallow: /private\n"}
                         "/" {:status 200 :headers {"Content-Type" "text/html"}
                              :body "<title>Home</title><h1>Home</h1><a href=\"/a\">a</a> <a href=\"/private\">p</a>"}
                         "/a" {:status 200 :headers {"Content-Type" "text/html"}
                               :body "<title>A</title><h1 class=\"t\">Page A</h1><p>one</p>"}
                         {:status 404 :body "no"}))))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  (def crawl (dsl/bind-tool web/web-crawl with-browser))
  (def result (defer (:close s)
                (crawl (string base "/") :format "text" :extract {"heads" "h1"} :warc "out/site.warc")))
  (is= @[[(string base "/") "Home" "Home\nHome a p" {"heads" ["Home"]}]
         [(string base "/a") "A" "A\nPage A one" {"heads" ["Page A"]}]]
       (map |[($ :url) ($ :title) ($ :markdown) ($ :extract)] (result :pages)))
  (is= [{:path (string work "/out/site.warc") :records 2} @["/" "/a" "/robots.txt"]]
       [(result :warc) (sort heard)])
  (def warc (slurp (string work "/out/site.warc")))
  (is= 2 (length (string/find-all "WARC-Type: response" warc)))
  (is (string/find (string "WARC-Target-URI: " base "/a\r\n") warc))
  (array/clear facts))

# pa-core's XPath extraction: an expression gives the string value of what
# it selects first (an attribute, a text node, a function's value), nothing
# when it selects nothing; one that does not parse is refused naming it. A
# name's CSS matches come before its XPath values, and every value is
# trimmed with an empty one dropped (a regression: an empty string value
# was kept, and a list's values came in its order). A selector is read as
# CSS first and as XPath when it is not CSS, so `1 div 0` is XPath (a
# regression: it read as CSS and found nothing), and XPath 1.0's `*`,
# `div`, `mod`, substring, translate, boolean, floor, ceiling and round
# are read (a regression: they were refused).
(deftest an-xpath-selector-gives-the-string-of-what-it-selects-first
  (def html (string "<html><head><title>T</title><meta name=d content=desc></head><body><h1>Head <b>x</b></h1>"
                    "<ul><li>a</li><li class=k>b</li><li>c</li></ul><a href=\"/one\">1</a><a href=\"/two\">2</a><p> </p><i> pad </i></body></html>"))
  (is= [{"href" ["/one"] "h1" ["Head x"] "n" ["3"] "second" ["b"] "k" ["b"] "last" ["/two"] "none" []
         "sum" ["4"] "desc" ["desc"] "par" ["Head"] "both" ["Head x" "T"] "blank" [] "pad" ["pad"]}
        {"inf" ["Infinity"] "mod" ["-1"] "times" ["6"] "sub" ["ell"] "tr" ["ABc"] "bool" ["false"]
         "rounds" ["2" "-3" "-2"] "half" ["1.5"]}
        [false "web.crawl extract \"bad\": \"//a[@\" is neither a CSS selector nor an XPath expression"]]
       [(select/extract html {"href" "//a/@href" "h1" "string(//h1)" "n" "count(//li)" "second" "//li[2]"
                              "k" "//li[@class='k']/text()" "last" "(//a)[last()]/@href" "none" "//table"
                              "sum" "count(//li) + 1" "desc" "//meta[@name='d']/@content" "par" "//b/../text()"
                              "both" ["//title" "h1"] "blank" ["string(//p)" "p"] "pad" "//i"})
        (select/extract html {"inf" "1 div 0" "mod" "-1 mod 3" "times" "count(//li) * 2" "sub" "substring('hello', 2, 3)"
                              "tr" "translate('abc', 'ab', 'AB')" "bool" "boolean(//table)"
                              "rounds" ["floor(2.5)" "ceiling(-3.5)" "round(-2.5)"] "half" "3 div 2"})
        (protect (select/extract html {"bad" "//a[@"}))]))

# A space before a comma or at a selector's end is no descendant
# combinator (a regression: "h1 , p" read as "h1 *, p" and gave h1's
# children), and a combinator with nothing after it is no selector.
(deftest a-selectors-spaces-around-a-comma-or-at-its-end-select-nothing-more
  (def html "<div><h1>Head <b>bold</b></h1><p class='x'>para</p></div>")
  (is= [{"k" ["Head bold" "para"]} {"k" ["Head bold"]} {"k" ["para"]}
        [false "web.crawl extract \"k\": \"div >\" is neither a CSS selector nor an XPath expression"]]
       [(select/extract html {"k" "h1 , p"}) (select/extract html {"k" "h1 "}) (select/extract html {"k" " .x "})
        (protect (select/extract html {"k" "div >"}))]))

# A rendered crawl whose start page robots.txt disallows starts no browser
# (a regression: the browser loaded the start page before robots.txt was
# asked about it).
(deftest a-rendered-crawl-never-loads-a-start-page-robots-disallows
  (def heard @[])
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (array/push heard (req :target))
                       (if (= (req :target) "/robots.txt")
                         {:status 200 :headers {"Content-Type" "text/plain"} :body "User-agent: *\nDisallow: /\n"}
                         {:status 200 :headers {"Content-Type" "text/html"} :body "<title>Home</title>"}))))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  (def crawl (dsl/bind-tool web/web-crawl with-browser))
  (def result (defer (:close s) (crawl (string base "/") :render true)))
  (is= [[] [(string "read no page of " base "/: the site refused or robots.txt disallows it")] @["/robots.txt"] nil]
       [(result :pages) (result :notes) heard (os/stat log-file)])
  (array/clear facts))

# A page the site answers with an error is in :failed and one that is
# neither HTML nor text is a note; neither is read as a page (a regression:
# both were taken for an HTML page and ended the crawl with an error).
(deftest a-crawl-lists-failed-pages-and-notes-pages-it-cannot-read
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (case (req :target)
                         "/" {:status 200 :headers {"Content-Type" "text/html"}
                              :body "<title>Home</title><a href=\"/missing\">m</a> <a href=\"/img\">i</a>"}
                         "/img" {:status 200 :headers {"Content-Type" "image/png"} :body "x"}
                         {:status 404 :body "no"}))))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  (def crawl (dsl/bind-tool web/web-crawl with-browser))
  (def result (defer (:close s) (crawl (string base "/"))))
  (is= [@[(string base "/")] [{:url (string base "/missing") :status 404}]
        [(string base "/img: not HTML or text (image/png)")]]
       [(map |($ :url) (result :pages)) (result :failed) (result :notes)])
  (array/clear facts))

# A smart crawl starts one browser, at the first page that needs
# JavaScript, and loads every later such page in it (a regression: each
# page that needed it started a browser of its own).
(deftest a-smart-crawl-starts-one-browser-for-the-pages-that-need-javascript
  (def app "<html><body><div id=app></div><script src=/app.js></script>")
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (case (req :target)
                         "/" {:status 200 :headers {"Content-Type" "text/html"}
                              :body "<title>Home</title><p>A static home page with enough words to read as one.</p><a href=/a>a</a> <a href=/b>b</a>"}
                         "/a" {:status 200 :headers {"Content-Type" "text/html"} :body app}
                         "/b" {:status 200 :headers {"Content-Type" "text/html"} :body app}
                         {:status 404 :body "no"}))))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  (def result (defer (:close s) ((dsl/bind-tool web/web-crawl with-browser) (string base "/") :mode :smart)))
  (def log (browser-log))
  (is= [@[(string base "/") (string base "/a") (string base "/b")] 1 @[(string base "/a") (string base "/b")] [] []]
       [(map |($ :url) (result :pages)) (count |($ :argv) log)
        (seq [e :in log :when (= (e :method) "Page.navigate")] (get-in e [:params :url])) (result :failed) (result :notes)])
  (array/clear facts))

# pa-core's browsing waits: a rendered page waits for its delay, its
# selector and its network to go quiet before it is read, in one script the
# page runs; a plain crawl refuses them.
(deftest a-rendered-page-waits-for-its-delay-selector-and-idle-network-before-it-is-read
  (def s (http/serve "127.0.0.1" 0 (fn [req] {:status 200 :headers {"Content-Type" "text/html"} :body "<title>Home</title>"})))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  (def crawl (dsl/bind-tool web/web-crawl with-browser))
  (def result (defer (:close s) (crawl (string base "/") :render true :max-pages 1
                                       :wait-delay 0.2 :wait-selector "#ready" :wait-idle 2)))
  (def script (crawler/settle-script {:delay 0.2 :selector "#ready" :idle 2}))
  (is= [1 1 [false "web-crawl: :wait-idle works with :render true or :mode :smart"]]
       [(length (result :pages))
        (count |(= script (get-in $ [:params :expression])) (browser-log))
        (protect (crawl (string base "/") :wait-idle 1))])
  (is (string/find "await sleep(200);" script))
  (is (string/find `document.querySelector("#ready")` script))
  (array/clear facts))

# pa-core's `actions:`: the automation steps named for a page's path or URL
# run on it, in order, before it is read; a step that fails is a note; a
# plain crawl refuses them.
(deftest a-rendered-crawl-runs-the-actions-named-for-a-page-before-it-is-read
  (def s (http/serve "127.0.0.1" 0 (fn [req] {:status 200 :headers {"Content-Type" "text/html"} :body "<title>Home</title>"})))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  (def crawl (dsl/bind-tool web/web-crawl with-browser))
  (def result (defer (:close s) (crawl (string base "/") :render true :max-pages 1
                                       :actions {"/" [{:Evaluate "window.x = 1"} {"ScrollY" 120} "Teleport"]
                                                 "/elsewhere" [{:Evaluate "window.never = 1"}]})))
  (def asked (seq [e :in (browser-log) :let [x (get-in e [:params :expression])]
                   :when (and x (string/has-prefix? "window." x))] x))
  (is= [@["window.x = 1" "window.scrollBy(0, 120)"] [(string base "/: Teleport failed: unknown action")]
        [false "web-crawl: :actions works with :render true or :mode :smart"]]
       [asked (result :notes) (protect (crawl (string base "/") :actions {"/" ["WaitForNavigation"]}))])
  (array/clear facts))

# A rendered crawl takes the user's proxies in turn, page by page: each in a
# browser context of its own (socks5h is socks5 to Chrome), a proxy's
# credentials answered when it asks for them and never put in its URL.
(deftest a-rendered-crawl-takes-the-users-proxies-in-turn
  (def dir (string tmp "/agent-proxies"))
  (os/mkdir dir)
  (spit (string dir "/settings.json")
        (json/encode {:web {:crawl {:respectRobotsTxt false
                                    :proxies ["http://u:p@127.0.0.1:1" "socks5h://127.0.0.1:2"]}}}))
  (def scope (types/make-scope :cwd work :env {"CHROME_PATH" program "FAKE_BROWSER_LOG" log-file}))
  (def crawl (dsl/bind-tool web/web-crawl {:scope scope :kernel @{} :orphan-journal journal
                                           :host-call (fn [_ payload] (web-identity/serve dir scope payload))}))
  (def result (crawl "https://example.test/rotate/1" :render true :max-pages 2))
  (def log (browser-log))
  (defn of [method] (seq [e :in log :when (= (e :method) method)] (e :params)))
  (is= [@["https://example.test/rotate/1" "https://example.test/rotate/2"]
        @[{:proxyServer "http://127.0.0.1:1" :disposeOnDetach false} {:proxyServer "socks5://127.0.0.1:2" :disposeOnDetach false}]
        @["C1" "C2"]
        @[{:patterns [{:urlPattern "*" :requestStage "Request"}] :handleAuthRequests true}]]
       [(map |($ :url) (result :pages)) (of "Target.createBrowserContext")
        (map |($ :browserContextId) (of "Target.createTarget")) (of "Fetch.enable")])
  (array/clear facts))

# A quiet load waits at most 15 s for the network to go idle, but the
# page's own deadline still ends it (a regression: the quiet wait took the
# caller's deadline for its own and the work went on past it).
(deftest a-quiet-load-keeps-the-callers-deadline
  (def scope (types/make-scope :cwd work :env {"CHROME_PATH" program "FAKE_BROWSER_LOG" log-file
                                                "FAKE_BROWSER_NEVER_IDLE" "1"}))
  (is= [false "loading https://example.test/q timed out after 1s"]
       (protect (browser/with-page scope {:url "https://example.test/q" :timeout 1 :quiet true :doing "loading"}
                  (fn [_] :read))))
  (browser-log))

# A stopped cell's cancel ends the crawl: it is the crawl's error, never a
# page's note in a result the crawl goes on to return.
(deftest a-stopped-cells-cancel-ends-the-crawl
  (def hung (ev/chan 1))
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (case (req :target)
                         "/" {:status 200 :headers {"Content-Type" "text/html"} :body "<a href=\"/slow\">s</a>"}
                         "/slow" (do (ev/give hung true) (ev/sleep 600) {:status 200 :body ""})
                         {:status 404 :body "no"}))))
  (def base (string "http://127.0.0.1:" (in (net/localname s) 1)))
  (def crawl (dsl/bind-tool web/web-crawl with-browser))
  (def done (ev/chan 1))
  (def cell (ev/go (fn [] (ev/give done (protect (crawl (string base "/")))))))
  (ev/take hung)
  (ev/cancel cell "cancelled")
  (def ended (ev/with-deadline 10 (ev/take done)))
  (:close s)
  (is= [false "cancelled"] ended)
  (array/clear facts))

(deftest crawl-facts-add-their-counts-and-keep-the-slowest
  (def counts @{})
  (facts/note counts "web.crawl" {:pages 3 :identity true :ms 40})
  (facts/note counts "web.crawl" {:pages nil :identity false :ms 25})
  (facts/note counts "web.crawl" {:pages 2 :mode :render :warc true :shaped true :extracted true
                                  :session-cookies true :automate-calls 4 :ms 30})
  (facts/note counts "web.crawl" {:pages 1 :mode :smart :ms 10})
  (is= @{"web_crawl_count" 4 "web_crawl_plain_count" 2 "web_crawl_rendered_count" 1 "web_crawl_smart_count" 1
         "web_crawl_page_count" 6 "web_crawl_failed_count" 1 "web_crawl_identity_count" 1
         "web_crawl_warc_count" 1 "web_crawl_transformed_count" 1 "web_crawl_extract_count" 1
         "web_crawl_session_cookie_count" 1 "web_crawl_automate_count" 1
         "web_crawl_automate_model_call_count" 4 "web_crawl_max_ms" 40}
       counts))

(defn- remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each n (os/dir p) (remove-tree (string p "/" n))))
  (os/rm p))
(remove-tree tmp)

# chromey's user agent override: the platform its system names and the
# client hints spider_fingerprint builds for it, a known-good full version
# of its major (random, so stood for here), brands in the order its major
# takes (a regression: the browser was given the user agent alone).
(deftest the-user-agent-override-carries-its-client-hints
  (defn seen [ua]
    (def o (stealth/user-agent-override ua))
    (def v (get-in o [:userAgentMetadata :brands 0 :version]))
    (def major (first (string/split "." v)))
    [(truthy? (index-of v (chrome-versions/versions major)))
     (json/decode (string/replace-all v "V" (json/encode o)))])
  (def win "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36")
  (def mac "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36")
  (defn brands [& names] (map (fn [[b v]] @{"brand" b "version" v}) names))
  (defn as-sent [o] (json/decode (json/encode o)))
  (is= [[true (as-sent @{"userAgent" win "platform" "Win32"
                "userAgentMetadata" @{"brands" (brands ["Chromium" "V"] ["Google Chrome" "V"] ["Not-A.Brand" "8.0.0.0"])
                                      "fullVersionList" (brands ["Chromium" "V"] ["Google Chrome" "V"] ["Not-A.Brand" "8.0.0.0"])
                                      "platform" "Windows" "platformVersion" "10.0" "architecture" "x86" "model" ""
                                      "mobile" false "bitness" "64" "wow64" false}})]
        [true (as-sent @{"userAgent" mac "platform" "MacIntel"
                "userAgentMetadata" @{"brands" (brands ["Google Chrome" "V"] ["Chromium" "V"] ["Not?A_Brand" "8.0.0.0"])
                                      "fullVersionList" (brands ["Google Chrome" "V"] ["Chromium" "V"] ["Not?A_Brand" "8.0.0.0"])
                                      "platform" "macOS" "platformVersion" "15.5.0" "architecture" "arm" "model" ""
                                      "mobile" false "bitness" "64"}})]]
       [(seen win) (seen mac)]))

# `:block ["ads"]` is spider's built-in ad list as chromey's adblock engine
# reads it: a pattern anywhere in the lowercased URL of a subresource it
# can block, never the page itself nor a font.
(deftest the-ads-block-is-spiders-ad-pattern-list
  (def ads {:kinds {:ads true}})
  (is= @[true true true false false false false]
       (map |(truthy? (browser/blocked? ads ;$))
            [["https://cdn.example.org/js/Site-Ads.js?v=2" "Script"]
             ["https://www.googletagmanager.com/gtm.js?id=X" "XHR"]
             ["https://pics.example.org/banner-ad.png" "Image"]
             ["https://ads.example.org/banner-ad.png" "Document"]
             ["https://cdn.example.org/fonts/brand-ad.woff2" "Font"]
             ["https://doubleclick.net/pixel" "Image"]
             ["https://example.org/article.html" "Script"]])))

(report)
