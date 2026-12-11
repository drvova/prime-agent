# A websocket client (RFC 6455, the client side only) over ./http's
# connections: plain `ws://` or `wss://` through the TLS shim, through an
# HTTP proxy when one is named. The opening handshake is checked as the
# RFC says (101, `Upgrade: websocket`, the key's Sec-WebSocket-Accept);
# every frame the client sends is masked with a fresh key; a server frame
# that is masked, a control frame that is fragmented or longer than 125
# bytes, an unknown opcode, or a message past the client's bound fails the
# connection. Fragmented messages are joined, a ping is answered with a
# pong carrying its payload, and a pong is dropped. No extension is
# offered, so no frame may set a reserved bit.
#
#   (def ws (websocket/connect "ws://127.0.0.1:9222/devtools/browser/x"))
#   (websocket/send-text ws "{...}")
#   (websocket/receive ws)  # {:type :text :data "..."}, nil at the end
#   (websocket/close ws)

(import ./http :as http)
(import ./sha1 :as sha1)

(def max-message
  "The largest message a connection takes unless told otherwise: a browser's full-page screenshot is a few tens of MiB of base64."
  (* 256 1024 1024))

(def- guid "The RFC's constant the accept key is derived with." "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")

(def- opcodes {:continuation 0 :text 1 :binary 2 :close 8 :ping 9 :pong 10})

(defn- frame
  "One masked client frame of `opcode` (a number) carrying `payload`."
  [opcode payload]
  (def n (length payload))
  (def out @"")
  (buffer/push-byte out (bor 0x80 opcode))
  (cond
    (< n 126) (buffer/push-byte out (bor 0x80 n))
    (< n 65536) (buffer/push-byte out (bor 0x80 126) (brshift n 8) (band n 0xFF))
    (do (buffer/push-byte out (bor 0x80 127))
      (loop [i :down-to [7 0]] (buffer/push-byte out (% (math/floor (/ n (math/pow 2 (* 8 i)))) 256)))))
  (def key (os/cryptorand 4))
  (buffer/push out key)
  (def at (length out))
  (buffer/push out payload)
  (for i 0 n (put out (+ at i) (bxor (out (+ at i)) (key (% i 4)))))
  out)

(defn- send-frame [ws opcode payload]
  (ev/acquire-lock (ws :write-lock))
  (defer (ev/release-lock (ws :write-lock))
    (((ws :conn) :write) (frame opcode payload))))

(defn send-text
  "Send `text` as one text message."
  [ws text]
  (send-frame ws (opcodes :text) text))

(defn send-binary
  "Send `bytes` as one binary message."
  [ws bytes]
  (send-frame ws (opcodes :binary) bytes))

(defn- fail
  "Fail the connection: close it and raise `why`."
  [ws why]
  (put ws :closed true)
  (try (((ws :conn) :close)) ([_] nil))
  (error (string "websocket: " why)))

(defn- read-frame
  "The next frame: [fin opcode payload], nil when the stream ended between frames."
  [ws]
  (def r (ws :reader))
  (when (empty? (r :buf))
    (if-let [got (http/read-some r)] (buffer/push (r :buf) got) (break nil)))
  (def head (http/read-exact r 2))
  (def fin (= 0x80 (band (head 0) 0x80)))
  (unless (zero? (band (head 0) 0x70)) (fail ws "the server set a reserved bit"))
  (def opcode (band (head 0) 0x0F))
  (when (= 0x80 (band (head 1) 0x80)) (fail ws "the server masked a frame"))
  (def short (band (head 1) 0x7F))
  (def n (case short
           126 (let [b (http/read-exact r 2)] (+ (* 256 (b 0)) (b 1)))
           127 (let [b (http/read-exact r 8)] (reduce (fn [acc x] (+ (* acc 256) x)) 0 b))
           short))
  (when (and (>= opcode 8) (or (> n 125) (not fin))) (fail ws "the server sent a malformed control frame"))
  (when (> (+ n (length (ws :partial))) (ws :max)) (fail ws (string "a message is longer than " (ws :max) " bytes")))
  [fin opcode (http/read-exact r n)])

