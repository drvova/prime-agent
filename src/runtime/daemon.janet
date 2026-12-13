# `--mode daemon`: one runtime per agent dir, served on loopback.
#
# Janet 1.37 cannot listen on a Unix socket here (it sets SO_REUSEPORT, which
# Unix sockets refuse), so the daemon listens on 127.0.0.1 and writes its
# port to <endpoint>.port and a random token to <endpoint>.token (mode
# 0600), the endpoint <dir>/daemon unless --daemon-socket (or
# PRIME_AGENT_DAEMON_SOCKET) names another: a client's first line must be
# {"method":"hello","params":{"token"}}.
# One daemon holds an agent dir (its lease on <dir>/daemon, src/lease.janet). At
# boot it revives the sessions with unfinished work.
#
# A stop (`daemon.shutdown`, or the process's stop signal) answers first,
# tells every client (`system/closing {reason}`, live only), ends their
# connections, and cuts each root session's running turn off with the
# continuation prompt queued at the front of its queue, which the next
# daemon runs (runtime/shutdown :continue-turns).

(import ../locked_file :as locked-file)
(import ../std/json :as json)
(import ../lease :as lease)
(import ../log :as log)
(import ../boot_import :as boot-import)
(import ./runtime :as runtime)
(import ./rpc :as rpc)
(import ./wire :as wire)
(import ./schedules :as schedules)
(import ./bus :as bus)
(import ./keeper :as keeper)
(import ./daemon_log :as daemon-log)
(import ../telemetry :as tm)
(import ../telemetry/platform :as platform)
(import ../agent_log :as agent-log)
(import ../kernel/processes :as processes)
(import ../std/natives :as natives)
(import ../kernel/worker :as worker)
(import ../kernel/spares :as spares)
(import ../launch_image :as launch-image)
(import ../agent :as agent)

(def closing-flush-seconds
  "How long a stop waits for a connection to take the frames in flight to it before its closing."
  10)

(defn- token [] (string/join (map |(string/format "%02x" $) (os/cryptorand 24))))

(defn- closing-of
  ```The `system/closing` data a `daemon.shutdown` with `params` announces:
  {:reason "shutdown"}, or for an update's restart ({"reason":"update"})
  {:reason "update" :payload {:resume true :updateId :estSeconds
  :sessions}}, the old `daemon_closing` update payload a window reads to
  wait for the successor (src/tui/reconnect.janet).```
  [params]
  (if (= "update" (get params :reason))
    {:reason "update"
     :payload {:resume true :updateId (get params :updateId "") :estSeconds (get params :estSeconds 10)
               :sessions (get params :sessions [])}}
    {:reason "shutdown"}))

(def socket-var "The variable that names the daemon endpoint when no --daemon-socket does." "PRIME_AGENT_DAEMON_SOCKET")

(defn endpoint-files
  ```The daemon's [port-file token-file] for agent dir `dir`: under
  `endpoint` (a path the files take as their stem) when given, else under
  <dir>/daemon.```
  [dir &opt endpoint]
  (def stem (or endpoint (string dir "/daemon")))
  [(string stem ".port") (string stem ".token")])

# ------------------------------------------------------------------
# Client

