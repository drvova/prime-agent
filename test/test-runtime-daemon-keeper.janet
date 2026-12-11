# runtime_daemon_e2e's keeper scenarios (keeper.rs) against the Janet
# daemon: a kept launch is the product's command line with the keeper
# variable set, run as its own process; the daemon is found through its
# lease, signalled only through src/kernel/processes.janet.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/lease :as lease)
(import ../src/runtime/daemon :as daemon)
(import ../src/runtime/keeper :as keeper)
(import ../src/kernel/processes :as processes)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-kept-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def bin (string (os/cwd) "/bin/prime-agent"))
(def janet (or (dyn *executable*) "janet"))

(defn wait-for [pred what]
  (def deadline (+ (os/clock :monotonic) 60))
  (var v (pred))
  (while (and (not v) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.05)
    (set v (pred)))
  (or v (errorf "timed out waiting for %s" what)))

(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(defn daemon-process
  ```Start a daemon on agent dir `dir` (kept when `kept-launch`), with
  `extra-env` and `extra-args` on its command line.```
  [dir kept-launch &opt extra-env extra-args]
  (os/spawn [janet bin "--mode" "daemon" "--agent-dir" dir ;(or extra-args [])] :pe
            (merge (os/environ) {"HOME" tmp "PRIME_AGENT_DIR" dir} (if kept-launch {keeper/keeper-env "1"} {})
                   (or extra-env {})
                   {:out (os/open "/dev/null" :w) :err (os/open "/dev/null" :w)})))

(defn kept
  "Start a kept daemon on agent dir `dir`: the keeper process."
  [dir &opt extra-env extra-args]
  (daemon-process dir true extra-env extra-args))

(defn answers? [dir]
  (if-let [c (and (os/stat (string dir "/daemon.port")) (try (daemon/connect dir) ([_] nil)))]
    (do ((c :close)) true)
    false))

(defn serving
  "The lease owner of the daemon answering on `dir`, once it is not `previous` (a pid)."
  [dir &opt previous]
  (wait-for |(when-let [o (lease/live-owner dir (string dir "/daemon"))]
               (and (not= (o :pid) previous) (answers? dir) o))
            "a daemon to serve"))

(defn deaths [dir]
  (if-let [text (try (slurp (string dir "/" keeper/death-log)) ([_] nil))]
    (map |(let [r (json/decode $)] {:pid (r :pid) :signal (r :signal) :consecutive (r :consecutive) :outcome (r :outcome)})
         (filter |(not (empty? $)) (string/split "\n" text)))
    @[]))

(defn exit-code
  "The keeper's exit code, once it exits (it is killed after 60 s)."
  [keeper-proc]
  (def r (ev/chan 1))
  (ev/go (fn [] (ev/give r (os/proc-wait keeper-proc))))
  (try (ev/with-deadline 60 (ev/take r))
    ([err] (processes/signal-child keeper-proc :kill) (ev/take r) (error err))))

(defn run-cli [args dir]
  (def p (os/spawn [janet bin ;args] :pe
                   (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp} {:out :pipe :err :pipe :in :pipe})))
  (:close (p :in))
  (def out (ev/read (p :out) :all))
  (def err (ev/read (p :err) :all))
  {:code (os/proc-wait p) :out (string out) :err (string err)})

(deftest a-killed-kept-daemon-is-restarted-its-death-recorded-and-a-signalled-keeper-stops-it
  (def dir (fresh-dir "killed"))
  (def k (kept dir))
  (def first-owner (serving dir))
  (is (processes/signal-process (first-owner :pid) (first-owner :processStartId) "KILL"))
  (def second-owner (serving dir (first-owner :pid)))
  (is= @[{:pid (first-owner :pid) :signal 9 :consecutive 1 :outcome "restarted"}] (deaths dir))
  # The next daemon's welcome names the death; status reads the log.
  (def c (daemon/connect dir))
  (is= (first-owner :pid) (get-in c [:welcome :lastDeath :pid]))
  ((c :close))
  (def status (run-cli ["status"] dir))
  (is (string/find (string "Last daemon death: pid " (first-owner :pid) ", killed by signal 9 at ") (status :out))
      (status :out))
  # A signal to the keeper stops its daemon, and nothing is restarted.
  (processes/signal-child k :term)
  (is= 0 (exit-code k))
  (is (not (lease/process-alive? (second-owner :pid))))
  (is (not (answers? dir)))
  (is= 1 (length (deaths dir))))

