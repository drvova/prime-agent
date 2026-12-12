# A program standing in for Chrome in the web tools' tests: it prints a
# DevTools endpoint as Chrome does, serves the protocol over a loopback
# websocket (./ws_server) with canned answers, and writes its command line
# and every command it was sent, one JSON line each, to $FAKE_BROWSER_LOG.
# It runs until it is killed. Not a test file of its own.

(import ./ws_server :as wss)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/std/png :as png)

(def log-path (os/getenv "FAKE_BROWSER_LOG"))
(defn log [v] (with [f (file/open log-path :a)] (file/write f (string (json/encode v) "\n"))))
(log {:argv (slice (dyn :args) 1)})

(var loaded "about:blank")
(var contexts 0)

(defn answer [msg send-event]
  (def p (or (msg :params) {}))
  (case (msg :method)
    "Target.createBrowserContext" {:browserContextId (string "C" (++ contexts))}
    "Target.createTarget" {:targetId "T1"}
    "Target.attachToTarget" {:sessionId "S1"}
    "Page.navigate" (do (set loaded (p :url))
                      (ev/go (fn [] (send-event {:method "Page.loadEventFired" :sessionId "S1" :params {:timestamp 1}})))
                      # A page whose network never goes idle names its loader, so a
                      # quiet load has one to wait for.
                      (if (os/getenv "FAKE_BROWSER_NEVER_IDLE") {:frameId "F1" :loaderId "L1"} {:frameId "F1"}))
    "Page.getLayoutMetrics" {:cssContentSize {:width 800 :height 2400}}
    "Page.captureScreenshot" {:data (http/base64 (png/encode 160 90 (buffer/new-filled (* 160 90 4) 255)))}
    "Page.printToPDF" {:data (http/base64 "%PDF bytes")}
    "Network.getCookies" {:cookies [{:name "sid" :value "s1" :domain "example.test" :path "/" :expires -1
                                     :secure false :httpOnly true :sameSite "Lax"}]}
    "Runtime.evaluate"
    (let [e (p :expression)]
      {:result {:type "object"
                :value (cond
                         (= e "document.title") "Fake page"
                         (= e "location.href") loaded
                         (= e "document.documentElement.outerHTML")
                         # A page under /rotate/ links the next one, for a crawl of two.
                         (string "<title>Rendered</title><p>" loaded "</p>"
                                 (if (string/find "/rotate/1" loaded) "<a href=\"/rotate/2\">two</a>" ""))
                         (string/has-prefix? "((fullPage, limit)" e)
                         [{:tag "a" :role :null :name "Next" :href "https://example.test/next" :selector "#next"
                           :left 10 :top 20 :width 30 :height 10}
                          {:tag "input" :role "text" :name "Search" :href :null :selector "form > input:nth-of-type(1)"
                           :left 100.4 :top 50 :width 41 :height 21}]
                         true)}})
    {}))

(def server
  (wss/serve
    (fn [peer _]
      (def send |((peer :send) (json/encode $)))
      (while (def frame ((peer :recv)))
        (when (= 1 (frame :opcode))
          (def msg (json/decode (frame :data)))
          (log {:method (msg :method) :params (or (msg :params) {}) :session (get msg :sessionId :null)})
          (send (merge {:id (msg :id) :result (answer msg send)} (if (msg :sessionId) {:sessionId (msg :sessionId)} {}))))))))

(eprint "noise before the endpoint")
(eprint "DevTools listening on ws://127.0.0.1:" (wss/port-of server) "/devtools/browser/fake")
(eflush)
(ev/sleep 1e9)
