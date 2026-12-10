# The `prime-agent` command: the composition root. It reads the process's
# working directory and environment once, as the launch environment, and
# hands them to the modes as data; nothing below it reads process state.

(import ./std/json :as json)
(import ./runtime/runtime :as runtime)
(import ./runtime/rpc :as rpc)
(import ./runtime/daemon :as daemon)
(import ./runtime/keeper :as keeper)
(import ./runtime/bus :as bus)
(import ./std/natives :as natives)
(import ./tui :as tui)
(import ./catalog :as catalog)
(import ./session :as session)
(import ./transcript :as transcript)
(import ./autonomous :as autonomous)
(import ./cli/commands :as commands)
(import ./cli/registry :as registry)
(import ./cli/args :as args)
(import ./cli/launch :as launch)
(import ./telemetry :as tm)
(import ./settings :as settings)
(import ./auth :as auth)
(import ./ai/models :as models)
(import ./tui/notices :as notices)

(defn- new-session-id [] (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))

(defn- previous-session
  "The id of the newest of `rows` ({:id :cwd :modified}) in `cwd`, or nil."
  [rows cwd]
  (get (first (sort-by |(- (or (transcript/iso-ms ($ :modified)) 0)) (filter |(= ($ :cwd) cwd) rows))) :id))

(defn- launch-command
  ```The command that starts this program again: the release binary alone
  (csrc/standalone.c), or `janet` with the script it is running.```
  []
  (if (dyn :prime-agent-standalone)
    [(dyn *executable*)]
    (let [f (dyn :current-file)]
      [(or (dyn *executable*) "janet") (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))])))

(defn- load-script [opts]
  (when-let [p (opts :script)] (array ;(json/decode (slurp p)))))

(defn- ensure-daemon
  "Connect to the agent dir's daemon, starting one (detached) if none answers."
  [dir env]
  (def attempt (fn [] (try (daemon/connect dir) ([_] nil))))
  (or (attempt)
      (do
        # A kept launch: the process started is the daemon's keeper (the
        # environment reaches it only with the :e flag).
        (os/spawn [;(launch-command) "--mode" "daemon" "--agent-dir" dir] :pde
                  (merge env {keeper/keeper-env "1"}))
        # Wait for the daemon's port file and a successful hello.
        (var c nil)
        (def deadline (+ (os/clock :monotonic) 10))
        (while (and (nil? c) (< (os/clock :monotonic) deadline))
          (ev/sleep 0.05)
          (set c (attempt)))
        (or c (errorf "the daemon for %s did not start" dir)))))


