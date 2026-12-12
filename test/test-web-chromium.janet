# `web-read :save` and `web-automate` in a real headless Chromium, when one
# is installed at /opt/pw-browsers/chromium (pa-core's web_crawl tests use
# the same one): a page served on loopback, a chat-completions endpoint on
# loopback standing in for the model, no network. Without the browser each
# test says it was skipped.

(use ./harness)
(import ../src/web :as web)
(import ../src/web_identity :as web-identity)
(import ../src/dsl :as dsl)
(import ../src/types :as types)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/kernel/processes :as processes)
(import ../src/web_automate :as automate)
(import ./socks_proxy :as socks-proxy)

(def chromium "/opt/pw-browsers/chromium")
(def key "sk-mock-0123456789abcdef")

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-web-chromium-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def journal (string tmp "/orphans.jsonl"))

(def page
  `<!doctype html><html><head><title>Shop</title></head><body><main id="m"><h1>Shop</h1><p>The front page of the fixture shop, with enough prose to be read.</p></main><a id="next" href="/next">next</a><button id="more" onclick="document.getElementById('m').insertAdjacentHTML('beforeend','<p>Order 42 is confirmed for a total of 9 euros.</p>')">order</button><div style="height:3000px"></div></body></html>`)
(def site (http/serve "127.0.0.1" 0 (fn [_] {:status 200 :headers {"Content-Type" "text/html" "Set-Cookie" "sid=s1; Path=/"} :body page})))
(def base (string "http://127.0.0.1:" (in (net/localname site) 1) "/"))

(defn- endpoint
  "A chat-completions endpoint answering its nth request (from 0) as `answer` says; nil never answers. Records each request's headers."
  [answer]
  (def heads @[])
  (def bodies @[])
  (def asked (ev/chan 16))
  (def server (http/serve "127.0.0.1" 0
                (fn [req]
                  (array/push heads (req :headers))
                  (array/push bodies (json/decode (string (req :body))))
                  (ev/give asked true)
                  (if-let [[status body] (answer (dec (length heads)) (req :headers))]
                    {:status status :headers {"Content-Type" "application/json"} :body body}
                    (ev/sleep 1e9)))))
  {:url (string "http://127.0.0.1:" (in (net/localname server) 1) "/v1/chat/completions")
   :heads heads :bodies bodies :asked asked :server server})

(defn- completion [plan]
  (json/encode {:choices [{:message {:role "assistant" :content (json/encode plan)}}]
                :usage {:prompt_tokens 100 :completion_tokens 10 :total_tokens 110}}))

(defn- context
  "A kernel context whose user turned web.crawl.ai on at `url`, with a key for the provider it names."
  [name url &opt model-name]
  (def dir (string tmp "/" name))
  (os/mkdir dir)
  (spit (string dir "/settings.json") (json/encode {:web {:crawl {:ai {:endpoint url :model (or model-name "mock-model") :keyFrom "mockai"}}}}))
  (spit (string dir "/auth.json") (json/encode {:mockai {:type "api_key" :key key}}))
  (def scope (types/make-scope :cwd dir :env {"CHROME_PATH" chromium "PATH" "/usr/bin:/bin" "HOME" dir}))
  {:scope scope :kernel @{} :orphan-journal journal :policy (fn [_] true)
   :host-call (fn [_ payload] (web-identity/serve dir scope payload))})

(defn- browsers-left
  "The browsers the journal still records as running."
  []
  (def live @{})
  (each line (string/split "\n" (string/trimr (or (try (slurp journal) ([_] nil)) "")))
    (unless (empty? line)
      (def r (json/decode line))
      (put live (r :pid) (when (r :active) true))))
  (sort (keys live)))

(defmacro- with-chromium [& body]
  ~(if (os/stat chromium) (do ,;body) (print "skipped: no Chromium at " chromium)))

(deftest a-full-page-with-marks-and-a-pdf-come-out-of-the-browser
  (with-chromium
    (def ctx (context "capture" "https://unused.example/"))
    (def read (dsl/bind-tool web/web-read ctx))
    (def shot (read base :save "a.png" :full-page true :marks true :viewport [400 300]))
    (def pdf (read base :save "a.pdf" :format "pdf" :landscape true))
    (is= [{:mark 1 :tag "a" :name "next" :href (string base "next") :selector "#next"}
          {:mark 2 :tag "button" :name "order" :selector "#more"}]
         # Where the boxes sit depends on the fonts installed: x and y left out.
         (tuple/slice (map |(table/to-struct (put (put (merge @{} $) :x nil) :y nil)) (shot :marks))))
    (is= ["Shop" "\x89PNG" "%PDF"]
         [(shot :title) (string/slice (slurp (shot :path)) 0 4) (string/slice (slurp (pdf :path)) 0 4)])
    # The page's cookie went into the session's jar.
    (is= @["sid"] (map |($ :name) (get-in ctx [:kernel :web-cookies])))))

