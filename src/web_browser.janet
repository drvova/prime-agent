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
(import ./std/json :as json)
(import ./types :as types)
(import ./kernel/orphan_journal :as orphans)
(import ./kernel/processes :as processes)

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
          (let [hit (filter |(and (= ($ :method) (msg :method)) (= ($ :session) (msg :sessionId))) (b :waiters))]
            (each w hit
              (ev/give (w :ch) {:params (msg :params)})
              (array/remove (b :waiters) (index-of w (b :waiters))))))))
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
           :next-id 0 :pending @{} :waiters @[]})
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
      (processes/signal-group (proc :pid) "KILL")
      (try (os/proc-wait proc) ([_] nil))
      (when journal (orphans/record journal (proc :pid) false log))
      (try (remove-tree profile) ([_] nil))
      (propagate err f))))

(defn stop
  "Close the connection, kill the browser's whole group and remove its profile."
  [b]
  (when (b :ws) (try (websocket/close (b :ws)) ([_] nil)))
  (processes/signal-group (b :pid) "KILL")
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

(defn try-navigate
  "Load `url` in `page` and wait for its load event: [true nil], or [false why] when the load failed."
  [page url]
  (def b (page :browser))
  # Waiting for the event is asked before the load that fires it.
  (def waiter {:method "Page.loadEventFired" :session (page :session) :ch (ev/chan 1)})
  (array/push (b :waiters) waiter)
  (def r (try (call page "Page.navigate" {:url url})
           ([err f] (when-let [i (index-of waiter (b :waiters))] (array/remove (b :waiters) i)) (propagate err f))))
  (if-let [why (r :errorText)]
    (do (when-let [i (index-of waiter (b :waiters))] (array/remove (b :waiters) i))
      [false (string "loading " url ": " why)])
    (let [got (ev/take (waiter :ch))]
      (when (got :error) (error (got :error)))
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

(defn with-page
  ```Open `setup` :url in a fresh headless browser and run (work page) on it
  once loaded, all within `setup` :timeout seconds; the browser is killed
  when this returns, raises or its fiber is cancelled. `setup` also has
  :identity (web_identity), :jar (the session's cookies, an array, or nil
  for none kept), :viewport [w h], :init-script, :journal and :doing (what
  the deadline's error says was being done: "capturing"). Returns
  [result started-with-session-cookies].```
  [scope setup work]
  (def url (setup :url))
  (def identity (or (setup :identity) {}))
  (def program (or (find-browser scope) (error no-browser)))
  (def doing (string (setup :doing) " " url))
  (def timeout (setup :timeout))
  (def jar (setup :jar))
  (var session-cookies false)
  (def b (start scope program (if-let [p (get-in identity [:proxies 0])] [(string "--proxy-server=" p)] [])
                (setup :journal)))
  (put b :doing doing)
  (defer (stop b)
    (try
      (ev/with-deadline timeout
        (def target ((command b "Target.createTarget" {:url "about:blank"}) :targetId))
        (def session ((command b "Target.attachToTarget" {:targetId target :flatten true}) :sessionId))
        (def page {:browser b :session session})
        (call page "Page.enable")
        (call page "Network.enable")
        (when-let [ua (identity :user-agent)] (call page "Network.setUserAgentOverride" {:userAgent ua}))
        # The session's cookies for the URL first, so the user's own
        # settings win, each set for the page's URL.
        (def from-jar (if jar (jar-cookies jar url) @[]))
        (set session-cookies (not (empty? from-jar)))
        (def cookies (array/concat from-jar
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
        (when-let [script (setup :init-script)]
          (call page "Page.addScriptToEvaluateOnNewDocument" {:source script}))
        (let [[ok why] (try-navigate page url)] (unless ok (error why)))
        (def done (work page))
        # What the page holds now, for the next load.
        (when jar (keep-cookies jar ((call page "Network.getCookies") :cookies)))
        [done session-cookies])
      ([err f]
        (if (= err "deadline expired")
          (errorf "%s timed out after %vs" doing timeout)
          (propagate err f))))))
