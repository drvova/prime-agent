# The hanging-sink guard for every launch path (AGENTS.md, "Performance and
# the critical path"): an analytics endpoint that accepts a connection and
# never answers must not delay a daemon's boot, a session's creation, the
# TUI's first paint or its ready prompt. Each test shows the delivery was
# really under way (the endpoint received the batch) while the launch had
# already finished, so it fails if any launch step awaits the worker.
(use ./harness)
(import ../src/runtime/daemon :as daemon)
(import ../src/runtime/runtime :as runtime)
(import ../src/telemetry :as tm)
(import ../perf/launch :as launch)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tlaunch-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(defn hanging-endpoint
  ```A loopback endpoint that reads every request and never answers. Returns
  {:url :received (fn [needle] true once a request held needle, within 10 s)
  :close}.```
  []
  (def seen @"")
  (def got (ev/chan 64))
  (def server (net/listen "127.0.0.1" "0"))
  (ev/go (fn []
           (try
             (net/accept-loop server
                              (fn [stream]
                                (while (def chunk (ev/read stream 4096))
                                  (buffer/push seen chunk)
                                  (unless (ev/full got) (ev/give got true)))))
             ([_] nil)))
         nil (ev/chan 1))
  {:url (string "http://127.0.0.1:" (in (net/localname server) 1) "/events")
   :received (fn [needle]
               (def deadline (+ (os/clock :monotonic) 10))
               (while (and (not (string/find needle seen)) (< (os/clock :monotonic) deadline))
                 (try (ev/with-deadline 0.5 (ev/take got)) ([_] nil)))
               (truthy? (string/find needle seen)))
   :close (fn [] (:close server))})

(def endpoint (hanging-endpoint))
(def hanging-env {"PRIME_AGENT_TELEMETRY_ENDPOINT" (endpoint :url) "PRIME_AGENT_TELEMETRY" "1"
                  "DO_NOT_TRACK" "" "PI_OFFLINE" ""})

(defn elapsed [f] (def t0 (os/clock :monotonic)) (f) (- (os/clock :monotonic) t0))

(deftest a-hanging-sink-never-delays-the-daemons-boot
  (def dir (fresh-dir "boot"))
  (var d nil)
  (def boot (elapsed (fn []
                       (set d (daemon/start dir :launch-env hanging-env))
                       ((daemon/connect dir) :close))))
  (is (< boot 1) (string "the boot took " boot " s"))
  # The boot's event went out and is still unanswered, and the daemon serves.
  (is ((endpoint :received) "worker_adoption"))
  (def c (daemon/connect dir))
  (is (< (elapsed (fn [] ((c :call) "sessions.list" {}))) 0.5))
  ((c :close))
  ((d :stop)))

(deftest a-hanging-sink-never-delays-a-sessions-creation
  (def dir (fresh-dir "create"))
  (def rt (runtime/make-runtime dir :launch-env hanging-env))
  (def first-create (elapsed (fn [] (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[]}))))
  (is (< first-create 1) (string "the create took " first-create " s"))
  (tm/flush-now (rt :telemetry))
  (is ((endpoint :received) "agent started"))
  # While that delivery hangs, the next session is created as fast.
  (def second-create (elapsed (fn [] (runtime/open-session rt "s2" {:create true :cwd tmp :model "faux" :script @[]}))))
  (is (< second-create 1) (string "the second create took " second-create " s"))
  (runtime/shutdown rt))

(deftest a-hanging-sink-never-delays-the-tuis-first-paint-or-its-ready-prompt
  # The same launch without delivery is the baseline: the hanging sink may
  # not add a delivery's worth of time (its request alone waits 1.5 s).
  (def env (merge (os/environ) {"PRIME_AGENT_TELEMETRY_ORIGIN" "test"}))
  (def base-dir (fresh-dir "tui-base"))
  (def hang-dir (fresh-dir "tui-hang"))
  (def base (defer (launch/stop-daemon base-dir) (launch/launch-tui base-dir (merge env {"DO_NOT_TRACK" "1"}))))
  (def hang (defer (launch/stop-daemon hang-dir) (launch/launch-tui hang-dir (merge env hanging-env))))
  (is ((endpoint :received) "\"startup\""))
  (is (< (- (hang :first-paint) (base :first-paint)) 1)
      (string/format "first paint %.3f s with the hanging sink, %.3f s without" (hang :first-paint) (base :first-paint)))
  (is (< (- (hang :ready) (base :ready)) 1)
      (string/format "ready %.3f s with the hanging sink, %.3f s without" (hang :ready) (base :ready))))

((endpoint :close))
(os/execute ["rm" "-rf" tmp] :p)
(report)
