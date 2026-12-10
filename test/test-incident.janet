# The incident classifier and its timeline report (ported from
# pa_types::incident's parse, classify and anomaly tests and pa-cli's
# incident report tests): the log lines, their events, the anomalies, and
# the report text over the 2026-09-10 crash and recovery fixture.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/incident/entries :as entries)
(import ../src/incident/classify :as classify)
(import ../src/incident/anomaly :as anomaly)
(import ../src/incident/report :as report)

(defn line "A JSON log line of `fields`." [& kvs] (json/encode-string (table ;kvs)))
(defn entry "The entry of a log line of `fields`." [& kvs] (entries/parse-log-line (line :level "warn" ;kvs)))
(defn events [es] (classify/collect es (classify/worker-pid-map es)))

(defn supervisor [ts msg & extra]
  (entry :ts ts :component "coding-agent.daemon-supervisor" :msg msg :pid 15026 ;extra))
(defn worker-start [ts socket pid]
  (entry :ts ts :component "coding-agent.daemon" :socketPath socket :pid pid
         :msg (string "Prime Agent daemon listening on " socket)))
(defn provider-failure [ts pid]
  (entry :ts ts :level "error" :component "ai.provider" :pid pid :msg "provider stream failure"
         :kind "rate_limit" :status 429))

(deftest timestamps-read-the-daemon-shapes-and-refuse-the-impossible
  (is= @[1789070400000 1789070400000 1788998400000 1789070400700 1789070400764 1789070520000 1789070520000 -1]
       (map entries/timestamp-ms ["2026-09-10T20:00:00.000Z" "2026-09-10T20:00:00Z" "2026-09-10" "2026-09-10T20:00:00.7Z"
                                  "2026-09-10T20:00:00.764Z" "2026-09-10T22:02+02:00" "2026-09-10T22:02+0200"
                                  "1969-12-31T23:59:59.999Z"]))
  (is= @[nil nil nil nil nil nil nil nil nil]
       (map entries/timestamp-ms ["not-a-timestamp" "" "2026-13-01" "2026-09-32" "2026-02-31T00:00:00Z"
                                  "2026-09-10T25:00:00Z" "2026-09-10T20:00:00." "2026-09-10T20:00:00+25:00"
                                  "2026-09-10T20:00:00+02:60"])))

(deftest a-log-line-reads-as-an-entry-with-defaults-and-malformed-lines-do-not
  (def r {:ts "2026-09-10T20:02:53.374Z" :level "error" :component "ai.provider" :pid 53615
          :msg "provider stream failure" :kind "rate_limit" :status 429})
  (is= {:time-ms 1789070573374 :level "error" :component "ai.provider" :pid 53615 :msg "provider stream failure"
        :fields r}
       (entries/parse-log-line (json/encode-string r)))
  (is= {:time-ms 1789070400000 :level "warn" :component "unknown" :msg "hi" :fields {:ts "2026-09-10T20:00:00Z" :msg "hi"}}
       (entries/parse-log-line `{"ts":"2026-09-10T20:00:00Z","msg":"hi"}`))
  (is= @[nil nil nil nil nil nil nil nil]
       (map entries/parse-log-line ["" "   " "this is not json" `{"noTs":true,"msg":"missing ts"}`
                                    `{"ts":123,"msg":"x"}` `{"ts":"garbage","msg":true}` `{"ts":"2026-09-10T20:00:00Z"}`
                                    `["an","array"]`])))

(deftest a-per-daemon-log-line-reads-as-a-supervisor-or-daemon-entry
  (is= {:time-ms 1789070559765 :level "warn" :component "coding-agent.daemon-supervisor"
        :msg "Supervisor command attach failed: Error: Timed out waiting for daemon worker response to attach" :fields {}}
       (entries/parse-daemon-log-line "[2026-09-10T20:02:39.765Z] supervisor: Supervisor command attach failed: Error: Timed out waiting for daemon worker response to attach"))
  (is= "coding-agent.daemon" ((entries/parse-daemon-log-line "[2026-09-10T20:23:24.945Z] uncaught exception: Error: write EPIPE") :component))
  (is= @[nil nil nil nil nil]
       (map entries/parse-daemon-log-line ["not a log line" "[not-a-timestamp] supervisor: msg" "[]"
                                           "[2026-09-10T20:00:00Z]   " "[2026-09-10T20:00:00Z] supervisor:"])))

