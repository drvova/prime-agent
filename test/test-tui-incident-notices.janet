# The agents view's incident notice (ported from pa-tui's
# incident_notice_tests.rs): derived notices, their time labels, the
# dismissal horizons, and the rotation-safe incremental read of
# logs/agent.jsonl.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/incident/entries :as entries)
(import ../src/tui/incident_notices :as notices)

(def base 1789597800000) # 2026-09-16T22:30:00Z
(def socket "/tmp/prime-agent-501/daemon.sock")
(defn- ago [ms] (entries/iso-time (- base ms)))
(defn- record [ms-ago msg &opt socket-path]
  (json/encode-string (merge {:ts (ago ms-ago) :level "warn" :component "coding-agent.daemon-supervisor" :msg msg}
                             (if socket-path {:socketPath socket-path :pid 15026} {}))))
(defn- entry [& args] (entries/parse-log-line (record ;args)))
(defn- timeout [minutes socket-path]
  (entry (* minutes 60000) "Supervisor command attach failed: Error: Timed out waiting for daemon worker response to attach\n    at Timeout._onTimeout (node:internal/timers:618:7)" socket-path))
(defn- start [minutes] (entry (* minutes 60000) (string "Prime Agent daemon supervisor e14de15c listening on " socket) socket))
(defn- crash [worker seconds]
  (record (* seconds 1000) (string "Session worker " worker " stderr: uncaught exception: Error: write EPIPE")))

(deftest each-subjects-timeout-burst-is-anchored-at-its-own-latest-timeout
  (def other "/tmp/prime-agent-501/daemon-other.sock")
  (def spaced "/tmp/prime-agent-501/daemon-spaced.sock")
  (def bursts (filter |(= ($ :kind) "timeout-burst")
                      (notices/derive [;(map |(timeout $ spaced) [200 190 180 30 29])
                                       ;(map (fn [[m s]] (timeout m s)) [[30 socket] [25 other] [20 socket] [5 other]])]
                                      base)))
  (is= @[[spaced (- base (* 180 60000))] [socket (- base (* 20 60000))] [other (- base (* 5 60000))]]
       (map |[($ :subject) ($ :time-ms)] (sort-by |($ :time-ms) bursts)))
  (is (string/find "3 command timeouts over 20m" ((find |(= ($ :subject) spaced) bursts) :text))))

(deftest an-update-restart-comes-only-from-repeated-successful-starts
  (def second-start (start 60))
  (is= @[{:kind "update-restart" :key (string "update-restart|" socket) :severity :info :subject socket
          :time-ms (second-start :time-ms) :text "daemon restarted for update at 21:30"}]
       (notices/derive [(start 120) second-start] base))
  (is= @[] (notices/derive [(start 60)] base))
  (is= @[] (notices/derive [(entry (* 30 60000) "Daemon supervisor startup failed: lock file is already being held by another process" socket)
                            (start 20)]
                           base)))

(deftest the-notice-time-reads-like-the-ts-labels
  (is= @["22:28" "9/15 22:30" "25/3/5 01:02"]
       (map |(notices/format-time $ base) [(- base 120000) (entries/timestamp-ms "2026-09-15T22:30:00.000Z")
                                           (entries/timestamp-ms "2025-03-05T01:02:03.000Z")])))

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-notices-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var logs 0)
(defn- log-path [] (def d (string tmp "/" (++ logs))) (os/mkdir d) (string d "/agent.jsonl"))
(defn- append-lines [path lines] (with [f (file/open path :a)] (file/write f (string/join lines "\n") "\n")))
(defn- timeout-line [minutes]
  (record (* minutes 60000) "Supervisor command attach failed: Error: Timed out waiting for daemon worker response to attach" socket))

(deftest a-dismissed-burst-comes-back-only-when-a-later-timeout-extends-it
  (def extended (log-path))
  (append-lines extended [(timeout-line 30) (timeout-line 29)])
  (def s (notices/make-state))
  (is (notices/refresh s extended base))
  (is (notices/dismiss s))
  (append-lines extended [(timeout-line 5)])
  (is (notices/refresh s extended base))
  (is= ["timeout-burst" (- base (* 5 60000))] [(get-in s [:notice :kind]) (get-in s [:notice :time-ms])])
  (def isolated (log-path))
  (append-lines isolated [(timeout-line 60) (timeout-line 59)])
  (def s2 (notices/make-state))
  (is (notices/refresh s2 isolated base))
  (is (notices/dismiss s2))
  (append-lines isolated [(timeout-line 5)])
  (is= false (notices/refresh s2 isolated base)))

(deftest the-rotated-log-bridges-the-first-read-and-a-rotation-mid-session
  # The .old's last line without a newline is read whole.
  (def p (log-path))
  (spit (string p ".old") (crash "5b1d3aeb91ee" 120))
  (spit p "")
  (def s (notices/make-state))
  (notices/refresh s p base)
  (is= "worker-crash" (get-in s [:notice :kind]))
  # A hard link: the .old is the live log's own generation, read once.
  (def same (log-path))
  (append-lines same [(record (* 600 60000) (string "Prime Agent daemon supervisor e14de15c listening on " socket) socket)])
  (os/link same (string same ".old"))
  (def s2 (notices/make-state))
  (notices/refresh s2 same base)
  (is= 1 (length (s2 :entries)))
  # The unread tail of a log that rotates out is read from the .old.
  (def mid (log-path))
  (append-lines mid [(crash "5b1d3aeb91ee" 60)])
  (def s3 (notices/make-state))
  (notices/refresh s3 mid base)
  (append-lines mid [(crash "9f2c7a44b021" 30)])
  (os/rename mid (string mid ".old"))
  (spit mid "")
  (notices/refresh s3 mid base)
  (is= "worker 9f2c7a44b021" (get-in s3 [:notice :subject])))

(deftest a-missing-log-keeps-its-offsets-and-the-notice-ages-out
  (def p (log-path))
  (append-lines p [(crash "5b1d3aeb91ee" 120)])
  (def s (notices/make-state))
  (is (notices/refresh s p base))
  (def read-to [(s :offset) (s :file-id)])
  (os/rm p)
  (is= false (notices/refresh s p base))
  (is= read-to [(s :offset) (s :file-id)])
  (is (notices/refresh s p (+ base notices/window-ms 1000)))
  (is= nil (s :notice)))

(deftest the-first-read-takes-the-tail-without-its-torn-leading-line
  (def p (log-path))
  (def filler (record (* 600 60000) "filler event for the tail bound"))
  (def lines (array/new-filled (inc (div notices/tail-bytes (length filler))) filler))
  (array/push lines (crash "5b1d3aeb91ee" 120))
  (def payload (string (string/join lines "\n") "\n"))
  (spit p payload)
  (def s (notices/make-state))
  (notices/refresh s p base)
  (is= ["worker 5b1d3aeb91ee" (length payload)] [(get-in s [:notice :subject]) (s :offset)]))

(os/execute ["rm" "-rf" tmp] :p)
(import ../src/tui/update_command :as update-command)

(deftest an-update-run-captures-its-output-and-leaves-no-descriptor-open
  (defn open-fds [] (length (os/dir "/proc/self/fd")))
  (def before (open-fds))
  (is= [0 "out\n" "err\n"] (update-command/run ["sh" "-c" "echo out; echo err >&2"] {"PATH" (os/getenv "PATH")}))
  (is= before (open-fds)))

(report)
