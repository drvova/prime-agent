# The hanging-sink guard for every launch path (AGENTS.md, "Performance and
# the critical path"): an analytics endpoint that accepts a connection and
# never answers must not delay a daemon's boot, a session's creation, the
# TUI's first paint or its ready prompt, a print or json run's answer, the
# rpc and acp modes' first replies, nor a daemon command's answer. Each test
# shows the delivery was really under way (the endpoint received the batch)
# while the launch had already finished, so it fails if any launch step
# awaits the worker; a process that ends gives its last delivery a bounded
# wait and exits.
(use ./harness)
(import ../src/runtime/daemon :as daemon)
(import ../src/runtime/runtime :as runtime)
(import ../src/telemetry :as tm)
(import ../perf/launch :as launch)
(import ../src/std/json :as json)
(import ../src/std/deadline :as deadline)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tlaunch-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(defn hanging-endpoint
  ```A loopback endpoint that reads every request and never answers. Returns
  {:url :mark (fn [] where the bytes received so far end) :received (fn
  [needle &opt from] true once a request held needle past mark `from`, within
  10 s) :close}. :host (127.0.0.1 by default) is where it listens and what
  its url names, :scheme (http by default) its url's scheme: under https
  a client's TLS handshake is read and never answered.```
  [&named host scheme]
  (def host (or host "127.0.0.1"))
  (def seen @"")
  (def got (ev/chan 64))
  (def server (net/listen host "0"))
  (ev/go (fn []
           (try
             (net/accept-loop server
                              (fn [stream]
                                (while (def chunk (ev/read stream 4096))
                                  (buffer/push seen chunk)
                                  (unless (ev/full got) (ev/give got true)))))
             ([_] nil)))
         nil (ev/chan 1))
  {:url (string (or scheme "http") "://" host ":" (in (net/localname server) 1) "/events")
   :mark (fn [] (length seen))
   :received (fn [needle &opt from]
               (def deadline (+ (os/clock :monotonic) 10))
               (while (and (not (string/find needle seen (or from 0))) (< (os/clock :monotonic) deadline))
                 (try (ev/with-deadline 0.5 (ev/take got)) ([_] nil)))
               (truthy? (string/find needle seen (or from 0))))
   :close (fn [] (:close server))})

(def endpoint (hanging-endpoint))
# The delivery hangs for 30 s (PRIME_AGENT_TELEMETRY_TIMEOUT): a launch step
# that awaited it would lag by far more than a loaded machine's noise, so the
# bounds below leave that noise several seconds.
(def hang-seconds 30)
(def slack "Seconds a launch may lag its bound or baseline under load." 6)
(def hanging-env {"PRIME_AGENT_TELEMETRY_ENDPOINT" (endpoint :url) "PRIME_AGENT_TELEMETRY" "1"
                  "PRIME_AGENT_TELEMETRY_TIMEOUT" (string hang-seconds)
                  "DO_NOT_TRACK" "" "PI_OFFLINE" ""})

(defn elapsed [f] (def t0 (os/clock :monotonic)) (f) (- (os/clock :monotonic) t0))

(deftest a-hanging-sink-never-delays-the-daemons-boot
  (def dir (fresh-dir "boot"))
  (var d nil)
  (def boot (elapsed (fn []
                       (set d (daemon/start dir :launch-env hanging-env))
                       ((daemon/connect dir) :close))))
  (is (< boot slack) (string "the boot took " boot " s"))
  # The boot's event went out and is still unanswered, and the daemon serves.
  (is ((endpoint :received) "worker_adoption"))
  (def c (daemon/connect dir))
  (is (< (elapsed (fn [] ((c :call) "sessions.list" {}))) slack))
  ((c :close))
  ((d :stop)))

(deftest a-hanging-sink-never-delays-a-sessions-creation
  (def dir (fresh-dir "create"))
  (def rt (runtime/make-runtime dir :launch-env hanging-env))
  (def first-create (elapsed (fn [] (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[]}))))
  (is (< first-create slack) (string "the create took " first-create " s"))
  (tm/flush-now (rt :telemetry))
  (is ((endpoint :received) "agent started"))
  # While that delivery hangs, the next session is created as fast.
  (def second-create (elapsed (fn [] (runtime/open-session rt "s2" {:create true :cwd tmp :model "faux" :script @[]}))))
  (is (< second-create slack) (string "the second create took " second-create " s"))
  (runtime/shutdown rt))

