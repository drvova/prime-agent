# Web tools: search, read, capture and crawl.
#
# Requests go through the session scope's proxy settings and keys, never
# the process's. An HTML page is read as markdown (src/web_read.janet: its
# main content, headings with anchors, code, tables and links; chrome
# dropped) and its links are collected. Search uses whichever keyed
# provider the scope's environment names (Serper, Brave, SearXNG); each
# endpoint can be pointed elsewhere with <PROVIDER>_ENDPOINT.

(use ./dsl)
(import ./types :as types)
(import ./std/http :as http)
(import ./std/json :as json)
(import ./web_read :as wr)
(import ./web_capture :as capture)
(import ./web_browser :as browser)
(import ./web_automate :as automate)
(import ./web_crawl :as crawler)
(import ./web_identity :as identity)
(import ./web_shape :as shape)
(import ./web_select :as select)

(def max-page-bytes "The most of one page that is read." (* 4 1024 1024))
(def default-text-chars "How much of a page's text web-read returns by default." 20000)

# ------------------------------------------------------------------
# HTML to text

(def- block-tags {"p" true "div" true "br" true "li" true "tr" true "h1" true "h2" true "h3" true
                  "h4" true "h5" true "h6" true "pre" true "section" true "article" true
                  "header" true "footer" true "table" true "ul" true "ol" true "blockquote" true})

(def- html-peg
  (peg/compile
    ~{:name (<- (some (+ :w (set "-:"))))
      :attrs (any (if-not ">" 1))
      :skip (* "<" (+ "script" "style" "noscript" "template" "SCRIPT" "STYLE")
               (thru (* "</" (+ "script" "style" "noscript" "template" "SCRIPT" "STYLE") (thru ">"))))
      :comment (* "<!--" (thru "-->"))
      :href (* "href" :s* "=" :s* (+ (* "\"" (<- (to "\"")) "\"") (* "'" (<- (to "'")) "'")
                                     (<- (some (if-not (+ :s ">") 1)))))
      :anchor (* "<" (set "aA") :s (any (if-not (+ ">" "href") 1))
                 (? (/ :href ,|[:link $])) :attrs ">")
      :title (* "<title" :attrs ">" (/ (<- (to "</")) ,|[:title $]))
      :tag (* "<" (? "/") (/ :name ,|[:tag (string/ascii-lower $)]) :attrs ">")
      :text (/ (<- (some (if-not "<" 1))) ,|[:text $])
      :main (any (+ :skip :comment :title :anchor :tag :text (/ (<- 1) ,|[:text $])))}))

(defn html->page
  ```Read HTML as {:title :text :links}; links are as written (resolve them
  with `resolve-url`).```
  [html]
  (def parts (or (peg/match html-peg html) @[]))
  (def buf @"")
  (def links @[])
  (var title nil)
  (each [kind v] parts
    (case kind
      :text (buffer/push buf v)
      :tag (when (block-tags v) (buffer/push buf "\n"))
      :link (array/push links (wr/decode-entities v))
      :title (set title (string/trim (wr/decode-entities v)))))
  (def lines (filter |(not= $ "")
                     (map (fn [l] (string/join (filter |(not= $ "") (string/split " " (string/replace-all "\t" " " (string/replace-all "\r" "" l)))) " "))
                          (string/split "\n" (wr/decode-entities (string buf))))))
  {:title title :text (string/join lines "\n") :links (distinct links)})

(defn resolve-url
  "Resolve `ref` against the page URL `base`; nil for non-http links."
  [base ref]
  (def ref (first (string/split "#" ref)))
  (cond
    (or (string/has-prefix? "http://" ref) (string/has-prefix? "https://" ref)) ref
    (string/has-prefix? "//" ref) (string (first (string/split ":" base)) ":" ref)
    (or (= ref "") (string/find ":" (first (string/split "/" ref)))) nil
    (let [u (http/parse-url base)
          origin (string (u :scheme) "://" (u :host)
                         (if (or (and (= (u :scheme) "https") (= (u :port) 443))
                                 (and (= (u :scheme) "http") (= (u :port) 80))) "" (string ":" (u :port))))
          path (first (string/split "?" (u :target)))]
      (if (string/has-prefix? "/" ref)
        (string origin ref)
        (string origin (string/slice path 0 (inc (or (last (string/find-all "/" path)) 0))) ref)))))

# ------------------------------------------------------------------
# Fetching