(deftest provider-failures-go-to-the-worker-owning-the-pid-at-that-time
  (def a "/tmp/prime-agent-501/worker-98ed5cb228d2-aaaaaaaaaaaa.sock")
  (def b "/tmp/prime-agent-501/worker-98ed5cb228d2-bbbbbbbbbbbb.sock")
  (is= @["provider stream failure (rate_limit 429) for worker aaaaaaaaaaaa"
         "provider stream failure (rate_limit 429) for worker bbbbbbbbbbbb"]
       (map |($ :summary) (filter |(= ($ :event-class) "provider")
                                  (events [(worker-start "2026-09-10T20:00:00.000Z" a 53615)
                                           (provider-failure "2026-09-10T20:01:00.000Z" 53615)
                                           (worker-start "2026-09-10T21:00:00.000Z" b 53615)
                                           (provider-failure "2026-09-10T21:01:00.000Z" 53615)]))))
  # A later sighting is never evidence of ownership.
  (is= @["provider stream failure (rate_limit 429) for pid 53615"]
       (map |($ :summary) (filter |(= ($ :event-class) "provider")
                                  (events [(provider-failure "2026-09-10T10:00:00.000Z" 53615)
                                           (worker-start "2026-09-10T10:10:00.000Z" b 53615)])))))

(deftest worker-ids-read-from-unix-and-named-pipe-socket-paths
  (is= @["5b1d3aeb91ee" "5b1d3aeb91ee" nil nil]
       (map classify/worker-id-of-socket ["/tmp/prime-agent-501/worker-98ed5cb228d2-5b1d3aeb91ee.sock"
                                          `\\.\pipe\prime-agent-worker-98ed5cb228d2-5b1d3aeb91ee`
                                          "/tmp/prime-agent-501/daemon.sock" nil])))

(deftest a-same-component-restart-is-real-and-a-cross-component-copy-is-dropped
  (def socket "/tmp/prime-agent-501/worker-98ed5cb228d2-5b1d3aeb91ee.sock")
  (is= 2 (length (events [(worker-start "2026-09-10T20:00:00.000Z" socket 100)
                          (worker-start "2026-09-10T20:00:01.000Z" socket 200)])))
  (def crashed (events [(entry :ts "2026-09-10T20:23:24.945Z" :component "coding-agent.daemon" :socketPath socket :pid 53615
                               :msg "uncaught exception: Error: write EPIPE")
                        (supervisor "2026-09-10T20:23:24.945Z" "Session worker 5b1d3aeb91ee stderr: uncaught exception: Error: write EPIPE")]))
  (is= @[{:time-ms 1789071804945 :severity :critical :category :supervisor :event-class "worker-crash"
          :subject "worker 5b1d3aeb91ee" :summary "worker 5b1d3aeb91ee crashed: uncaught exception: Error: write EPIPE"
          :tokens ["5b1d3aeb91ee"]}]
       crashed))

(deftest command-failures-classify-by-their-error-body
  (each [msg class severity summary]
    [["Supervisor command attach failed: Error: Timed out waiting for daemon worker response to attach"
      "timeout" :error "command attach failed: timed out waiting for worker response"]
     ["Supervisor command list_agent_peers failed: Error: Worker authentication failed"
      "auth" :error "command list_agent_peers failed: worker authentication failed"]
     ["Supervisor command send_message failed: Error: Session worker is starting"
      "command-failure" :warn "command send_message failed: session worker is starting"]
     ["Supervisor command send_message failed: Error: the update is preparing an update for install"
      "command-failure" :info "command send_message failed: update restart in preparation"]
     ["Supervisor command send_message failed: Error: Unknown active session: aabbccddeeff"
      "command-failure" :warn "command send_message failed: unknown active session aabbccddeeff"]]
    (def [e] (events [(supervisor "2026-09-10T20:02:39.764Z" msg)]))
    (is= [class severity summary] [(e :event-class) (e :severity) (e :summary)]))
  (is= ["Faerie"] ((first (events [(supervisor "2026-09-10T20:02:39.764Z"
                                               `Supervisor command set_session_name failed: Error: Agent name "Faerie" is unavailable`)]))
                    :tokens)))