(deftest the-model-drives-the-page-to-its-goal-with-the-users-credential
  (with-chromium
    (def model (endpoint (fn [n _] [200 (completion (if (zero? n)
                                                       {:label "place the order" :done false :steps [{:Click "#more"}]}
                                                       {:label "order placed" :done true :steps [] :extracted {:order 42}}))])))
    (defer (:close (model :server))
      (def reply ((dsl/bind-tool web/web-automate (context "drive" (model :url))) base "place the order"
                  :extract "the order number"))
      (is= [true "order placed" 1 {:order 42} {:llm-calls 2 :prompt-tokens 200 :completion-tokens 20 :total-tokens 220}
            true 2 true false @[]]
           [(reply :success) (reply :label) (reply :steps) (reply :extracted) (reply :usage)
            (truthy? (string/find "Order 42 is confirmed" (reply :markdown)))
            (length (model :heads))
            (all |(= ($ "authorization") (string "Bearer " key)) (model :heads))
            (truthy? (string/find key (string/format "%j" reply)))
            (browsers-left)]))))

# spider_agent's round: its system prompt, the run context, page and goal as
# its user message, and for a vision model the screenshot as an image; a
# step that failed is told to the model at the head of the next round's
# instructions, and only the steps that ran count.
(deftest a-vision-model-gets-spider-agents-prompt-the-screenshot-and-the-failed-steps
  (with-chromium
    (def model (endpoint (fn [n _] [200 (completion (if (zero? n)
                                                       {:label "order" :done false :steps [{:Click "#missing"} {:Click "#more"}]}
                                                       {:label "ordered" :done true :steps []}))])))
    (defer (:close (model :server))
      (def reply ((dsl/bind-tool web/web-automate (context "vision" (model :url) "gpt-5-mock")) base "place the order"))
      (def [first-body second-body] (model :bodies))
      (def text |(get-in $ [:messages 1 :content 0 :text]))
      (is= [true 1 "gpt-5-mock" 0.1 1024 {:type "json_object"} automate/system-prompt "image_url" true
            true true
            true true]
           [(reply :success) (reply :steps) (first-body :model) (first-body :temperature) (first-body :max_tokens)
            (first-body :response_format) (get-in first-body [:messages 0 :content])
            (get-in first-body [:messages 1 :content 1 :type])
            (string/has-prefix? "data:image/png;base64,iVBOR" (get-in first-body [:messages 1 :content 1 :image_url :url]))
            (string/has-prefix? (string "RUN CONTEXT:\n- url_input: " base "\n- round: 1\n- stagnated: false\n\nCURRENT URL:\n"
                                        base "\n\nPAGE TITLE:\nShop\n\nHTML CONTEXT:\n<html>")
                                (text first-body))
            (string/has-suffix? "</html>\n\n---\nUSER INSTRUCTIONS:\nThe goal: place the order\n\nTASK:\nReturn the next automation steps as a single JSON object (no prose).\n"
                                (text first-body))
            (truthy? (string/find "- round: 2\n" (text second-body)))
            (truthy? (string/find "---\nUSER INSTRUCTIONS:\nPREVIOUS ACTION RESULTS:\n- Click → FAILED: selector not found: #missing\n- Click → ok\n\nThe goal: place the order\n\n"
                                  (text second-body)))]))))

# pa-core's crawl_automates_each_rendered_page: with :automate the model
# drives each rendered page toward the goal before it is read, and its
# requests are counted on the page and the crawl.
(deftest a-rendered-crawl-lets-the-model-drive-each-page-before-it-is-read
  (with-chromium
    (def model (endpoint (fn [n _] [200 (completion (if (zero? n)
                                                       {:label "order" :done false :steps [{:Click "#more"}]}
                                                       {:label "ordered" :done true :steps []}))])))
    (defer (:close (model :server))
      (def result ((dsl/bind-tool web/web-crawl (context "crawl-automate" (model :url))) base
                   :render true :max-pages 1 :automate "place the order"))
      (def [p] (result :pages))
      (is= ["render" true {:llm-calls 2 :prompt-tokens 200 :completion-tokens 20 :total-tokens 220}
            {:llm-calls 2 :total-tokens 220} @[]]
           [(result :mode) (truthy? (string/find "Order 42 is confirmed" (p :markdown))) (p :automation)
            (result :automation) (browsers-left)]))))

