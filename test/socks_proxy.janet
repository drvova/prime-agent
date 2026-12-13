# A SOCKS5 proxy on loopback for the web tools' tests: it asks for a user
# and password (RFC 1929), records each tunnel asked for as [user password
# host port], and connects it to that port on loopback whatever the host
# names (so a test can crawl a made-up host Chrome sends no loopback
# bypass for). Not a test file of its own.

(defn serve
  "Start the proxy; {:port :heard :close}."
  []
  (def heard @[])
  (def listener (net/listen "127.0.0.1" "0"))
  (ev/go (fn []
           (try
             (net/accept-loop listener
               (fn [c]
                 (defn take-n [n] (def b @"") (while (< (length b) n) (unless (ev/read c (- n (length b)) b) (error "closed"))) b)
                 (def methods (take-n ((take-n 2) 1)))
                 (ev/write c (string/from-bytes 5 (if (index-of 2 methods) 2 0xff)))
                 (def user (string (take-n ((take-n 2) 1))))
                 (def password (string (take-n ((take-n 1) 0))))
                 (ev/write c (string/from-bytes 1 0))
                 (def head (take-n 5))
                 (def host (string (take-n (head 4))))
                 (def pb (take-n 2))
                 (def port (+ (* 256 (pb 0)) (pb 1)))
                 (array/push heard [user password host port])
                 (def up (net/connect "127.0.0.1" (string port) :stream))
                 (ev/write c (string/from-bytes 5 0 0 1 127 0 0 1 0 0))
                 (ev/go (fn [] (try (while (def b (ev/read c 4096)) (ev/write up b)) ([_] nil)) (try (ev/close up) ([_] nil))))
                 (try (while (def b (ev/read up 4096)) (ev/write c b)) ([_] nil))
                 (ev/close c)))
             ([_] nil))))
  {:port (in (net/localname listener) 1) :heard heard :close (fn [] (:close listener))})