(deftest a-recovery-breakdown-ranks-and-caps-the-operations
  (def ops (string/join [;(array/new-filled 408 "tool_execution_start") ;(array/new-filled 62 "auto_retry_end")
                         ;(array/new-filled 47 "agent_end") ;(array/new-filled 16 "message_start")] ", "))
  (is= "worker 5b1d3aeb91ee recovered; 533 uncertain operations not replayed (tool_execution_start x408, auto_retry_end x62, agent_end x47, message_start x16)"
       ((first (events [(supervisor "2026-09-10T20:23:29.521Z" (string "Recovered worker 5b1d3aeb91ee without replaying uncertain operations: " ops))])) :summary))
  (is= "worker 5b1d3aeb91ee recovered; 6 uncertain operations not replayed (b x2, a x1, c x1, d x1, +1 more)"
       ((first (events [(supervisor "2026-09-10T20:23:29.521Z" "Recovered worker 5b1d3aeb91ee without replaying uncertain operations: b, b, a, c, d, e")])) :summary)))

(deftest passivation-tokens-skip-the-empty-name-and-stack-frames-are-noise
  (def [e] (events [(supervisor "2026-09-10T20:05:00.000Z" `Session worker 5b1d3aeb91ee stderr: Passivated idle child sessionId=feedface1234 name="" idleMinutes=5`)]))
  (is= [["5b1d3aeb91ee" "feedface1234"] "passivated idle child session feedface1234 (idle 5m)"] [(e :tokens) (e :summary)])
  (is= 1 (length (events [(supervisor "2026-09-10T20:23:24.945Z" "Session worker 5b1d3aeb91ee stderr: uncaught exception: Error: write EPIPE")
                          (supervisor "2026-09-10T20:23:24.946Z" "Session worker 5b1d3aeb91ee stderr:     at afterWriteDispatched (node:internal/stream_base_commons:159:15)")]))))

(deftest the-janet-daemons-own-lines-classify
  (is= @[[:critical "worker-crash" "session s1" "session s1 crashed: kernel crashed: boom"]
         [:info "recovery-replay" "session s1" "session s1 recovered (rebuilt from its transcript)"]
         [:error "recovery-failure" "session s1" "session s1 failed after 6 crashes in a row; not started again"]
         [:critical "worker-crash" "daemon" "daemon pid 42 was killed by signal 9; restarting (death 1/5 in a row)"]
         [:info "supervisor-stop" "daemon" "daemon stopping (shutdown); 2 active session(s) closed"]]
       (map |[($ :severity) ($ :event-class) ($ :subject) ($ :summary)]
            (events [(supervisor "2026-09-10T20:00:00.000Z" "Session s1 crashed: kernel crashed: boom")
                     (supervisor "2026-09-10T20:00:01.000Z" "Recovered session s1")
                     (supervisor "2026-09-10T20:00:02.000Z" "Session s1 failed after 6 crashes in a row")
                     (supervisor "2026-09-10T20:00:03.000Z" "Daemon pid 42 was killed by signal 9; restarting (death 1/5 in a row)")
                     (supervisor "2026-09-10T20:00:04.000Z" "Daemon stopping (shutdown); closing 2 active session(s)")]))))

(defn- timeout-event [subject t] {:time-ms t :severity :error :category :supervisor :event-class "timeout"
                                  :subject subject :summary (string subject " timeout") :tokens []})
(defn- burst-event [subject t] {:time-ms t :severity :warn :category :supervisor :event-class "command-failure"
                                :subject subject :summary (string subject " failure " t) :tokens []})
(def base 1789070400000)
(def minute 60000)

