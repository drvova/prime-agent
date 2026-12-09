# `web-read :save` and `web-automate` (pa-core's web_crawl/capture.rs,
# browser.rs and kernel/scheme/host_api/web.scm's refusals): a capture runs
# the browser it finds with the session's environment and copies what the
# browser saved to the path under the session's directory; the options it
# cannot honour are refused before anything starts; a write is asked of the
# call policy; and a missing browser is refused with pa-core's words. The
# browser here is a program standing in for Chrome that saves what it was
# asked to load, so no network or real browser is involved.

(use ./harness)
(import ../src/web :as web)
(import ../src/web_capture :as capture)
(import ../src/dsl :as dsl)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-web-capture-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def bin (string tmp "/bin"))
(os/mkdir bin)
(def work (string tmp "/work"))
(os/mkdir work)
(def args-file (string tmp "/args"))
(spit (string bin "/chromium")
      (string "#!/bin/sh\nprintf '%s\\n' \"$@\" > " args-file "\n"
              "for a in \"$@\"; do case \"$a\" in --screenshot=*) out=\"${a#--screenshot=}\";; "
              "--print-to-pdf=*) out=\"${a#--print-to-pdf=}\";; esac; url=\"$a\"; done\n"
              "printf 'saved %s' \"$url\" > \"$out\"\n"))
(os/chmod (string bin "/chromium") 8r755)

(def asked @[])
(defn- context [env &opt policy]
  {:scope (types/make-scope :cwd work :env env) :kernel @{}
   :policy (or policy (fn [call] (array/push asked (call :tool)) true))})
(def with-browser (context {"PATH" bin}))

(deftest a-capture-saves-what-the-browser-saved-under-the-sessions-directory
  (def got ((dsl/bind-tool web/web-read with-browser) "https://example.test/a" :save "shots/a.png"
            :viewport [320 200] :wait 2))
  (is= {:url "https://example.test/a" :final-url "https://example.test/a" :path (string work "/shots/a.png")
        :bytes (length "saved https://example.test/a")}
       got)
  (is= "saved https://example.test/a" (string (slurp (string work "/shots/a.png"))))
  (is= @["web-read" "web-read save"] asked)
  # The browser ran headless on a profile of its own, which is gone.
  (def argv (string/split "\n" (string/trimr (slurp args-file))))
  (def profile (string/slice (find |(string/has-prefix? "--user-data-dir=" $) argv) (length "--user-data-dir=")))
  (is= nil (os/stat profile))
  (is= @["--headless=new" "--hide-scrollbars" "--window-size=320,200" "--virtual-time-budget=2000"
         (string "--screenshot=" profile "/capture.png") "https://example.test/a"]
       (filter |(index-of $ ["--headless=new" "--hide-scrollbars" "--window-size=320,200"
                              "--virtual-time-budget=2000" (string "--screenshot=" profile "/capture.png")
                              "https://example.test/a"])
               argv)))

(deftest the-options-a-capture-cannot-take-are-refused-before-it-starts
  (def read (dsl/bind-tool web/web-read with-browser))
  (def url "https://example.test/")
  (is= @["web-read: :max-chars does not apply with :save"
         "web-read: :format is \"png\" or \"pdf\""
         "web-read: :full-page does not apply to :format \"pdf\""
         "web-read: :landscape does not apply to :format \"png\""
         "web-read: :marks needs the browser's DevTools protocol, which this build of Prime Agent does not drive; capture the viewport (:viewport [width height]) instead"
         "web-read: :viewport sides must be 1 to 8192 pixels"
         "web-read: :viewport applies with :save only"
         "web-read: :format \"pdf\" applies with :save only"]
       (map |(get (protect ($)) 1)
            [|(read url :save "a.png" :max-chars 10)
             |(read url :save "a.png" :format "text")
             |(read url :save "a.pdf" :format "pdf" :full-page true)
             |(read url :save "a.png" :landscape true)
             |(read url :save "a.png" :marks true)
             |(read url :save "a.png" :viewport [0 100])
             |(read url :viewport [100 100])
             |(read url :format "pdf")]))
  (is= @["shots"] (os/dir work)))

(deftest a-capture-the-call-policy-refuses-writes-nothing
  (def refusing (context {"PATH" bin} |(if (= ($ :tool) "web-read save") (string "refused for a read-only worker: " ($ :call)) true)))
  (is= [false "refused for a read-only worker: (web-read \"https://example.test/\" :save \"b.png\")"]
       (protect ((dsl/bind-tool web/web-read refusing) "https://example.test/" :save "b.png")))
  (is= nil (os/stat (string work "/b.png"))))

(deftest without-a-browser-a-capture-and-an-automation-say-how-to-get-one
  (def none (context {"PATH" bin "CHROME_PATH" (string tmp "/no-such-browser")}))
  (is= [[false capture/no-browser] [false capture/no-browser]]
       [(protect ((dsl/bind-tool web/web-read none) "https://example.test/" :save "c.png"))
        (protect ((dsl/bind-tool web/web-automate none) "https://example.test/" "find the price"))]))

(defn- remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each n (os/dir p) (remove-tree (string p "/" n))))
  (os/rm p))
(remove-tree tmp)
(report)