(deftest a-turn-a-killed-daemon-was-running-is-continued-by-the-restarted-one
  (def dir (fresh-dir "killed-mid-turn"))
  (def work (fresh-dir "killed-mid-turn-work"))
  (def k (kept dir))
  (def first-owner (serving dir))
  (def c (daemon/connect dir))
  (def sid (((c :call) "session.create"
             {:cwd work :model "faux"
              :script [{:code `(bash "touch started; until [ -f go ]; do sleep 0.02; done; echo released")`}
                       {:text "continued"}]}) :id))
  (def sent ((c :call) "publish" {:topic (string "agent/" sid "/input") :data {:text "run it"}}))
  (wait-for |(os/stat (string work "/started")) "the turn's command")
  ((c :close))
  (is (processes/signal-process (first-owner :pid) (first-owner :processStartId) "KILL"))
  (serving dir (first-owner :pid))
  # The restarted daemon revived the session: its turn's call is answered
  # as of unknown outcome, and the turn goes on to the model's answer.
  (def c2 (daemon/connect dir))
  (def done ((c2 :call) "task.wait" {:id (sent :task) :timeout 30}))
  (is= ["done" "continued"] [(done :status) (get-in done [:result :text])])
  (is= @[[sid "daemon_restart"]] (map |[($ :session) ($ :kind)] ((c2 :call) "crashes.list" {})))
  ((c2 :close))
  (processes/signal-child k :term)
  (is= 0 (exit-code k)))

(deftest a-deliberate-stop-of-a-kept-daemon-is-not-restarted
  # A client's daemon.shutdown: answered, then the daemon and its keeper end.
  (def shut (fresh-dir "shut"))
  (def k1 (kept shut))
  (serving shut)
  (def c (daemon/connect shut))
  (is= true ((c :call) "daemon.shutdown" {}))
  ((c :close))
  # The daemon's own drain on SIGTERM.
  (def drained (fresh-dir "drained"))
  (def k2 (kept drained))
  (def o2 (serving drained))
  (processes/signal-process (o2 :pid) (o2 :processStartId) "TERM")
  # A stop that escalates: the intent recorded, then a kill.
  (def killed (fresh-dir "intent"))
  (def k3 (kept killed))
  (def o3 (serving killed))
  (keeper/record-stop-intent killed)
  (processes/signal-process (o3 :pid) (o3 :processStartId) "KILL")
  (is= [0 0 0] [(exit-code k1) (exit-code k2) (exit-code k3)])
  (is= [false false false] [(answers? shut) (answers? drained) (answers? killed)])
  (is= [@[] @[] @[]] [(deaths shut) (deaths drained) (deaths killed)]))

(deftest shutdown-force-stops-a-kept-daemon-and-its-keeper-does-not-restart-it
  (def dir (fresh-dir "forced"))
  (def k (kept dir))
  (def o (serving dir))
  (def out (run-cli ["shutdown" "--force"] dir))
  (is= [0 true] [(out :code) (truthy? (string/find (string "stopped " dir "/daemon.port: stopped the runtime daemon (pid " (o :pid) ")") (out :out)))])
  (is= 0 (exit-code k))
  (is= [false @[]] [(answers? dir) (deaths dir)]))