(deftest a-hanging-sink-never-delays-the-tuis-first-paint-or-its-ready-prompt
  # The same launch without delivery is the baseline: the hanging sink may
  # not add a delivery's worth of time.
  (def env (merge (os/environ) {"PRIME_AGENT_TELEMETRY_ORIGIN" "test"}))
  (def base-dir (fresh-dir "tui-base"))
  (def hang-dir (fresh-dir "tui-hang"))
  (def base (defer (launch/stop-daemon base-dir) (launch/launch-tui base-dir (merge env {"DO_NOT_TRACK" "1"}))))
  (def hang (defer (launch/stop-daemon hang-dir) (launch/launch-tui hang-dir (merge env hanging-env))))
  (is ((endpoint :received) "\"startup\""))
  (is (< (- (hang :first-paint) (base :first-paint)) slack)
      (string/format "first paint %.3f s with the hanging sink, %.3f s without" (hang :first-paint) (base :first-paint)))
  (is (< (- (hang :ready) (base :ready)) slack)
      (string/format "ready %.3f s with the hanging sink, %.3f s without" (hang :ready) (base :ready))))

(def- read-bound "Seconds a launch's output and exit are waited for." 120)

(defn launch
  ```Run bin/prime-agent with `args` on agent dir `dir` under launch
  environment `env`, writing `input` lines to its stdin (line i once
  i needles were seen). Returns
  {:marks [s ...] :exit s :code n}: the seconds from exec at which each of
  `needles` appeared on stdout, in order, and when the process exited.
  stdin closes at once without input, else once every needle was seen.```
  [args dir env needles &named input]
  (def input (or input []))
  (def t0 (os/clock :monotonic))
  (def p (os/spawn [(or (dyn *executable*) "janet") launch/bin ;args]
                   :pe (merge (os/environ) env {"PRIME_AGENT_DIR" dir "HOME" tmp
                                                "PRIME_AGENT_TELEMETRY_ORIGIN" "test"
                                                :in :pipe :out :pipe :err :pipe})))
  (def seen @"")
  (def marks @[])
  (var fed 0)
  (var open true)
  (defn feed []
    (while (and (< fed (length input)) (<= fed (length marks)))
      (ev/write (p :in) (string (input fed) "\n"))
      (++ fed))
    (when (and open (= fed (length input)) (or (empty? input) (= (length marks) (length needles))))
      (set open false)
      (:close (p :in))))
  (feed)
  # The bounds only end a hung run: the guard compares a launch with its
  # baseline, and under a loaded full suite a print run's turn has taken
  # longer than 30 s (the read cut off then was the W13 "empty print run").
  (def found (deadline/within read-bound
               (fn []
                 (var chunk true)
                 (while (and chunk (< (length marks) (length needles)))
                   (set chunk (ev/read (p :out) 4096))
                   (when chunk (buffer/push seen chunk))
                   (while (and (< (length marks) (length needles))
                               (string/find (needles (length marks)) seen))
                     (array/push marks (- (os/clock :monotonic) t0))
                     (feed))))))
  (def code (deadline/within read-bound (fn [] (os/proc-wait p))))
  (def exit (- (os/clock :monotonic) t0))
  # A read cut off by its deadline says so: a launch slower than it (under
  # load) is not a run that exited without its output.
  (unless (= (length marks) (length needles))
    (errorf "%j printed %j of %j (%s, exit %v): %s" args (string seen) needles
            (if (= found :timed-out) (string "read timed out after " read-bound " s") "output ended") code (string (ev/read (p :err) :all))))
  {:marks marks :exit exit :code code})

(def quiet-env {"DO_NOT_TRACK" "1"})