(defn receive
  ```The next message: {:type :text :data string}, {:type :binary :data
  string} or {:type :close :code n :reason string} (the server's close,
  answered); nil when the connection ended without one.```
  [ws]
  (var out nil)
  (while (and (nil? out) (not (ws :closed)))
    (def got (read-frame ws))
    (if (nil? got)
      (do (put ws :closed true) (break))
      (let [[fin opcode payload] got]
        (case opcode
          9 (send-frame ws (opcodes :pong) payload)
          10 nil
          8 (let [code (when (>= (length payload) 2) (+ (* 256 (payload 0)) (payload 1)))]
              (unless (ws :closing) (try (send-frame ws (opcodes :close) (string/slice payload 0 (min 2 (length payload)))) ([_] nil)))
              (put ws :closed true)
              (try (((ws :conn) :close)) ([_] nil))
              (set out {:type :close :code code :reason (string (string/slice payload (min 2 (length payload))))}))
          (cond
            (index-of opcode [1 2])
            (if (ws :kind) (fail ws "a new message started inside a fragmented one")
              (if fin
                (set out {:type (if (= opcode 1) :text :binary) :data (string payload)})
                (do (put ws :kind (if (= opcode 1) :text :binary)) (buffer/push (ws :partial) payload))))
            (= opcode 0)
            (if (nil? (ws :kind)) (fail ws "a continuation frame arrived outside a message")
              (do (buffer/push (ws :partial) payload)
                (when fin
                  (set out {:type (ws :kind) :data (string (ws :partial))})
                  (put ws :kind nil)
                  (buffer/clear (ws :partial)))))
            (fail ws (string "the server sent the unknown opcode " opcode)))))))
  out)

(defn close
  "Send a close frame (1000, a normal closure) and close the connection."
  [ws]
  (unless (ws :closed)
    (put ws :closing true)
    (try (send-frame ws (opcodes :close) "\x03\xE8") ([_] nil))
    (put ws :closed true)
    (try (((ws :conn) :close)) ([_] nil))))

(defn connect
  ```Open a websocket to `url` (ws:// or wss://). Options: :headers (sent
  with the handshake), :proxy (an HTTP proxy URL), :verify (TLS, default
  true), :max (the largest message taken, default `max-message`). Raises
  when the server does not complete the handshake as RFC 6455 asks.```
  [url &named headers proxy verify max]
  (def http-url (cond
                  (string/has-prefix? "ws://" url) (string "http://" (string/slice url 5))
                  (string/has-prefix? "wss://" url) (string "https://" (string/slice url 6))
                  (errorf "websocket: %v is not a ws:// or wss:// URL" url)))
  (def u (http/parse-url http-url))
  (def [conn absolute] (http/open-conn u {:proxy proxy :verify (if (nil? verify) true verify)}))
  (def key (http/base64 (os/cryptorand 16)))
  (def host (if (index-of (u :port) [80 443]) (u :host) (string (u :host) ":" (u :port))))
  (def request @"")
  (buffer/push request "GET " (if absolute http-url (u :target)) " HTTP/1.1\r\nHost: " host
               "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " key
               "\r\nSec-WebSocket-Version: 13\r\n")
  (eachp [k v] (or headers {}) (buffer/push request k ": " v "\r\n"))
  (buffer/push request "\r\n")
  (def r (http/reader conn))
  (def ok
    (try
      (do
        ((conn :write) request)
        (def status-line (or (http/read-line r) (error "websocket: the server closed the connection during the handshake")))
        (def status (scan-number (or (get (string/split " " status-line) 1) "")))
        (def head @{})
        (var line (http/read-line r))
        (while (and line (not= line ""))
          (when-let [i (string/find ":" line)]
            (put head (string/ascii-lower (string/trim (string/slice line 0 i))) (string/trim (string/slice line (inc i)))))
          (set line (http/read-line r)))
        (unless (= status 101) (errorf "websocket: %s answered the handshake with %v" url status-line))
        (unless (= "websocket" (string/ascii-lower (get head "upgrade" ""))) (errorf "websocket: %s did not upgrade to a websocket" url))
        (unless (= (head "sec-websocket-accept") (http/base64 (sha1/digest (string key guid))))
          (errorf "websocket: %s answered the handshake with the wrong Sec-WebSocket-Accept" url))
        true)
      ([e f] ((conn :close)) (propagate e f))))
  @{:conn conn :reader r :write-lock (ev/lock) :max (or max max-message) :partial @"" :kind nil :closed false})