(deftest durations-and-anomalies-report-the-cluster-span
  (is= @["1s" "1s" "3s" "2m" "19m18s" "10m7s" "1h1m" "24h"]
       (map anomaly/format-duration [0 999 2500 120000 1158000 607000 3700000 86400000]))
  (def a "/tmp/prime-agent-501/daemon.sock")
  (def b "/tmp/other/daemon.sock")
  (def found (anomaly/compute [;(map |(timeout-event a (+ base (* $ minute))) [2 8 9 21])
                               ;(map |(timeout-event b (+ base (* $ minute))) [3 10 30])]))
  (is= @[[(+ base (* 2 minute)) (string a ": 4 command timeouts over 19m")]
         [(+ base (* 3 minute)) (string b ": 3 command timeouts over 27m")]]
       (map |[($ :time-ms) ($ :summary)] found)))

(deftest isolated-failures-never-merge-bursts-surface-and-session-gaps-are-flagged
  (def day 86400000)
  (def s "/tmp/prime-agent-501/daemon.sock")
  (is= @[] (anomaly/compute [(burst-event s base) (burst-event s (+ base (* 2 day))) (burst-event s (+ base (* 4 day)))
                             (timeout-event s base) (timeout-event s (+ base (* 2 day)))]))
  (is= @[(string s ": 3 warnings/errors over 2m")]
       (map |($ :summary) (anomaly/compute (map |(burst-event s (+ base (* $ minute))) [1 2 3]))))
  (is= @[{:time-ms (+ base (* 5 minute)) :severity :warn :category :anomaly :event-class "anomaly"
          :subject "session aabbccddeeff" :summary "session aabbccddeeff: 25m event gap (no logged events)" :tokens []}]
       (anomaly/compute (map |(burst-event "session aabbccddeeff" (+ base (* $ minute))) [0 5 30]))))

(deftest the-latest-stall-timeout-follows-the-densest-cluster
  (def events (map |(timeout-event "spaced" (- base (* $ minute))) [200 190 180 30 29]))
  (is= @{"spaced" (- base (* 180 minute))} (anomaly/latest-stall-timeout events)))

# ------------------------------------------------------------------
# The report

(def since 1789070400000)
(def until 1789072200000)
(defn- report-of [lines &opt opts]
  (report/build (keep entries/parse-log-line lines) (merge {:since-ms since :until-ms until} (or opts {}))))
(defn- sup-line [ts msg] (line :ts ts :level "warn" :component "coding-agent.daemon-supervisor" :msg msg :pid 15026
                               :socketPath "/tmp/prime-agent-501/daemon.sock"))