(defn guard-launch
  ```A launch path's guard: `run` (fn [env] launch result) with delivery off
  is the baseline; with the hanging sink every mark may not lag it by a
  delivery's worth of time, the endpoint receives `event`, and the
  process still exits within its bounded last delivery. :sink names
  another hanging endpoint and the environment that sends to it, and
  `event` is then the text it must receive.```
  [what event run &named sink]
  (def [to env needle] (if sink [(sink :endpoint) (sink :env) event] [endpoint hanging-env (string/format "%j" event)]))
  (def base (run quiet-env))
  # Only what this launch sent counts: an earlier test's batch holds the same event.
  (def from ((to :mark)))
  (def hang (run env))
  (is ((to :received) needle from) (string what ": the endpoint received no " event))
  (for i 0 (length (base :marks))
    (is (< (- ((hang :marks) i) ((base :marks) i)) slack)
        (string/format "%s: mark %d at %.3f s with the hanging sink, %.3f s without"
                       what i ((hang :marks) i) ((base :marks) i))))
  # The last delivery waits at most 2 s (telemetry `shutdown`), then the process exits.
  (is (< (- (hang :exit) (base :exit)) (+ 2 slack))
      (string/format "%s: exit at %.3f s with the hanging sink, %.3f s without" what (hang :exit) (base :exit)))
  (is= [0 0] [(base :code) (hang :code)]))

(def script (launch/script-file tmp))

(deftest a-hanging-sink-never-delays-a-print-runs-answer
  (guard-launch "print" "agent run completed"
                (fn [env] (launch ["-p" "--model" "faux" "--script" script "go"] (fresh-dir "print") env ["done"]))))

(deftest a-hanging-tls-endpoint-by-name-never-delays-a-print-runs-answer
  # The real endpoint as far as loopback stands in for it: an https url on a
  # host name (resolved, then the TLS handshake, on the delivery's thread),
  # the analytics path, and a server that takes the connection and never
  # answers the handshake, as a black-holed analytics host leaves a client
  # waiting. The handshake's ClientHello names the host (SNI).
  (def tls (hanging-endpoint :host "localhost" :scheme "https"))
  (defer ((tls :close))
    (def url (string/replace "/events" "/api/v1/agent-analytics/events" (tls :url)))
    (guard-launch "print over tls" "localhost"
                  (fn [env] (launch ["-p" "--model" "faux" "--script" script "go"] (fresh-dir "print-tls") env ["done"]))
                  :sink {:endpoint tls :env (merge hanging-env {"PRIME_AGENT_TELEMETRY_ENDPOINT" url})})))

(deftest a-hanging-sink-never-delays-a-json-runs-events
  (guard-launch "json" "agent run completed"
                (fn [env] (launch ["--mode" "json" "--model" "faux" "--script" script "go"] (fresh-dir "json") env
                                  ["\"type\":\"session\"" "\"type\":\"turn_end\""]))))

(deftest a-hanging-sink-never-delays-the-rpc-modes-replies
  (def create (json/encode {:id 1 :method "session.create" :params {:cwd tmp :model "faux" :script [{:text "done"}]}}))
  (guard-launch "rpc" "agent started"
                (fn [env] (launch ["--mode" "rpc"] (fresh-dir "rpc") env ["\"id\":1"] :input [create]))))

(deftest a-hanging-sink-never-delays-the-acp-modes-replies
  (def init (json/encode {:jsonrpc "2.0" :id 1 :method "initialize" :params {:protocolVersion 1}}))
  (def new (json/encode {:jsonrpc "2.0" :id 2 :method "session/new" :params {:cwd tmp :mcpServers []}}))
  (guard-launch "acp" "agent started"
                (fn [env] (launch ["--mode" "acp"] (fresh-dir "acp") env ["\"protocolVersion\"" "\"sessionId\""]
                                  :input [init new]))))

(deftest a-hanging-sink-never-delays-a-daemon-commands-answer
  # The daemon boots under the hanging sink; a daemon command answers while its delivery hangs.
  (def dir (fresh-dir "commands"))
  (def from ((endpoint :mark)))
  (def d (daemon/start dir :launch-env hanging-env))
  (defer ((d :stop))
    (is ((endpoint :received) "worker_adoption" from))
    (def r (launch ["sessions"] dir hanging-env ["No"]))
    (is (< (first (r :marks)) slack) (string/format "the command answered at %.3f s" (first (r :marks))))
    (is= 0 (r :code))))

((endpoint :close))
(os/execute ["rm" "-rf" tmp] :p)
(report)
