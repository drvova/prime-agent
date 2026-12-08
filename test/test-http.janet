(use ./harness)
(import ../src/std/http :as http)
(import ../src/std/sse :as sse)

(deftest parse-url
  (is= {:scheme "https" :host "api.x.com" :port 443 :target "/v1/m?a=1"}
       (http/parse-url "https://api.x.com/v1/m?a=1#frag"))
  (is= {:scheme "http" :host "::1" :port 8080 :target "/"} (http/parse-url "http://[::1]:8080"))
  (throws (http/parse-url "ftp://x") "invalid URL"))

(deftest proxy-selection-reads-the-scope-env-only
  (def env {"HTTPS_PROXY" "http://p:3128" "NO_PROXY" "internal.corp,.svc"})
  (is= "http://p:3128" (http/proxy-for env (http/parse-url "https://api.x.com/")))
  (is (nil? (http/proxy-for env (http/parse-url "https://a.internal.corp/"))))
  (is (nil? (http/proxy-for env (http/parse-url "https://x.svc/"))))
  (is (nil? (http/proxy-for env (http/parse-url "http://127.0.0.1:1/")))))

(defn port-of [server] (in (net/localname server) 1))

(deftest round-trip-against-local-server
  (def server
    (http/serve "127.0.0.1" 0
      (fn [req]
        {:status 201 :headers {"X-Echo" (req :method)}
         :body (string (req :target) "|" (req :body))})))
  (defer (:close server)
    (def res (http/request "POST" (string "http://127.0.0.1:" (port-of server) "/a?b=1")
                           {:body "payload" :timeout 5}))
    (is= 201 (res :status))
    (is= "POST" (get-in res [:headers "x-echo"]))
    (is= "/a?b=1|payload" (res :body))))

(deftest server-refuses-oversized-bodies
  (def server (http/serve "127.0.0.1" 0 (fn [_] {:body "ok"}) 4))
  (defer (:close server)
    (is= 413 ((http/request "POST" (string "http://127.0.0.1:" (port-of server) "/")
                            {:body "too long" :timeout 5}) :status))))

(deftest chunked-sse-stream
  # A raw server that streams a chunked SSE body in pieces.
  (def server (net/listen "127.0.0.1" "0"))
  (ev/go (fn []
           (def s (net/accept server))
           (ev/read s 4096)
           (ev/write s "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
           (each piece ["data: he" "llo\n\nda" "ta: [DONE]\n\n"]
             (ev/write s (string/format "%x\r\n%s\r\n" (length piece) piece))
             (ev/sleep 0.01))
           (ev/write s "0\r\n\r\n")
           (ev/close s)))
  (defer (:close server)
    (def res (http/open "GET" (string "http://127.0.0.1:" (port-of server) "/s")))
    (def next-event (sse/events (res :next-chunk)))
    (is= {:event "message" :data "hello"} (next-event))
    (is= {:event "message" :data "[DONE]"} (next-event))
    (is (nil? (next-event)))
    ((res :close))))

(deftest close-delimited-body
  (def server (net/listen "127.0.0.1" "0"))
  (ev/go (fn []
           (def s (net/accept server))
           (ev/read s 4096)
           (ev/write s "HTTP/1.0 200 OK\r\n\r\nall of it")
           (ev/close s)))
  (defer (:close server)
    (is= "all of it" ((http/request "GET" (string "http://127.0.0.1:" (port-of server) "/")) :body))))

(deftest timeout-cancels-a-hanging-request
  (def server (net/listen "127.0.0.1" "0"))
  (ev/go (fn [] (def s (net/accept server)) (ev/sleep 5) (ev/close s)))
  (defer (:close server)
    (throws (http/request "GET" (string "http://127.0.0.1:" (port-of server) "/") {:timeout 0.2})
            "deadline")))

# Live TLS through the environment's proxy; skipped (with the reason) offline.
(def live (os/getenv "PRIME_AGENT_LIVE_TLS"))
(if live
  (deftest live-https
    (def env (os/environ))
    (def url "https://example.com/")
    (def res (http/request "GET" url {:proxy (http/proxy-for env (http/parse-url url)) :timeout 20}))
    (is= 200 (res :status))
    (is (string/find "Example Domain" (res :body))))
  (print "  skip live-https (set PRIME_AGENT_LIVE_TLS=1 to run against the network)"))

(deftest tls-verification-refuses-a-wrong-host
  (unless live (break))
  (def env (os/environ))
  # Connect to example.com's address but verify against another name.
  (def url "https://example.com/")
  (def proxy (http/proxy-for env (http/parse-url url)))
  (when proxy (break)) # A MITM proxy re-signs for the requested name; nothing to check.
  (throws (http/request "GET" "https://wrong.host.badssl.com/" {:timeout 20}) "verify"))

(report)