(defn- fixture
  "The 2026-09-10 crash and recovery: attach timeouts, the EPIPE crash, the recovery's held backlog."
  []
  (def crashed "/tmp/prime-agent-501/worker-98ed5cb228d2-5b1d3aeb91ee.sock")
  (def out @[(line :ts "2026-09-10T19:42:09.064Z" :level "warn" :component "coding-agent.daemon" :socketPath crashed
                   :pid 53615 :msg (string "Prime Agent daemon listening on " crashed))])
  (each ts ["2026-09-10T20:02:39.764Z" "2026-09-10T20:08:37.410Z" "2026-09-10T20:09:16.853Z" "2026-09-10T20:21:53.062Z"]
    (array/push out (sup-line ts "Supervisor command attach failed: Error: Timed out waiting for daemon worker response to attach\n    at Timeout._onTimeout (node:internal/timers:618:7)")))
  (array/push out (sup-line "2026-09-10T20:02:33.708Z" "Failed to catch up client daemon-client:ac0fbf2a for dcdced964c0d: Error: Timed out waiting for daemon worker response to attach"))
  (each ts ["2026-09-10T20:04:50.397Z" "2026-09-10T20:11:29.190Z" "2026-09-10T20:14:57.615Z"]
    (array/push out (sup-line ts "Failed to catch up client daemon-client:dc5ad892 for 2339fb7da605: Error: Timed out waiting for daemon worker response to attach")))
  (array/push out (sup-line "2026-09-10T20:21:58.137Z" "Could not list heartbeats from a worker: Timed out waiting for daemon worker response to heartbeats_list"))
  (array/push out (sup-line "2026-09-10T20:02:30.000Z" "Supervisor command list_agent_peers failed: Error: Worker authentication failed\n    at handleCommand (chunk.js:1:1)"))
  (for i 0 30
    (array/push out (line :ts (string/format "2026-09-10T20:%02d:%02d.000Z" (+ 2 (div i 2)) (mod i 60)) :level "error"
                          :component "ai.provider" :pid 53615 :msg "provider stream failure"
                          :kind (if (zero? (mod i 5)) "server_error" "rate_limit") :status (if (zero? (mod i 5)) 504 429))))
  (array/push out (line :ts "2026-09-10T20:23:24.945Z" :component "coding-agent.daemon" :socketPath crashed :pid 53615
                        :msg "uncaught exception: Error: write EPIPE\n    at afterWriteDispatched (node:internal/stream_base_commons:159:15)"))
  (array/push out (sup-line "2026-09-10T20:23:24.945Z" "Session worker 5b1d3aeb91ee stderr: uncaught exception: Error: write EPIPE"))
  (array/push out (sup-line "2026-09-10T20:23:24.946Z" "Session worker 5b1d3aeb91ee stderr:     at afterWriteDispatched (node:internal/stream_base_commons:159:15)"))
  (array/push out (sup-line "2026-09-10T20:23:29.521Z"
                            (string "Recovered worker 5b1d3aeb91ee without replaying uncertain operations: "
                                    (string/join [;(array/new-filled 408 "tool_execution_start") ;(array/new-filled 62 "auto_retry_end")
                                                  ;(array/new-filled 47 "agent_end") ;(array/new-filled 16 "message_start")] ", "))))
  (array/push out (sup-line "2026-09-10T20:23:39.520Z" "Could not adopt worker 5b1d3aeb91ee: Error: Session worker process is no longer running"))
  out)

(deftest the-report-reconstructs-the-incident-narrative
  (def text (report-of (fixture)))
  (each want ["command attach failed: timed out waiting for worker response (x4, until 09-10 20:21:53)"
              "client catch-up failed for session 2339fb7da605: Timed out waiting for daemon worker response to attach (x3, until 09-10 20:14:57)"
              "command list_agent_peers failed: worker authentication failed"
              "09-10 20:23:24  critical  worker 5b1d3aeb91ee crashed: uncaught exception: Error: write EPIPE"
              "worker 5b1d3aeb91ee recovered; 533 uncertain operations not replayed (tool_execution_start x408, auto_retry_end x62, agent_end x47, message_start x16)"
              "could not adopt worker 5b1d3aeb91ee: Session worker process is no longer running"
              "/tmp/prime-agent-501/daemon.sock: 5 command timeouts over 19m18s"
              "session 2339fb7da605: 3 command timeouts over 10m7s"
              "provider stream failure (rate_limit 429) for worker 5b1d3aeb91ee (x24"
              "provider stream failure (server_error 504) for worker 5b1d3aeb91ee (x6"]
    (is (string/find want text) want))
  (is= 1 (length (string/find-all "crashed" text))))

(deftest the-report-keeps-its-window-and-filters-by-session-prefix
  (def windowed (report-of (fixture) {:since-ms 1789070700000 :until-ms 1789071000000}))
  (is (string/find "command attach failed: timed out waiting for worker response (x2, until 09-10 20:09:16)" windowed))
  (is (not (string/find "write EPIPE" windowed)))
  (def filtered (report-of (fixture) {:session "2339fb7"}))
  (is (string/find "session 2339fb7da605: 3 command timeouts over 10m7s" filtered))
  (is (string/find "Session filter: 2339fb7" filtered))
  (is (not (string/find "command attach failed: timed out" filtered)))
  (is (not (string/find "dcdced964c0d" filtered)))
  (is (string/find `reference session "deadbeef1234"` (report-of (fixture) {:session "deadbeef1234"})))
  # An empty passivation name matches no filter.
  (is (string/find `reference session "aabbccddeeff"`
                   (report-of [(line :ts "2026-09-10T20:05:00.000Z" :level "warn" :component "coding-agent.daemon"
                                     :socketPath "/tmp/prime-agent-501/worker-98ed5cb228d2-5b1d3aeb91ee.sock" :pid 53615
                                     :msg `Passivated idle child sessionId=feedface1234 name="" idleMinutes=5`)]
                              {:session "aabbccddeeff"})))
  (is (string/find `Agent name "Faerie" is unavailable`
                   (report-of [(line :ts "2026-09-10T20:05:00.000Z" :level "warn" :component "coding-agent.daemon"
                                     :socketPath "/tmp/prime-agent-501/worker-98ed5cb228d2-5b1d3aeb91ee.sock" :pid 53615
                                     :msg `daemon command "set_session_name" failed: Error: Agent name "Faerie" is unavailable`)]
                              {:session "Faerie"}))))

