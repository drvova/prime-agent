# The local headless Chrome or Chromium the web tools drive, over its
# DevTools protocol (CDP) on ./std/websocket (pa-core's web_crawl/browser.rs
# and capture.rs `with_page`).
#
# The browser is found as pa-core finds it (CHROME_PATH in the session's
# environment, else a Chromium-family program on its PATH, else the usual
# install places) and started as every program a session starts: its own
# session and process group (setsid), in the session's orphan journal while
# it runs, on a fresh profile, and killed with its whole group when the work
# ends for any reason (a deadline, an error, a stopped cell: `with-page`'s
# cleanup runs as its fiber unwinds). It listens for DevTools on loopback
# only, on a port it picks and prints. The fibers that read it report to
# supervisors of their own, never to the caller's (a cell's `par-map`
# counts the events its supervisor gets as its items' ends).
#
# `with-page` opens one page with the user's `web.crawl` identity (its user
# agent, headers, cookies for the page's URL, first proxy; never the Basic
# credentials, which a browser would send to every host) and the session
# jar's cookies for the URL, runs the caller's work on the loaded page, and
# puts the cookies the page then holds back into the jar. The jar lives in
# the kernel's memory only: never on disk, never in a result.

(import ./std/websocket :as websocket)
(import ./std/http :as http)
(import ./std/socks_relay :as socks-relay)
(import ./std/json :as json)
(import ./types :as types)
(import ./kernel/orphan_journal :as orphans)
(import ./kernel/processes :as processes)
(import ./web_identity :as web-identity)
(import ./web_stealth :as stealth)

(def no-browser
  "What the error for a missing browser says to do (pa-core's NO_BROWSER)."
  "web-crawl render: #t needs Chrome or Chromium and none was found on PATH or in its usual install places; install one (Debian/Ubuntu: `sudo apt install chromium`, Windows: `winget install Google.Chrome`) or set CHROME_PATH to its executable")

(def startup-wait "Seconds a started browser has to print its DevTools endpoint." 20)
(def max-jar "The most cookies a session's jar keeps; the oldest go first." 2000)

(def- names
  "Program names a Chromium-family browser goes by on PATH."
  ["chromium" "chromium-browser" "google-chrome" "google-chrome-stable" "chrome" "microsoft-edge" "msedge"])

(def- install-places
  "Where the platform's installers put a Chromium-family browser."
  ["/usr/bin/chromium" "/usr/bin/chromium-browser" "/usr/bin/google-chrome" "/snap/bin/chromium"
   "/opt/google/chrome/chrome"])

(defn- executable? [p]
  (def st (os/stat p))
  (and st (= (st :mode) :file) (not= 0 (band (st :int-permissions) 8r111))))

(defn find-browser
  "The browser `scope` would start: CHROME_PATH, else one on its PATH, else one in the install places; nil when none."
  [scope]
  (if-let [named (types/scope-getenv scope "CHROME_PATH")]
    (when (executable? named) named)
    (or (some (fn [dir] (some |(let [p (string (if (= dir "") "." dir) "/" $)] (when (executable? p) p)) names))
              (string/split ":" (or (types/scope-getenv scope "PATH") "")))
        (find executable? install-places))))

(defn- remove-tree [p]
  (if (= :directory (os/lstat p :mode))
    (do (each f (os/dir p) (remove-tree (string p "/" f))) (os/rmdir p))
    (os/rm p)))

# ------------------------------------------------------------------
# The DevTools connection