(defn- fetch
  ```The `method` request of `url`, following redirects, with `headers`
  over the default ones on every hop and `site`'s (`{:host :headers}`)
  only on a hop to its host (a leading www. aside), so a redirect off the
  site never carries them (pa-core's RequestIdentity). Through `proxy`
  when one is named, else the scope's environment's.```
  [scope method url &named headers body site proxy]
  (var url url)
  (var res nil)
  (var hops 0)
  (defn bare [host] (let [h (string/ascii-lower host)] (if (string/has-prefix? "www." h) (string/slice h 4) h)))
  (while (nil? res)
    (def u (http/parse-url url))
    (def on-site (and site (= (bare (u :host)) (bare (site :host)))))
    (def r (http/request method url {:headers (merge {"User-Agent" "prime-agent" "Accept" "*/*"} (or headers {})
                                                     (if on-site (site :headers) {}))
                                     :body body :timeout 30
                                     :proxy (or proxy (http/proxy-for (scope :env) u))}))
    (if (and (index-of (r :status) [301 302 303 307 308]) (get-in r [:headers "location"]) (< hops 5))
      (do (++ hops) (set url (resolve-url url (get-in r [:headers "location"]))))
      (set res (merge r {:url url}))))
  (when (> (length (res :body)) max-page-bytes)
    (put (merge res) :body (buffer/slice (res :body) 0 max-page-bytes)))
  res)

(defn read-page
  ```Fetch `url` (its #fragment left off), with `headers` and `site` as
  `fetch` takes them, and read it: {:url :status :title :text :links
  :content-type}; an HTML page's :text is its readable markdown. With
  `shaping` (./web_shape `parse`'s) an HTML page is shaped instead
  (:method "html-transformed", and :language when its format is a code
  view), and any other page carries a note that it was not.```
  [scope url &named headers site shaping]
  (unless (or (string/has-prefix? "http://" url) (string/has-prefix? "https://" url))
    (errorf "web-read: only http(s) URLs are read, got %s" url))
  (def r (fetch scope "GET" (first (string/split "#" url)) :headers headers :site site))
  (def ct (get-in r [:headers "content-type"] ""))
  (def body (string (r :body)))
  (def html? (or (string/find "html" ct) (and (= ct "") (string/find "<html" (string/ascii-lower body)))))
  (def page (cond
              (and html? shaping)
              (let [shaped (shape/shape body |(resolve-url (r :url) $) shaping :url (r :url))]
                (merge (html->page body) shaped
                       {:method "html-transformed" :language (shape/language (shaping :format))}))
              html? (let [md (wr/html->markdown body |(resolve-url (r :url) $))]
                      (merge (html->page body) {:title (md :title) :text (md :markdown)}))
              {:title nil :text body :links []
               :notes (when shaping [(string "format: and transform: shape HTML pages; this "
                                             (if (= ct "") "page" (first (string/split ";" ct))) " is shown as usual")])}))
  (merge page {:url (r :url) :status (r :status) :content-type ct
               :links (tuple/slice (filter identity (map |(resolve-url (r :url) $) (page :links))))}))

# ------------------------------------------------------------------
# Search providers

(defn- endpoint [scope name default] (types/scope-getenv scope (string name "_ENDPOINT") default))

(defn- post-json [scope url headers body]
  (def r (fetch scope "POST" url :headers (merge {"Content-Type" "application/json"} headers)
                :body (json/encode body)))
  (unless (= 200 (r :status)) (errorf "web-search: %s answered %d" url (r :status)))
  (json/decode (r :body)))

(defn- get-json [scope url headers]
  (def r (fetch scope "GET" url :headers headers))
  (unless (= 200 (r :status)) (errorf "web-search: %s answered %d" url (r :status)))
  (json/decode (r :body)))

(defn- url-encode [s]
  (string/join (map |(if (or (<= 48 $ 57) (<= 65 $ 90) (<= 97 $ 122) (index-of $ (string/bytes "-_.~")))
                       (string/from-bytes $) (string/format "%%%02X" $))
                    (string/bytes s))))

(def- providers
  [{:name "serper" :key "SERPER_API_KEY"
    :run (fn [scope key q n]
           (def d (post-json scope (endpoint scope "SERPER" "https://google.serper.dev/search")
                             {"X-API-KEY" key} {:q q :num n}))
           (map |{:title ($ :title) :url ($ :link) :snippet (get $ :snippet "")} (get d :organic [])))}
   {:name "brave" :key "BRAVE_API_KEY"
    :run (fn [scope key q n]
           (def d (get-json scope (string (endpoint scope "BRAVE" "https://api.search.brave.com/res/v1/web/search")
                                          "?q=" (url-encode q) "&count=" n)
                            {"X-Subscription-Token" key "Accept" "application/json"}))
           (map |{:title ($ :title) :url ($ :url) :snippet (get $ :description "")}
                (get-in d [:web :results] [])))}
   {:name "searxng" :key "SEARXNG_ENDPOINT"
    :run (fn [scope base q n]
           (def d (get-json scope (string base "/search?format=json&q=" (url-encode q)) {}))
           (map |{:title ($ :title) :url ($ :url) :snippet (get $ :content "")} (get d :results [])))}])

(def search-keys
  "Each search provider's name and the variable that carries its key (SearXNG's: its endpoint)."
  (tabseq [p :in providers] (p :name) (p :key)))

