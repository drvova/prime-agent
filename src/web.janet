# Web tools: search, read and crawl.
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

(defn- fetch [scope method url &named headers body]
  (var url url)
  (var res nil)
  (var hops 0)
  (while (nil? res)
    (def u (http/parse-url url))
    (def r (http/request method url {:headers (merge {"User-Agent" "prime-agent" "Accept" "*/*"} (or headers {}))
                                     :body body :timeout 30
                                     :proxy (http/proxy-for (scope :env) u)}))
    (if (and (index-of (r :status) [301 302 303 307 308]) (get-in r [:headers "location"]) (< hops 5))
      (do (++ hops) (set url (resolve-url url (get-in r [:headers "location"]))))
      (set res (merge r {:url url}))))
  (when (> (length (res :body)) max-page-bytes)
    (put (merge res) :body (buffer/slice (res :body) 0 max-page-bytes)))
  res)

(defn read-page
  ```Fetch `url` (its #fragment left off) and read it: {:url :status :title
  :text :links :content-type}; an HTML page's :text is its readable
  markdown.```
  [scope url]
  (unless (or (string/has-prefix? "http://" url) (string/has-prefix? "https://" url))
    (errorf "web-read: only http(s) URLs are read, got %s" url))
  (def r (fetch scope "GET" (first (string/split "#" url))))
  (def ct (get-in r [:headers "content-type"] ""))
  (def body (string (r :body)))
  (def page (if (or (string/find "html" ct) (and (= ct "") (string/find "<html" (string/ascii-lower body))))
              (let [md (wr/html->markdown body |(resolve-url (r :url) $))]
                (merge (html->page body) {:title (md :title) :text (md :markdown)}))
              {:title nil :text body :links []}))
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

(def-tool web-search
  "Search the web; returns [{:title :url :snippet} ...]."
  {:effect :net}
  [query :string &named count [:maybe :integer]]
  (search (ctx :scope) query (max 1 (min 50 (or count 10)))))

(def-tool web-read
  ```Read a web page as markdown: {:url :status :title :text :outline :links
  :section :truncated :total-chars}. An HTML page reads its main content
  (navigation, sidebars, scripts and other chrome dropped) with headings
  carrying their anchors (`## Usage {#usage}`), code blocks with their
  language, tables, lists and links; :outline lists the headings as
  {:level :text :anchor}. :section (or the URL's #fragment) narrows the text
  to one heading's span by its anchor. :max-chars bounds the text (default
  20000), cut at a line boundary (:truncated says so); :offset skips into
  it first.```
  {:effect :net}
  [url :string &named max-chars [:maybe :integer] offset [:maybe :integer] section [:maybe :string]]
  (def p (read-page (ctx :scope) url))
  (def heads (wr/outline (p :text)))
  (def wanted (or section (get (string/split "#" url) 1)))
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
              :links (tuple/slice (take 200 (p :links)))})))

(def-tool web-crawl
  ```Read `url` and the pages it links to, breadth first: [{:url :title :text}
  ...]. :max-pages (default 10, at most 100), :depth (default 2), :same-host
  (default true) keeps the crawl on the start page's host.```
  {:effect :net}
  [url :string &named max-pages [:maybe :integer] depth [:maybe :integer] same-host [:maybe :boolean]]
  (def scope (ctx :scope))
  (def limit (max 1 (min 100 (or max-pages 10))))
  (def max-depth (or depth 2))
  (def host ((http/parse-url url) :host))
  (def seen @{url true})
  (def queue @[[url 0]])
  (def out @[])
  (while (and (not (empty? queue)) (< (length out) limit))
    (def [u d] (first queue))
    (array/remove queue 0)
    (def p (try (read-page scope u) ([err] {:url u :error (string err) :links []})))
    (array/push out {:url u :title (p :title) :text (string/slice (or (p :text) "") 0 (min (length (or (p :text) "")) 5000))
                     :error (p :error)})
    (when (< d max-depth)
      (each l (p :links)
        (when (and (not (seen l))
                   (or (= same-host false) (= ((http/parse-url l) :host) host)))
          (put seen l true)
          (array/push queue [l (inc d)])))))
  (tuple/slice out))
