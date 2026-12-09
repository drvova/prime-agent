# `(web-read url :save path)`: one page loaded in a local headless Chrome or
# Chromium and saved as a PNG screenshot of its viewport or a PDF (pa-core's
# web_crawl/capture.rs and browser.rs).
#
# The browser is found as pa-core finds it (CHROME_PATH in the session's
# environment, else a Chromium-family program on its PATH, else the usual
# install places) and run through its own command line (`--screenshot`,
# `--print-to-pdf`) on a fresh profile: the Janet port drives no browser over
# its DevTools protocol, so what needs that protocol (the whole page, marks,
# landscape and background printing, an init script, the user's crawl
# identity and the session's cookie jar) is refused, naming the option. The
# browser runs as src/shell.janet's `run` runs a command: its own process
# group, in the session's orphan journal while it runs, its group killed
# when the capture times out or its cell is stopped. It writes into its
# profile directory; the file is copied to `path` (a relative path is under
# the session's working directory) only once it is whole.

(import ./shell :as shell)
(import ./types :as types)

(def no-browser
  "What the error for a missing browser says to do (pa-core's NO_BROWSER)."
  "web-crawl render: #t needs Chrome or Chromium and none was found on PATH or in its usual install places; install one (Debian/Ubuntu: `sudo apt install chromium`, Windows: `winget install Google.Chrome`) or set CHROME_PATH to its executable")

(def default-timeout "A capture's deadline in seconds unless asked otherwise." 30)
(def max-timeout "The longest deadline a capture may ask for, in seconds." 120)
(def max-wait "The longest wait after the page loaded, in seconds." 60)
(def max-viewport "The largest viewport side, in CSS pixels." 8192)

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

(defn capture
  ```Load `url` in a headless browser and save it at `path` as `kind` ("png",
  the viewport, or "pdf"). `viewport` is [width height]; `wait` is seconds
  of page time to let pass after the load; `timeout` the deadline in
  seconds. `journal` is the session's orphan journal. Returns {:url
  :final-url :path :bytes}.```
  [scope url path kind &named viewport wait timeout journal]
  (def browser (or (find-browser scope) (error no-browser)))
  (def target (if (string/has-prefix? "/" path) path (string (scope :cwd) "/" path)))
  (def profile (string (or (os/getenv "TMPDIR") "/tmp") "/prime-agent-browser-"
                       (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))
  (os/mkdir profile)
  (def out (string profile "/capture." kind))
  (def argv [browser "--headless=new" "--no-first-run" "--no-default-browser-check"
             "--disable-background-networking" "--disable-component-update" "--disable-default-apps"
             "--disable-extensions" "--disable-sync" "--disable-gpu" "--mute-audio" "--password-store=basic"
             "--use-mock-keychain" "--hide-scrollbars" (string "--user-data-dir=" profile)
             # Chrome refuses to start its sandbox as root.
             ;(if (= 0 (os/stat "/proc/self" :uid)) ["--no-sandbox"] [])
             ;(if viewport [(string "--window-size=" (viewport 0) "," (viewport 1))] [])
             ;(if wait [(string "--virtual-time-budget=" (math/round (* 1000 wait)))] [])
             ;(if (= kind "pdf") [(string "--print-to-pdf=" out) "--no-pdf-header-footer"] [(string "--screenshot=" out)])
             url])
  (def limit (or timeout default-timeout))
  (defer (remove-tree profile)
    (def r (shell/run scope (string/join (map shell/sh-quote argv) " ") :timeout limit :journal journal))
    (when (r :timed-out) (errorf "capturing %s timed out after %ss" url limit))
    (def bytes (when (= :file (os/stat out :mode)) (slurp out)))
    (unless (and bytes (pos? (length bytes)) (= 0 (r :exit)))
      (def said (string/trim (string (r :stderr))))
      (errorf "capturing %s: the browser saved nothing (exit status %d)%s" url (r :exit)
              (if (empty? said) "" (string "; it said: " (string/slice said (max 0 (- (length said) 2000)))))))
    (def parent (string/slice target 0 (last (string/find-all "/" target))))
    (unless (empty? parent)
      (var at "")
      (each part (string/split "/" (string/slice parent 1))
        (set at (string at "/" part))
        (unless (os/stat at) (os/mkdir at))))
    (spit target bytes)
    {:url url :final-url url :path target :bytes (length bytes)}))