(defn- dispatch
  "Read the browser's messages: a command's answer goes to its waiter, an event to those waiting for it."
  [b]
  (var lost nil)
  (try
    (while (def m (websocket/receive (b :ws)))
      (when (= (m :type) :text)
        (def msg (json/decode (m :data)))
        (if-let [id (msg :id)]
          (when-let [ch (get (b :pending) id)]
            (put (b :pending) id nil)
            (ev/give ch msg))
          (let [params (msg :params)
                hit (filter |(and (= ($ :method) (msg :method)) (= ($ :session) (msg :sessionId))
                                  (or (nil? ($ :when)) (($ :when) params)))
                            (b :waiters))]
            (each w hit
              (ev/give (w :ch) {:params params})
              (array/remove (b :waiters) (index-of w (b :waiters))))
            # A listener's work that asks the browser runs on a fiber of
            # its own, so this reader is never the one waiting.
            (each l (b :listeners)
              (when (and (= (l :method) (msg :method)) (= (l :session) (msg :sessionId)))
                (if (l :inline) ((l :fn) params) (ev/go (fn [] ((l :fn) params)) nil (ev/chan 1)))))))))
    ([err] (set lost err)))
  # Every command still waiting, and every event waiter, gets why.
  (def why (string "the browser closed before " (or (b :doing) "the work") " was done"
                   (if lost (string " (" lost ")") "")))
  (put b :closed why)
  (eachp [_ ch] (b :pending) (ev/give ch {:error why}))
  (table/clear (b :pending))
  (each w (b :waiters) (ev/give (w :ch) {:error why}))
  (array/clear (b :waiters)))

(defn command
  ```Send DevTools command `method` with `params` (to the page of `session`
  when given) and wait for its result; raises with the browser's message.```
  [b method &opt params session]
  (when (b :closed) (error (b :closed)))
  (def id (++ (b :next-id)))
  (def ch (ev/chan 1))
  (put (b :pending) id ch)
  (def msg @{:id id :method method :params (or params {})})
  (when session (put msg :sessionId session))
  (websocket/send-text (b :ws) (json/encode msg))
  (def r (try (ev/take ch) ([err f] (put (b :pending) id nil) (propagate err f))))
  (cond
    (r :error) (if (string? (r :error)) (error (r :error))
                 (errorf "%s: %s" method (get-in r [:error :message] "failed")))
    (r :result)))

