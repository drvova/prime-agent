# runtime_daemon_e2e's reliability.rs against the Janet daemon: a crash in
# one session's kernel fails its turn with the crash's reason, is logged and
# announced (`agent/<id>/crashed`, `/recovered`, mirrored onto the stream
# around the cut-off turn's `turn_end`), and the session heals from its
# transcript while another session runs on; a session that keeps crashing
# is given up on after the sixth crash in a row and its client is told.
# With leases.rs: a given-up session's lease went with it and an open makes
# it a session of its own; a session the next daemon revived is supervised
# in that daemon's lifetime, and an open answers with it.
# The crashes use the test seams a daemon launched with
# PRIME_AGENT_TEST_SEAMS gives its kernels: a cell's `(test-crash)`, and
# `(test-block fifo)`, a cell no interrupt reaches.
(use ./harness)
(use ./daemon_bed)
(import ../src/runtime/daemon :as daemon)
(import ../src/log :as log)
(import ../src/runtime/bus :as bus)
(import ../src/std/json :as json)

(def crash-cell
  "A cell that kills its kernel thread and waits on a host call the crash fails."
  `(test-crash) (agent-receive :timeout 30)`)

(defmacro with-seamed-daemon
  ```Run `body` with a daemon whose kernels have the test seams (and whose
  rebuilds wait 10 ms) on a fresh agent dir `name`, its client bound to `c`
  and `call`.```
  [[c call name] & body]
  (with-syms [d dir]
    ~(let [,dir (,fresh-dir ,name)
           ,d (,daemon/start ,dir :launch-env {"PRIME_AGENT_TEST_SEAMS" "1" "PRIME_AGENT_STUCK_CELL_GRACE_MS" "300"})]
       (put (,d :runtime) :crash-backoff 0.01)
       (defer ((,d :stop))
         (def ,c (,daemon/connect ,dir))
         (def ,call (,c :call))
         (defer ((,c :close)) ,;body)))))

(defn publish [call sid text]
  (call "publish" {:topic (string "agent/" sid "/input") :data {:text text}}))

(defn settled [call reply] (call "task.wait" {:id (reply :task) :timeout 20}))

(defn create [call work script]
  ((call "session.create" {:cwd work :model "faux" :script script}) :id))

(defn fault-frames
  "The crash, recovery and failure frames (and the stream's run ends) client `c` gets up to the first that satisfies `done?`."
  [c done?]
  (keep |(cond
           (string/has-suffix? "/stream" ($ :event))
           (when (index-of (stream-type $) ["session_crashed" "agent_end" "session_recovered" "session_failed"])
             [(stream-type $) (get-in $ [:data :failures])])
           (index-of (last (string/split "/" ($ :event))) ["crashed" "recovered" "failed"]) [(last (string/split "/" ($ :event)))])
        (frames-until c done?)))

(deftest a-crash-in-one-session-fails-its-turn-is-reported-and-heals-while-another-runs
  (with-seamed-daemon [c call "crash"]
    (def other-work (fresh-dir "crash-other"))
    (def other (create call other-work [{:code hold} {:text "beside"}]))
    (def crashing (create call (fresh-dir "crash-work") [{:code crash-cell} {:text "healed"}]))
    (call "subscribe" {:topic (string "agent/" other "/stream")})
    (def beside (publish call other "run beside"))
    (frames-until c |(= "toolcall_end" (stream-type $)))
    (call "subscribe" {:topic (string "agent/" crashing "/*")})
    (def failed (settled call (publish call crashing "crash now")))
    (is= ["failed" true] [(failed :status) (string/has-prefix? "kernel crashed: " (failed :error))])
    (is= @[["crashed"] ["session_crashed" nil] ["agent_end" nil] ["recovered"] ["session_recovered" 1]]
         (fault-frames c |(= "session_recovered" (stream-type $))))
    (is= @[[crashing "kernel"]] (map |[($ :session) ($ :kind)] (call "crashes.list" {})))
    (is= crashing (get-in (call "session.snapshot" {:id crashing :shape "state"}) [:lastCrash :session]))
    # Healed from its transcript; the other session ran on, uncrashed.
    (def healed (settled call (publish call crashing "again")))
    (is= ["done" "healed"] [(healed :status) (get-in healed [:result :text])])
    (spit (string other-work "/go") "")
    (is= "done" ((settled call beside) :status))
    (is= 1 (length (call "crashes.list" {})))))

