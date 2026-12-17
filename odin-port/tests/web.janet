# Web reading from eval sessions: public addresses only, readable text in Janet.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))

# Readable text and search results are plain Janet, checked without the network.
(assert (deep= {:title "T" :text "# Head\n\nOne two & three\n\n- a (http://x/y)" :links @[{:text "a" :url "http://x/y"}]}
           (html->text "<title>T</title><h1>Head</h1><p>One  <b>two</b> &amp; three<ul><li><a href='http://x/y'>a</a></ul>")))
(assert (= "http://h.com/a/c" (resolve-url "http://h.com/a/b?q" "c")))
(assert (= "http://h.com/c" (resolve-url "http://h.com/a/b" "/c")))
(assert (= "https://o.org/x" (resolve-url "http://h.com/a" "https://o.org/x")))
(assert (= "a%20b%26c" (url-encode "a b&c")))
(assert (deep= @[{:title "Janet language" :url "https://janet-lang.org/" :snippet "A functional language"}]
               (duckduckgo-results
                 `<div><a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fjanet%2Dlang.org%2F&amp;rut=1">Janet <b>language</b></a>
                  <a class="result__snippet" href="x">A functional <b>language</b></a></div>`)))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")

  (def web (open-eval-session :timeout 10 :limits {:web true}))
  (defn cell [code] (eval-cell web code))
  (def page (cell (string `(def p (web-read "` origin `/page")) [(p :title) (p :text) (p :links) (p :status) (p :truncated)]`)))
  (assert (= (string `("Fixture & page" "# Title\n\nBody text.\n\nNext page (/next)" @[{:text "Next page" :url "` origin `/next"}] 200 false)`)
             (page :value)) (page :error))
  (assert (= "\"[application/octet-stream content, 3 bytes, not shown]\""
             ((cell (string `(string/format "%j" ((web-read "` origin `/binary") :text))`)) :value)))
  (each url ["http://10.255.255.1/" "http://169.254.169.254/latest/meta-data" "http://[::ffff:10.0.0.1]/"
             "http://[::127.0.0.1]/" "http://[::ffff:0:127.0.0.1]/" "http://[2002:a00:1::1]/"
             "http://[fec0::1]/"
             "http://192.168.1.1/" "http://0.0.0.0/" (string origin "/to-private")]
    (def started (os/clock))
    (def reply (cell (string `(web-read "` url `")`)))
    (assert (string/find "not on the public internet" (reply :error)) (string url ": " (reply :error)))
    (assert (< (- (os/clock) started) 3) (string url " is refused before connecting")))
  (assert (string/find "only http and https" ((cell `(web-read "file:///etc/passwd")`) :error)))
  (close-eval-session web)

  (def offline (open-eval-session :timeout 5 :limits {:root "." :access :shell}))
  (assert (string/find "may not use the web" ((eval-cell offline (string `(web-read "` origin `/page")`)) :error)))
  (close-eval-session offline)
  (print "Web fixtures passed"))