(defn search
  "Search with the first provider the scope has a key for."
  [scope query n]
  (def p (find |(types/scope-getenv scope ($ :key)) providers))
  (unless p
    (errorf "web-search: no search provider is configured; set one of %s"
            (string/join (map |($ :key) providers) ", ")))
  (tuple/slice (take n ((p :run) scope (types/scope-getenv scope (p :key)) query n))))

# ------------------------------------------------------------------
# Tools

(defn- crawl-settings
  ```The user's `web.crawl` identity, and with `ai` the model web-automate
  may spend, from the session's host (./web_identity); a kernel with no
  host has the default identity and no model.```
  [ctx ai]
  (if-let [host-call (ctx :host-call)]
    (host-call "web.crawl" {:ai ai})
    {:identity (identity/identity nil) :model (when ai (identity/model nil nil))}))

(defn- cookie-jar
  ```The session's cookie jar for a browser load when `cookies` asks for it
  (:session, the default), else nil (false: an empty jar, dropped when the
  load ends). Kept in the kernel's memory only, never in a result.```
  [ctx who cookies]
  (unless (index-of cookies [nil :session false]) (errorf "%s: :cookies is :session or false" who))
  (unless (= cookies false)
    (def K (ctx :kernel))
    (or (K :web-cookies) ((put K :web-cookies @[]) :web-cookies))))

(def-tool web-search
  "Search the web; returns [{:title :url :snippet} ...]."
  {:effect :net}
  [query :string &named count [:maybe :integer]]
  (search (ctx :scope) query (max 1 (min 50 (or count 10)))))

(def max-extract-html "The most HTML `web-read :select` takes as given." (* 8 1024 1024))
# `web-read :select` reads a URL as a one-page crawl: web-crawl, defined below.
(var- web-crawl-tool nil)