(defn- print-run
  ```A print (or json) run: the session chosen, forked or created, each
  prompt a turn in order, then the last answer on stdout (json: every
  stream event as a JSON line as it comes, after the session's header).
  --no-session keeps the run's store in a scratch directory, removed after.
  Returns the exit code.```
  [p &named dir env cwd json-mode prompts model]
  (def scratch (when (p :no-session)
                 (string (get env "TMPDIR" "/tmp") "/prime-agent-no-session-"
                         (string/join (map |(string/format "%02x" $) (os/cryptorand 6))))))
  (when scratch (os/mkdir scratch))
  (def rt (runtime/make-runtime dir :launch-env env :execution-mode (if json-mode "json" "print")
                                :store-path (when scratch (string scratch "/agent.wal"))))
  (defer (do (runtime/shutdown rt)
           (when scratch (each f (os/dir scratch) (os/rm (string scratch "/" f))) (os/rmdir scratch)))
    # A session the flags cannot name or open is the run's error, as in the
    # Rust release: one line on stderr, exit 1.
    (def [opened id entry]
      (try
        (let [rows (map |{:id ($ :id) :path ($ :locator) :cwd ($ :cwd)} (session/list-sessions (rt :store)))
              chosen (when-let [sel (or (p :session) (p :resume) (p :fork))]
                       (if (p :session) sel (launch/find-session rows sel cwd)))
              id (cond
                   (p :fork) ((runtime/fork rt chosen) :id)
                   chosen chosen
                   (or (when (p :continue) (previous-session ((catalog/page (rt :store)) :rows) cwd))
                       (new-session-id)))]
          [true id (runtime/open-session rt id {:create true :cwd cwd :model model :env env :script (load-script p)
                                                 :kept-nowhere (p :no-session)
                                                 :launch (launch/launch-options p cwd env)
                                                 :key-overrides (launch/key-overrides p model)})])
        ([err] (eprint "Error: " err) [false])))
    (if (not opened)
      1
      (do
        (def ch (when json-mode
                  (print (json/encode (first (session/transcript-rows (rt :store) id))))
                  ((bus/subscribe (rt :bus) (string "agent/" id "/stream")) :chan)))
        (def printer (when ch (ev/go (fn [] (forever (print (json/encode ((ev/take ch) :data))))) nil (ev/chan 1))))
        (var code 0)
        (var last-text nil)
        (each text prompts
          (when (zero? code)
            (def done (runtime/wait-task rt ((runtime/prompt rt id text) :id) 3600))
            (if (= (done :status) "done")
              (set last-text (get-in done [:result :text]))
              (do (eprint "prime-agent: " (or (done :error) (done :status))) (set code 1)))))
        (when printer
          (ev/cancel printer "done")
          (while (pos? (ev/count ch)) (print (json/encode ((ev/take ch) :data)))))
        (when (and (zero? code) last-text (not json-mode)) (print last-text))
        # The autonomous contract holds in both output modes.
        (when-let [run (get-in entry [:session :autonomous])
                   failure (autonomous/exit-stderr run (autonomous/now-ms))]
          (eprint failure)
          (set code 1))
        code))))

