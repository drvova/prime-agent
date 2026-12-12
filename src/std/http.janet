# HTTP/1.1 for Prime Agent: a client (plain, TLS through the tls shim, and
# HTTPS through an HTTP CONNECT proxy) and a minimal server for loopback
# webhooks. Bodies may be fixed-length, chunked, or close-delimited.
#
# A connection is a struct of three functions, so plain sockets, TLS streams
# and test doubles are interchangeable:
#   {:read (fn [n buf] ...) :write (fn [bytes] ...) :close (fn [] ...)}

(import ./natives :as natives)

(def- tls-module
  (delay
    (def path (string (natives/native-dir) "/tls.so"))
    (try (native path)
      ([err] (errorf "http: TLS shim not available at %s (%s); build it with `make janet-native`"
                     path err)))))

(defn- tls-fn [name] (get-in (tls-module) [(symbol name) :value]))

# ------------------------------------------------------------------
# URLs

(def- url-grammar
  (peg/compile
    ~{:scheme (* (capture (+ "https" "http")) "://")
      :host (+ (* "[" (capture (some (if-not "]" 1))) "]")
               (capture (some (if-not (set ":/?#") 1))))
      :port (? (* ":" (/ (capture (some (range "09"))) ,scan-number)))
      :target (+ (capture (* (set "/?") (any (if-not "#" 1)))) (constant "/"))
      :main (* :scheme :host (+ (* ":" (/ (capture (some (range "09"))) ,scan-number)) (constant nil))
               :target (? (* "#" (any 1))) -1)}))

(defn parse-url
  "Split an http(s) URL into {:scheme :host :port :target}."
  [url]
  (def m (peg/match url-grammar url))
  (unless m (errorf "http: invalid URL %v" url))
  (def [scheme host port target] m)
  (def target (if (string/has-prefix? "?" target) (string "/" target) target))
  {:scheme scheme :host host
   :port (or port (if (= scheme "https") 443 80))
   :target target})

# ------------------------------------------------------------------
# Connections

(defn stream-conn
  "A connection over a raw Janet stream."
  [stream]
  {:read (fn [n buf] (ev/read stream n buf))
   :write (fn [bytes] (ev/write stream bytes))
   :close (fn [] (ev/close stream))})

(defn tls-conn
  "A TLS connection over a connected stream."
  [stream host verify]
  (def t ((tls-fn "wrap") stream host verify))
  (def rd (tls-fn "read"))
  (def wr (tls-fn "write"))
  (def cl (tls-fn "close"))
  {:read (fn [n buf] (rd t n buf))
   :write (fn [bytes] (wr t bytes))
   :close (fn [] (cl t))})

# ------------------------------------------------------------------
# Buffered reading

(defn reader
  "Wrap a connection in a buffered reader."
  [conn]
  @{:conn conn :buf @"" :eof false})

(defn- fill [r]
  (if (r :eof)
    false
    (let [before (length (r :buf))
          res ((get-in r [:conn :read]) 16384 (r :buf))]
      (if (or (nil? res) (= before (length (r :buf))))
        (do (put r :eof true) false)
        true))))

(defn- take-bytes [r n]
  (def buf (r :buf))
  (def out (string/slice buf 0 n))
  (put r :buf (buffer/slice buf n))
  out)

(defn read-line
  "Read one CRLF- or LF-terminated line without its terminator; nil at EOF."
  [r &opt limit]
  (default limit 65536)
  (var res nil)
  (var done false)
  (while (not done)
    (if-let [i (string/find "\n" (r :buf))]
      (do
        (def line (take-bytes r (inc i)))
        (set res (string/trimr line "\r\n"))
        (set done true))
      (do
        (when (> (length (r :buf)) limit) (error "http: line too long"))
        (unless (fill r)
          (unless (empty? (r :buf)) (set res (take-bytes r (length (r :buf)))))
          (set done true)))))
  res)