(defn connect
  ```Connect to the daemon of agent dir `dir` (at `endpoint`, see
  `endpoint-files`). Returns a client:
  @{:call (fn [method params] result) :events <chan of events> :close f}.```
  [dir &opt endpoint]
  (def [port-path token-path] (endpoint-files dir endpoint))
  (unless (os/stat port-path) (errorf "no daemon is running for %s" dir))
  (def stream (natives/connect "127.0.0.1" (string/trim (slurp port-path))))
  (def next-line (rpc/line-reader stream))
  (def pending @{})
  (def events (ev/chan 4096))
  (var seq 0)
  (def lock (ev/lock))
  (defn send [msg] (ev/with-lock lock (rpc/write-json stream msg)))
  (def c @{:events events})
  (send {:id 0 :method "hello" :params {:token (string/trim (slurp token-path)) :name "client"}})
  (def hello (json/decode (or (next-line) (error "daemon closed the connection"))))
  (when (hello :error) (errorf "daemon refused: %s" (hello :error)))
  (put c :welcome (hello :result))
  (put c :reader
       (ev/go (fn []
                (while (def line (next-line))
                  (def m (json/decode line))
                  (if (m :event)
                    (unless (ev/full events) (ev/give events m))
                    (when-let [ch (pending (m :id))]
                      (put pending (m :id) nil)
                      (ev/give ch m))))
                (each ch (values pending) (ev/give ch {:error "daemon connection closed"}))
                # A reader of the events learns the connection ended: after
                # the events it was sent, a take answers nil (closing the
                # channel would drop those still queued).
                (ev/give events nil))
              nil (ev/chan 1)))
  (put c :call (fn [method &opt params]
                 (def id (++ seq))
                 (def ch (ev/chan 1))
                 (put pending id ch)
                 (send {:id id :method method :params (or params {})})
                 (def r (ev/take ch))
                 (cond
                   # A refusal with its info raises both ({:message :info}).
                   (r :info) (error {:message (r :error) :info (r :info)})
                   (r :error) (error (r :error))
                   (r :result))))
  (put c :close (fn [] (try (ev/close stream) ([_] nil))))
  c)

# ------------------------------------------------------------------
# Daemon

