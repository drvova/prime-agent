# The launch benchmarks (`pa-perf`'s launch scenarios, for the Janet port):
# the real `bin/prime-agent`, timed from a triggering action to an
# observable needle, offline (a faux-scripted model) and in an agent dir of
# its own.
#
#   cold-start       exec -> the first paint (the header), no daemon running
#   cold-ready       the same launch, exec -> the prompt line, drawn once
#                    the daemon is up and the session is created
#   warm-start       exec -> the first paint, the daemon already running
#   warm-ready       the same launch, exec -> the prompt line
#   first-eval       daemon wire, no TUI, on a daemon started just before:
#                    session.create -> the first `eval` result event
#   warm-first-eval  the same on a daemon that already ran a session
#
# `janet perf/launch.janet [runs]` (`make janet-bench`) prints each
# scenario's median seconds as JSON beside its budget (perf/budgets.jdn)
# and exits non-zero when one is over. A scenario over its budget is
# measured once more and keeps the faster reading (`checked`), the machine's
# load recorded as the reason. The suite runs it once per scenario through
# test/test-launch-bench.janet. Nothing here signals a process: the
# daemons are stopped with `daemon.shutdown` and waited for.

(import ../src/std/json :as json)
(import ../src/std/deadline :as deadline)
(import ../src/runtime/daemon :as daemon)
(import ../src/tui/theme :as theme)