(defn read-exact
  "Read exactly n bytes, raising if the stream ends first."
  [r n]
  (while (< (length (r :buf)) n)
    (unless (fill r) (error "http: connection closed mid-body")))
  (take-bytes r n))

(defn read-some
  "Read whatever is buffered or arrives next; nil at EOF."
  [r]
  (when (empty? (r :buf)) (fill r))
  (if (empty? (r :buf)) nil (take-bytes r (length (r :buf)))))

# ------------------------------------------------------------------
# Messages

(defn- parse-headers [r]
  (def headers @{})
  (var line (read-line r))
  (while (and line (not= line ""))
    (def i (string/find ":" line))
    (unless i (errorf "http: malformed header %v" line))
    (def k (string/ascii-lower (string/trim (string/slice line 0 i))))
    (def v (string/trim (string/slice line (inc i))))
    (put headers k (if-let [old (headers k)] (string old ", " v) v))
    (when (> (length headers) 200) (error "http: too many headers"))
    (set line (read-line r)))
  (table/to-struct headers))

(defn body-reader
  ```Return a function yielding successive body chunks (strings), then nil.
  `mode` is {:length n}, {:chunked true} or {:until-close true}.```
  [r mode]
  (cond
    (mode :chunked)
    (do
      (var done false)
      (fn []
        (if done nil
          (let [size-line (read-line r)]
            (unless size-line (error "http: connection closed in chunked body"))
            (def size (scan-number (first (string/split ";" (string/trim size-line))) 16))
            (unless size (errorf "http: bad chunk size %v" size-line))
            (if (zero? size)
              (do
                # Trailers, then the blank line.
                (var l (read-line r))
                (while (and l (not= l "")) (set l (read-line r)))
                (set done true)
                nil)
              (let [chunk (read-exact r size)]
                (read-line r)
                chunk))))))
    (mode :length)
    (do
      (var left (mode :length))
      (fn []
        (if (<= left 0) nil
          (do
            (when (empty? (r :buf))
              (unless (fill r) (error "http: connection closed mid-body")))
            (def n (min left (length (r :buf))))
            (-= left n)
            (take-bytes r n)))))
    (fn [] (read-some r))))

(defn- body-mode [headers status method]
  (def te (get headers "transfer-encoding"))
  (def cl (get headers "content-length"))
  (cond
    (or (= method "HEAD") (= status 204) (= status 304) (and status (< status 200))) {:length 0}
    (and te (string/find "chunked" (string/ascii-lower te))) {:chunked true}
    cl (let [n (scan-number cl)]
         (unless (and n (int? n) (>= n 0)) (errorf "http: bad content-length %v" cl))
         {:length n})
    status {:until-close true}
    {:length 0}))

(defn read-all
  "Drain a chunk function into one string."
  [next-chunk &opt limit]
  (default limit (* 256 1024 1024))
  (def buf @"")
  (var c (next-chunk))
  (while c
    (buffer/push buf c)
    (when (> (length buf) limit) (error "http: body too large"))
    (set c (next-chunk)))
  (string buf))

(defn- write-headers [buf headers]
  (eachp [k v] headers
    (when (or (string/find "\r" (string v)) (string/find "\n" (string v))
              (string/find "\n" (string k)))
      (errorf "http: header %v contains a line break" k))
    (buffer/push buf (string k) ": " (string v) "\r\n")))

(defn- request-bytes [method target host headers body]
  (def buf @"")
  (buffer/push buf method " " target " HTTP/1.1\r\n")
  (def hs (merge {"Host" host "User-Agent" "prime-agent" "Accept-Encoding" "identity"
                  "Connection" "close"}
                 (if body {"Content-Length" (length body)} {})
                 (or headers {})))
  (write-headers buf hs)
  (buffer/push buf "\r\n")
  (when body (buffer/push buf body))
  buf)

(defn- read-status [r]
  (def line (read-line r))
  (unless line (error "http: connection closed before a response"))
  (def m (peg/match ~(* "HTTP/1." (set "01") " " (/ (capture (3 (range "09"))) ,scan-number)
                        (? (* " " (capture (any 1)))))
                    line))
  (unless m (errorf "http: malformed status line %v" line))
  m)