(deftest the-report-layout-matches-the-ts-shape
  (is= (string/join ["Prime Agent incident timeline"
                     "Window: 09-10 20:00:00 → 09-10 20:30:00 UTC (30m)"
                     ""
                     "Supervisor events"
                     "  09-10 20:00:05  info      daemon supervisor listening"
                     ""
                     "Session anomalies"
                     "  (none)"
                     ""
                     "Recovery"
                     "  (none)"] "\n")
       (report-of [(sup-line "2026-09-10T20:00:05.000Z" "Prime Agent daemon supervisor e14de15c listening on /tmp/prime-agent-501/daemon.sock")])))

# ------------------------------------------------------------------
# The command: options, window, sources

(import ../src/cli/incident :as incident)

(def now 1789597800000) # 2026-09-16T22:30:00Z

(deftest options-read-separated-and-attached-values-and-refuse-the-rest
  (is= {:since "20:02" :until "21:00" :session "abc"}
       (incident/parse-options ["--since" "20:02" "--until=21:00" "--session" "abc"]))
  (is= {} (incident/parse-options []))
  (is= @[[:error "Unknown option for incident: --json"] [:error "Unknown option for incident: extra"]
         [:error "Option --since requires a value."] [:error "Option --since requires a value."]
         [:error "Option --since requires a value."] [:error "Option --session requires a value."]]
       (map incident/parse-options [["--json"] ["extra"] ["--since"] ["--since" ""] ["--since="] ["--session" "  "]])))

(deftest time-bounds-read-iso-dates-and-bare-times-as-utc
  (is= @[(entries/timestamp-ms "2026-09-16T20:02:00Z") (entries/timestamp-ms "2026-09-16T00:00:00Z")
         (entries/timestamp-ms "2026-09-16T20:02:00Z") (entries/timestamp-ms "2026-09-16T20:02:39.764Z")
         (entries/timestamp-ms "2026-09-16T20:02:39.700Z") (entries/timestamp-ms "2026-09-16T14:17:00Z")
         (entries/timestamp-ms "2026-09-16T15:02:00Z")]
       (map |(incident/parse-time-bound $ now "--since")
            ["2026-09-16T20:02" "2026-09-16" "20:02" "2026-09-16T20:02:39.764" "2026-09-16T20:02:39.7"
             "2026-09-16T20:02+05:45" "2026-09-16T20:02+05"]))
  (each garbage ["yesterday" "2026-13-01" "2026-09-32" "25:00" "2026-09-16T" "2026-02-31" "2026-09-16T25:00"
                 "2026-09-16T20:99" "2026-09-16T20:02+00:60" "2026-09-16T20:02+24:00"]
    (is= [:error (string "Invalid time for --since: \"" garbage "\". Use \"2026-09-16T20:02\", \"2026-09-16\", or \"20:02\" (today, UTC).")]
         (incident/parse-time-bound garbage now "--since")))
  (is= [:error "--until requires a time."] (incident/parse-time-bound "  " now "--until")))

(deftest the-window-defaults-to-a-day-and-refuses-unordered-bounds
  (is= {:since-ms (- now incident/default-window-ms) :until-ms now} (incident/resolve-window {} now))
  (is= [:error "--until must be after --since."]
       (incident/resolve-window {:since "2026-09-10T20:30" :until "2026-09-10T20:00"} now)))

