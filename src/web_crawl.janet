# `(web-crawl url)`: a site read page by page, breadth first (pa-core's
# web_crawl/mod.rs over spider). A page is read over HTTP (`:mode :http`,
# the default), loaded in a local headless browser (`:render true` or
# `:mode :render`: one browser for the crawl, over ./web_browser's DevTools
# client), or read over HTTP and loaded in a browser only when its HTML
# says it needs JavaScript (`:mode :smart`: one browser for the crawl too,
# started by the first such page). The crawl obeys the site's
# robots.txt (unless the user's `web.crawl.respectRobotsTxt` is false),
# stays on the start page's host (`:subdomains` adds those under it),
# within `:max-pages` and `:max-depth`, and returns what it read by its
# `:timeout`. Each page can be shaped (`:format`), have values extracted
# (`:extract`, ./web_select), be handed to the user's web.crawl.ai model
# first (`:automate`, rendered crawls only: ./web_automate's engine, three
# rounds a page), and every response is appended to a WARC file (`:warc`).
# A followed link must match an `:include` regex and none of the
# `:exclude` ones; `:budget` caps the pages under path prefixes;
# `:external-domains` names other hosts of the site; `:sitemap` reads the
# site's /sitemap.xml once its links are done. Past the result's
# 400,000-char budget a page is paged out under a handle (`:keep`).
#
# A stopped cell stops the crawl: every wait runs where a cancellation of
# the call goes on up (./web_automate `bounded`), so it never reads as one
# page's failure.

(import ./web_browser :as browser)
(import ./web_automate :as automate)
(import ./web_read :as wr)
(import ./web_select :as select)
(import ./std/http :as http)
(import ./shell/regex :as regex)

(def default-pages "Pages unless asked otherwise." 20)
(def max-pages "The most pages a crawl may ask for." 200)
(def default-depth "Links from the start page unless asked otherwise." 3)
(def max-depth "The deepest a crawl may ask to go." 25)
(def default-chars "Characters of each page's markdown unless asked otherwise." 8000)
(def default-timeout "The whole crawl's deadline in seconds unless asked otherwise." 60)
(def max-timeout "The longest deadline a crawl may ask for, in seconds." 600)
(def automate-rounds "Model rounds `:automate` runs on each page." 3)
(def formats "The renderings `:format` takes." ["markdown" "commonmark" "text" "html" "xml"])
(def- page-timeout "Seconds one page's read may take." 30)
(def total-chars "Characters of markdown one crawl's result holds; a page past them is paged out." 400000)
(def max-budget "The most pages one `:budget` entry may allow." 200)
(def max-wait "The longest any one browser wait may be, in seconds." 60)
(def- max-sitemaps "The most sitemap files one crawl reads (an index and the sitemaps it lists)." 10)

(defn patterns
  ```The `:include` or `:exclude` (`name`): one regex or a list of them, compiled
  (Perl's syntax, as the regex crate spider uses); an invalid one raises
  naming it.```
  [name value]
  (def all (cond (nil? value) [] (string? value) [value] (indexed? value) value
                 (errorf "web-crawl: %s is a URL regex or a list of them" name)))
  (seq [p :in all]
    (unless (string? p) (errorf "web-crawl: %s takes regexes as strings" name))
    (match (protect (regex/compile p :perl true))
      [true re] re
      [false err] (errorf "web.crawl: invalid pattern %j: %s" p err))))

(defn budget
  ```The `:budget` ({path-prefix pages}, "*" for every path) as [[prefix pages]
  ...], longest prefix first; an entry out of range raises.```
  [value]
  (unless (dictionary? value) (error "web.crawl budget must map paths to page counts"))
  (sort-by |(- (length ($ 0)))
           (seq [[path pages] :pairs value]
             (unless (and (int? pages) (<= 1 pages max-budget))
               (errorf "web.crawl budget for %j must be 1 to %d pages" (string path) max-budget))
             [(string path) pages])))