(deftest a-cell-that-ignores-its-interrupt-is-reported-as-stuck-and-its-session-rebuilt
  (with-seamed-daemon [c call "stuck"]
    (def work (fresh-dir "stuck-work"))
    (def fifo (string work "/release"))
    (os/execute ["mkfifo" fifo] :px)
    (def sid (create call work [{:code (string/format "(test-block %j)" fifo)} {:text "after the rebuild"}]))
    (call "subscribe" {:topic (string "agent/" sid "/*")})
    (def wedged (publish call sid "block the kernel"))
    (wait-for |(os/stat (string fifo ".blocked")) "the blocked cell")
    # The abort reaches the turn, never the blocked thread: after the grace
    # the cell is reported stuck and the session rebuilt.
    (call "session.abort_and_send_queued" {:id sid})
    (is= @[["agent_end" nil] ["crashed"] ["session_crashed" nil] ["recovered"] ["session_recovered" 1]]
         (fault-frames c |(= "session_recovered" (stream-type $))))
    (is= "aborted" ((settled call wedged) :status))
    # The abandoned thread is let go; the rebuilt session runs on a new kernel.
    (file/close (file/open fifo :w))
    (def after (settled call (publish call sid "go on")))
    (is= ["done" "after the rebuild"] [(after :status) (get-in after [:result :text])])
    (is= @[[sid "stuck"]] (map |[($ :session) ($ :kind)] (call "crashes.list" {})))))

(deftest a-stop-reports-a-cell-that-ignores-its-interrupt-and-never-waits-on-it
  (with-seamed-daemon [c call "stuck-stop"]
    (def work (fresh-dir "stuck-stop-work"))
    (def fifo (string work "/release"))
    (os/execute ["mkfifo" fifo] :px)
    (def sid (create call work [{:code (string/format "(test-block %j)" fifo)}]))
    (call "subscribe" {:topic (string "agent/" sid "/crashed")})
    (def wedged (publish call sid "block the kernel"))
    (wait-for |(os/stat (string fifo ".blocked")) "the blocked cell")
    # The stop answers after the grace, the cell reported stuck; nothing is
    # rebuilt for a session that stops.
    (is= true (ev/with-deadline 20 (call "session.stop" {:id sid})))
    (is= @[[sid "stuck"]] (map |[($ :session) ($ :kind)] (call "crashes.list" {})))
    (is= "stuck" (get-in (last (frames-until c |(string/has-suffix? "/crashed" ($ :event)))) [:data :kind]))
    (is= false ((call "session.snapshot" {:id sid :shape "state"}) :open))
    (file/close (file/open fifo :w))))

(deftest a-session-that-keeps-crashing-is-given-up-on-and-its-client-is-told
  (with-seamed-daemon [c call "given-up"]
    (def sid (create call (fresh-dir "given-up-work") (array/new-filled 6 {:code crash-cell})))
    (call "subscribe" {:topic (string "agent/" sid "/*")})
    (for n 1 6
      (is= "failed" ((settled call (publish call sid (string "crash " n))) :status))
      (is= ["session_recovered" n] (last (fault-frames c |(= "session_recovered" (stream-type $))))))
    (is= "failed" ((settled call (publish call sid "crash 6")) :status))
    (is= ["session_failed" 6] (last (fault-frames c |(= "session_failed" (stream-type $)))))
    # Given up on: its next input fails at once, naming why.
    (def after (settled call (publish call sid "anyone?")))
    (is= ["failed" true] [(after :status) (truthy? (string/find "failed after repeated crashes" (after :error)))])
    # leases.rs: its lease went with it, and an open makes it a session of
    # its own again, after the stop path ended what was left of it.
    (call "subscribe" {:topic "runtime/sessions"})
    (call "session.open" {:id sid :script [{:text "reopened"}]})
    (is= @["stopped" "opened"]
         (map |(get-in $ [:data :event])
              (filter |(= "runtime/sessions" ($ :event)) (frames-until c |(= "opened" (get-in $ [:data :event]))))))
    (def again (settled call (publish call sid "back?")))
    (is= ["done" "reopened"] [(again :status) (get-in again [:result :text])])))

(deftest a-revived-session-stays-supervised-and-an-open-answers-with-it
  (def dir (fresh-dir "revived"))
  (def work (fresh-dir "revived-work"))
  (def sid
    (let [d (daemon/start dir)
          c (daemon/connect dir)
          call (c :call)]
      (def sid (create call work [{:code hold} {:text "continued"} {:code crash-cell} {:text "healed"}]))
      (call "subscribe" {:topic (string "agent/" sid "/stream")})
      (publish call sid "run the cell")
      (frames-until c |(= "toolcall_end" (stream-type $)))
      (call "daemon.shutdown" {})
      (wait-for |(d :stopped) "the daemon to stop")
      ((c :close))
      sid))
  # The next daemon revives the session (its continuation answered); an
  # open answers with that session, and a crash there is the first of the
  # lifetime this daemon watches.
  (def d (daemon/start dir :launch-env {"PRIME_AGENT_TEST_SEAMS" "1"}))
  (put (d :runtime) :crash-backoff 0.01)
  (defer ((d :stop))
    (def c (daemon/connect dir))
    (def call (c :call))
    (call "subscribe" {:topic (string "agent/" sid "/*") :since {:after 0}})
    (frames-until c |(= "continued" (get-in $ [:data :result :text])))
    (is= {:id sid} (call "session.open" {:id sid}))
    (is= "failed" ((settled call (publish call sid "crash now")) :status))
    (is= ["session_recovered" 1] (last (fault-frames c |(= "session_recovered" (stream-type $)))))
    (is= ["done" "healed"] (let [t (settled call (publish call sid "again"))] [(t :status) (get-in t [:result :text])]))
    ((c :close))))

