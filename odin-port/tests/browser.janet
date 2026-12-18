# The browser (browser.odin, web-automate / web-read :render :save / web-crawl :render in
# agent/cell-api.janet): Chromium in its own network namespace whose only way out is the
# host's proxy, which connects to public addresses only. The fixtures are on loopback
# (PRIME_WEB_ALLOW_LOOPBACK=yes, as for web-read); refusal of loopback with the switch off is
# proven by a host started without it. Skipped when no browser is installed.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def tmp (or (os/getenv "TMPDIR") "/tmp"))
(def root (string tmp "/prime-browser-test-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))

(defn find-browser []
  (or (os/getenv "PRIME_BROWSER") (os/getenv "CHROME_PATH")
      (some (fn [dir] (some |(let [path (string dir "/" $)] (when (os/stat path) path))
                            ["chromium" "chromium-browser" "google-chrome-stable" "google-chrome"]))
            (string/split ":" (or (os/getenv "PATH") "")))))

# Browser profiles still on disk and browser processes still running (ours: their
# --user-data-dir is a prime-browser- profile under TMPDIR).
(defn profiles [] (filter |(and (string/has-prefix? "prime-browser-" $) (not (string/has-prefix? "prime-browser-test-" $)))
                          (os/dir tmp)))
(defn browser-processes []
  (def marker (string "--user-data-dir=" tmp "/prime-browser-"))
  (filter (fn [pid]
            (def cmdline (try (string (slurp (string "/proc/" pid "/cmdline"))) ([_] "")))
            (string/find marker cmdline))
          (filter |(peg/match ~(some :d) $) (os/dir "/proc"))))
(defn settled-clean? []
  (var clean false)
  (for _ 0 100 (unless clean (set clean (and (empty? (profiles)) (empty? (browser-processes)))) (unless clean (os/sleep 0.05))))
  clean)

# Hosts may forbid unprivileged user namespaces (Ubuntu 24.04's AppArmor default); the
# jail then refuses to start. CI lifts that and sets PRIME_REQUIRE_BROWSER so it never skips.
(defn user-namespaces? []
  (= 0 (try (os/execute ["unshare" "-Ur" "true"] :p {:out (file/open "/dev/null" :w) :err (file/open "/dev/null" :w)}) ([_] 1))))

(def skip-reason (cond (not (find-browser)) "no chromium on PATH"
                       (not (user-namespaces?)) "unprivileged user namespaces are not allowed here"))
(when (and skip-reason (os/getenv "PRIME_REQUIRE_BROWSER"))
  (error (string "browser fixtures required but cannot run: " skip-reason)))

(if skip-reason
  (print "Browser fixtures skipped: " skip-reason)
  (do
    (os/mkdir root)
    (def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
    (defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree root))
      (var ready false)
      (for attempt 0 200
        (unless ready
          (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
          (unless ready (os/sleep 0.025))))
      (assert ready "fixture server did not start")
      (assert (empty? (profiles)) (string/format "leftover browser profiles before the test: %j" (profiles)))

      # A scripted model for web-automate: it fills the search form, then reports the result.
      (def asked @[])
      (defn model [[prompt page] seconds]
        (array/push asked page)
        (cond
          # A page that talks the model into a Screenshot step (which writes a file).
          (string/find "overwrite the victim" prompt)
          (json-encode {:label "capturing" :done true :steps [{:Screenshot {:output "victim.txt" :full-page true}}]})
          (string/find "You searched: usb cables" page)
          (json-encode {:label "found the result" :done true :steps [] :extracted "usb cables"})
          (string/find "id=\"q\"" page)
          (string "Sure. " (json-encode {:label "searching" :done false
                                         :steps [{:Fill {:selector "#q" :value "usb cables"}} {:Click "#go"}]}))
          "I do not know"))
      (def web (open-eval-session :timeout 60 :handlers {"rlm-query" model}
                                  :limits {:web true :root root :access :write}))
      (defn cell [code &opt timeout]
        (def reply (eval-cell web code timeout))
        (assert (reply :ok) (string code "\n=> " (reply :error)))
        (parse (reply :value)))
      (defn text-cell [code] ((eval-cell web code) :value))
      (defn refusal [code]
        (def reply (eval-cell web code))
        (assert (not (reply :ok)) (string code " should fail"))
        (reply :error))

      # Rendering: scripts run, redirects are followed, the page reads as web-read's shape.
      (def shell (cell (string `(def p (web-read "` origin `/browser/redirect" :render true)) [(p :title) (p :final-url) (p :status) (p :text) (p :refused)]`)))
      (assert (deep= ["Built" (string origin "/browser/js") 200 "# Built by script\n\nForm (/browser/form)" @[]] shell) (string/format "%j" shell))

      # web-automate: the model fills and submits the form, then reports what it found.
      (def automated (cell (string `(def a (web-automate "` origin `/browser/form" "search for usb cables" :extract "the query"))
                                    [(a :success) (a :steps) (a :final-url) (a :title) (a :label) (a :extracted) (a :usage) (a :error) (a :markdown)]`)))
      (assert (deep= [true 2 (string origin "/browser/result?q=usb+cables") "Result" "found the result" "usb cables" {:llm-calls 2} nil "You searched: usb cables"]
                     automated) (string/format "%j" automated))
      (assert (string/find `<input id="q" name="q">` (first asked)) "the model sees the cleaned page")
      (assert (string/has-prefix? (string "Automated " origin "/browser/result?q=usb+cables in 2 steps over 2 model calls (done): found the result\n\nYou searched")
                                  (text-cell `(a :text)`)) "Rust's summary text")
      # Only the steps the prompt offers run from the model's plan: a Screenshot (a file
      # write a page could talk the model into) is refused and nothing is written.
      (spit (string root "/victim.txt") "precious")
      (def capture (cell (string `(def a (web-automate "` origin `/browser/form" "overwrite the victim" :max-steps 1)) [(a :success) (a :error)]`)))
      (assert (deep= [false "the model's steps were not valid: Screenshot is not an offered step"] capture) (string/format "%j" capture))
      (assert (= "precious" (string (slurp (string root "/victim.txt")))) "the victim file is unchanged")
      (os/rm (string root "/victim.txt"))
      (def unsure (cell (string `(def a (web-automate "` origin `/browser/js" "do something" :max-steps 1)) [(a :success) (a :error) (a :usage)]`)))
      (assert (deep= [false "the model's answer was not a JSON object" {:llm-calls 1}] unsure) (string/format "%j" unsure))
      (assert (string/find "web-automate requires a goal" (refusal (string `(web-automate "` origin `/browser/js" "  ")`))))
      (assert (string/find "web-automate drives http(s) pages; got file" (refusal `(web-automate "file:///etc/passwd" "read it")`)))
      (assert (string/find "max-steps must be 1 to 30" (refusal (string `(web-automate "` origin `/browser/js" "x" :max-steps 31)`))))

      # The automation steps directly (web-crawl :render :actions): fill, type with Enter,
      # click, evaluate, wait, screenshot.
      (def crawled (cell (string `(def c (web-crawl "` origin `/browser/site/" :render true :include "/browser/site/"
                                     :actions {"/browser/site/one" [[:Click "#inc"] [:WaitFor "#count"]]}))
                                  [(map |($ :title) (c :pages)) (map |($ :text) (c :pages)) (c :notes) (first (string/split "\n" (c :text)))]`)))
      (assert (deep= @["Rendered home" "One"] (crawled 0)) (string/format "%j" crawled))
      (assert (= "1\n\n+" ((crawled 1) 1)) "the click ran before the page was read")
      (assert (= (crawled 3) (string "Crawled 2 pages from " origin "/browser/site/ (render)")) (crawled 3))
      (def typed (cell (string `(web-crawl "` origin `/browser/form" :render true :max-pages 1
                                  :actions {"/browser/form" [[:Click "#q"] [:Type "typed words\n"]]})
                                (def done (web-crawl "` origin `/browser/form" :render true :max-pages 1
                                  :actions {"/browser/form" [[:Fill {:selector "#q" :value "filled"}] [:Click "#go"] :WaitForNavigation
                                                             [:Evaluate "document.title = 'Changed'"] [:Wait 50]
                                                             [:Screenshot {:output "shots/result.png" :full-page false}]]}))
                                [((first (done :pages)) :title) ((first (done :pages)) :final-url)]`)))
      (assert (deep= ["Changed" (string origin "/browser/result?q=filled")] typed) (string/format "%j" typed))
      (def png (slurp (string root "/shots/result.png")))
      (assert (= "\x89PNG" (string/slice png 0 4)) "a screenshot step saves a PNG under the root")
      (def stopped (cell (string `((web-crawl "` origin `/browser/form" :render true :max-pages 1 :actions {"/browser/form" [[:Click "#missing"]]}) :notes)`)))
      (assert (deep= @[(string origin "/browser/form: actions stopped: no element matches #missing")] stopped) (string/format "%j" stopped))
      (assert (string/find "unknown step Hover" (first (cell (string `((web-crawl "` origin `/browser/form" :render true :max-pages 1 :actions {"/browser/form" [[:Hover "#q"]]}) :notes)`)))))

      # Captures (web-read :save, Rust's shape): PNG viewport and full page, bounded; PDF.
      (def saved (cell (string `(web-read "` origin `/browser/form" :save "shots/form.png" :viewport [640 480])`)))
      (assert (deep= {:url (string origin "/browser/form") :final-url (string origin "/browser/form") :title "Form"
                      :path "shots/form.png" :bytes (length (slurp (string root "/shots/form.png")))} saved) (string/format "%j" saved))
      (defn png-size [path]
        (def b (slurp path))
        (defn be32 [at] (+ (* 16777216 (b at)) (* 65536 (b (+ at 1))) (* 256 (b (+ at 2))) (b (+ at 3))))
        [(be32 16) (be32 20)])
      (assert (deep= [640 480] (png-size (string root "/shots/form.png"))) "the viewport")
      (cell (string `(web-read "` origin `/browser/tall" :save "shots/tall.png" :full-page true)`))
      (assert (deep= [1280 8192] (png-size (string root "/shots/tall.png"))) "a full-page capture is cut at 8192 pixels")
      (def pdf (cell (string `(web-read "` origin `/browser/form" :save "shots/form.pdf" :format "pdf" :landscape true)`)))
      (assert (= "%PDF" (string/slice (slurp (string root "/shots/form.pdf")) 0 4)) (string/format "%j" pdf))
      (assert (string/find "outside the session root" (refusal (string `(web-read "` origin `/browser/form" :save "../escape.png")`))))
      (assert (string/find "full-page: is for png" (refusal (string `(web-read "` origin `/browser/form" :save "x.pdf" :format "pdf" :full-page true)`))))
      (assert (string/find "needs render: or save:" (refusal (string `(web-read "` origin `/browser/form" :viewport [800 600])`))))

      # Containment: private targets are refused natively by navigation, redirect,
      # subresource, fetch, XHR and WebSocket; non-http(s) URLs and downloads go nowhere.
      (each url ["http://10.255.255.1/" "http://169.254.169.254/latest/meta-data/" "http://192.168.1.1/"
                 "http://[fd00::1]/" "https://10.0.0.1/" (string origin "/browser/to-private")]
        (def started (os/clock))
        (def error (refusal (string `(web-read "` url `" :render true)`)))
        (assert (string/find "refused: the address is not on the public internet" error) (string url ": " error))
        (assert (< (- (os/clock) started) 10) (string url " is refused promptly")))
      # The text is the crawl's, read once every probe has settled (no fixed wait); the
      # refusals are recorded as each connection is tried, at load.
      (def probe (cell (string `(def c (web-crawl "` origin `/browser/probe" :render true :max-pages 1
                                  :actions {"/browser/probe" [[:Evaluate "new Promise(r => { const t = setInterval(() => { if (!document.body.innerText.includes('pending')) { clearInterval(t); r(true); } }, 50); })"]]}))
                                (def p (web-read "` origin `/browser/probe" :render true))
                                [((first (c :pages)) :text) (sort (p :refused))]`)))
      (assert (= "fetch blocked\n\nws blocked\n\nimg blocked\n\nxhr blocked\n\nlocal ok" (probe 0)) (probe 0))
      (assert (deep= @["10.255.255.1:80" "169.254.169.254:80" "192.168.1.1:80" "[fd00::1]:80"] (probe 1)) (string/format "%j" probe))
      (assert (string/find "only http and https" (refusal `(web-read "file:///etc/passwd" :render true)`)))
      (assert (string/find "only http and https" (refusal `(web-read "chrome://version" :render true)`)))
      (def local (cell (string `(def p (web-read "` origin `/browser/to-file" :render true :wait 0.5)) [(p :final-url) (p :title)]`)))
      (assert (deep= [(string origin "/browser/to-file") "Local"] local) (string/format "a page cannot open file:// %j" local))
      (def dialog (text-cell (string `((web-read "` origin `/browser/dialog" :render true) :text)`)))
      (assert (= "after" dialog) "dialogs are dismissed")
      (eval-cell web (string `(web-read "` origin `/browser/download" :render true)`))
      (assert (deep= @["shots"] (os/dir root)) "a download writes nothing")

      # Cleanup: the browser ends with its cell, also when the cell fails or times out.
      (assert (settled-clean?) (string/format "browser left behind: %j %j" (profiles) (browser-processes)))
      (refusal (string `(web-crawl "` origin `/browser/form" :render true :actions {"/browser/form" [[:Evaluate "undefined.x"]]}) (error "after")`))
      (assert (settled-clean?) "a failing cell ends its browser")
      (def slow (eval-cell web (string `(web-crawl "` origin `/browser/form" :render true :actions {"/browser/form" [[:Wait 20000]]})`) 3))
      (assert (string/find "time limit" (slow :error)) (slow :error))
      (assert (settled-clean?) (string/format "a timed-out cell ends its browser: %j %j" (profiles) (browser-processes)))
      (assert (string/find "no browser is open" (refusal `(cap/call "browse" "{\"cmd\":\"page\"}")`)) "a browser does not outlive its cell")

      # Limits: steps per call.
      (assert (string/find "at most 100 steps at once"
                           (refusal (string `(web-crawl "` origin `/browser/form" :render true :actions {"/browser/form" (seq [_ :range [0 101]] [:Wait 0])})`))))

      # The trust gate and the :web grant, natively.
      (put web :untrusted true)
      (assert (string/find "refused for an untrusted turn: browse" (refusal (string `(web-read "` origin `/browser/form" :render true)`))))
      (assert (string/find "refused for an untrusted turn" (refusal (string `(web-automate "` origin `/browser/form" "x")`))))
      (put web :untrusted false)
      (close-eval-session web)
      (def offline (open-eval-session :timeout 10 :limits {:root root :access :shell}))
      (assert (string/find "may not use the web" ((eval-cell offline (string `(web-read "` origin `/browser/form" :render true)`)) :error)))
      (assert (string/find "may not use the web" ((eval-cell offline `(cap/call "browse" "{\"cmd\":\"open\"}")`) :error)))
      (close-eval-session offline)
      (def reader (open-eval-session :timeout 20 :limits {:web true :root root :access :read}))
      (assert (string/find "may not write files" ((eval-cell reader (string `(web-read "` origin `/browser/form" :save "x.png")`)) :error)))
      (close-eval-session reader)

      # Hosts started with other settings: loopback refused with the switch off (also by
      # name: the proxy resolves it), and the memory bound.
      (def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
      (def script (string root "/host.janet"))
      (spit script `(do (def s (open-eval-session :timeout 30 :limits {:web true}))
(def r (eval-cell s (string "(web-read \"" (os/getenv "TARGET") "\" :render true :wait 2)")))
(close-eval-session s)
(unless (string/find (os/getenv "EXPECT") (string (r :error))) (eprint "unexpected: " (r :value) (r :error)) (os/exit 1)))`)
      (each [target expect extra] [[(string origin "/browser/form") "not on the public internet (127.0.0.1:" {}]
                                   [(string "http://localhost:" port "/browser/form") "not on the public internet (localhost:" {}]
                                   [(string origin "/browser/form") "exceeded its memory limit (20 MiB)" {"PRIME_WEB_ALLOW_LOOPBACK" "yes" "PRIME_BROWSER_MEMORY_MB" "20"}]]
        (def env (merge @{"PATH" (os/getenv "PATH") "TARGET" target "EXPECT" expect} extra))
        (each name ["TMPDIR" "PRIME_BROWSER" "CHROME_PATH" "LANG" "FONTCONFIG_FILE"] (when (os/getenv name) (put env name (os/getenv name))))
        (assert (= 0 (os/execute [(os/getenv "PRIME_ODIN") ;modules script] :e env)) expect))
      (assert (settled-clean?) "the other hosts' browsers are gone")
      # A host that dies leaves no browser: its jail sees the lifeline close, kills the
      # browser's namespace and removes the profile.
      (def doomed-script (string root "/doomed.janet"))
      (spit doomed-script `(do (def s (open-eval-session :timeout 60 :limits {:web true}))
(eval-cell s (string "(web-crawl \"" (os/getenv "TARGET") "\" :render true :actions {\"/browser/form\" [[:Wait 30000]]})")))`)
      (def doomed (os/spawn [(os/getenv "PRIME_ODIN") ;modules doomed-script] :e
                            @{"PATH" (os/getenv "PATH") "TARGET" (string origin "/browser/form") "PRIME_WEB_ALLOW_LOOPBACK" "yes"
                              "TMPDIR" tmp}))
      (var running false)
      (for _ 0 200 (unless running (set running (not (empty? (browser-processes)))) (unless running (os/sleep 0.05))))
      (assert running "the doomed host's browser started")
      (os/sleep 1)
      (os/proc-kill doomed true :kill)
      (assert (settled-clean?) (string/format "a dead host's browser is gone: %j %j" (profiles) (browser-processes)))
      (print "Browser fixtures passed"))))