(deftest daemon-log-file-names-match-the-hash-suffix
  (is= @[true true true false false false false true]
       (map incident/daemon-log-name? ["daemon.sock.98ed5cb2.log" "old-sock.a1b2c3d4.log" "prime-daemon.a1b2c3d4.log"
                                       "agent.jsonl" "agent.jsonl.old" "daemon.sock.log" "daemon.sock.98ED5CB2.log"
                                       ".98ed5cb2.log"])))

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-incident-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var dirs 0)
(defn- agent-dir [] (def d (string tmp "/" (++ dirs))) (os/mkdir d) (os/mkdir (string d "/logs")) d)
(defn- run-text [dir args]
  (def out @"")
  (def code (with-dyns [:out out] (incident/run args dir now {"NO_COLOR" "1"})))
  [code (string out)])
(def window ["--since" "2026-09-10T20:00" "--until" "2026-09-10T20:30"])

(deftest malformed-lines-and-a-torn-multibyte-tail-are-skipped-not-fatal
  (def dir (agent-dir))
  (spit (string dir "/logs/agent.jsonl")
        (string "this is not json\n" `{"noTs":true,"msg":"missing ts"}` "\n"
                (sup-line "2026-09-10T20:02:39.764Z" "Session worker 5b1d3aeb91ee stderr: uncaught exception: Error: write EPIPE") "\n"
                `{"ts":"2026-09-10T20:06:00.000Z","msg":"daemon restarting ` "\xE2\x9A"))
  (def [code text] (run-text dir window))
  (is= 0 code)
  (is (string/find "worker 5b1d3aeb91ee crashed: uncaught exception: Error: write EPIPE" text) text)
  (is (string/find (string "Source: " dir "/logs/agent.jsonl (4 lines scanned, 1 events in window, 3 unreadable skipped)") text) text))

(deftest the-newest-per-daemon-log-is-the-fallback-and-a-parsing-agent-log-wins
  (def dir (agent-dir))
  (spit (string dir "/logs/old-sock.a1b2c3d4.log")
        "[2026-09-09T10:00:00.000Z] supervisor: Daemon supervisor startup failed: Error: Lock file is already being held\n")
  (spit (string dir "/logs/daemon.sock.98ed5cb2.log")
        (string/join ["[2026-09-10T20:00:05.000Z] supervisor: Daemon supervisor startup failed: Error: Lock file is already being held"
                      "[2026-09-10T20:23:29.521Z] supervisor: Recovered worker 5b1d3aeb91ee without replaying uncertain operations: tool_execution_start, agent_end"] "\n"))
  # A directory matching the pattern, newer than both, is never the pick.
  (os/mkdir (string dir "/logs/daemon.sock.deadbeef.log"))
  (os/execute ["touch" "-d" "@2000000000" (string dir "/logs/daemon.sock.deadbeef.log")] :p)
  (os/execute ["touch" "-d" "@1900000000" (string dir "/logs/daemon.sock.98ed5cb2.log")] :p)
  (spit (string dir "/logs/agent.jsonl") "\n")
  (def [_ text] (run-text dir window))
  (is (string/find "daemon.sock.98ed5cb2.log" text) text)
  (is (string/find "supervisor startup blocked: another daemon holds the lock" text) text)
  (is (string/find "worker 5b1d3aeb91ee recovered; 2 uncertain operations not replayed (agent_end x1, tool_execution_start x1)" text) text)
  (spit (string dir "/logs/agent.jsonl") (string (sup-line "2026-09-11T20:00:00.000Z" "Recovered session s1") "\n"))
  (def [_ structured] (run-text dir window))
  (is (string/find "/logs/agent.jsonl (1 lines scanned, 0 events in window)" structured) structured)
  (is (not (string/find "98ed5cb2" structured)) structured))

(deftest missing-logs-and-usage-errors-are-reported
  (def dir (agent-dir))
  (is= [0 (string "No daemon logs found under " dir "/logs.\n")] (run-text dir []))
  (def err @"")
  (is= 1 (with-dyns [:err err] (incident/run ["--json"] dir now {})))
  (is= "Error: Unknown option for incident: --json\nRun \"prime-agent help incident\" for usage.\n" (string err)))