(deftest a-daemon-stop-waits-the-stuck-cell-grace-once-for-all-its-sessions
  # Each stopping session waits its own grace for its kernel: together, so
  # two stuck sessions add one grace to the stop, not two. What shows it is
  # the order of what the stop does, never the time it takes: each session's
  # lane parks as its stop sends its kernel the interrupt, and its stuck
  # crash is recorded when its grace ends. Stopped together, both lanes park
  # before either crash; one after another, the second parks only after the
  # first one's crash.
  (def dir (fresh-dir "stuck-shutdown"))
  (def d (daemon/start dir :launch-env {"PRIME_AGENT_TEST_SEAMS" "1" "PRIME_AGENT_STUCK_CELL_GRACE_MS" "1000"}))
  (def c (daemon/connect dir))
  (def call (c :call))
  (def blocked
    (seq [n :in ["one" "two"]]
      (def work (fresh-dir (string "stuck-shutdown-" n)))
      (def fifo (string work "/release"))
      (os/execute ["mkfifo" fifo] :px)
      (def sid (create call work [{:code (string/format "(test-block %j)" fifo)}]))
      (publish call sid "block the kernel")
      (wait-for |(os/stat (string fifo ".blocked")) "the blocked cell")
      [sid fifo]))
  ((c :close))
  # What the stop does, in order, heard on the daemon's own bus.
  (def bus ((d :runtime) :bus))
  (def heard (ev/chan 64))
  (def subs (seq [[sid _] :in blocked
                  [topic what] :in [[(string "agent/" sid "/stream") :parked] [(string "agent/" sid "/crashed") :crashed]]]
              (def sub (bus/subscribe bus topic))
              # A lane's queue view stays parked once it is: its first such frame.
              (ev/go (fn []
                       (var parked false)
                       (while (def e (ev/take (sub :chan)))
                         (cond
                           (= what :crashed) (ev/give heard [what sid])
                           (and (not parked) (get-in e [:data :queue :parked]))
                           (do (set parked true) (ev/give heard [what sid]))))))
              sub))
  ((d :stop))
  (each sub subs (bus/unsubscribe bus sub))
  (each [_ fifo] blocked (file/close (file/open fifo :w)))
  (def order (seq [_ :range [0 4]] (ev/with-deadline 20 (ev/take heard))))
  (is= @[:parked :parked :crashed :crashed] (map first order))
  (is= (sorted (map first blocked)) (sorted (distinct (map last (take 2 order)))))
  (def store (log/open (string dir "/agent.wal")))
  (is= @["stuck" "stuck"] (map |($ :kind) (log/read-stream store "crashes")))
  (log/close store))

(deftest a-parent-crash-closes-its-running-child-and-relists-it-as-failed
  # parent_death.rs: the crash ends the running child's session (its
  # ledger edge stays), and the rebuilt parent lists it again as a settled
  # child whose cut-off run failed.
  (with-seamed-daemon [c call "parent-death"]
    (def work (fresh-dir "parent-death-work"))
    (def sid ((call "session.create"
                    {:cwd work :model "faux"
                     :script [{:code `(rlm-spawn "hold on" :name "kid" :background true)`} {:text "spawn turn done"}
                              {:code crash-cell} {:text "after the rebuild"}]
                     :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:delayMs 600000 :text "kid done"}])}}) :id))
    (settled call (publish call sid "spawn the kid"))
    (def [kid] (call "session.children" {:id sid}))
    (wait-for |(get-in (call "session.snapshot" {:id (kid :id) :shape "state"}) [:isStreaming]) "the child's turn")
    (call "subscribe" {:topic (string "agent/" sid "/recovered")})
    (is= "failed" ((settled call (publish call sid "crash now")) :status))
    (frames-until c |(string/has-suffix? "/recovered" ($ :event)))
    (def relisted (wait-for |(let [[row] (call "session.children" {:id sid})]
                               (when (= "failed" (get row :status)) row))
                            "the relisted child"))
    (is= [[(kid :id) "kid" "running"] [(kid :id) "kid" "failed"] false
          @[[sid "active"] [(kid :id) "failed"]]]
         [[(kid :id) (kid :name) (kid :status)] [(relisted :id) (relisted :name) (relisted :status)]
          (get (call "session.snapshot" {:id (kid :id) :shape "state"}) :open)
          (map |[($ :id) ($ :status)] (call "runtime.roster" {:root sid}))])))

(remove-root)
(report)