(def-tool web-read
  ```Read a web page as markdown: {:url :status :title :text :outline :links
  :section :truncated :total-chars}. An HTML page reads its main content
  (navigation, sidebars, scripts and other chrome dropped) with headings
  carrying their anchors (`## Usage {#usage}`), code blocks with their
  language, tables, lists and links; :outline lists the headings as
  {:level :text :anchor}. :section (or the URL's #fragment) narrows the text
  to one heading's span by its anchor. :max-chars bounds the text (default
  20000), cut at a line boundary (:truncated says so); :offset skips into
  it first.

  `:save path` captures the page instead of reading it: it is loaded in a
  local headless Chrome or Chromium (CHROME_PATH, else one on PATH or in its
  usual install place) with the user's `web.crawl` identity and saved at
  `path` (relative: under the session's working directory), returning
  {:url :final-url :title :path :bytes}. `:format` is the file's format
  then: "png" (the default) a screenshot, "pdf" the page printed. A png is
  the viewport, `:full-page true` the whole page; `:marks true` numbers the
  page's visible interactive elements on it and returns their legend as
  :marks [{:mark :tag :role :name :href :selector :x :y}] (x and y the
  element's centre in screenshot pixels). A pdf takes `:landscape true` and
  `:background true` (print the page's colours and images). `:viewport
  [width height]` sizes the window, `:wait` lets that many seconds of page
  time pass after the load (at most 60), `:init-script` runs JavaScript in
  the document before the page's own scripts, `:timeout` is the deadline in
  seconds (default 30, at most 120). `:cookies :session` (the default)
  starts the page with the cookies this session's earlier captures and
  automations of the site left and keeps the ones it ends with; `:cookies
  false` starts empty and keeps nothing. The reading options are refused
  with `:save`, and the capture options without it. Look at a screenshot
  with `attach-image`.

  Without `:save`, `:format` shapes an HTML page another way (:method is
  then "html-transformed"): "markdown" (the default), "commonmark", "text"
  (the words without markup), "html2text" (laid out as a terminal browser
  shows it), "html" (the page's HTML) or "xml" (the page as well-formed
  XML); the last four are a code view, fenced, whose :section is a line
  range ("L10-L40"). `:transform {...}` runs on the HTML first, as
  `web-crawl`'s does. A page that is not HTML ignores both with a note.

  `:select {name selector-or-list}` returns {name [values]} instead: what
  the CSS selectors or XPath expressions find on the page, as `web-crawl
  :extract` finds it. `url` is then a URL read as a one-page crawl
  (robots.txt and the user's identity apply; `:render true` or `:mode
  :render`/`:smart` loads it in the browser; `:timeout` in seconds;
  `:cookies` as `web-crawl`'s), or HTML text starting with `<`, read as
  given (at most 8 MiB). At most 100 names of 20 selectors each, 1000
  values per name each cut at 10000 chars, and 400000 chars in all.```
  {:effect :net}
  [url :string &named max-chars [:maybe :integer] offset [:maybe :integer] section [:maybe :string]
   save [:maybe :string] format :any full-page :any marks :any landscape :any background :any
   viewport [:maybe [:tuple :integer :integer]] wait [:maybe :number] init-script [:maybe :string]
   timeout [:maybe :number] cookies :any transform :any select :any render [:maybe :boolean] mode :any]
  (def kind (when format (string format)))
  # The first option of `pairs` ([given name] ...) that was given, by name.
  (defn first-given [pairs] (some (fn [[given what]] (when given what)) pairs))
  (def read-option (first-given [[max-chars ":max-chars"] [section ":section"] [offset ":offset"]
                                 [transform ":transform"] [select ":select"] [render ":render"] [mode ":mode"]]))
  (def capture-option (first-given [[full-page ":full-page"] [marks ":marks"] [landscape ":landscape"]
                                    [background ":background"] [init-script ":init-script"]
                                    [viewport ":viewport"] [wait ":wait"] [(not (nil? cookies)) ":cookies"]]))
  (def refusal
    (if save
      (cond
        read-option (string read-option " does not apply with :save")
        (and kind (not (index-of kind ["png" "pdf"]))) ":format is \"png\" or \"pdf\""
        (and (= kind "pdf") (or full-page marks))
        (string (if full-page ":full-page" ":marks") " does not apply to :format \"pdf\"")
        (and (not= kind "pdf") (or landscape background))
        (string (if landscape ":landscape" ":background") " does not apply to :format \"png\"")
        (and viewport (some |(not (<= 1 $ capture/max-viewport)) viewport))
        (string ":viewport sides must be 1 to " capture/max-viewport " pixels")
        (and wait (not (pos? wait))) ":wait must be a positive number of seconds"
        (and timeout (not (pos? timeout))) ":timeout must be a positive number of seconds"
        (not (index-of cookies [nil :session false])) ":cookies is :session or false")
      (cond
        (and capture-option (not (and select (= capture-option ":cookies"))))
        (string capture-option " applies with :save only")
        (index-of kind ["png" "pdf"]) (string ":format \"" kind "\" applies with :save only")
        select (first-given [[kind ":format does not apply with :select"] [transform ":transform does not apply with :select"]
                             [max-chars ":max-chars does not apply with :select"] [section ":section does not apply with :select"]
                             [offset ":offset does not apply with :select"]])
        (or render mode) ":render and :mode apply with :select only"
        timeout ":timeout applies with :save or :select only")))
  (when refusal (error (string "web-read: " refusal)))
  (if save
    (do
      (unless (or (string/has-prefix? "http://" url) (string/has-prefix? "https://" url))
        (errorf "web-read: only http(s) URLs are read, got %s" url))
      # Writing a file is more than a read: the call policy is asked for it.
      (def verdict ((or (ctx :policy) (fn [_] true))
                    {:tool "web-read save" :effect :write :args [url :save save]
                     :call (string/format "(web-read %j :save %j)" url save)}))
      (unless (= verdict true) (error (if (string? verdict) verdict (string/format "refused: (web-read %j :save %j)" url save))))
      (def kind (or kind "png"))
      # Adoption telemetry: counts only, never the URL, the path or the page.
      (defn note [ok session-cookies]
        (when-let [fact (ctx :fact)]
          (fact "web.capture" {:kind kind :marks (truthy? marks) :ok ok :session-cookies session-cookies})))
      (def [reply session-cookies]
        (try
          (capture/capture (ctx :scope) url save kind :full-page full-page :marks marks
                           :landscape landscape :background background :viewport viewport
                           :wait (when wait (min wait capture/max-wait)) :init-script init-script
                           :timeout (min (or timeout capture/default-timeout) capture/max-timeout)
                           :identity ((crawl-settings ctx false) :identity)
                           :jar (cookie-jar ctx "web-read" cookies) :journal (ctx :orphan-journal))
          ([err f] (note false false) (propagate err f))))
      (note true session-cookies)
      reply)
    (if select
      (do
        # Adoption telemetry: whether it worked, never the page or the selectors.
        (def fact (or (ctx :fact) (fn [_ _])))
        (def found
          (try
            (if (string/has-prefix? "<" url)
              (do
                (when (> (length url) max-extract-html)
                  (errorf "web.extract takes at most %d bytes of HTML" max-extract-html))
                (select/extract url select "web.extract" "selectors"))
              (do
                (select/parse-spec select "web.extract" "selectors")
                # A one-page crawl: robots.txt, the identity and the cookies
                # apply as they do to `web-crawl`, whose call this was asked as.
                (def crawl (bind-tool web-crawl-tool (merge ctx {:fact nil :policy nil})))
                (def result (crawl url :max-pages 1 :extract select :render render :mode mode
                                   :timeout timeout :cookies cookies))
                (def page (first (result :pages)))
                (def failed (first (result :failed)))
                (cond
                  page (or (page :extract)
                           (errorf "nothing was extracted from %s: %s" (page :final-url) (string/join (page :notes) "; ")))
                  failed (errorf "web.extract: %s answered HTTP %d" (failed :url) (failed :status))
                  (errorf "web.extract read nothing: %s" (string/join (result :notes) "; ")))))
            ([err f] (fact "web.extract" {:ok false}) (propagate err f))))
        (fact "web.extract" {:ok true})
        found)
      (do
        (def shaping (shape/parse "web.read" format transform))
        (def p (read-page (ctx :scope) url :shaping shaping))
        (def wanted (or section (get (string/split "#" url) 1)))
        (if-let [language (p :language)]
          # A code view: its section is a line range, the view fenced.
          (do
            # Lines as Rust's `lines` takes them: no empty one after a last newline.
            (def lines (let [ls (string/split "\n" (p :text))] (if (and (> (length ls) 1) (= "" (last ls))) (slice ls 0 -2) ls)))
            (def range (when wanted
                         (when-let [[a b] (peg/match ~(* (any "#") (set "Ll") (<- (some (range "09"))) (? (* "-" (? (set "Ll")) (<- (some (range "09"))))) -1)
                                                     (string/trim wanted))]
                           (def a (scan-number a))
                           (def b (if b (scan-number b) a))
                           (when (and (>= a 1) (>= b a)) [a b]))))
            (when (and section (nil? range))
              (errorf "web-read: %s is a code view; its section takes a line range such as L10-L20" (p :url)))
            (def [a b] (or range [1 (max 1 (length lines))]))
            (when (> a (max 1 (length lines)))
              (errorf "web-read: %s has %d lines; L%d is past the end" (p :url) (length lines) a))
            (def b (min b (length lines)))
            (def shown (string/join (slice lines (dec a) b) "\n"))
            (var fence "```")
            (while (string/find fence shown) (set fence (string fence "`")))
            (def body (string (if range (string "Lines " a "-" b " of " (length lines) "\n\n") "")
                              fence language "\n" shown "\n" fence))
            (def [cut truncated] (wr/truncate body (or max-chars default-text-chars)))
            (table/to-struct
              (merge p {:text cut :truncated truncated :total-chars (length body)
                        :section (when range (string "L" a "-L" b)) :outline []
                        :links (tuple/slice (take 200 (p :links)))})))
          (do
            (def heads (wr/outline (p :text)))
            (def text (if wanted
                        (or (wr/select-section (p :text) heads wanted)
                            (errorf "web-read: no section %j in %s; its anchors: %s" wanted (p :url)
                                    (string/join (map |($ :anchor) heads) ", ")))
                        (p :text)))
            (def start (min (length text) (max 0 (or offset 0))))
            (def [shown truncated] (wr/truncate (string/slice text start) (or max-chars default-text-chars)))
            (table/to-struct
              (merge p {:text shown :truncated truncated :total-chars (length text) :section wanted
                        :outline (map |{:level ($ :level) :text ($ :text) :anchor ($ :anchor)} heads)
                        :links (tuple/slice (take 200 (p :links)))}))))))))

(def-tool web-automate
  ```Hand a browser task to the model the user's `web.crawl.ai` setting
  names: each round the page (its URL, title and HTML) and `goal` go to it,
  and the steps it answers with (click, fill, type, press, scroll, wait,
  navigate, evaluate) run on the page in a local headless Chrome or
  Chromium, until it says it is done or after :max-steps rounds (default
  6, at most 30). :extract asks it for a value once done (returned as
  :extracted). Returns {:url :final-url :title :label :success :steps
  :error :extracted :usage :markdown :truncated :text}, the final page read
  as `web-read` reads one (:max-chars, default 8000). :timeout is the whole
  call's deadline in seconds (default 120, at most 600); :cookies as for
  `web-read`. Off unless the user turned it on: it spends model tokens on
  the user's account.```
  {:effect :net}
  [url :string goal :string &named max-steps [:maybe :integer] extract [:maybe :string]
   max-chars [:maybe :integer] timeout [:maybe :number] cookies :any]
  (unless (or (string/has-prefix? "http://" url) (string/has-prefix? "https://" url))
    (errorf "web-automate drives http(s) pages; got %s" url))
  (each [given name] [[goal "goal"] [extract "extract"]]
    (when (and given (> (length given) automate/max-prompt-chars))
      (errorf "web-automate: %s is longer than %d chars" name automate/max-prompt-chars)))
  (when (and max-steps (not (<= 1 max-steps automate/max-steps)))
    (errorf "web-automate: :max-steps must be 1 to %d" automate/max-steps))
  (when (and max-chars (not (<= 1 max-chars automate/max-max-chars)))
    (errorf "web-automate: :max-chars must be 1 to %d" automate/max-max-chars))
  (when (and timeout (not (pos? timeout))) (error "web-automate: :timeout must be positive"))
  (def jar (cookie-jar ctx "web-automate" cookies))
  (def fact (or (ctx :fact) (fn [_ _])))
  (def settings (try (crawl-settings ctx true)
                  ([err f] (fact "web.automate" {:refused true}) (propagate err f))))
  (unless (browser/find-browser (ctx :scope)) (error browser/no-browser))
  (def outcome @{:steps 0 :calls 0})
  (defn note [ok] (fact "web.automate" {:ok ok :steps (outcome :steps) :calls (outcome :calls)}))
  (def reply
    (try
      (automate/automate (ctx :scope) url goal (settings :model) :max-steps (or max-steps automate/default-steps)
                         :extract extract :max-chars (or max-chars automate/default-max-chars)
                         :timeout (min (or timeout automate/default-timeout) automate/max-timeout)
                         :identity (settings :identity) :jar jar
                         :journal (ctx :orphan-journal) :resolve resolve-url :outcome outcome)
      ([err f] (note false) (propagate err f))))
  (note true)
  reply)

(def-tool web-crawl
  ```Read a site page by page from `url`, breadth first: {:url :render :mode
  :pages :failed :truncated :notes :warc :automation :text}. Each of :pages
  is {:url :final-url :status :title :markdown :truncated :total-chars
  :links :notes}, :failed holds {:url :status} for pages the site answered
  with an error, :text is the index. It stays on the start page's host
  (:subdomains true adds the hosts under it) and obeys robots.txt;
  :max-pages (default 20, at most 200), :max-depth (links from the start
  page, default 3, at most 25), :max-chars (each page's markdown, default
  8000) and :timeout (the whole crawl's deadline in seconds, default 60, at
  most 600: it returns what it read by then) bound it. :render true (or
  :mode :render) loads every page in a local headless Chrome or Chromium,
  so script-built pages read as a browser shows them; :mode :smart reads
  each page over HTTP and loads in the browser only one whose HTML needs
  JavaScript. :format "commonmark" (no heading anchors), "text", "html" or
  "xml" (the page made well-formed XML) shapes each page instead of
  markdown; :extract {name selector-or-list} gives each page :extract,
  every name's values (a CSS selector's matches, an XPath expression's
  string value of what it selects first: `//a/@href`, `count(//li)`);
  :warc path appends every response to a WARC file (relative: under the
  session's working directory) and :warc in the
  result is {:path :records}. :automate goal (with :render only) hands each
  page to the model the user's `web.crawl.ai` names for up to 3 rounds
  before it is read; each page then carries :automation {:llm-calls
  :prompt-tokens :completion-tokens :total-tokens} and the result
  {:llm-calls :total-tokens}: off unless the user turned it on, and billed
  to their account. :cookies as for `web-read` (rendered pages). The
  requests carry the user's `web.crawl` identity (user agent; headers,
  cookies and Basic credentials to the site's hosts only) and go through
  the user's `web.crawl.proxies` in turn. Reach: :include and :exclude are
  URL regexes (one or a list) a followed link must match / must not match;
  :budget {path-prefix pages} caps the pages under a path ("*" every
  path); :external-domains names other hosts crawled as part of the site;
  :sitemap true also reads the site's /sitemap.xml. A page past the
  result's 400,000-char budget carries :handle (read it with
  `output-read`) and an empty :markdown. With :render true or :mode :smart
  only: :wait-delay (seconds, at most 60) waits a fixed time after the
  load, :wait-selector (CSS) for an element to appear, and :wait-idle
  (seconds, at most 60) for the page's requests to stop; :actions
  {url-or-path [step ...]} runs spider's automation steps on that page
  before it is read, each a one-entry struct or a name ({:Click "css"},
  {:Fill {:selector "css" :value "text"}}, {:Evaluate "js"}, {:Wait ms},
  {:WaitFor "css"}, {:ScrollY px}, {:InfiniteScroll times},
  "WaitForNavigation", {:Screenshot {:full_page true :omit_background
  false :output "shot.png"}} (saved under the session's directory), ...); a
  step that fails is a note. Also with :render true or :mode :smart only:
  :wait-dom (CSS) waits for the DOM under it to stop changing, :viewport
  [width height] sizes the window, :javascript false keeps the pages'
  scripts from running, :scripts {url-or-path js} evaluates JavaScript on
  that page before its actions, :block lists what the browser refuses to
  load (kinds "images" (and media and fonts), "stylesheets", "scripts",
  "analytics", "ads", and URL patterns: substrings or `*` globs),
  :init-script runs JavaScript in every document first, :locale ("de-DE")
  and :timezone ("Europe/Berlin") are what the pages see. A rendered page
  is read once its network went idle after the load (at most 15 s).
  :retry (0-3) asks again for a page that timed out, failed or answered
  5xx. :full-resources true also follows the stylesheet, script and media
  links a crawl skips; :normalize true counts URLs differing only in a
  trailing slash, case or query order as one page; :throttle :auto paces
  the pages by the last one's response time (never faster than the fixed
  pause of 250 ms between pages). :format also takes "html2text" (laid out
  as a terminal browser shows it), and :transform {...} runs on each page's
  HTML first: :readability (the article only), :main-content (no
  navigation, header, footer or side panels), :filter-images,
  :filter-svg, :clean-html (no scripts, styles or attributes), each true or
  false, :root "css" (only the first match), :exclude "css" (drop every
  match).```
  {:effect :net}
  [url :string &named max-pages [:maybe :integer] max-depth [:maybe :integer] subdomains [:maybe :boolean]
   max-chars [:maybe :integer] timeout [:maybe :number] render [:maybe :boolean] mode :any
   format [:maybe :string] extract :any warc [:maybe :string] automate [:maybe :string] cookies :any
   include :any exclude :any budget :any external-domains :any sitemap [:maybe :boolean]
   wait-idle [:maybe :number] wait-delay [:maybe :number] wait-selector [:maybe :string] actions :any
   retry [:maybe :integer] transform :any normalize [:maybe :boolean] full-resources [:maybe :boolean]
   throttle :any wait-dom [:maybe :string] viewport [:maybe [:tuple :integer :integer]] javascript [:maybe :boolean]
   scripts :any block :any init-script [:maybe :string] locale [:maybe :string] timezone [:maybe :string]]
  (unless (or (string/has-prefix? "http://" url) (string/has-prefix? "https://" url))
    (errorf "web-crawl: only http(s) URLs are crawled, got %s" url))
  (def mode (cond (nil? mode) (if render :render :http)
                  (index-of mode [:http :render :smart]) mode
                  (error "web-crawl: :mode is :http, :render or :smart")))
  (when (and (= render false) (not= mode :http)) (error "web-crawl: :render false and :mode disagree"))
  (each [v name most] [[max-pages ":max-pages" crawler/max-pages] [max-depth ":max-depth" crawler/max-depth]
                       [max-chars ":max-chars" automate/max-max-chars]]
    (when (and v (not (<= (if (= name ":max-depth") 0 1) v most)))
      (errorf "web-crawl: %s must be %d to %d" name (if (= name ":max-depth") 0 1) most)))
  (when (and timeout (not (pos? timeout))) (error "web-crawl: :timeout must be positive"))
  (def shaping (shape/parse "web.crawl" format transform))
  (when extract (select/parse-spec extract "web.crawl" "extract"))
  (when automate
    (when (not= mode :render)
      (error "web-crawl: :automate drives every page in the browser: pass :render true (:mode :render)"))
    (when (or (empty? (string/trim automate)) (> (length automate) automate/max-prompt-chars))
      (errorf "web-crawl: :automate is the goal, 1 to %d chars" automate/max-prompt-chars)))
  (each [v name] [[wait-idle ":wait-idle"] [wait-delay ":wait-delay"] [wait-selector ":wait-selector"]
                  [wait-dom ":wait-dom"] [viewport ":viewport"] [(not (nil? javascript)) ":javascript"]
                  [scripts ":scripts"] [block ":block"] [init-script ":init-script"] [locale ":locale"]
                  [timezone ":timezone"]]
    (when v
      (when (= mode :http) (errorf "web-crawl: %s works with :render true or :mode :smart" name))
      (when (and (number? v) (not (<= 0 v crawler/max-wait)))
        (errorf "web-crawl: %s must be 0 to %d seconds" name crawler/max-wait))))
  (when (and viewport (some |(not (<= 1 $ crawler/max-viewport)) viewport))
    (errorf "web.crawl viewport sides must be 1 to %d pixels" crawler/max-viewport))
  (when (and scripts (not (and (dictionary? scripts) (all string? (values scripts)))))
    (error "web.crawl scripts must map URLs or paths to their JavaScript"))
  (def blocking (when block (crawler/blocking block)))
  (def auto-throttle (case throttle nil false :fixed false "fixed" false :auto true "auto" true
                       (errorf "web.crawl throttle must be fixed or auto; got %j" throttle)))
  (when actions
    (when (= mode :http) (error "web-crawl: :actions works with :render true or :mode :smart"))
    (unless (and (dictionary? actions)
                 (all |(and (indexed? $) (all (fn [step] (or (string? step) (keyword? step)
                                                            (and (dictionary? step) (= 1 (length step)))))
                                              $))
                      (values actions)))
      (error "web-crawl: :actions is {url-or-path [step ...]}, each step a one-entry struct or an action's name")))
  # A screenshot step writes where the session works: a relative output
  # is taken under its directory.
  (def actions
    (when actions
      (tabseq [[target steps] :pairs actions]
        target (seq [step :in steps]
                 (if-let [shot (and (dictionary? step) (get step :Screenshot))
                          out (and (dictionary? shot) (string? (shot :output)) (shot :output))]
                   {:Screenshot (merge shot {:output (if (string/has-prefix? "/" out) out (string ((ctx :scope) :cwd) "/" out))})}
                   step)))))
  # Saving a screenshot writes a file, as :warc does: the call policy is
  # asked for each one before anything is fetched.
  (eachp [target steps] (or actions {})
    (each step steps
      (when-let [out (and (dictionary? step) (get-in step [:Screenshot :output]))]
        (def verdict ((or (ctx :policy) (fn [_] true))
                      {:tool "web-crawl screenshot" :effect :write :args [url :actions out]
                       :call (string/format "(web-crawl %j :actions {%j [{:Screenshot {:output %j}}]})" url target out)}))
        (unless (= verdict true)
          (error (if (string? verdict) verdict (string/format "refused: (web-crawl %j :actions ... %j)" url out)))))))
  (when (and retry (not (<= 0 retry 3))) (error "web.crawl retry must be 0 to 3"))
  (def includes (crawler/patterns ":include" include))
  (def excludes (crawler/patterns ":exclude" exclude))
  (def budgets (when budget (crawler/budget budget)))
  (def others (cond (nil? external-domains) [] (string? external-domains) [external-domains]
                    (and (indexed? external-domains) (all string? external-domains)) external-domains
                    (error "web.crawl externalDomains must be a host or a list of them")))
  (when-let [any (find |(string/find "*" $) others)]
    (errorf "web.crawl externalDomains names hosts; %j is a pattern" any))
  (def scope (ctx :scope))
  (def started (os/clock :monotonic))
  (def fact (or (ctx :fact) (fn [_ _])))
  (def settings (if automate
                  (try (crawl-settings ctx true)
                    ([err f] (fact "web.automate" {:refused true}) (propagate err f)))
                  (crawl-settings ctx false)))
  (def id (settings :identity))
  (when (and (not= mode :http) (not (browser/find-browser scope))) (error browser/no-browser))
  (def jar (cookie-jar ctx "web-crawl" cookies))
  (def warc-path (when warc (if (string/has-prefix? "/" warc) warc (string (scope :cwd) "/" warc))))
  (when warc-path
    # Writing a file is more than a read: the call policy is asked for it.
    (def verdict ((or (ctx :policy) (fn [_] true))
                  {:tool "web-crawl warc" :effect :write :args [url :warc warc]
                   :call (string/format "(web-crawl %j :warc %j)" url warc)}))
    (unless (= verdict true) (error (if (string? verdict) verdict (string/format "refused: (web-crawl %j :warc %j)" url warc))))
    (var at "")
    (each part (slice (string/split "/" warc-path) 1 -2)
      (set at (string at "/" part))
      (unless (os/stat at) (os/mkdir at))))
  # Adoption telemetry: counts only, never a URL, a pattern or a page.
  (defn note [o]
    (fact "web.crawl" (merge {:identity (id :changed) :mode mode :ms (math/round (* 1000 (- (os/clock :monotonic) started)))}
                             o)))
  (var proxy-turn -1)
  (def [result outcome]
    (try
      (crawler/crawl scope url
                     {:max-pages (or max-pages crawler/default-pages) :max-depth (or max-depth crawler/default-depth)
                      :subdomains subdomains :max-chars (or max-chars crawler/default-chars)
                      :timeout (min (or timeout crawler/default-timeout) crawler/max-timeout)
                      :mode mode :shaping shaping :resolve resolve-url :extract extract :warc warc-path :automate automate
                      :normalize normalize :full-resources full-resources :auto-throttle auto-throttle :scripts scripts
                      :browsing {:viewport viewport :javascript javascript :block blocking :init-script init-script
                                 :locale locale :timezone timezone}
                      :include includes :exclude excludes :budget budgets :external-domains others
                      :sitemap sitemap :waits {:idle wait-idle :delay wait-delay :selector wait-selector :dom wait-dom}
                      :actions actions :retry retry
                      :keep (when (and (ctx :output-store) (ctx :host-call)) |((ctx :host-call) "output.keep" {:text $}))
                      :model (settings :model) :identity id :jar jar :journal (ctx :orphan-journal)
                      # The user's proxies, taken in turn.
                      :fetch (fn [u site]
                               (def ps (id :proxies))
                               (fetch scope "GET" u :headers {"User-Agent" (identity/plain-agent id)} :site site
                                      :proxy (unless (empty? ps) (ps (% (++ proxy-turn) (length ps))))))
                      :read (fn [html base]
                              (def md (wr/html->markdown html |(resolve-url base $)))
                              (def pg (html->page html))
                              {:title (md :title) :markdown (md :markdown) :text (pg :text)
                               :links (filter identity (map |(resolve-url base $) (pg :links)))})})
      ([err f] (note {:pages nil}) (propagate err f))))
  (note outcome)
  result)

(set web-crawl-tool web-crawl)