(defn settle-script
  ```The JavaScript a rendered page runs before it is read, for `waits`
  ({:delay secs :selector css :idle secs}; each at most `max-wait`): a
  promise that resolves once the delay passed, the selector matches (or
  its wait ran out) and the page's resources stopped growing for half a
  second (at most :idle seconds); nil when there is nothing to wait for.```
  [waits]
  (def {:delay delay :selector selector :idle idle} waits)
  (when (or delay selector idle)
    (string "(async () => {const sleep = ms => new Promise(r => setTimeout(r, ms));"
            (if delay (string "await sleep(" (math/round (* 1000 delay)) ");") "")
            (if selector
              (string/format "for (const end = Date.now() + %d; !document.querySelector(%j) && Date.now() < end;) await sleep(100);"
                             (* 1000 max-wait) selector)
              "")
            (if idle
              (string "for (let end = Date.now() + " (math/round (* 1000 idle)) ", seen = -1, still = 0; still < 500 && Date.now() < end;)"
                      " {const n = performance.getEntriesByType('resource').length;"
                      " if (n === seen && document.readyState === 'complete') still += 100; else {seen = n; still = 0;}"
                      " await sleep(100);}")
              "")
            "return true;})()")))

(defn page-steps
  ```The automation steps `actions` ({url-or-path [step ...]}) names for
  page `u`, as [[action value] ...]: a step is a one-entry dictionary
  ({:Click "css"}) or an action's name alone ("WaitForNavigation").```
  [actions u]
  (def path (or ((http/parse-url u) :target) "/"))
  (seq [[k steps] :pairs (or actions {})
        :when (index-of (string k) [u path])
        step :in steps
        pair :in (if (dictionary? step) (pairs step) [[step nil]])]
    [(keyword (pair 0)) (pair 1)]))

(defn sitemap-locations
  "The <loc> URLs of sitemap XML `text`, in order."
  [text]
  (or (peg/match ~(any (+ (* "<loc>" (any (set " \t\r\n")) (<- (to (* (any (set " \t\r\n")) "</loc>")))) 1)) text) @[]))

(defn- bare [host] (let [h (string/ascii-lower (or host ""))] (if (string/has-prefix? "www." h) (string/slice h 4) h)))

# ------------------------------------------------------------------
# robots.txt

(defn robots-rules
  ```The rules robots.txt `text` sets for `agent` (a user agent): the
  groups naming a token the agent contains, else the `*` groups, as
  [[allow? path-pattern] ...]; empty when nothing applies.```
  [text agent]
  (def agent (string/ascii-lower agent))
  (def groups @[])
  (var current nil)
  (var in-agents false)
  (each raw (string/split "\n" text)
    (def line (string/trim (first (string/split "#" raw))))
    (when-let [at (string/find ":" line)]
      (def field (string/ascii-lower (string/trim (string/slice line 0 at))))
      (def value (string/trim (string/slice line (inc at))))
      (case field
        "user-agent" (do (unless in-agents (set current @{:agents @[] :rules @[]}) (array/push groups current))
                       (array/push (current :agents) (string/ascii-lower value))
                       (set in-agents true))
        "allow" (when current (set in-agents false) (array/push (current :rules) [true value]))
        "disallow" (when current (set in-agents false) (array/push (current :rules) [false value]))
        (set in-agents false))))
  (def named (filter (fn [g] (some |(and (not= $ "*") (not (empty? $)) (string/find $ agent)) (g :agents))) groups))
  (def chosen (if (empty? named) (filter |(index-of "*" ($ :agents)) groups) named))
  (seq [g :in chosen r :in (g :rules) :unless (empty? (r 1))] r))

(defn- pattern-matches? [pattern path]
  # `*` any run, a closing `$` the path's end.
  (def anchored (string/has-suffix? "$" pattern))
  (def parts (string/split "*" (if anchored (string/slice pattern 0 -2) pattern)))
  (var at 0)
  (var ok (string/has-prefix? (first parts) path))
  (when ok (set at (length (first parts))))
  (each p (slice parts 1)
    (when ok
      (if-let [i (string/find p path at)] (set at (+ i (length p))) (set ok false))))
  (and ok (or (not anchored)
              (if (= 1 (length parts)) (= at (length path))
                (string/has-suffix? (last parts) path)))))