# ------------------------------------------------------------------
# Client

(defn proxy-for
  ```The proxy URL a scope's environment names for `url`, or nil. Reads
  HTTPS_PROXY/HTTP_PROXY (either case) and honors NO_PROXY host suffixes.```
  [env u]
  (def env (or env {}))
  (defn ev [k] (or (get env k) (get env (string/ascii-lower k))))
  (def no-proxy (or (ev "NO_PROXY") ""))
  (def host (u :host))
  (def bypass
    (some (fn [entry]
            (def e (string/trim entry))
            (and (not= e "")
                 (or (= e "*") (= e host) (string/has-suffix? (string "." (string/triml e ".")) host)
                     (= (string/triml e ".") host))))
          (string/split "," no-proxy)))
  (unless (or bypass (= host "127.0.0.1") (= host "localhost") (= host "::1"))
    (def p (if (= (u :scheme) "https") (ev "HTTPS_PROXY") (ev "HTTP_PROXY")))
    (when (and p (not= p "")) p)))

(defn base64
  "Standard base64 (RFC 4648) with padding."
  [s]
  (def alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
  (def out @"")
  (var i 0)
  (def n (length s))
  (while (< i n)
    (def b0 (s i))
    (def b1 (if (< (+ i 1) n) (s (+ i 1)) 0))
    (def b2 (if (< (+ i 2) n) (s (+ i 2)) 0))
    (def v (bor (blshift b0 16) (blshift b1 8) b2))
    (buffer/push-byte out (alphabet (band (brshift v 18) 63)) (alphabet (band (brshift v 12) 63)))
    (buffer/push-byte out (if (< (+ i 1) n) (alphabet (band (brshift v 6) 63)) 61))
    (buffer/push-byte out (if (< (+ i 2) n) (alphabet (band v 63)) 61))
    (+= i 3))
  (string out))

(defn base64-decode
  "The bytes of standard base64 (RFC 4648) text; padding and line breaks are skipped, any other stray character raises."
  [text]
  (def out @"")
  (var acc 0)
  (var bits 0)
  (each c text
    (def v (cond (<= 65 c 90) (- c 65) (<= 97 c 122) (- c 71) (<= 48 c 57) (+ c 4)
                 (= c 43) 62 (= c 47) 63 (index-of c [61 10 13]) nil
                 (errorf "base64: %v is not a base64 character" (string/from-bytes c))))
    (when v
      (set acc (bor (blshift (band acc 0xffff) 6) v))
      (+= bits 6)
      (when (>= bits 8)
        (-= bits 8)
        (buffer/push-byte out (band (brushift acc bits) 0xff)))))
  out)

(def- proxy-grammar
  (peg/compile
    ~{:userinfo (? (* (<- (any (if-not (set ":@/") 1))) (? (* ":" (<- (any (if-not (set "@/") 1))))) "@"))
      :main (* (<- (+ "socks5h" "socks5" "https" "http")) "://" (group :userinfo)
               (<- (some (if-not (set ":/") 1))) (? (* ":" (/ (<- (some (range "09"))) ,scan-number))) (? "/") -1)}))

(defn parse-proxy
  ```A proxy URL (http, https, socks5 or socks5h, with an optional
  user:password@) as {:scheme :host :port :user :password}; raises naming
  it when it is none of those.```
  [proxy]
  (def m (peg/match proxy-grammar proxy))
  (unless m (errorf "http: invalid proxy URL %v" proxy))
  (def [scheme [user password] host port] m)
  {:scheme scheme :host host :user user :password password
   :port (or port (case scheme "https" 443 "http" 80 1080))})

(defn- read-exactly [stream n]
  (def buf @"")
  (while (< (length buf) n)
    (unless (ev/read stream (- n (length buf)) buf) (error "http: the SOCKS proxy closed the connection")))
  buf)

(defn- socks5-connect
  ```Ask the SOCKS5 proxy on `stream` (`pu`, parse-proxy's) for a tunnel to
  `host`:`port` (RFC 1928, the name resolved by the proxy; RFC 1929's
  user and password when `pu` has them).```
  [stream pu host port]
  (def auth (pu :user))
  (ev/write stream (if auth (string/from-bytes 5 2 0 2) (string/from-bytes 5 1 0)))
  (def [version method] (read-exactly stream 2))
  (unless (= version 5) (error "http: the proxy does not speak SOCKS5"))
  (case method
    0 nil
    2 (let [u (or auth "") p (or (pu :password) "")]
        (ev/write stream (string (string/from-bytes 1 (length u)) u (string/from-bytes (length p)) p))
        (unless (= 0 ((read-exactly stream 2) 1)) (error "http: the SOCKS proxy refused the user and password")))
    (error "http: the SOCKS proxy accepts none of the offered authentication methods"))
  (when (> (length host) 255) (errorf "http: the host %s is too long for SOCKS5" host))
  (ev/write stream (string (string/from-bytes 5 1 0 3 (length host)) host
                           (string/from-bytes (band (brshift port 8) 0xff) (band port 0xff))))
  (def [_ reply _ kind] (read-exactly stream 4))
  (unless (= reply 0) (errorf "http: the SOCKS proxy refused the connection to %s:%d (reply %d)" host port reply))
  (read-exactly stream (+ 2 (case kind 1 4 4 16 3 ((read-exactly stream 1) 0)
                                  (errorf "http: the SOCKS proxy answered an unknown address type %d" kind)))))

(defn open-conn
  ```A connection to the parsed URL `u` (parse-url): plain or TLS, through
  the proxy `opts` :proxy names (parse-proxy's URLs: an HTTP proxy tunnels
  HTTPS with CONNECT, a SOCKS5 one every scheme), with :verify for TLS.
  Returns [conn absolute headers], `absolute` when requests go to a
  plain-HTTP proxy with the whole URL as their target, `headers` the
  proxy's credentials such a request carries.```
  [u opts]
  (def proxy (opts :proxy))
  (def pu (when proxy (parse-proxy proxy)))
  (def credentials
    (when (and pu (pu :user))
      {"Proxy-Authorization" (string "Basic " (base64 (string (pu :user) ":" (or (pu :password) ""))))}))
  (cond
    (and pu (string/has-prefix? "socks5" (pu :scheme)))
    (let [stream (net/connect (pu :host) (string (pu :port)) :stream)]
      (try (socks5-connect stream pu (u :host) (u :port))
        ([err f] (ev/close stream) (propagate err f)))
      [(if (= (u :scheme) "https") (tls-conn stream (u :host) (get opts :verify true)) (stream-conn stream))
       false nil])
    pu
    (let [stream (net/connect (pu :host) (string (pu :port)) :stream)
          raw (stream-conn stream)]
      (if (= (u :scheme) "https")
        (do
          # Tunnel: CONNECT, then TLS end to end inside it.
          (def authority (string (u :host) ":" (u :port)))
          ((raw :write) (request-bytes "CONNECT" authority authority (merge {"Connection" "keep-alive"} (or credentials {})) nil))
          (def r (reader raw))
          (def [status] (read-status r))
          (parse-headers r)
          (unless (= status 200)
            ((raw :close))
            (errorf "http: proxy refused CONNECT to %s (status %d)" authority status))
          (unless (empty? (r :buf)) (error "http: proxy sent data before the tunnel opened"))
          [(tls-conn stream (u :host) (get opts :verify true)) false nil])
        [raw true credentials]))
    (let [stream (net/connect (u :host) (string (u :port)) :stream)]
      [(if (= (u :scheme) "https") (tls-conn stream (u :host) (get opts :verify true))
         (stream-conn stream))
       false nil])))

(defn open
  ```Send a request and read the response head. Returns
  {:status :reason :headers :next-chunk :close}; call `:next-chunk` until nil.
  Options: :headers :body :proxy :verify.```
  [method url &opt opts]
  (default opts {})
  (def u (parse-url url))
  (def [conn absolute credentials] (open-conn u opts))
  (def host (if (or (= (u :port) 80) (= (u :port) 443)) (u :host) (string (u :host) ":" (u :port))))
  (def body (when-let [b (opts :body)] (string b)))
  (def ok
    (try
      (do
        ((conn :write) (request-bytes method (if absolute url (u :target)) host (merge (or (opts :headers) {}) (or credentials {})) body))
        (def r (reader conn))
        (var [status reason] (read-status r))
        (var headers (parse-headers r))
        # Skip interim 1xx responses other than 101.
        (while (and (>= status 100) (< status 200) (not= status 101))
          (set [status reason] (read-status r))
          (set headers (parse-headers r)))
        {:status status :reason (or reason "") :headers headers
         :next-chunk (body-reader r (body-mode headers status method))
         :close (conn :close)})
      ([err f] ((conn :close)) (propagate err f))))
  ok)

(defn request
  ```Perform a request and read the whole body. Returns {:status :headers :body}.
  Options: :headers :body :proxy :verify :timeout (seconds).```
  [method url &opt opts]
  (default opts {})
  (defn run []
    (def res (open method url opts))
    (defer ((res :close))
      {:status (res :status) :reason (res :reason) :headers (res :headers)
       :body (read-all (res :next-chunk))}))
  (if-let [t (opts :timeout)]
    (ev/with-deadline t (run))
    (run)))

# ------------------------------------------------------------------
# Server (loopback webhooks and tests)

(def- reasons {200 "OK" 201 "Created" 202 "Accepted" 204 "No Content" 400 "Bad Request"
               401 "Unauthorized" 403 "Forbidden" 404 "Not Found" 405 "Method Not Allowed"
               413 "Payload Too Large" 500 "Internal Server Error"})

(defn write-response
  "Write a response {:status :headers :body} to a connection."
  [conn res]
  (def status (get res :status 200))
  (def body (string (get res :body "")))
  (def buf @"")
  (buffer/push buf "HTTP/1.1 " (string status) " " (get reasons status "Status") "\r\n")
  (write-headers buf (merge {"Content-Length" (length body) "Connection" "close"}
                            (get res :headers {})))
  (buffer/push buf "\r\n" body)
  ((conn :write) buf))

(defn read-request
  "Read one request from a connection: {:method :target :headers :body}."
  [conn &opt body-limit]
  (default body-limit (* 1024 1024))
  (def r (reader conn))
  (def line (read-line r))
  (unless line (error "http: connection closed before a request"))
  (def m (peg/match '(* (capture (some (range "AZ"))) " " (capture (some (if-not " " 1)))
                        " HTTP/1." (set "01") -1)
                    line))
  (unless m (errorf "http: malformed request line %v" line))
  (def [method target] m)
  (def headers (parse-headers r))
  (def mode (body-mode headers nil method))
  (when (and (mode :length) (> (mode :length) body-limit)) (error "http: body too large"))
  {:method method :target target :headers headers
   :body (read-all (body-reader r mode) body-limit)})

(defn serve
  ```Serve HTTP on host:port, calling (handler request) for each request and
  writing the response it returns. Returns the listening stream; close it to stop.
  Port "0" picks a free port (see `net/localname`).```
  [host port handler &opt body-limit]
  (def server (net/listen host (string port)))
  (ev/go
    (fn []
      (try
        (net/accept-loop server
          (fn [stream]
            (def conn (stream-conn stream))
            (defer (ev/close stream)
              (def req (try (read-request conn body-limit) ([err] err)))
              (def res
                (cond
                  (and (string? req) (string/has-prefix? "http: body too large" req))
                  {:status 413 :body "payload too large"}
                  (string? req) {:status 400 :body req}
                  (try (handler req)
                    ([err] {:status 500 :body (string "handler failed: " err)}))))
              (try (write-response conn res) ([_] nil)))))
        ([_] nil))))
  server)