(def root (let [f (dyn :current-file)
                abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
            (string/slice abs 0 (- (length abs) (length "/perf/launch.janet")))))
(def bin (string root "/bin/prime-agent"))
(def janet (or (dyn *executable*) "janet"))

(def first-paint-needle "Prime Agent")

(def budgets
  "Each scenario's budget: the most its median may take, in seconds."
  (parse (slurp (string root "/perf/budgets.jdn"))))

(defn- now [] (os/clock :monotonic))

(defn script-file
  "Write the faux model's script for the scenarios (one eval cell, then an answer) into `dir`."
  [dir]
  (def p (string dir "/script.json"))
  (spit p (json/encode [{:code "(+ 1 2)"} {:text "done"}]))
  p)

(defn launch-tui
  ```Launch the TUI on agent dir `dir` with launch environment `env` (the
  bench's own variables are added), and time what it paints: returns
  {:first-paint s :ready s} from exec, then quits it (end of input) and
  waits for it. Raises when a needle does not appear within `limit` s.```
  [dir env &named limit]
  # The daemon the TUI starts inherits its output: errors go to a file, so
  # nothing here waits for the daemon to close a pipe.
  (def err-path (string dir "/tui.err"))
  (def err-file (os/open err-path :wct))
  (def t0 (now))
  (def p (os/spawn [janet bin "--model" "faux" "--script" (script-file dir)]
                   :pe (merge env {"PRIME_AGENT_DIR" dir "PRIME_AGENT_TUI_STDIN" "1" :in :pipe :out :pipe :err err-file})))
  (:close err-file)
  (def seen @"")
  (def marks @{})
  # Ready is the prompt line, painted in the default theme's prompt role
  # for the terminal `env` describes.
  (def prompt-sgr ((from-pairs ((theme/load nil nil env) 0)) :prompt))
  (def needles {:first-paint first-paint-needle :ready (string "\e[" prompt-sgr "m> ")})
  (def done (ev/chan 1))
  (ev/go (fn []
           (while (def chunk (ev/read (p :out) 4096))
             (buffer/push seen chunk)
             (eachp [k needle] needles
               (when (and (nil? (marks k)) (string/find needle seen)) (put marks k (- (now) t0))))
             (when (= (length marks) (length needles)) (ev/give done true) (break)))
           (ev/give done false))
         nil (ev/chan 1))
  (def found (deadline/within (or limit 30) (fn [] (ev/take done))))
  # End of input quits the TUI; its daemon keeps running (warm launches use it).
  (:close (p :in))
  (def code (deadline/within 30 (fn [] (os/proc-wait p))))
  (unless (= found true)
    (errorf "the TUI did not paint %s (exit %v): %s" (string/join (map string (keys needles)) ", ")
            code (slurp err-path)))
  (table/to-struct marks))

(defn stop-daemon
  "Stop the daemon of agent dir `dir`, if one answers, and wait until its port file is gone."
  [dir]
  (when-let [c (try (daemon/connect dir) ([_] nil))]
    (try ((c :call) "daemon.shutdown" {}) ([_] nil))
    ((c :close))
    (def deadline (+ (now) 30))
    (while (and (os/stat (string dir "/daemon.port")) (< (now) deadline)) (ev/sleep 0.01))))

(defn- daemon-client
  "Spawn a daemon for `dir` and connect once it answers; returns [process client]."
  [dir env]
  (def p (os/spawn [janet bin "--mode" "daemon" "--agent-dir" dir] :pe env))
  (var c nil)
  (def deadline (+ (now) 30))
  (while (and (nil? c) (< (now) deadline))
    (set c (try (daemon/connect dir) ([_] (ev/sleep 0.01) nil))))
  (unless c (errorf "the daemon for %s did not answer" dir))
  [p c])

(defn first-eval
  ```On client `c`: create a faux session in `cwd`, prompt it, and time
  session.create -> the first eval result event on its stream (seconds).```
  [c cwd script]
  (def call (c :call))
  (def t0 (now))
  (def id ((call "session.create" {:cwd cwd :model "faux" :script (json/decode (slurp script))}) :id))
  (call "subscribe" {:topic (string "agent/" id "/stream")})
  (call "session.prompt" {:id id :text "go"})
  (def r (deadline/within 30 (fn []
                               (var e (ev/take (c :events)))
                               (while (not= "tool_execution_end" (get-in e [:data :type])) (set e (ev/take (c :events))))
                               (- (now) t0))))
  (when (= r :timed-out) (error "no eval result within 30 s"))
  r)

(defn- median [xs] (def s (sort (array ;xs))) (s (math/floor (/ (length s) 2))))

(defn run-scenarios
  ```Run every scenario `runs` times under `tmp` (a fresh directory per run)
  with launch environment `env`. Returns {scenario median-seconds}.```
  [tmp env runs]
  (def samples @{})
  (defn sample [k v]
    (unless (samples k) (put samples k @[]))
    (array/push (samples k) v))
  (for i 0 runs
    (def dir (string tmp "/run-" i))
    (os/mkdir dir)
    (defer (stop-daemon dir)
      (def cold (launch-tui dir env))
      (sample :cold-start (cold :first-paint))
      (sample :cold-ready (cold :ready))
      (def warm (launch-tui dir env))
      (sample :warm-start (warm :first-paint))
      (sample :warm-ready (warm :ready)))
    (def edir (string tmp "/eval-" i))
    (os/mkdir edir)
    (def [p c] (daemon-client edir (merge env {"PRIME_AGENT_DIR" edir})))
    (defer (do ((c :close)) (stop-daemon edir) (deadline/within 30 (fn [] (os/proc-wait p))))
      (def script (script-file edir))
      (sample :first-eval (first-eval c edir script))
      (sample :warm-first-eval (first-eval c edir script))))
  (table/to-struct (tabseq [[k v] :pairs samples] k (median v))))

(defn over-budget
  "The scenarios of `results` over their budget, as [scenario median budget]."
  [results]
  (seq [[k v] :pairs results :when (> v (budgets k))] [k v (budgets k)]))

(defn checked
  ```Measure with `measure` (fn [] -> {scenario median-seconds}) and check
  the medians against the budgets. A scenario over its budget is measured
  once more (the whole set, in fresh directories) and keeps the faster of
  its two readings: a launch path that regressed is over both times, while
  one a busy machine slowed (other test suites, builds) is seldom slowed
  twice. Returns {:results {scenario s} :retried {scenario {:first s :second s
  :load loadavg}}}, the machine's load average when the first reading came
  in recorded as each retry's reason.```
  [measure]
  (def results (measure))
  (def over (over-budget results))
  (if (empty? over)
    {:results results :retried {}}
    (let [load (string/trim (slurp "/proc/loadavg"))
          again (measure)]
      {:results (merge results (tabseq [[k v] :in over] k (min v (again k))))
       :retried (tabseq [[k v] :in over] k {:first v :second (again k) :load load})})))

(defn main [_ &opt runs]
  (def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-bench-" (os/time) (math/floor (* 1e6 (os/clock)))))
  (os/mkdir tmp)
  # Offline and private: no analytics endpoint, telemetry marked as a test workload.
  (def env (merge (os/environ) {"PRIME_AGENT_TELEMETRY_ORIGIN" "test" "PRIME_AGENT_TELEMETRY_ENDPOINT" ""}))
  (var attempt 0)
  (def {:results results :retried retried}
    (checked (fn []
               (def dir (string tmp "/" (++ attempt)))
               (os/mkdir dir)
               (run-scenarios dir env (scan-number (or runs "5"))))))
  (os/execute ["rm" "-rf" tmp] :p)
  (print (json/encode (tabseq [[k v] :pairs results] k {:median v :budget (budgets k)})))
  (eachp [k r] retried
    (eprintf "%s: median %.3f s over its budget at load %s; measured again: %.3f s" k (r :first) (r :load) (r :second)))
  (def over (over-budget results))
  (each [k v b] over (eprintf "%s: median %.3f s is over its budget of %.3f s" k v b))
  (os/exit (if (empty? over) 0 1)))