# pa-core's smart mode: a page read over HTTP is loaded in the browser only
# when its HTML needs JavaScript, so a script-built page reads as built and
# a plain one costs no browser.
(deftest a-smart-crawl-renders-only-the-page-that-needs-javascript
  (with-chromium
    (def app (http/serve "127.0.0.1" 0
                         (fn [req]
                           {:status 200 :headers {"Content-Type" "text/html"}
                            :body (if (= (req :target) "/")
                                    `<html><body><div id="app"></div><script>document.getElementById('app').innerHTML='<h1>Built</h1><p>Written by the script.</p><a href="/plain">plain</a>'</script></body></html>`
                                    `<html><head><title>Plain</title></head><body><p>A page with its text in the HTML already, long enough to need no browser.</p></body></html>`)})))
    (defer (:close app)
      (def result ((dsl/bind-tool web/web-crawl (context "crawl-smart" "https://unused.example/"))
                   (string "http://127.0.0.1:" (in (net/localname app) 1) "/") :mode :smart))
      (is= ["smart" 2 true true @[]]
           [(result :mode) (length (result :pages))
            (truthy? (string/find "Written by the script." (get-in result [:pages 0 :markdown])))
            (truthy? (string/find "long enough" (get-in result [:pages 1 :markdown])))
            (browsers-left)]))))

(deftest a-key-the-endpoint-echoes-never-reaches-the-result
  (with-chromium
    (def model (endpoint (fn [_ head] [401 (json/encode {:error {:message (string "refused " (head "authorization"))}})])))
    (defer (:close (model :server))
      # The refusal ends the round's model requests (three tries) and so the
      # run: its error is in the reply, whatever the endpoint echoed.
      (def [ok r] (protect ((dsl/bind-tool web/web-automate (context "echo" (model :url))) base "place the order" :max-steps 1)))
      (def text (if ok (string/format "%j" r) (string r)))
      (is= [true 3 false true] [ok (length (model :heads)) (truthy? (string/find key text))
                                (truthy? (string/find "Bearer [redacted key]" text))]))))

(defn- groups-running
  "The process groups of the browsers the journal ever recorded that still run."
  []
  (def pids (distinct (seq [line :in (string/split "\n" (string/trimr (or (try (slurp journal) ([_] nil)) "")))
                            :unless (empty? line)]
                        ((json/decode line) :pid))))
  (filter processes/group-alive? pids))

(deftest an-automation-past-its-deadline-stops-with-its-browser
  (with-chromium
    (def model (endpoint (fn [_ _] nil)))
    (defer (:close (model :server))
      (def [ok err] (protect ((dsl/bind-tool web/web-automate (context "stall" (model :url))) base "place the order" :timeout 3)))
      (is= [false (string "automating " base " timed out after 3s") 1 @[] @[]]
           [ok err (length (model :heads)) (browsers-left) (groups-running)]))))

# A stopped cell cancels the call's fiber wherever it waits: the browser's
# whole group is killed and its journal entry closed as the fiber unwinds.
# The call's supervisor hears only the call's own end, never the fibers
# reading the browser (a cell's par-map counts its supervisor's events).
(deftest a-stopped-automation-kills-its-browser-and-its-supervisor-hears-only-its-end
  (with-chromium
    (def model (endpoint (fn [_ _] nil)))
    (defer (:close (model :server))
      (def ended (ev/chan 1))
      (def call (ev/go (fn [] ((dsl/bind-tool web/web-automate (context "stopped" (model :url))) base "place the order"))
                       nil ended))
      (ev/take (model :asked))
      (ev/cancel call "stopped")
      (def [signal _] (ev/take ended))
      (is= [:error @[] @[]] [signal (browsers-left) (groups-running)]))))

(defn- serving
  "A loopback site serving `pages` (target -> [content-type body]), recording each target asked in `heard`; [server base]."
  [pages heard]
  (def s (http/serve "127.0.0.1" 0
                     (fn [req]
                       (array/push heard (req :target))
                       (if-let [[ct body] (pages (req :target))]
                         {:status 200 :headers {"Content-Type" ct} :body body}
                         {:status 404 :body "no"}))))
  [s (string "http://127.0.0.1:" (in (net/localname s) 1) "/")])