(defn allowed?
  "Whether `rules` (`robots-rules`') let `path` (with its query) be read: the longest match wins, an allow a tie."
  [rules path]
  (var best nil)
  (each [allow pattern] rules
    (when (pattern-matches? pattern path)
      (when (or (nil? best) (> (length pattern) (length (best 1)))
                (and (= (length pattern) (length (best 1))) allow))
        (set best [allow pattern]))))
  (or (nil? best) (best 0)))

# ------------------------------------------------------------------
# WARC

(defn- warc-record
  "One WARC/1.1 record of `kind` for `url` holding `block` of `content-type`."
  [kind url content-type block]
  (def id (string/join (map |(string/format "%02x" $) (os/cryptorand 16))))
  (string "WARC/1.1\r\nWARC-Type: " kind
          "\r\nWARC-Record-ID: <urn:uuid:" (string/slice id 0 8) "-" (string/slice id 8 12) "-" (string/slice id 12 16)
          "-" (string/slice id 16 20) "-" (string/slice id 20) ">"
          "\r\nWARC-Date: " (os/strftime "%Y-%m-%dT%H:%M:%SZ" (os/time))
          "\r\nWARC-Target-URI: " url "\r\nContent-Type: " content-type
          "\r\nContent-Length: " (length block) "\r\n\r\n" block "\r\n\r\n"))

# ------------------------------------------------------------------
# The crawl

(defn- needs-js?
  "Whether a page read over HTTP needs a browser (smart mode): an app shell with next to no text, or a <noscript> asking for JavaScript."
  [html text]
  (def lower (string/ascii-lower html))
  (or (and (< (length (string/trim text)) 50) (truthy? (string/find "<script" lower)))
      (truthy? (when-let [at (string/find "<noscript" lower)]
                 (string/find "javascript" (string/slice lower at (or (string/find "</noscript" lower at) (length lower))))))))