(deftest shutdown-force-kills-a-wedged-daemon-after-recording-its-stop
  (def dir (fresh-dir "wedged"))
  (def k (kept dir))
  (def o (serving dir))
  # Stopped, the daemon holds its lease and answers nothing: TERM stays
  # pending, so the stop escalates to a kill, which its keeper does not undo.
  (is (processes/signal-process (o :pid) (o :processStartId) "STOP"))
  (is= "unreachable" (get-in (json/decode ((run-cli ["status" "--json"] dir) :out)) [0 :status]))
  (def out (run-cli ["shutdown" "--force"] dir))
  (is= {:code 0 :out (string "stopped " dir "/daemon.port: killed unreachable background service (pid " (o :pid) ")\n") :err ""}
       out)
  (is= 0 (exit-code k))
  (is= @[] (deaths dir)))

(deftest a-process-the-lease-names-that-is-not-its-holder-is-never-signalled
  # The daemon's lease names a live process whose start identity it does
  # not record (as a lease an earlier release wrote, or a forged one):
  # nothing proves that pid is still the daemon, so --force reports it and
  # leaves it running.
  (def dir (fresh-dir "not-the-holder"))
  (def bystander (os/spawn ["/bin/sleep" "60"] :p))
  (def l (lease/acquire dir (string dir "/daemon") "daemon"))
  (def owner-path (string (l :dir) "/owner.json"))
  (spit owner-path (json/encode (put (put (merge (json/decode (slurp owner-path))) :pid (bystander :pid)) :processStartId nil)))
  (def out (run-cli ["shutdown" "--force"] dir))
  (is= [1 true] [(out :code) (truthy? (string/find (string "could not safely stop daemon (pid " (bystander :pid) ")") (out :out)))])
  (is (processes/running? (bystander :pid)))
  (processes/signal-child bystander :kill)
  (os/proc-wait bystander)
  (os/proc-close bystander))

(deftest a-kept-daemon-stopped-while-it-boots-drains-and-is-not-restarted
  # TERM once the daemon holds its lease, before it serves: the drain it
  # was sent for, not a death.
  (def dir (fresh-dir "booting"))
  (def hold (string tmp "/booting-go"))
  (def k (kept dir {"PRIME_AGENT_TEST_BOOT_HOLD" hold}))
  (def o (wait-for |(lease/live-owner dir (string dir "/daemon")) "the daemon to take its lease"))
  (is (processes/signal-process (o :pid) (o :processStartId) "TERM"))
  (spit hold "")
  (is= [0 @[]] [(exit-code k) (deaths dir)]))

(deftest a-daemon-that-dies-at-every-start-is-given-up-on-and-the-next-daemon-says-so
  (def dir (fresh-dir "dies"))
  # The endpoint's directory is a regular file: the daemon cannot write its
  # port file and exits, every time.
  (def blocker (string tmp "/blocked"))
  (spit blocker "not a directory")
  (def k (kept dir {} ["--daemon-socket" (string blocker "/daemon")]))
  (is= 1 (exit-code k))
  (is= @[[1 "restarted"] [2 "restarted"] [3 "restarted"] [4 "restarted"] [5 "gave_up"]]
       (map |[($ :consecutive) ($ :outcome)] (deaths dir)))
  # The give-up had no daemon after it to report it: the next keeper's
  # first daemon does, in its welcome.
  (def k2 (kept dir))
  (serving dir)
  (def c (daemon/connect dir))
  (is= [5 "gave_up" true] (let [d (get-in c [:welcome :lastDeath])] [(d :consecutive) (d :outcome) (d :gaveUp)]))
  ((c :close))
  (processes/signal-child k2 :term)
  (is= 0 (exit-code k2)))

(deftest a-wedged-daemon-holding-the-lease-is-reaped-and-the-next-one-starts
  (def dir (fresh-dir "wedged-holder"))
  (def wedged (daemon-process dir false))
  (def o (serving dir))
  (is (processes/signal-process (o :pid) (o :processStartId) "STOP"))
  (def next-daemon (daemon-process dir false))
  (def o2 (serving dir (o :pid)))
  (is= [(next-daemon :pid) 137] [(o2 :pid) (os/proc-wait wedged)])
  (os/proc-close wedged)
  (processes/signal-child next-daemon :term)
  (is= 0 (os/proc-wait next-daemon))
  (os/proc-close next-daemon))

(os/execute ["rm" "-rf" tmp] :p)
(report)