# pa-core's a_rendered_crawl_blocks_injects_and_emulates: the browser never
# asks for the blocked image, runs the init script first, and shows the
# page the locale and time zone asked for.
(deftest a-rendered-crawl-blocks-injects-and-emulates
  (with-chromium
    (def heard @[])
    (def [s at] (serving {"/" ["text/html" `<!doctype html><html><head><title>Seen</title></head><body><main id="m"></main><img src="/pixel.png"><script>document.getElementById('m').innerHTML='<h1>Seen</h1><p>The page saw the init marker '+window.__initMarker+', the locale '+Intl.DateTimeFormat().resolvedOptions().locale+' and the time zone '+Intl.DateTimeFormat().resolvedOptions().timeZone+'.</p>';</script></body></html>`]
                          "/pixel.png" ["image/png" "not really a png"]}
                         heard))
    (def result (defer (:close s)
                  ((dsl/bind-tool web/web-crawl (context "crawl-emulate" "https://unused.example/")) at
                   :render true :max-pages 1 :block ["images"] :init-script "window.__initMarker = 'early-bird';"
                   :locale "de-DE" :timezone "Asia/Tokyo")))
    (is= [true false @[]]
         [(truthy? (string/find "The page saw the init marker early-bird, the locale de-DE and the time zone Asia/Tokyo."
                                (get-in result [:pages 0 :markdown])))
          (truthy? (index-of "/pixel.png" heard))
          (browsers-left)])))

# A page's :scripts run before its :actions, a Screenshot step saves its
# file under the session's directory, :viewport is the window the page
# sees, and :wait-dom reads the page once the DOM under it went quiet.
(deftest a-rendered-crawl-scripts-sizes-waits-for-the-dom-and-saves-a-screenshot
  (with-chromium
    (def heard @[])
    (def [s at] (serving {"/" ["text/html" `<!doctype html><html><head><title>Late</title></head><body><main><div id="m"></div><div id="s"></div></main><script>setTimeout(()=>{document.getElementById('m').innerHTML='<p>Written late into a window '+innerWidth+' wide.</p>'},300)</script></body></html>`]}
                         heard))
    (def ctx (context "crawl-shot" "https://unused.example/"))
    (def result (defer (:close s)
                  ((dsl/bind-tool web/web-crawl ctx) at :render true :max-pages 1 :viewport [640 480] :wait-dom "#m"
                   :scripts {"/" "document.getElementById('s').innerHTML='<p>The script ran.</p>'"}
                   :actions {"/" [{:Screenshot {:full_page true :output "shots/page.png"}}]})))
    (def md (get-in result [:pages 0 :markdown]))
    (is= [true true "\x89PNG" @[]]
         [(truthy? (string/find "Written late into a window 640 wide." md)) (truthy? (string/find "The script ran." md))
          (string/slice (slurp (string ((ctx :scope) :cwd) "/shots/page.png")) 0 4) (browsers-left)])))

# :javascript false keeps the page's own scripts from running.
(deftest a-rendered-crawl-without-javascript-reads-the-page-as-served
  (with-chromium
    (def [s at] (serving {"/" ["text/html" `<!doctype html><html><head><title>Static</title></head><body><p id="p">As served.</p><script>document.getElementById('p').textContent='Rewritten.'</script></body></html>`]}
                         @[]))
    (def result (defer (:close s)
                  ((dsl/bind-tool web/web-crawl (context "crawl-nojs" "https://unused.example/")) at
                   :render true :max-pages 1 :javascript false)))
    (is= [true false] [(truthy? (string/find "As served." (get-in result [:pages 0 :markdown])))
                       (truthy? (string/find "Rewritten." (get-in result [:pages 0 :markdown])))])))

