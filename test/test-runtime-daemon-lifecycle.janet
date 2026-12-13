# runtime_daemon_e2e's lifecycle.rs and main.rs against the Janet daemon: a
# second daemon on one agent dir refuses to start; a stop answers the client
# that asked, tells every client (the live-only `system/closing`), ends
# their connections, removes its files and frees its sessions' leases; a
# stop while a turn runs cuts it off with the continuation prompt queued
# first, which the next daemon runs once.
(use ./harness)
(use ./daemon_bed)
(import ../src/runtime/daemon :as daemon)
(import ../src/lease :as lease)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/std/json :as json)
(import ../src/std/natives :as natives)

(deftest a-second-daemon-on-one-agent-dir-refuses-to-start
  (def dir (fresh-dir "second"))
  (def d (daemon/start dir))
  (defer ((d :stop))
    (throws (daemon/start dir) (string "a runtime daemon is already running on " dir))))

(defn closing-follower
  "A client of the daemon on `dir` that follows system/closing."
  [dir]
  (def c (daemon/connect dir))
  ((c :call) "subscribe" {:topic "system/closing"})
  (frames-until c |(= "backfilled" ($ :event)))
  c)

(defn until-closed
  "The events client `c` gets until the daemon ends its connection."
  [c]
  (ev/with-deadline 20
    (def out @[])
    (while (def f (ev/take (c :events))) (array/push out (f :event)))
    out))

(deftest a-stop-answers-tells-every-client-and-frees-what-it-held
  (def dir (fresh-dir "stop"))
  (def d (daemon/start dir))
  (def stopper (closing-follower dir))
  (def watcher (closing-follower dir))
  (def {:id sid} ((stopper :call) "session.create" {:cwd root :model "faux"}))
  (is= true ((stopper :call) "daemon.shutdown" {}))
  (is= @["system/closing"] (until-closed stopper))
  (is= @["system/closing"] (until-closed watcher))
  (wait-for |(d :stopped) "the daemon to stop")
  (is= [nil nil] [(os/stat (string dir "/daemon.port")) (os/stat (string dir "/daemon.token"))])
  # The session it held can be leased again.
  (def l (lease/acquire dir (string dir "/sessions/" sid ".jsonl") sid))
  (lease/release l))

(deftest a-stop-mid-turn-is-continued-by-the-next-daemon-once
  (def dir (fresh-dir "continued"))
  (def work (fresh-dir "continued-work"))
  (def [sid cut]
    (let [d (daemon/start dir)
          c (daemon/connect dir)
          call (c :call)]
      (def {:id sid} (call "session.create" {:cwd work :model "faux" :script [{:code hold} {:text "continued"}]}))
      (call "subscribe" {:topic (string "agent/" sid "/stream")})
      (def t (call "publish" {:topic (string "agent/" sid "/input") :data {:text "run the cell"}}))
      (frames-until c |(= "toolcall_end" (stream-type $)))
      (call "daemon.shutdown" {})
      (wait-for |(d :stopped) "the daemon to stop")
      ((c :close))
      [sid (t :task)]))
  # The next daemon revives the session and runs the continuation as its
  # own task, once, answered from what is left of the session's faux
  # script; the cut-off task settled and is not run again.
  (def d2 (daemon/start dir))
  (defer ((d2 :stop))
    (def c (daemon/connect dir))
    (def call (c :call))
    (call "subscribe" {:topic (string "agent/" sid "/tasks") :since {:after 0}})
    (def settled (last (frames-until c |(and (= (get-in $ [:data :text]) runtime/continuation-prompt)
                                             (index-of (get-in $ [:data :status]) ["done" "failed"])))))
    (is= ["daemon" "done" "continued"]
         [(get-in settled [:data :source]) (get-in settled [:data :status]) (get-in settled [:data :result :text])])
    (is= ["aborted" "cut off by the daemon's stop"]
         (let [t (call "task.wait" {:id cut :timeout 1})] [(t :status) (t :error)]))
    (is= @["run the cell" runtime/continuation-prompt]
         (filter |(not (string/has-prefix? "[harness]" $))
                 (map last (filter |(= "user" (first $)) (conversation call sid)))))
    ((c :close))))

(deftest the-shutdown-waits-for-a-slow-readers-in-flight-frames
  # shutdown_flush.rs: a reader that reads nothing until the stop was
  # answered keeps megabytes of frames in flight past it; each reaches it
  # whole, then the closing, before its connection ends.
  (with-daemon [c call dir "flush"]
    (def sid ((call "session.create" {:cwd (fresh-dir "flush-work") :model "faux" :script []}) :id))
    (def input (string "agent/" sid "/input"))
    (def [port-path token-path] (daemon/endpoint-files dir))
    (def stream (natives/connect "127.0.0.1" (string/trim (slurp port-path))))
    (def next-line (rpc/line-reader stream))
    (rpc/write-json stream {:id 0 :method "hello" :params {:token (string/trim (slurp token-path))}})
    (rpc/write-json stream {:id 1 :method "subscribe" :params {:topic input}})
    # Subscribed once its subscription answers.
    (while (not= 1 ((json/decode (next-line)) :id)))
    (def frame-text (* 900 1024))
    (for i 0 12
      (call "publish" {:topic input :data {:text (string i ":" (string/repeat "x" frame-text))}}))
    # The stop is answered while the reader has read none of its frames.
    (is= true (call "daemon.shutdown" {}))
    (def heard @[])
    (var closing nil)
    (ev/with-deadline 30
      (while (def line (next-line))
        (def m (json/decode line))
        (cond
          (= (m :event) input) (array/push heard [(first (string/split ":" (get-in m [:data :text]))) (length (get-in m [:data :text]))])
          (= (m :event) "system/closing") (set closing (m :data)))))
    (is= [(seq [i :range [0 12]] [(string i) (+ (length (string i)) 1 frame-text)]) {:reason "shutdown"}]
         [heard closing])))

(remove-root)
(report)
