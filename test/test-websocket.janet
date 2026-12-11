(use ./harness)
(import ../src/std/websocket :as websocket)
(import ../src/std/sha1 :as sha1)
(import ./ws_server :as wss)

(defn hex [bytes] (string/join (map |(string/format "%02x" $) bytes)))

(deftest sha1-matches-the-standard-vectors
  (is= ["a9993e364706816aba3e25717850c26c9cd0d89d"
        "da39a3ee5e6b4b0d3255bfef95601890afd80709"
        "84983e441c3bd26ebaae4aa1f95129e5e54670f1"]
       (tuple ;(map |(hex (sha1/digest $)) ["abc" "" "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"]))))

(deftest a-session-joins-fragments-answers-pings-and-ends-on-the-servers-close
  (def seen (ev/chan 8))
  (def server
    (wss/serve
      (fn [peer head]
        (ev/give seen [(head "sec-websocket-version") (head "x-probe")])
        (def hello ((peer :recv)))
        (ev/give seen [(hello :masked) (hello :opcode) (hello :data)])
        # A fragmented text message with a ping between its fragments.
        ((peer :send-raw) (wss/server-frame 0x01 "frag"))
        ((peer :send-raw) (wss/server-frame 0x89 "are you there"))
        ((peer :send-raw) (wss/server-frame 0x80 "mented"))
        (def pong ((peer :recv)))
        (ev/give seen [(pong :opcode) (pong :data)])
        ((peer :send-raw) (wss/server-frame 0x82 "\0\x01"))
        ((peer :send-raw) (wss/server-frame 0x88 "\x03\xE9going"))
        (def close ((peer :recv)))
        (ev/give seen [(close :opcode) (close :data)]))))
  (defer (:close server)
    (def ws (websocket/connect (string "ws://127.0.0.1:" (wss/port-of server) "/devtools")
                               :headers {"X-Probe" "1"}))
    (websocket/send-text ws "hello")
    (is= [{:type :text :data "fragmented"}
          {:type :binary :data "\0\x01"}
          {:type :close :code 1001 :reason "going"}
          nil]
         [(websocket/receive ws) (websocket/receive ws) (websocket/receive ws) (websocket/receive ws)])
    (is= [["13" "1"] [true 1 "hello"] [10 "are you there"] [8 "\x03\xE9"]]
         [(ev/take seen) (ev/take seen) (ev/take seen) (ev/take seen)])))

(deftest long-messages-use-the-extended-lengths-both-ways
  (def server
    (wss/serve
      (fn [peer _]
        (def got ((peer :recv)))
        ((peer :send-raw) (wss/server-frame 0x81 (string (length (got :data)))))
        ((peer :send-raw) (wss/server-frame 0x81 (string/repeat "y" 300)))
        ((peer :send-raw) (wss/server-frame 0x81 (string/repeat "z" 70000))))))
  (defer (:close server)
    (def ws (websocket/connect (string "ws://127.0.0.1:" (wss/port-of server) "/")))
    (websocket/send-text ws (string/repeat "x" 70000))
    (is= ["70000" 300 70000]
         [((websocket/receive ws) :data) (length ((websocket/receive ws) :data)) (length ((websocket/receive ws) :data))])
    (websocket/close ws)))

(deftest a-message-past-the-bound-fails-the-connection
  (def server (wss/serve (fn [peer _] ((peer :send-raw) (wss/server-frame 0x81 (string/repeat "z" 2000))) ((peer :recv)))))
  (defer (:close server)
    (def ws (websocket/connect (string "ws://127.0.0.1:" (wss/port-of server) "/") :max 1024))
    (throws (websocket/receive ws) "websocket: a message is longer than 1024 bytes")))

(deftest a-handshake-with-the-wrong-accept-is-refused
  (def server (net/listen "127.0.0.1" "0"))
  (ev/go (fn []
           (try (net/accept-loop server
                  (fn [s]
                    (ev/read s 4096)
                    (ev/write s "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: bm90IGl0\r\n\r\n")
                    (ev/close s)))
                ([_] nil))))
  (defer (:close server)
    (def url (string "ws://127.0.0.1:" (wss/port-of server) "/"))
    (throws (websocket/connect url) "the wrong Sec-WebSocket-Accept")))

(report)