# Every browser reads navigator.webdriver false, as chromey launches it;
# the user's `stealth` also runs spider's scripts: with the honest user
# agent, which names no Chrome, the page sees no window.chrome.
(deftest the-users-stealth-hides-the-automation-from-the-page
  (with-chromium
    (def [s at] (serving {"/" ["text/html" `<!doctype html><html><head><title>Probe</title></head><body><p id="p"></p><script>document.getElementById('p').textContent='webdriver '+navigator.webdriver+', chrome '+typeof window.chrome+'.'</script></body></html>`]}
                         @[]))
    (def dir (string tmp "/stealth"))
    (os/mkdir dir)
    (spit (string dir "/settings.json") (json/encode {:web {:crawl {:stealth true}}}))
    (def scope (types/make-scope :cwd dir :env {"CHROME_PATH" chromium "PATH" "/usr/bin:/bin" "HOME" dir}))
    (def ctx {:scope scope :kernel @{} :orphan-journal journal :policy (fn [_] true)
              :host-call (fn [_ payload] (web-identity/serve dir scope payload))})
    (def probe |(get-in ((dsl/bind-tool web/web-crawl $) at :render true :max-pages 1) [:pages 0 :markdown]))
    (def [plain hidden] (defer (:close s) [(probe (context "no-stealth" "https://unused.example/")) (probe ctx)]))
    (is= [true true]
         [(truthy? (string/find "webdriver false, chrome object." plain))
          (truthy? (string/find "webdriver false, chrome undefined." hidden))])))

# A rendered crawl through a `socks5://user:pass@` proxy (Chrome has no
# SOCKS authentication: a regression, the page failed to load): the
# browser goes through a relay on loopback, and the proxy hears the user's
# credentials for the page as the browser named it.
(deftest a-rendered-crawl-goes-through-a-socks-proxy-that-asks-for-a-password
  (with-chromium
    (def [s at] (serving {"/" ["text/html" `<!doctype html><html><head><title>Behind</title></head><body><p>Reached through the proxy.</p></body></html>`]}
                         @[]))
    (def port (in (net/localname s) 1))
    (def socks (socks-proxy/serve))
    (def dir (string tmp "/socks"))
    (os/mkdir dir)
    (spit (string dir "/settings.json") (json/encode {:web {:crawl {:proxies [(string "socks5://su:spw@127.0.0.1:" (socks :port))]}}}))
    (def scope (types/make-scope :cwd dir :env {"CHROME_PATH" chromium "PATH" "/usr/bin:/bin" "HOME" dir}))
    (def ctx {:scope scope :kernel @{} :orphan-journal journal :policy (fn [_] true)
              :host-call (fn [_ payload] (web-identity/serve dir scope payload))})
    (def result (defer (do (:close s) ((socks :close)))
                  ((dsl/bind-tool web/web-crawl ctx) (string "http://behind.test:" port "/") :render true :max-pages 1)))
    (is= [true true @[]]
         [(truthy? (string/find "Reached through the proxy." (get-in result [:pages 0 :markdown] "")))
          (truthy? (index-of ["su" "spw" "behind.test" port] (socks :heard)))
          (browsers-left)])))

# The browser gets the user agent's client hints over DevTools as chromey
# sends them (a regression: the user agent alone, so a Windows user agent
# read as Linux in navigator.userAgentData), and stealth with a viewport
# spoofs the screen as spider_fingerprint does (a dock's worth of it
# unavailable).
(deftest a-rendered-page-sees-the-client-hints-and-with-stealth-a-persons-screen
  (with-chromium
    (def [s at] (serving {"/" ["text/html" `<!doctype html><html><head><title>Hints</title></head><body><p id="p"></p><script>document.getElementById('p').textContent='platform '+navigator.userAgentData.platform+', brand '+navigator.userAgentData.brands.map(b=>b.brand).join('+')+', dock '+(screen.height-screen.availHeight>=30)+'.'</script></body></html>`]}
                         @[]))
    (def ua "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36")
    (defn probe [name crawl-settings]
      (def dir (string tmp "/" name))
      (os/mkdir dir)
      (spit (string dir "/settings.json") (json/encode {:web {:crawl (merge {:userAgent ua} crawl-settings)}}))
      (def scope (types/make-scope :cwd dir :env {"CHROME_PATH" chromium "PATH" "/usr/bin:/bin" "HOME" dir}))
      (def ctx {:scope scope :kernel @{} :orphan-journal journal :policy (fn [_] true)
                :host-call (fn [_ payload] (web-identity/serve dir scope payload))})
      (def md (get-in ((dsl/bind-tool web/web-crawl ctx) at :render true :max-pages 1 :viewport [640 480]) [:pages 0 :markdown]))
      (string/slice md (string/find "platform" md)))
    (is= ["platform Windows, brand Chromium+Google Chrome+Not-A.Brand, dock false."
          "platform Windows, brand Chromium+Google Chrome+Not-A.Brand, dock true."]
         (defer (:close s) [(probe "hints" {}) (probe "hints-stealth" {:stealth true})]))))

(defn- remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each n (os/dir p) (remove-tree (string p "/" n))))
  (os/rm p))
(:close site)
(remove-tree tmp)
(report)