(defn crawl
  ```Crawl `url` for `scope`. `opts`: :max-pages :max-depth :subdomains
  :max-chars :timeout :mode (:http :render :smart) :format :extract :warc
  (an absolute path) :include and :exclude (`patterns`), :budget
  (`budget`), :external-domains, :sitemap, :waits (`settle-script`'s),
  :actions (`page-steps`'), :retry (0 to 3),
  :keep (fn [text] -> a handle
  or nil), :automate (a goal) with :model, :identity, :jar,
  :journal, and the reader's :fetch (fn [url site] -> {:url :status
  :reason :headers :body}) and :read (fn [html url] -> {:title :markdown
  :text :links}, links absolute). Returns [result outcome]: result {:url
  :render :mode :pages :failed :truncated :notes :warc :automation :text},
  outcome the counts telemetry takes.```
  [scope url opts]
  (def started (os/clock :monotonic))
  (def {:fetch fetch :read read-html :identity id :mode mode} opts)
  (def limit (opts :max-pages))
  (def depth-limit (opts :max-depth))
  (def max-chars (opts :max-chars))
  (def timeout (opts :timeout))
  (def goal (opts :automate))
  (def includes (or (opts :include) []))
  (def excludes (or (opts :exclude) []))
  (def budgets (or (opts :budget) []))
  (def all-pages (if-let [[_ n] (find |(= "*" ($ 0)) budgets)] (min n limit) limit))
  (def taken @{})
  (var chars 0)
  (var sitemap-read (not (opts :sitemap)))
  (def model (opts :model))
  (def start (http/parse-url url))
  (def site {:host (start :host) :headers (id :site-headers)})
  (def origin (string (start :scheme) "://" (start :host)
                      (if (index-of (start :port) [80 443]) "" (string ":" (start :port)))))
  (def pages @[])
  (def failed @[])
  (def notes @[])
  (def usage @{:llm-calls 0 :prompt-tokens 0 :completion-tokens 0 :total-tokens 0})
  (var records 0)
  (var session-cookies false)
  (var timed-out false)
  (defn archive [kind u content-type block]
    (when-let [path (opts :warc)]
      (with [f (file/open path :ab)] (file/write f (warc-record kind u content-type block)))
      (++ records)))
  (defn on-site? [u]
    (def h (bare ((http/parse-url u) :host)))
    (def s (bare (start :host)))
    (or (= h s) (and (opts :subdomains) (string/has-suffix? (string "." s) h))
        (truthy? (index-of h (map bare (or (opts :external-domains) []))))))
  # robots.txt, read without the user's headers, cookies and credentials.
  (def rules
    (if (id :robots)
      (match (automate/bounded page-timeout |(fetch (string origin "/robots.txt") nil))
        [:value r] (if (= 200 (r :status)) (robots-rules (string (r :body)) (id :user-agent)) [])
        _ [])
      []))
  (defn permitted? [u] (allowed? rules (or ((http/parse-url u) :target) "/")))
  (def seen @{})
  (def queue @[])
  # A followed link (not the start page) must match an include and no exclude.
  (defn wanted? [u depth]
    (or (zero? depth)
        (and (or (empty? includes) (some |(regex/find $ u) includes))
             (not (some |(regex/find $ u) excludes)))))
  (defn enqueue [u depth]
    (def u (first (string/split "#" u)))
    (when (and (not (seen u)) (on-site? u) (wanted? u depth))
      (put seen u true)
      (array/push queue [u depth])))
  (enqueue url 0)
  # One page read: kept, failed or noted.
  (defn keep-page [u final-url status html depth automation]
    (def p (read-html html final-url))
    (def shaped (case (opts :format) "text" (p :text) "html" html "xml" (wr/to-xml html)
                   "commonmark" (wr/commonmark (p :markdown)) (p :markdown)))
    (def [shown truncated] (wr/truncate shaped max-chars))
    (def entry @{:url u :final-url final-url :status status :title (p :title) :markdown shown
                 :truncated truncated :total-chars (length shaped) :links (tuple/slice (take 200 (p :links))) :notes @[]})
    (when automation (put entry :automation automation))
    (when-let [spec (opts :extract)]
      (match (protect (select/extract html spec))
        [true v] (put entry :extract v)
        [false err] (array/push (entry :notes) (string "nothing extracted: " err))))
    # Past the result's budget the page is paged out (the extraction stays).
    (if (<= (+ chars (length shown)) total-chars)
      (+= chars (length shown))
      (let [handle (when-let [keep (opts :keep)] (keep shaped))
            note (if handle
                   (string/format "past the crawl's %d-char output budget: the page is paged out as %s (%d chars); read it with output-read"
                                  total-chars handle (length shaped))
                   (string/format "past the crawl's %d-char output budget and this session keeps no paged-out output: read it with web-read"
                                  total-chars))]
        (when handle (put entry :handle handle))
        (array/push (entry :notes) note)
        (merge-into entry {:markdown "" :truncated true :text note})))
    (array/push pages entry)
    (when (< depth depth-limit) (each l (p :links) (enqueue l (inc depth)))))
  # A page over HTTP: [response body] when it is HTML for the caller to
  # read; anything else is kept, failed or noted here and answers nil.
  (defn read-http [u depth]
    # A page that timed out, failed or answered 5xx is asked again, `:retry` times at most.
    (var answer (automate/bounded page-timeout |(fetch u site)))
    (for _ 0 (or (opts :retry) 0)
      (when (match answer [:value r] (>= (r :status) 500) _ true)
        (set answer (automate/bounded page-timeout |(fetch u site)))))
    (match answer
      [:timeout] (do (array/push notes (string u ": timed out after " page-timeout "s")) nil)
      [:error err] (do (array/push notes (string u ": " err)) nil)
      [:value r]
      (let [ct (get-in r [:headers "content-type"] "")
            body (string (r :body))]
        (archive "response" (r :url) "application/http; msgtype=response"
                 (string "HTTP/1.1 " (r :status) " " (or (r :reason) "") "\r\n"
                         (string/join (seq [[k v] :pairs (or (r :headers) {})] (string k ": " v "\r\n")))
                         "\r\n" body))
        (cond
          (>= (r :status) 400) (do (array/push failed {:url u :status (r :status)}) nil)
          (or (string/find "html" ct) (and (= ct "") (string/find "<html" (string/ascii-lower body)))) [r body]
          (string/has-prefix? "text/" ct) (do (array/push pages @{:url u :final-url (r :url) :status (r :status) :title nil
                                                                  :markdown (first (wr/truncate body max-chars))
                                                                  :truncated (> (length body) max-chars)
                                                                  :total-chars (length body) :links [] :notes @[]})
                                            nil)
          (do (array/push notes (string u ": not HTML or text (" ct ")")) nil)))))
  # A page in the browser: loaded (unless it is the one already there),
  # automated, and read as it is then.
  (defn read-rendered [page u depth first-load]
    (match (automate/bounded page-timeout |(if first-load [true nil] (browser/try-navigate page u)))
      [:timeout] (array/push notes (string u ": timed out after " page-timeout "s"))
      [:error err] (array/push notes (string u ": " err))
      [:value [false why]] (array/push notes (string u ": " why))
      [:value _]
      (let [_ (when-let [script (settle-script (or (opts :waits) {}))]
                (match (automate/bounded (+ (* 3 max-wait) 5) |(browser/try-evaluate page script))
                  [:value [false why]] (array/push notes (string u ": the wait failed: " why))
                  [:timeout] (array/push notes (string u ": the wait ran out"))
                  [:error err] (array/push notes (string u ": the wait failed: " err))
                  _ nil))
            # The automation steps named for the page's URL or path, in order.
            _ (each [action value] (page-steps (opts :actions) u)
                (when-let [why (automate/run-step page action value)]
                  (array/push notes (string u ": " action " failed: " why))))
            answered (browser/evaluate page "performance.getEntriesByType('navigation')[0]?.responseStatus || 200")
            status (if (number? answered) answered 200)]
        (if (>= status 400)
          (array/push failed {:url u :status status})
          (let [automation
                (when goal
                  (def before (merge @{} usage))
                  (automate/rounds scope page u model automate-rounds (string "The goal on this page: " goal)
                                   :usage usage :outcome @{:steps 0 :calls 0})
                  {:llm-calls (- (usage :llm-calls) (before :llm-calls))
                   :prompt-tokens (- (usage :prompt-tokens) (before :prompt-tokens))
                   :completion-tokens (- (usage :completion-tokens) (before :completion-tokens))
                   :total-tokens (- (usage :total-tokens) (before :total-tokens))})
                final-url (browser/evaluate page "location.href")
                html (browser/evaluate page "document.documentElement.outerHTML")]
            (archive "resource" final-url "text/html" html)
            (keep-page u final-url status html depth automation))))))
  # The budget entry `u`'s path falls under (the longest prefix but "*"),
  # or nil; a full one skips the page.
  (defn budget-of [u]
    (def path (or ((http/parse-url u) :target) "/"))
    (find |(and (not= "*" ($ 0)) (string/has-prefix? ($ 0) path)) budgets))
  # The sitemap's pages join the frontier once the links are done; an
  # index's sitemaps are read in turn.
  (defn read-sitemap []
    (set sitemap-read true)
    (def files @[(string origin "/sitemap.xml")])
    (var read-files 0)
    (while (and (not (empty? files)) (< read-files max-sitemaps))
      (def f (first files))
      (array/remove files 0)
      (++ read-files)
      (match (automate/bounded page-timeout |(fetch f nil))
        [:value r] (when (= 200 (r :status))
                     (def text (string (r :body)))
                     (each loc (sitemap-locations text)
                       (if (string/find "<sitemapindex" text) (array/push files loc) (enqueue loc depth-limit))))
        [:timeout] (array/push notes (string f ": timed out after " page-timeout "s"))
        [:error err] (array/push notes (string f ": " err)))))
  (var smart-page nil)
  (var bfs nil)
  (set bfs (fn [page]
    (var first-load (not (nil? page)))
    (while (and (or (not (empty? queue)) (not sitemap-read)) (< (+ (length pages) (length failed)) all-pages))
      (when (empty? queue) (read-sitemap))
      (def [u depth] (if (empty? queue) [nil nil] (first queue)))
      (unless (empty? queue) (array/remove queue 0))
      (def entry (when u (budget-of u)))
      (when (and u (permitted? u) (or (nil? entry) (< (get taken (entry 0) 0) (entry 1))))
        (when entry (put taken (entry 0) (inc (get taken (entry 0) 0))))
        (cond
          page (do (read-rendered page u depth first-load) (set first-load false))
          (= mode :smart)
          (when-let [[r body] (read-http u depth)]
            (def p (read-html body (r :url)))
            (cond
              (not (needs-js? body (p :text))) (keep-page u (r :url) (r :status) body depth nil)
              # One browser for the crawl, started by the first page that
              # needs it: the rest of the crawl goes on inside it.
              smart-page (read-rendered smart-page u depth false)
              (match (automate/bounded (+ timeout 5)
                                       |(browser/with-page scope {:url u :identity id :jar (opts :jar) :timeout (+ timeout 5)
                                                                  :journal (opts :journal) :doing "rendering"}
                                          (fn [pg]
                                            (set smart-page pg)
                                            (read-rendered pg u depth true)
                                            (bfs nil))))
                [:value [_ cookies]] (do (set smart-page nil) (when cookies (set session-cookies true)))
                # A browser that ended early leaves the rest of the queue to
                # the loop, and the next page that needs one starts another.
                [:timeout] (do (set smart-page nil) (array/push notes (string u ": timed out after " (+ timeout 5) "s")))
                [:error err] (do (set smart-page nil) (array/push notes (string u ": " err))))))
          (when-let [[r body] (read-http u depth)] (keep-page u (r :url) (r :status) body depth nil)))))))
  (match (automate/bounded timeout
                           |(cond
                              # robots.txt keeps the browser off a start page it disallows.
                              (not (permitted? url)) nil
                              (= mode :render)
                              (let [[_ cookies] (browser/with-page scope {:url url :identity id :jar (opts :jar)
                                                                          :timeout (+ timeout 5) :journal (opts :journal)
                                                                          :doing "crawling"}
                                                  bfs)]
                                (set session-cookies cookies))
                              (bfs nil)))
    [:timeout] (set timed-out true)
    # The browser's own deadline words the crawl's when it fires inside it.
    [:error (err (and (string? err) (string/has-prefix? (string "crawling " url " timed out after") err)))] (set timed-out true)
    [:error err] (error err)
    _ nil)
  (when timed-out (array/push notes (string "the crawl's " timeout "s deadline passed; these are the pages read by then")))
  (when (and (empty? pages) (empty? failed))
    (array/push notes (string "read no page of " url ": the site refused or robots.txt disallows it")))
  (def truncated (or timed-out (not (empty? queue))))
  (def mode-name (case mode :render "render" :smart "smart" "http"))
  (def automation (when goal {:llm-calls (usage :llm-calls) :total-tokens (usage :total-tokens)}))
  (def lines @[(string "Crawled " (length pages) " page" (if (= 1 (length pages)) "" "s") " from " url
                       " (" (case mode :render "rendered" :smart "smart" "http") ")" (if truncated ", truncated" ""))])
  (eachp [i p] pages
    (array/push lines (string (inc i) ". " (or (p :title) "(untitled)") " - " (p :final-url) " (" (p :total-chars) " chars"
                              (if-let [h (p :handle)] (string ", paged out as " h) "") ")")))
  (each f failed (array/push lines (string "Failed: " (f :url) " (HTTP " (f :status) ")")))
  (when automation
    (array/push lines (string "automate:: " (automation :llm-calls) " model request" (if (= 1 (automation :llm-calls)) "" "s")
                              " (" (automation :total-tokens) " tokens), billed to the user's web.crawl.ai account")))
  (each n notes (array/push lines (string "Note: " n)))
  (def result {:url url :render (not= mode :http) :mode mode-name
               :pages (tuple/slice (map table/to-struct (map |(put $ :notes (tuple/slice ($ :notes))) pages)))
               :failed (tuple/slice failed) :truncated truncated :notes (tuple/slice notes)
               :warc (when (opts :warc) {:path (opts :warc) :records records})
               :automation automation :text (string/join lines "\n")})
  [(automate/scrub result (get model :key))
   {:pages (length pages) :mode mode :warc (truthy? (opts :warc)) :shaped (truthy? (opts :format))
    :extracted (truthy? (opts :extract)) :session-cookies session-cookies
    :automate-calls (when goal (usage :llm-calls))
    :ms (math/round (* 1000 (- (os/clock :monotonic) started)))}])
