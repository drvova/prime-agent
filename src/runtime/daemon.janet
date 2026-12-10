# `--mode daemon`: one runtime per agent dir, served on loopback.
#
# Janet 1.37 cannot listen on a Unix socket here (it sets SO_REUSEPORT, which
# Unix sockets refuse), so the daemon listens on 127.0.0.1 and writes its
# port to <dir>/daemon.port and a random token to <dir>/daemon.token (mode
# 0600): a client's first line must be {"method":"hello","params":{"token"}}.
# One daemon holds an agent dir (its lease on <dir>/daemon, src/lease.janet). At
# boot it revives the sessions with unfinished work.
#
# A stop (`daemon.shutdown`, or the process's stop signal) answers first,
# tells every client (`system/closing {reason}`, live only), ends their
# connections, and cuts each root session's running turn off with the
# continuation prompt queued at the front of its queue, which the next
# daemon runs (runtime/shutdown :continue-turns).

(import ../std/json :as json)
(import ../lease :as lease)
(import ../log :as log)
(import ../session_files :as session-files)
(import ../agent_state :as agent-state)
(import ./runtime :as runtime)
(import ./rpc :as rpc)
(import ./schedules :as schedules)
(import ./bus :as bus)
(import ./keeper :as keeper)
(import ./daemon_log :as daemon-log)
(import ../telemetry :as tm)
(import ../telemetry/platform :as platform)

(defn- token [] (string/join (map |(string/format "%02x" $) (os/cryptorand 24))))