# ------------------------------------------------------------------
# The writer and the daemon's lines

(import ../src/agent_log :as agent-log)
(import ../src/runtime/daemon :as daemon)

(deftest the-log-is-private-keeps-its-reserved-keys-and-rotates-past-its-cap
  (def dir (agent-dir))
  (def file (agent-log/path dir))
  (os/rm (string dir "/logs"))
  (is= nil (agent-log/append dir "warn" "coding-agent.session" "first" {:msg "a field's msg" :pid -1 :kind "x"}))
  (def rec (entries/parse-log-line (string/trim (slurp file))))
  (is= ["warn" "coding-agent.session" "first" "x" 8r600]
       [(rec :level) (rec :component) (rec :msg) (get-in rec [:fields :kind]) (os/stat file :int-permissions)])
  (is (not= -1 (rec :pid)))
  # A sparse file past the cap: the next line starts a new log.
  (os/execute ["truncate" "-s" (string (inc agent-log/max-bytes)) file] :p)
  (agent-log/append dir "info" "c" "after")
  (is= [(inc agent-log/max-bytes) "after"]
       [(os/stat (string file ".old") :size) ((entries/parse-log-line (string/trim (slurp file))) :msg)]))

(deftest the-daemon-logs-its-start-a-refused-start-its-failed-commands-and-its-stop
  (def dir (agent-dir))
  (def d (daemon/start dir))
  (protect (daemon/start dir))
  (def c (daemon/connect dir))
  (protect ((c :call) "no.such.method" {}))
  (def events (c :events))
  ((c :call) "subscribe" {:topic "system/closing"})
  ((c :call) "daemon.shutdown" {:reason "update" :estSeconds 7})
  (var closing nil)
  (ev/with-deadline 20
    (while (def f (ev/take events)) (when (= (f :event) "system/closing") (set closing (f :data)))))
  (is= {:reason "update" :payload {:resume true :updateId "" :estSeconds 7 :sessions []}} closing)
  (ev/with-deadline 20 (while (not (d :finished)) (ev/sleep 0.01)))
  (def lines (map entries/parse-log-line (filter |(not (empty? $)) (string/split "\n" (slurp (agent-log/path dir))))))
  (is= @["coding-agent.daemon-supervisor"] (distinct (map |($ :component) lines)))
  (is= @[["info" "supervisor-start" "daemon supervisor listening"]
         ["warn" "supervisor-start" "supervisor startup blocked: another daemon holds the lock"]
         ["warn" "command-failure" "command no.such.method failed: unknown method no.such.method"]
         ["info" "supervisor-stop" "daemon stopping (update); 0 active session(s) closed"]]
       (map |(let [[e] (classify/collect [$] {})] [($ :level) (e :event-class) (e :summary)]) lines)))

(import ../src/runtime/runtime :as runtime)

(deftest a-daemon-sessions-provider-failure-is-a-line-the-timeline-reads
  (def dir (agent-dir))
  (def d (daemon/start dir))
  (defer ((d :stop))
    (def rt (d :runtime))
    (runtime/open-session rt "p1" {:create true :cwd dir :model "faux"
                                   :script @[{:error "https://faux.test returned 429: slow down"}]})
    (runtime/wait-task rt ((runtime/prompt rt "p1" "hi") :id) 20)
    (def lines (keep entries/parse-log-line (string/split "\n" (slurp (agent-log/path dir)))))
    (def failures (filter |(= ($ :component) "ai.provider") lines))
    (is= @[["error" "provider stream failure" "rate_limit" 429 "p1"]]
         (map |[($ :level) ($ :msg) (get-in $ [:fields :kind]) (get-in $ [:fields :status]) (get-in $ [:fields :sessionId])] failures))
    (is= ["provider" (string "provider stream failure (rate_limit 429) for pid " ((first failures) :pid))]
         (let [[e] (classify/collect failures {})] [(e :event-class) (e :summary)]))))

(os/execute ["rm" "-rf" tmp] :p)

(report)