(defn start
  ```Start a daemon for agent dir `dir`. Returns @{:runtime :server :port
  :stop}; :stopping is set when a stop starts, :stopped when it is done, and :finished once everything is let go. Options: :port (0 picks one), :launch-env. A client's hello
  {"method":"hello","params":{"token","name"}} is answered by the welcome
  {:daemon :version :protocol :lastSeq}, with :lastDeath when the keeper started
  this daemon after a death (src/runtime/keeper.janet). :endpoint names
  where its port and token files go (`endpoint-files`).```
  [dir &named port launch-env endpoint]
  (def [port-file token-path] (endpoint-files dir endpoint))
  (locked-file/make-dirs dir)
  # A named endpoint's directory may not exist yet: install-rust.sh's
  # launcher names ${TMPDIR}/prime-agent-rust-<uid>/daemon.sock, which the
  # Rust daemon made when it bound the socket. Made here, it is the owner's
  # only, as the token in it.
  (def endpoint-dir (locked-file/parent-dir port-file))
  (unless (os/stat endpoint-dir)
    (locked-file/make-dirs endpoint-dir)
    (os/chmod endpoint-dir 8r700))
  # The daemon's lines in <dir>/logs/agent.jsonl, as the old supervisor
  # wrote them: what `prime-agent incident` and the window's incident
  # notices read (src/incident/).
  (defn note [level msg]
    (agent-log/append dir level "coding-agent.daemon-supervisor" msg {:socketPath (string dir "/daemon.port")}))
  (defn refuse [err]
    (note "warn" (string "Daemon supervisor startup failed: lock file is already being held (" err ")"))
    (errorf "a runtime daemon is already running on %s: %s" dir err))
  # The boot reap (boot_reap.rs): a holder that does not answer on this
  # endpoint within 3 s is a wedged predecessor. It is stopped (TERM, then
  # KILL after 2 s, each only while its pid keeps the start identity the
  # lease records) once shown to be a daemon of this agent dir serving this
  # endpoint: the lease names the daemon, and its command line is a daemon
  # launch whose endpoint (--daemon-socket, else the launch environment's
  # variable, else the default) is this one. Anything else refuses the boot.
  (def lease
    (try (lease/acquire dir (string dir "/daemon") "daemon")
      ([err]
        (def holder (lease/live-owner dir (string dir "/daemon")))
        (def pid (get holder :pid))
        (def words (when pid (string/split "\0" (or (try (slurp (string "/proc/" pid "/cmdline")) ([_] nil)) ""))))
        (def vars (when pid (string/split "\0" (or (try (slurp (string "/proc/" pid "/environ")) ([_] nil)) ""))))
        (def flagged (when-let [at (and words (index-of "--daemon-socket" words))] (get words (inc at))))
        (def env-named (when vars (when-let [v (find |(string/has-prefix? (string socket-var "=") $) vars)]
                                    (let [e (string/slice v (inc (length socket-var)))] (unless (empty? e) e)))))
        (def holder-endpoint (or flagged env-named (string dir "/daemon")))
        (unless (and holder (= "daemon" (holder :activeSessionId)) (holder :processStartId)
                     (string/find "--mode\0daemon\0" (string/join words "\0"))
                     (= holder-endpoint (or endpoint (string dir "/daemon")))
                     (not (try (do (((ev/with-deadline 3 (connect dir endpoint)) :close)) true) ([_] false))))
          (refuse err))
        (defn gone-within [seconds]
          (def deadline (+ (os/clock :monotonic) seconds))
          (while (and (processes/running? pid) (< (os/clock :monotonic) deadline)) (ev/sleep 0.02))
          (not (processes/running? pid)))
        (def start-id (holder :processStartId))
        (unless (or (and (processes/signal-process pid start-id "TERM") (gone-within 2))
                    (and (processes/signal-process pid start-id "KILL") (gone-within 2)))
          (errorf "a wedged runtime daemon (pid %d) holds the lock on %s and outlived SIGKILL" pid dir))
        (note "warn" (string "boot reap: a wedged runtime daemon (pid " pid ") held the agent dir's lock"))
        (try (lease/acquire dir (string dir "/daemon") "daemon") ([err2] (refuse err2))))))
  # The test seam that holds a test build's boot after its lease is taken,
  # until the named file exists: where a stop while booting lands.
  (when-let [hold (and worker/test-build (get (or launch-env {}) "PRIME_AGENT_TEST_BOOT_HOLD"))]
    (while (not (os/stat hold)) (ev/sleep 0.02)))
  (def rt (runtime/make-runtime dir :launch-env launch-env))
  (put rt :note note)
  # A store mostly of overwritten keys and trimmed bus events is rewritten
  # once at boot, before anything is served.
  (when (> ((rt :store) :records) (+ 1000 (* 2 (log/live-records (rt :store)))))
    (log/compact (rt :store)))
  (def secret (token))
  (def d @{:runtime rt :lease lease})
  # The connections served now: stream -> send.
  (def conns @{})
  (def last-death (when-let [rec (get (or launch-env {}) "PRIME_AGENT_DAEMON_DEATH")]
                    (try (json/decode rec) ([_] nil))))
  (defn handle-conn [stream]
    (def next-line (rpc/line-reader stream))
    (def lock (ev/lock))
    (defn send [msg] (try (ev/with-lock lock (rpc/write-json stream msg)) ([_] nil)))
    (def hello (try (json/decode (or (next-line) "")) ([_] nil)))
    (if (and hello (= (hello :method) "hello") (= (get-in hello [:params :token]) secret))
      (do
        (def conn (rpc/make-conn send (get-in hello [:params :name] "client")))
        (put conns stream conn)
        # The welcome names the store's newest durable event: a client
        # subscribes after it, or after the last sequence it saw before.
        (send {:id (hello :id) :result {:daemon "prime-agent" :version platform/version :protocol 2 :lastSeq (bus/last-seq (rt :bus))
                                         :lastDeath last-death}})
        (rpc/serve-lines rt next-line send
                         (fn [conn req]
                           (when (= (req :method) "daemon.shutdown")
                             (ev/go (fn [] (ev/sleep 0.05) ((d :stop) (closing-of (req :params)))))
                             {:id (req :id) :result true}))
                         conn))
      (send {:id nil :error "unauthorized"}))
    (put conns stream nil)
    (try (ev/close stream) ([_] nil)))
  (def server (net/listen "127.0.0.1" (string (or port 0))))
  (put d :server server)
  (put d :port (in (net/localname server) 1))
  (spit token-path "")
  (os/chmod token-path 8r600)
  (spit token-path secret)
  (spit port-file (string (d :port)))
  (note "info" (string "Prime Agent daemon supervisor " platform/version " listening on 127.0.0.1:" (d :port)))
  (put d :accept (ev/go (fn [] (try (net/accept-loop server handle-conn) ([_] nil))) nil (ev/chan 1)))
  # Spare kernels, built in the background from now on (src/kernel/spares.janet):
  # a session that opens takes one instead of waiting for a build.
  (put rt :spares (spares/fill (spares/make-pool agent/default-tool-modules)))
  # The release binary's launch image (src/launch_image.janet), made again
  # on a thread of its own when it does not match the tree it serves; nothing
  # waits on it, and a failure is the daemon log's.
  (when (dyn :prime-agent-standalone)
    (def exe (dyn :executable))
    (when-let [done (launch-image/refresh (string/slice exe 0 (last (string/find-all "/" exe))))]
      (ev/go (fn []
               (match (ev/take done)
                 [:error reason] (daemon-log/append dir (string "the launch image was not made: " reason))
                 [:ok] nil)))))
  # A Rust install's transcripts, then its other state, come in once, on
  # their own fiber (src/boot_import.janet): nothing the daemon serves waits
  # on the copy but what needs it, at the gate (rt :boot-import): a due
  # job's wake, a listing, and a client's open of a session the import
  # brings in or revives, so that open answers once its revival settled.
  # Its report arrives on (d :imported), the state's under :state, and
  # reaches the daemon log, as the Rust daemon writes it.
  (put rt :boot-import (boot-import/gate (rt :store)))
  # Scheduled jobs run before revival, so a revived session's jobs are served.
  # A due job waits for the boot import below (and the revival of what it
  # brought in): a wake that opened a session a Rust daemon died holding
  # would run before its interrupted turn was continued.
  (put d :schedules (schedules/start rt :open-opts {:env (or launch-env {})}))
  (put d :revived (runtime/revive rt {:env (or launch-env {})}))
  # The boot's adoption event goes out now, on the worker: nothing waits on it.
  (tm/track (rt :telemetry) "daemon event" {:kind "worker_adoption" :boot "plain" :daemon_kind "runtime"
                                            :revived (length (d :revived))})
  (tm/flush-now (rt :telemetry))
  (put d :imported (ev/chan 1))
  (boot-import/start (rt :boot-import) dir :env (or launch-env {})
                     # A test build's seam: the import held before each file while this file exists.
                     :hold (when worker/test-build (get (or launch-env {}) "PRIME_AGENT_TEST_IMPORT_HOLD"))
                     :cron-store (get-in d [:schedules :store]) :registry (rt :events)
                     :after (fn [report]
                              # The sessions a Rust daemon died holding with work unfinished
                              # are revived as this daemon's own were at its boot.
                              (def revive (get-in report [:state :revive] []))
                              (unless (empty? revive)
                                (def [ok revived] (protect (runtime/revive rt {:env (or launch-env {})} revive)))
                                (if ok
                                  (array/concat (d :revived) revived)
                                  (daemon-log/append dir (string "revival of the Rust daemon's sessions stopped: " revived))))
                              (ev/give (d :imported) report)
                              report))
  (put d :import (get-in rt [:boot-import :fiber]))
  (put d :stop
       (fn [&opt closing]
         (def closing (or closing {:reason "shutdown"}))
         (unless (d :stopping)
           (put d :stopping true)
           # :finished once everything is let go: the process may end then.
           (defer (put d :finished true)
             # A deliberate stop: the keeper restarts nothing, even should
             # the stop end in a kill.
             (keeper/record-stop-intent dir)
             (note "info" (string "Daemon stopping (" (closing :reason) "); closing " (length (rt :sessions)) " active session(s)"))
             (unless (index-of (fiber/status (d :import)) [:dead :error])
               (ev/cancel (d :import) "daemon stopping"))
             # Every client hears the stop, then its connection ends.
             # Every connection's frames in flight reach it whole first (a
             # slow reader's too, for a while), then the closing.
             (def flushed (ev/chan (length conns)))
             (eachp [stream conn] conns
               (ev/go (fn []
                        (def deadline (+ (os/clock :monotonic) closing-flush-seconds))
                        (while (and (not (wire/drained? conn)) (< (os/clock :monotonic) deadline))
                          (ev/sleep 0.01))
                        ((conn :send) {:event "system/closing" :sub "system/closing" :seq 0 :data closing})
                        (try (ev/close stream) ([_] nil))
                        (ev/give flushed true))
                      nil (ev/chan 1)))
             (repeat (length conns) (ev/take flushed))
             (:close server)
             (schedules/stop (d :schedules))
             (runtime/shutdown rt :continue-turns true)
             (each p [port-file token-path]
               (when (os/stat p) (os/rm p)))
             (lease/release lease)
             (put d :stopped true)))))
  d)