(defn start
  ```Start a daemon for agent dir `dir`. Returns @{:runtime :server :port
  :stop}; :stopping is set when a stop starts, :stopped when it is done, and :finished once everything is let go. Options: :port (0 picks one), :launch-env. A client's hello
  {"method":"hello","params":{"token","name"}} is answered by the welcome
  {:daemon :version :protocol :lastSeq}, with :lastDeath when the keeper started
  this daemon after a death (src/runtime/keeper.janet).```
  [dir &named port launch-env]
  (unless (os/stat dir) (os/mkdir dir))
  (def lease (try (lease/acquire dir (string dir "/daemon") "daemon")
               ([err] (errorf "a runtime daemon is already running on %s: %s" dir err))))
  (def rt (runtime/make-runtime dir :launch-env launch-env))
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
        (put conns stream send)
        # The welcome names the store's newest durable event: a client
        # subscribes after it, or after the last sequence it saw before.
        (send {:id (hello :id) :result {:daemon "prime-agent" :version platform/version :protocol 2 :lastSeq (bus/last-seq (rt :bus))
                                         :lastDeath last-death}})
        (rpc/serve-lines rt next-line send
                         (fn [conn req]
                           (when (= (req :method) "daemon.shutdown")
                             (ev/go (fn [] (ev/sleep 0.05) ((d :stop))))
                             {:id (req :id) :result true}))
                         (get-in hello [:params :name] "client")))
      (send {:id nil :error "unauthorized"}))
    (put conns stream nil)
    (try (ev/close stream) ([_] nil)))
  (def server (net/listen "127.0.0.1" (string (or port 0))))
  (put d :server server)
  (put d :port (in (net/localname server) 1))
  (def token-path (string dir "/daemon.token"))
  (spit token-path "")
  (os/chmod token-path 8r600)
  (spit token-path secret)
  (spit (string dir "/daemon.port") (string (d :port)))
  (put d :accept (ev/go (fn [] (try (net/accept-loop server handle-conn) ([_] nil))) nil (ev/chan 1)))
  # Scheduled jobs run before revival, so a revived session's jobs are served.
  (put d :schedules (schedules/start rt :open-opts {:env (or launch-env {})}))
  (put d :revived (runtime/revive rt {:env (or launch-env {})}))
  # The boot's adoption event goes out now, on the worker: nothing waits on it.
  (tm/track (rt :telemetry) "daemon event" {:kind "worker_adoption" :boot "plain" :daemon_kind "runtime"
                                            :revived (length (d :revived))})
  (tm/flush-now (rt :telemetry))
  # A Rust install's transcripts, then its other state, come in once, on
  # their own fiber: nothing the daemon serves waits on the copy. Its report
  # arrives on (d :imported), the state's under :state.
  (put d :imported (ev/chan 1))
  # The report also reaches the daemon log, as the Rust daemon writes it: a
  # transcript summary line when anything was found, one per failure.
  (put d :import
       (ev/go (fn []
                (def report
                  (try (merge (session-files/import-all (rt :store) dir :env (or launch-env {}))
                              {:state (agent-state/import-all (rt :store) dir :env (or launch-env {})
                                                              :cron-store (get-in d [:schedules :store]))})
                    ([err] {:error (string err)})))
                (def state (report :state))
                (cond
                  (report :error) (daemon-log/append dir (string "boot import stopped: " (report :error)))
                  (do
                    (unless (and (empty? (report :imported)) (empty? (report :failed)))
                      (daemon-log/append dir (string/format "transcript import: %d session file(s) imported (%d bytes), %d already stored, %d failed"
                                                            (length (report :imported)) (report :bytes)
                                                            (length (report :skipped)) (length (report :failed)))))
                    (each [locator reason] (report :failed)
                      (daemon-log/append dir (string "transcript import skipped " locator " (retried on the next boot): " reason)))
                    (unless (and (empty? (state :imported)) (empty? (state :failed)))
                      (daemon-log/append dir (string/format "agent state import: %d file(s) imported, %d already held, %d failed"
                                                            (length (state :imported)) (length (state :skipped))
                                                            (length (state :failed)))))
                    (each [name reason] (state :failed)
                      (daemon-log/append dir (string "agent state import skipped " name ": " reason)))))
                (ev/give (d :imported) report))
              nil (ev/chan 1)))
  (put d :stop
       (fn []
         (unless (d :stopping)
           (put d :stopping true)
           # :finished once everything is let go: the process may end then.
           (defer (put d :finished true)
             # A deliberate stop: the keeper restarts nothing, even should
             # the stop end in a kill.
             (keeper/record-stop-intent dir)
             (unless (index-of (fiber/status (d :import)) [:dead :error])
               (ev/cancel (d :import) "daemon stopping"))
             # Every client hears the stop, then its connection ends.
             (each [stream send] (pairs conns)
               (send {:event "system/closing" :sub "system/closing" :seq 0 :data {:reason "shutdown"}})
               (try (ev/close stream) ([_] nil)))
             (:close server)
             (schedules/stop (d :schedules))
             (runtime/shutdown rt :continue-turns true)
             (each f ["daemon.port" "daemon.token"]
               (def p (string dir "/" f))
               (when (os/stat p) (os/rm p)))
             (lease/release lease)
             (put d :stopped true)))))
  d)

# ------------------------------------------------------------------
# Client

(defn connect
  ```Connect to the daemon of agent dir `dir`. Returns a client:
  @{:call (fn [method params] result) :events <chan of events> :close f}.```
  [dir]
  (def port-path (string dir "/daemon.port"))
  (unless (os/stat port-path) (errorf "no daemon is running for %s" dir))
  (def stream (net/connect "127.0.0.1" (string/trim (slurp port-path))))
  (def next-line (rpc/line-reader stream))
  (def pending @{})
  (def events (ev/chan 4096))
  (var seq 0)
  (def lock (ev/lock))
  (defn send [msg] (ev/with-lock lock (rpc/write-json stream msg)))
  (def c @{:events events})
  (send {:id 0 :method "hello" :params {:token (string/trim (slurp (string dir "/daemon.token"))) :name "client"}})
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
                 (if (r :error) (error (r :error)) (r :result))))
  (put c :close (fn [] (try (ev/close stream) ([_] nil))))
  c)