(defn start
  ```Start the browser at `program` headless on a fresh profile, with
  `extra-args` after the fixed ones, and connect to its DevTools endpoint.
  `journal` is the session's orphan journal. Returns the browser; `stop` it.```
  [scope program extra-args journal]
  (def profile (string (or (os/getenv "TMPDIR") "/tmp") "/prime-agent-browser-"
                       (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))
  (os/mkdir profile)
  (def argv [program "--headless=new" "--remote-debugging-address=127.0.0.1" "--remote-debugging-port=0"
             "--no-first-run" "--no-default-browser-check" "--disable-background-networking"
             "--disable-component-update" "--disable-default-apps" "--disable-extensions" "--disable-sync"
             "--disable-gpu" "--mute-audio" "--password-store=basic" "--use-mock-keychain"
             # As chromey launches it for spider: navigator.webdriver reads false.
             "--disable-blink-features=AutomationControlled"
             (string "--user-data-dir=" profile) ;extra-args
             # Chrome refuses to start its sandbox as root.
             ;(if (= 0 (os/stat "/proc/self" :uid)) ["--no-sandbox"] [])
             "about:blank"])
  (def setsid (if (os/stat "/usr/bin/setsid") ["/usr/bin/setsid"] []))
  (def proc (try (os/spawn [;setsid ;argv] :e (merge (scope :env) {:in :pipe :out :pipe :err :pipe}))
              ([err] (remove-tree profile) (errorf "starting %s: %s" program err))))
  (def log |(types/scope-log scope :warn $0 $1))
  (when journal (orphans/record journal (proc :pid) true log))
  (def b @{:proc proc :pid (proc :pid) :profile profile :journal journal :log log
           :next-id 0 :pending @{} :waiters @[] :listeners @[] :contexts @{} :relays @[]})
  (try
    (do
      (ev/close (proc :in))
      (ev/go (fn [] (while (ev/read (proc :out) 65536))) nil (ev/chan 1))
      # Its first lines until the endpoint; the rest is read and dropped
      # so a full pipe never stalls it.
      (def printed @[])
      (def lines (ev/chan 64))
      (ev/go (fn []
               (def buf @"")
               (while (def chunk (ev/read (proc :err) 65536))
                 (buffer/push buf chunk)
                 (while (def i (string/find "\n" buf))
                   (ev/give lines (string (buffer/slice buf 0 i)))
                   (buffer/blit buf buf 0 (inc i))
                   (buffer/popn buf (inc i)))
                 # A line without an end is bounded too.
                 (when (> (length buf) 65536) (buffer/clear buf)))
               (ev/give lines nil))
             nil (ev/chan 1))
      (def endpoint
        (try
          (ev/with-deadline startup-wait
            (var found nil)
            (while (nil? found)
              (def line (ev/take lines))
              (cond
                (nil? line) (errorf "%s ended before it was ready: %s" program (string/join printed " | "))
                (string/find "ws://" line) (set found (string/trim (string/slice line (string/find "ws://" line))))
                (< (length printed) 20) (array/push printed line)))
            found)
          ([err f]
            (if (= err "deadline expired")
              (errorf "%s printed no DevTools endpoint within %ds: %s" program startup-wait (string/join printed " | "))
              (propagate err f)))))
      (ev/go (fn [] (while (ev/take lines))) nil (ev/chan 1))
      (put b :ws (websocket/connect endpoint))
      (ev/go (fn [] (dispatch b)) nil (ev/chan 1))
      b)
    ([err f]
      (processes/kill-group (proc :pid))
      (try (os/proc-wait proc) ([_] nil))
      (when journal (orphans/record journal (proc :pid) false log))
      (try (remove-tree profile) ([_] nil))
      (propagate err f))))

(defn stop
  "Close the connection, kill the browser's whole group and remove its profile."
  [b]
  (when (b :ws) (try (websocket/close (b :ws)) ([_] nil)))
  (each relay (b :relays) ((relay :close)))
  # The whole group is gone when this returns: the browser's renderers
  # die after their leader, and a SIGKILL lands asynchronously.
  (processes/kill-group (b :pid))
  (try (os/proc-wait (b :proc)) ([_] nil))
  (try (os/proc-close (b :proc)) ([_] nil))
  (when (b :journal) (orphans/record (b :journal) (b :pid) false (b :log)))
  # Best effort: a renderer still closing may hold a file briefly.
  (try (remove-tree (b :profile)) ([_] nil)))

# ------------------------------------------------------------------
# A page

(defn try-evaluate
  ```JavaScript `expression` on `page` (a promise awaited): [true value] as
  JSON gives it back, or [false text] with the exception the page raised.```
  [page expression]
  (def r (command (page :browser) "Runtime.evaluate"
                  {:expression expression :returnByValue true :awaitPromise true} (page :session)))
  (if-let [x (r :exceptionDetails)]
    [false (string "the page raised: " (or (get-in x [:exception :description]) (x :text)))]
    [true (get-in r [:result :value])]))

(defn evaluate
  "The value of JavaScript `expression` on `page`, as `try-evaluate` gives it; raises with the page's exception."
  [page expression]
  (def [ok v] (try-evaluate page expression))
  (if ok v (error v)))

(defn call
  "DevTools command `method` with `params` on `page`'s target."
  [page method &opt params]
  (command (page :browser) method params (page :session)))

(def ready-js
  "A promise that settles once the document has loaded: evaluated after a step that may have navigated the page."
  "new Promise((done) => document.readyState === 'complete' ? done(true) : addEventListener('load', () => done(true), { once: true }))")

(def quiet-wait "The longest a crawl waits after a load for the page's network to go idle, in seconds." 15)

(defn try-navigate
  ```Load `url` in `page` and wait for its load event, and on a page whose
  setup asks for :quiet for its network to go idle (no request for half a
  second, Chrome's networkIdle; at most `quiet-wait` seconds), as spider
  reads a rendered page: [true nil], or [false why] when the load failed.```
  [page url]
  (def b (page :browser))
  (def quiet (get-in page [:setup :quiet]))
  # Waiting for the event is asked before the load that fires it.
  (def waiter {:method "Page.loadEventFired" :session (page :session) :ch (ev/chan 1)})
  (defn unwait [] (when-let [i (index-of waiter (b :waiters))] (array/remove (b :waiters) i)))
  (array/push (b :waiters) waiter)
  (def r (try (call page "Page.navigate" {:url url})
           ([err f] (unwait) (propagate err f))))
  (if-let [why (r :errorText)]
    (do (unwait) [false (string "loading " url ": " why)])
    (let [got (ev/take (waiter :ch))]
      (when (got :error) (error (got :error)))
      (when quiet
        (def idle (page :idle))
        # The wait runs in a fiber of its own, so only its own deadline
        # ends it quietly: the caller's deadline or cancel goes on up.
        (def done (ev/chan 1))
        (def waiting
          (ev/go (fn []
                   (try
                     (ev/with-deadline quiet-wait
                       (while (not= (get idle :loader) (r :loaderId))
                         (def seen (ev/take (idle :ch)))
                         (when (seen :error) (error (seen :error)))))
                     ([err f] (unless (= err "deadline expired") (propagate err f)))))
                 nil done))
        (defer (unless (= :dead (fiber/status waiting)) (ev/cancel waiting "stopped"))
          (ev/take done))
        (unless (= :dead (fiber/status waiting)) (error (fiber/last-value waiting))))
      [true nil])))

# ------------------------------------------------------------------
# The session's cookie jar

(defn- jar-cookies
  "The cookies `jar` holds for `url`, as DevTools' Network.setCookies takes them."
  [jar url]
  (def now (os/time))
  (def u (http/parse-url url))
  (def host (string/ascii-lower (u :host)))
  (seq [c :in jar
        :let [domain (string/ascii-lower (string/triml (c :domain) "."))]
        :when (and (or (= host domain) (string/has-suffix? (string "." domain) host))
                   (string/has-prefix? (or (c :path) "/") (u :target))
                   (or (not (c :secure)) (= (u :scheme) "https"))
                   (or (nil? (c :expires)) (<= (c :expires) 0) (> (c :expires) now)))]
    (def p @{:name (c :name) :value (c :value) :path (or (c :path) "/")
             :secure (truthy? (c :secure)) :httpOnly (truthy? (c :httpOnly))})
    # A host-only cookie is set for the URL; a domain cookie for its domain.
    (if (string/has-prefix? "." (c :domain)) (put p :domain (c :domain)) (put p :url url))
    (when (and (c :expires) (pos? (c :expires))) (put p :expires (c :expires)))
    (when (index-of (c :sameSite) ["Strict" "Lax" "None"]) (put p :sameSite (c :sameSite)))
    p))

(defn- keep-cookies
  "Put `cookies` (DevTools' Cookie objects) into `jar`, each replacing one of its name, domain and path."
  [jar cookies]
  (each c cookies
    (def kept {:name (c :name) :value (c :value) :domain (c :domain) :path (c :path)
               :expires (c :expires) :secure (c :secure) :httpOnly (c :httpOnly)
               :sameSite (when (string? (c :sameSite)) (c :sameSite))})
    (when-let [i (find-index |(and (= ($ :name) (kept :name)) (= ($ :domain) (kept :domain)) (= ($ :path) (kept :path))) jar)]
      (array/remove jar i))
    (array/push jar kept))
  (when (> (length jar) max-jar) (array/remove jar 0 (- (length jar) max-jar))))

# ------------------------------------------------------------------
# What the browser refuses to load, and proxies' credentials

(def- analytics-hosts
  "Hosts of analytics and tracking requests (`:block [\"analytics\"]`)."
  ["google-analytics.com" "googletagmanager.com" "analytics.google.com" "stats.g.doubleclick.net" "segment.io"
   "segment.com" "cdn.segment.com" "api.segment.io" "mixpanel.com" "hotjar.com" "static.hotjar.com" "fullstory.com"
   "amplitude.com" "heap.io" "heapanalytics.com" "clarity.ms" "plausible.io" "matomo.cloud" "newrelic.com"
   "nr-data.net" "quantserve.com" "scorecardresearch.com" "chartbeat.com" "mc.yandex.ru" "bat.bing.com"
   "connect.facebook.net" "snap.licdn.com" "px.ads.linkedin.com" "t.co" "static.ads-twitter.com"])

(def- ad-patterns
  ```What `:block ["ads"]` refuses: spider_network_blocker's ADBLOCK_PATTERNS,
  each matched (as chromey's adblock engine reads a plain filter) anywhere
  in the lowercased URL of a script, image, media, stylesheet, fetch or XHR
  request.```
  (map string/ascii-lower
       ["-advertisement." "-advertisement-icon." "-advertisement-management/" "-advertisement/script."
        "-ads." "-ads/script." "-ad." "ads.js" "gtm.js?" "googletagmanager.com" "ssl.google-analytics.com"
        "-tracking." "-tracking/script." ".tracking" ".snowplowanalytics.snowplow" ".mountain.com" "tracking.js"
        "track.js" "/upi/jslogger" "otBannerSdk.js" "analytics.js" "analytics.min.js" "ob.cityrobotflower.com"
        "siteintercept.qualtrics.com" "iesnare.com" "iovation.com" "forter.com" "/first.iovation.com"
        "/simpleads/impression" "googlesyndication.com" ".googlesyndication.com/safeframe/" "adsafeprotected.com"
        "cxense.com/" ".sharethis.com" "amazon-adsystem.com" "g.doubleclick.net" "privacy-notice.js"
        "insight.min.js"]))

(defn- host-in? [url hosts]
  (def host (string/ascii-lower (or (get (peg/match '(* (some (range "az" "AZ")) "://" (? (* (to "@") "@")) (<- (some (if-not (set "/:?#") 1)))) url) 0) "")))
  (some |(or (= host $) (string/has-suffix? (string "." $) host)) hosts))

(defn- pattern-hit?
  "Whether `url` matches a block `pattern`: a substring, or a glob where `*` is any run."
  [pattern url]
  (if (string/find "*" pattern)
    (let [parts (string/split "*" pattern)]
      (var at 0)
      (var ok (string/has-prefix? (first parts) url))
      (when ok (set at (length (first parts))))
      (each part (slice parts 1)
        (when ok (if-let [i (string/find part url at)] (set at (+ i (length part))) (set ok false))))
      (and ok (or (= "" (last parts)) (string/has-suffix? (last parts) url))))
    (truthy? (string/find pattern url))))

(defn blocked?
  ```Whether a request for `url` of DevTools resource type `kind` is one
  `block` ({:kinds {kind true} :patterns [...]}) refuses: images (and
  media and fonts), stylesheets, scripts, analytics, ads, or a URL
  pattern; first-party or not. The page's document itself never is.```
  [block url kind]
  (def kinds (or (block :kinds) {}))
  (and (not= kind "Document")
       (truthy? (or (and (kinds :images) (index-of kind ["Image" "Media" "Font"]))
                    (and (kinds :stylesheets) (= kind "Stylesheet"))
                    (and (kinds :scripts) (= kind "Script"))
                    (and (kinds :analytics) (host-in? url analytics-hosts))
                    (and (kinds :ads) (index-of kind ["Script" "Image" "Media" "Stylesheet" "Fetch" "XHR"])
                         (some |(string/find $ (string/ascii-lower url)) ad-patterns))
                    (some |(pattern-hit? $ url) (or (block :patterns) []))))))

(defn- proxy-parts
  "A proxy URL as [server user password]: the server without its credentials, as Chrome takes one (socks5h is socks5 there)."
  [proxy]
  (def [scheme rest] (let [i (string/find "://" proxy)] [(string/slice proxy 0 i) (string/slice proxy (+ i 3))]))
  (def at (last (string/find-all "@" rest)))
  (def creds (when at (string/slice rest 0 at)))
  (def server (string (if (= scheme "socks5h") "socks5" scheme) "://" (if at (string/slice rest (inc at)) rest)))
  (def [user password] (if creds (let [i (string/find ":" creds)] (if i [(string/slice creds 0 i) (string/slice creds (inc i))] [creds ""])) [nil nil]))
  [(string/trimr server "/") user password])

# ------------------------------------------------------------------
# A page

(defn- open-target
  ```Open a page on `b` for `setup` (`with-page`'s), in proxy turn `turn`'s
  browser context when the identity names proxies, and set it up before
  any load: the user agent with stealth and fingerprint, the locale, time
  zone, viewport, JavaScript, the init script, the blocking and the
  proxy's credentials, the session's and the user's cookies for `url`,
  the user's headers. Returns [page started-with-session-cookies].```
  [b setup url turn]
  (def identity (or (setup :identity) {}))
  (def proxies (or (identity :proxies) []))
  (def proxy (unless (empty? proxies) (proxy-parts (proxies (% turn (length proxies))))))
  # Chrome answers no SOCKS proxy's challenge: such a proxy is reached
  # through a relay on loopback that answers it.
  (def socks-auth (and proxy (proxy 1) (string/has-prefix? "socks5://" (proxy 0))))
  (def context
    (when proxy
      (def k (% turn (length proxies)))
      (or (get-in b [:contexts k])
          (let [server (if socks-auth
                         (let [relay (socks-relay/start (proxies k) (b :log))]
                           (array/push (b :relays) relay)
                           (relay :url))
                         (proxy 0))
                id ((command b "Target.createBrowserContext" {:proxyServer server :disposeOnDetach false}) :browserContextId)]
            (put (b :contexts) k id)
            id))))
  (def target ((command b "Target.createTarget" (if context {:url "about:blank" :browserContextId context} {:url "about:blank"})) :targetId))
  (def session ((command b "Target.attachToTarget" {:targetId target :flatten true}) :sessionId))
  (def page @{:browser b :session session :target target :setup setup :turn turn})
  (call page "Page.enable")
  (call page "Network.enable")
  (when (setup :quiet)
    # The page's networkIdle loaders, for `try-navigate` to wait on.
    (def idle @{:ch (ev/chan 64)})
    (put page :idle idle)
    (array/push (b :listeners)
                {:method "Page.lifecycleEvent" :session session :inline true
                 :fn (fn [p] (when (= (p :name) "networkIdle")
                               (put idle :loader (p :loaderId))
                               (when (< (ev/count (idle :ch)) 60) (ev/give (idle :ch) {:loader (p :loaderId)}))))})
    (call page "Page.setLifecycleEventsEnabled" {:enabled true}))
  (def ua (web-identity/browser-agent identity))
  (when ua
    (def override (stealth/user-agent-override ua))
    (call page "Network.setUserAgentOverride" override)
    (call page "Emulation.setUserAgentOverride" override))
  # A crawl renders as spider does: the stealth and fingerprint scripts
  # with the init script wrapped after them; a capture adds its init
  # script as it is.
  (def emulated (if (setup :emulate)
                  (stealth/emulation ua {:stealth (identity :stealth) :fingerprint (identity :fingerprint) :viewport (setup :viewport)
                                         :init-script (setup :init-script)})
                  {:script (setup :init-script)}))
  (when-let [n (emulated :concurrency)] (call page "Emulation.setHardwareConcurrencyOverride" {:hardwareConcurrency n}))
  (when-let [locale (setup :locale)] (call page "Emulation.setLocaleOverride" {:locale locale}))
  (when-let [zone (setup :timezone)] (call page "Emulation.setTimezoneOverride" {:timezoneId zone}))
  (when (= false (setup :javascript)) (call page "Emulation.setScriptExecutionDisabled" {:value true}))
  # Requests are held for a verdict only when something is refused or a
  # proxy asks for credentials.
  (def block (setup :block))
  (def credentials (when (and proxy (proxy 1) (not socks-auth)) proxy))
  (when (or block credentials)
    (def continue |(command b "Fetch.continueRequest" {:requestId $} session))
    (array/push (b :listeners)
                {:method "Fetch.requestPaused" :session session
                 :fn (fn [p] (try (if (and block (blocked? block (get-in p [:request :url]) (p :resourceType)))
                                    (command b "Fetch.failRequest" {:requestId (p :requestId) :errorReason "BlockedByClient"} session)
                                    (continue (p :requestId)))
                               ([err] ((b :log) "web: a held request was not let go" {:error (string err)}))))})
    (array/push (b :listeners)
                {:method "Fetch.authRequired" :session session
                 :fn (fn [p] (try (command b "Fetch.continueWithAuth"
                                           {:requestId (p :requestId)
                                            :authChallengeResponse
                                            (if (and credentials (= "Proxy" (get-in p [:authChallenge :source])))
                                              {:response "ProvideCredentials" :username (credentials 1) :password (credentials 2)}
                                              {:response "Default"})}
                                           session)
                               ([err] ((b :log) "web: a proxy's challenge was not answered" {:error (string err)}))))})
    (call page "Fetch.enable" {:patterns [{:urlPattern "*" :requestStage "Request"}] :handleAuthRequests (truthy? credentials)}))
  # The session's cookies for the URL first, so the user's own settings
  # win, each set for the page's URL.
  (def jar (setup :jar))
  (def from-jar (if jar (jar-cookies jar url) @[]))
  (def cookies (array/concat @[] from-jar
                             (seq [pair :in (string/split ";" (or (identity :cookies) ""))
                                   :let [i (string/find "=" pair)] :when i]
                               {:name (string/trim (string/slice pair 0 i))
                                :value (string/trim (string/slice pair (inc i))) :url url :path "/"})))
  (unless (empty? cookies) (call page "Network.setCookies" {:cookies cookies}))
  # The browser sends the headers on the page's own requests, to
  # whichever host each goes; the cookies are the page's URL's.
  (unless (empty? (or (identity :headers) {}))
    (call page "Network.setExtraHTTPHeaders" {:headers (identity :headers)}))
  (when-let [[w h] (setup :viewport)]
    (call page "Emulation.setDeviceMetricsOverride" {:width w :height h :deviceScaleFactor 1 :mobile false}))
  (when-let [script (emulated :script)] (call page "Page.addScriptToEvaluateOnNewDocument" {:source script}))
  [page (not (empty? from-jar))])

(defn- close-target
  "Keep the cookies `page` holds in its setup's jar, and close its target and its listeners."
  [page]
  (def b (page :browser))
  (when-let [jar (get-in page [:setup :jar])] (keep-cookies jar ((call page "Network.getCookies") :cookies)))
  (def mine (filter |(= ($ :session) (page :session)) (b :listeners)))
  (each l mine (array/remove (b :listeners) (index-of l (b :listeners))))
  (command b "Target.closeTarget" {:targetId (page :target)}))

(defn rotate
  ```Before `page` loads `url`: with more than one proxy in its identity, move
  it to a fresh page in the next proxy's browser context (its cookies kept
  in the jar, the new one set up as the first was), so every proxy is
  taken in turn, page by page; with one proxy or none, nothing changes.```
  [page url]
  (def proxies (or (get-in page [:setup :identity :proxies]) []))
  (when (> (length proxies) 1)
    (close-target page)
    (def [fresh _] (open-target (page :browser) (page :setup) url (inc (page :turn))))
    (merge-into page fresh)))

(defn with-page
  ```Open `setup` :url in a fresh headless browser and run (work page) on it
  once loaded, all within `setup` :timeout seconds; the browser is killed
  when this returns, raises or its fiber is cancelled. `setup` also has
  :identity (web_identity), :jar (the session's cookies, an array, or nil
  for none kept), :viewport [w h], :init-script, :locale, :timezone,
  :javascript (false: the pages' scripts do not run), :block (`blocked?`'s),
  :emulate (the identity's stealth and fingerprint scripts, as a crawl's),
  :quiet (a load waits for the network to go idle), :journal and :doing
  (what the deadline's error says was being done: "capturing"). Returns
  [result started-with-session-cookies].```
  [scope setup work]
  (def url (setup :url))
  (def program (or (find-browser scope) (error no-browser)))
  (def doing (string (setup :doing) " " url))
  (def timeout (setup :timeout))
  (def b (start scope program [] (setup :journal)))
  (put b :doing doing)
  (defer (stop b)
    (try
      (ev/with-deadline timeout
        (def [page session-cookies] (open-target b setup url 0))
        (let [[ok why] (try-navigate page url)] (unless ok (error why)))
        (def done (work page))
        # What the page holds now, for the next load.
        (when-let [jar (setup :jar)] (keep-cookies jar ((call page "Network.getCookies") :cookies)))
        [done session-cookies])
      ([err f]
        (if (= err "deadline expired")
          (errorf "%s timed out after %vs" doing timeout)
          (propagate err f))))))
