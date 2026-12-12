# The bed runtime_daemon_e2e's Janet scenarios share: a temporary root, a
# daemon per agent dir served over its wire, and waits on what a client
# observes (frames, tasks, files), never on time.
(import ../src/runtime/daemon :as daemon)

(def root (string (os/getenv "TMPDIR" "/tmp") "/pa-e2e-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir root)

(defn fresh-dir "A new directory under the bed's root." [name]
  (def d (string root "/" name))
  (os/mkdir d)
  d)

(defn remove-root "Remove the bed's root (at the end of a test file)." []
  (os/execute ["rm" "-rf" root] :p))

(defn frames-until
  "Event frames from client `c` up to and including the first that satisfies `done?` (20 s at most)."
  [c done?]
  (ev/with-deadline 20
    (def out @[])
    (while (not (and (not (empty? out)) (done? (last out))))
      (def f (ev/take (c :events)))
      (unless f (error "the daemon connection closed"))
      (array/push out f))
    out))

(defn stream-type
  "The stream event type of a frame: a message_update's is its stream event's (text_delta, toolcall_end, ...)."
  [frame]
  (if (= "message_update" (get-in frame [:data :type]))
    (get-in frame [:data :assistantMessageEvent :type])
    (get-in frame [:data :type])))

(defn wait-for
  "Poll `pred` (an observable condition) until it answers truthy; raises naming `what` after 30 s."
  [pred what]
  (def deadline (+ (os/clock :monotonic) 30))
  (var v (pred))
  (while (and (not v) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.02)
    (set v (pred)))
  (or v (errorf "timed out waiting for %s" what)))

(def hold
  ```A cell that holds its turn until the test creates <cwd>/go: the test
  waits for the cell's call on the stream, never for time.```
  `(bash "until [ -f go ]; do sleep 0.02; done; echo released")`)

(defmacro with-daemon
  ```Run `body` with a daemon on a fresh agent dir `name` (bound to `dir`)
  and a connected client bound to `c` (and its call to `call`); both end
  with it. Extra daemon options follow the name.```
  [[c call dir name & opts] & body]
  (with-syms [d]
    ~(let [,dir (,fresh-dir ,name)
           ,d (,daemon/start ,dir ,;opts)]
       (defer ((,d :stop))
         (def ,c (,daemon/connect ,dir))
         (def ,call (,c :call))
         (defer ((,c :close)) ,;body)))))

(defn conversation
  "A session's user and assistant rows with text, as [role text] pairs."
  [call sid]
  (map |[($ :role) ($ :text)]
       (filter |(and (index-of ($ :role) ["user" "assistant"]) (not (empty? (get $ :text ""))))
               (call "session.messages" {:id sid}))))

(defn daemon-connect "Another client of the daemon of agent dir `dir`." [dir] (daemon/connect dir))