(defn run
  "Run the command with `args` (without the program name). Returns an exit code."
  [args &named env cwd]
  (def env (or env (os/environ)))
  (def cwd (or cwd (os/cwd)))
  (def stdin-tty (truthy? (os/isatty stdin)))
  (def routed (commands/handle args :env env :cwd cwd :interactive stdin-tty))
  (when (= :done (first routed)) (break (routed 1)))
  (def p (args/parse (routed 1)))
  (unless (empty? (p :diagnostics))
    (each d (p :diagnostics) (eprint "Error: " d))
    (break 1))
  (when (p :version) (print registry/version) (break 0))
  (when (p :help) (print (registry/top-level-help)) (break 0))
  (def dir (commands/agent-dir (p :agent-dir) env))
  # A launch harness without a terminal (perf/launch.janet) drives the TUI
  # through a pipe; everywhere else a piped stdin makes a print run, as in
  # the Rust release.
  (def mode (launch/app-mode p (or stdin-tty (= "1" (get env "PRIME_AGENT_TUI_STDIN")))))
  (when-let [refused (launch/check p mode dir env)]
    (eprint "Error: " refused)
    (break 1))
  (def session-cwd (if-let [c (p :cwd)] (if (string/has-prefix? "/" c) c (string cwd "/" c)) cwd))
  (when (and (p :cwd) (not= :directory (os/stat session-cwd :mode)))
    (eprint "Error: Cannot use cwd " session-cwd ": ENOENT: no such file or directory, chdir '" cwd "' -> '" session-cwd "'")
    (break 1))
  # --offline holds for everything this run starts.
  (def env (if (p :offline) (merge env {"PI_OFFLINE" "1"}) env))
  (def [model-ok model] (protect (launch/model-ref p)))
  (unless model-ok (eprint "Error: " model) (break 1))
  (case mode
    "daemon"
    (if (get env keeper/keeper-env)
      (keeper/run dir [;(launch-command) "--mode" "daemon" "--agent-dir" dir] env)
      (let [d (daemon/start dir :launch-env env)]
        (os/sigaction :term (fn [] ((d :stop))) true)
        (os/sigaction :int (fn [] ((d :stop))) true)
        (while (not (d :finished)) (ev/sleep 0.05))
        0))
    "rpc"
    (let [rt (runtime/make-runtime dir :launch-env env :execution-mode "rpc")]
      (rpc/run-stdio rt (os/open "/dev/stdin" :r) (os/open "/dev/stdout" :w))
      (runtime/shutdown rt)
      0)
    "acp"
    (let [rt (runtime/make-runtime dir :launch-env env :execution-mode "acp")]
      (rpc/run-acp rt (os/open "/dev/stdin" :r) (os/open "/dev/stdout" :w) :launch-env env)
      (runtime/shutdown rt)
      0)
    "interactive"
    (let [tty-env (try (native (string (natives/native-dir) "/tty.so")) ([_] nil))
          [files-ok files] (protect (launch/file-text (p :file-args) session-cwd))]
      (unless files-ok (eprint files) (break 1))
      # The TUI reads :session once connected, so --continue and --resume
      # resolve the session after the first paint, on the connecting fiber.
      (def conf (settings/open dir :cwd session-cwd))
      (def info @{:cwd session-cwd :model model :session (p :session) :env env :script (load-script p) :agent-dir dir
                  :launch (launch/launch-options p session-cwd env)
                  :key-overrides (launch/key-overrides p model)
                  :initial-prompts (launch/prompts (p :messages) files nil)
                  # A connection the daemon's death ended: polled for, and a
                  # daemon started once when none comes back (src/tui/reconnect.janet).
                  :reconnect (fn [] (daemon/connect dir))
                  # /update runs this program's `update` (src/tui/update_command.janet).
                  :update-command [;(launch-command) "update"]
                  # A daemon whose keeper still owns the dir is its keeper's to restart.
                  :ensure-daemon (fn [] (unless (os/stat (string dir "/" keeper/owner-file)) (ensure-daemon dir env)))
                  # A bare --resume (and `agents`) opens the sessions picker.
                  :open-screen (when (p :resume-bare) "sessions")
                  :theme (settings/get-setting conf "theme")
                  :telemetry (tm/build-client dir env "interactive")
                  :terminal (tabseq [k :in [:showImages :fullscreenMouse :notifyOnTurnEnd :showTerminalProgress]]
                              k (settings/get-setting conf (string "terminal." k)))
                  # The first-run row for a model nothing signs in (read on the
                  # connecting fiber, after first paint; never a refresh).
                  :onboarding (fn [model-id]
                                (def m (try (models/find-model model-id) ([_] nil)))
                                (def vars (if m (get models/key-env-vars (m :provider) []) []))
                                (def [ok stored] (protect (auth/load (auth/auth-path dir))))
                                (cond
                                  (not ok) [(string stored) :error]
                                  (and m (not (empty? vars)) (nil? (get stored (string (m :provider))))
                                       (nil? (models/env-key {:env env} (m :provider))))
                                  (notices/onboarding-row model-id (string (m :provider)) vars)))})
      (tui/run (fn []
                 (def c (ensure-daemon dir env))
                 (when-let [_ (or (p :continue) (p :resume) (p :fork))
                            _ (nil? (p :session))
                            rows (((c :call) "sessions.summaries" {}) :sessions)]
                   (def picked (cond
                                 (p :continue) (previous-session rows session-cwd)
                                 (launch/find-session rows (or (p :resume) (p :fork)) session-cwd)))
                   (put info :session (if (p :fork) (((c :call) "session.fork" {:id picked}) :id) picked)))
                 c)
               info
               :tty-lib (when tty-env (fn [name] (get-in tty-env [(symbol name) :value])))))
    # print and json
    (let [[files-ok files] (protect (launch/file-text (p :file-args) session-cwd))]
      (unless files-ok (eprint files) (break 1))
      (print-run p :dir dir :env env :cwd session-cwd :json-mode (= mode "json") :model model
                 :prompts (launch/prompts (p :messages) files (launch/read-piped-stdin env))))))
