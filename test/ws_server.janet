# A loopback websocket server for tests: the server side of RFC 6455's
# handshake and framing, enough to drive src/std/websocket.janet and to
# play a browser's DevTools endpoint. Not a module of the product.

(import ../src/std/http :as http)
(import ../src/std/sha1 :as sha1)

(defn server-frame
  "One unmasked server frame; `first-byte` carries FIN and the opcode."
  [first-byte payload]
  (def n (length payload))
  (def out @"")
  (buffer/push-byte out first-byte)
  (cond
    (< n 126) (buffer/push-byte out n)
    (< n 65536) (buffer/push-byte out 126 (brshift n 8) (band n 0xFF))
    (do (buffer/push-byte out 127 0 0 0 0)
      (buffer/push-byte out (band (brshift n 24) 0xFF) (band (brshift n 16) 0xFF) (band (brshift n 8) 0xFF) (band n 0xFF))))
  (buffer/push out payload))

(defn- read-client-frame
  "The next client frame, unmasked: {:fin :opcode :data :masked}; nil at the end."
  [r]
  (def head (try (http/read-exact r 2) ([_] nil)))
  (when head
    (def short (band (head 1) 0x7F))
    (def n (case short
             126 (let [b (http/read-exact r 2)] (+ (* 256 (b 0)) (b 1)))
             127 (let [b (http/read-exact r 8)] (reduce (fn [acc x] (+ (* acc 256) x)) 0 b))
             short))
    (def masked (= 0x80 (band (head 1) 0x80)))
    (def key (when masked (http/read-exact r 4)))
    (def data (buffer (http/read-exact r n)))
    (when masked (for i 0 n (put data i (bxor (data i) (key (% i 4))))))
    {:fin (= 0x80 (band (head 0) 0x80)) :opcode (band (head 0) 0x0F) :data (string data) :masked masked}))

(defn serve
  ```Listen on 127.0.0.1 port 0 and run (handler peer request-headers) per
  connection after a correct handshake. `peer` has :recv (the next client
  frame, nil at the end), :send-raw (bytes), :send (text as one frame) and
  :close. Returns the listening stream.```
  [handler]
  (def server (net/listen "127.0.0.1" "0"))
  (ev/go
    (fn []
      (try
        (net/accept-loop server
          (fn [stream]
            (def conn (http/stream-conn stream))
            (def r (http/reader conn))
            (defer (ev/close stream)
              (http/read-line r)
              (def head @{})
              (var line (http/read-line r))
              (while (and line (not= line ""))
                (when-let [i (string/find ":" line)]
                  (put head (string/ascii-lower (string/slice line 0 i)) (string/trim (string/slice line (inc i)))))
                (set line (http/read-line r)))
              (def accept (http/base64 (sha1/digest (string (head "sec-websocket-key") "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))))
              (ev/write stream (string "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " accept "\r\n\r\n"))
              (handler @{:recv (fn [] (read-client-frame r))
                         :send-raw (fn [bytes] (ev/write stream bytes))
                         :send (fn [text] (ev/write stream (server-frame 0x81 text)))
                         :close (fn [] (ev/close stream))}
                       head))))
        ([_] nil))))
  server)

(defn port-of "The port a listening stream took." [server] (in (net/localname server) 1))
