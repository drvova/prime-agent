# A SOCKS5 relay on loopback that asks for nothing and goes on through an
# upstream SOCKS5 proxy with its user and password (RFC 1929). Chrome has
# no SOCKS proxy authentication, so a rendered crawl gives the browser
# this relay for a `socks5://user:pass@` proxy, and the relay answers the
# proxy's challenge. Each connection asks for one CONNECT tunnel (RFC 1928;
# BIND and UDP ASSOCIATE are refused); the destination is passed upstream
# as Chrome names it, so the upstream resolves names as socks5h does.

(import ./http :as http)
(import ./natives :as natives)

(def- max-connections "Tunnels one relay holds open at once; past it a new one is refused." 256)

(defn- read-exactly [stream n]
  (def buf @"")
  (while (< (length buf) n)
    (unless (ev/read stream (- n (length buf)) buf) (error "the client closed the connection")))
  buf)

(defn- destination
  "The CONNECT request's host and port read from `c` (after its greeting); nil for a command other than CONNECT."
  [c]
  (def [_ command _ kind] (read-exactly c 4))
  (def host
    (case kind
      1 (string/join (map string (read-exactly c 4)) ".")
      3 (string (read-exactly c ((read-exactly c 1) 0)))
      4 (let [b (read-exactly c 16)]
          (string/join (seq [i :range [0 16 2]] (string/format "%x" (+ (* 256 (b i)) (b (inc i))))) ":"))
      (error "an unknown address type")))
  (def [hi lo] (read-exactly c 2))
  (when (= command 1) [host (+ (* 256 hi) lo)]))

(defn start
  ```Start a relay for the upstream proxy `upstream` (a socks5:// or
  socks5h:// URL with its user and password). Returns {:url :close}: the
  relay's socks5:// URL on loopback, and a function that stops it and
  every tunnel it holds. `log` (message fields) hears a tunnel that could
  not be opened.```
  [upstream log]
  (def pu (http/parse-proxy upstream))
  (def listener (net/listen "127.0.0.1" "0"))
  (def open @{})
  (defn close-all []
    (try (:close listener) ([_] nil))
    (each s (keys open) (try (:close s) ([_] nil)))
    (table/clear open))
  (defn tunnel [c]
    (put open c true)
    (defer (do (put open c nil) (try (:close c) ([_] nil)))
      (def [_ n] (read-exactly c 2))
      (read-exactly c n)
      (ev/write c (string/from-bytes 5 0))
      (if-let [[host port] (destination c)]
        (match (protect (let [up (natives/connect (pu :host) (string (pu :port)))]
                          (put open up true)
                          (try (do (http/socks5-connect up pu host port) up)
                            ([err f] (put open up nil) (:close up) (propagate err f)))))
          [true up]
          (defer (do (put open up nil) (try (:close up) ([_] nil)))
            (ev/write c (string/from-bytes 5 0 0 1 0 0 0 0 0 0))
            (ev/go (fn [] (try (while (def chunk (ev/read c 65536)) (ev/write up chunk)) ([_] nil))
                     (try (:close up) ([_] nil)))
                   nil (ev/chan 1))
            (try (while (def chunk (ev/read up 65536)) (ev/write c chunk)) ([_] nil)))
          [false err]
          (do (log "web: the SOCKS relay could not open a tunnel" {:host host :port port :error (string err)})
            # General failure.
            (ev/write c (string/from-bytes 5 1 0 1 0 0 0 0 0 0))))
        # Command not supported.
        (ev/write c (string/from-bytes 5 7 0 1 0 0 0 0 0 0)))))
  (ev/go (fn []
           (while (def c (try (net/accept listener) ([_] nil)))
             (if (>= (length open) max-connections)
               (:close c)
               # Each tunnel's end goes to a channel of its own, never to
               # the caller's supervisor.
               (ev/go (fn [] (try (tunnel c) ([_] nil))) nil (ev/chan 1)))))
         nil (ev/chan 1))
  {:url (string "socks5://127.0.0.1:" (in (net/localname listener) 1)) :close close-all})
