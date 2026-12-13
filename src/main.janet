# The `prime-agent` command: the composition root. It reads the process's
# working directory and environment once, as the launch environment, and
# hands them to the modes as data; nothing below it reads process state.

(import ./std/json :as json)
(import ./runtime/runtime :as runtime)
(import ./runtime/rpc :as rpc)
(import ./runtime/daemon :as daemon)
(import ./runtime/local_client :as local-client)
(import ./engine/agent_events :as agent-events)
(import ./runtime/keeper :as keeper)
(import ./runtime/bus :as bus)
(import ./std/natives :as natives)
(import ./tui :as tui)
(import ./catalog :as catalog)
(import ./session :as session)
(import ./boot_import :as boot-import)
(import ./lease :as lease)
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
(import ./provider_sign_in :as provider-sign-in)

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

(defn- scratch-dir
  ```A directory for a --no-session run's store (removed by `remove-scratch`),
  under the launch's TMPDIR.```
  [env]
  (def d (string (get env "TMPDIR" "/tmp") "/prime-agent-no-session-"
                 (string/join (map |(string/format "%02x" $) (os/cryptorand 6)))))
  (os/mkdir d)
  d)

(defn- remove-scratch [d]
  (each f (os/dir d) (os/rm (string d "/" f)))
  (os/rmdir d))

(defn- in-session-dir
  "The session rows ({:path}) addressed under `session-dir` (all of them when nil)."
  [rows session-dir]
  (if session-dir (filter |(string/has-prefix? (string session-dir "/") (or ($ :path) "")) rows) rows))

(defn- load-script [opts]
  (when-let [p (opts :script)] (array ;(json/decode (slurp p)))))

(defn- ensure-daemon
  ```Connect to the agent dir's daemon (at `endpoint`, see
  daemon/endpoint-files), starting one (detached) if none answers.```
  [dir env endpoint]
  (def attempt (fn [] (try (daemon/connect dir endpoint) ([_] nil))))
  (or (attempt)
      (do
        # A kept launch: the process started is the daemon's keeper (the
        # environment reaches it only with the :e flag).
        (os/spawn [;(launch-command) "--mode" "daemon" "--agent-dir" dir
                   ;(if endpoint ["--daemon-socket" endpoint] [])] :pde
                  (merge env {keeper/keeper-env "1"}))
        # Wait for the daemon's port file and a successful hello.
        (var c nil)
        (def deadline (+ (os/clock :monotonic) 10))
        (while (and (nil? c) (< (os/clock :monotonic) deadline))
          (ev/sleep 0.05)
          (set c (attempt)))
        (or c (errorf "the daemon for %s did not start" dir)))))


(defn- own-boot-import
  ```The boot imports (src/boot_import.janet) for a run that keeps the store
  of agent dir `dir` itself (print, json, rpc, acp), on runtime `rt`'s
  store, unless a daemon, which imports at its boot, holds it. With
  :serving (the rpc and acp modes) they run on a fiber of their own while
  the mode reads its frames, a command waiting at their gate for what it
  needs of them; the gate is returned (nil when they do not run). A print
  run waits for them.```
  [rt dir env &named serving]
  (unless (lease/live-owner dir (string dir "/daemon"))
    (if serving
      (in (put rt :boot-import (boot-import/start (boot-import/gate (rt :store)) dir :env env)) :boot-import)
      (boot-import/run (rt :store) dir :env env))))

(defn- print-run
  ```A print (or json) run: the session chosen, forked or created, each
  prompt a turn in order, then the last answer on stdout (json: every
  stream event as a JSON line as it comes, after the session's header).
  --no-session keeps the run's store in a scratch directory, removed after.
  `launch` is the new session's launch options, `images` the first
  prompt's attachments and `session-dir` the directory --continue and
  --resume look in. Returns the exit code.```
  [p &named dir env cwd json-mode prompts images model launch session-dir]
  (def scratch (when (p :no-session) (scratch-dir env)))
  (def rt (runtime/make-runtime dir :launch-env env :execution-mode (if json-mode "json" "print")
                                :store-path (when scratch (string scratch "/agent.wal"))))
  (defer (do (runtime/shutdown rt) (when scratch (remove-scratch scratch)))
    # The first run after an upgrade from a Rust install sees its sessions
    # and harness, as the Rust print run reads agent.db.
    (unless scratch (own-boot-import rt dir env))
    # A session the flags cannot name or open is the run's error, as in the
    # Rust release: one line on stderr, exit 1.
    (def [opened id entry]
      (try
        (let [rows (in-session-dir (map |{:id ($ :id) :path ($ :locator) :cwd ($ :cwd)} (session/list-sessions (rt :store)))
                                   session-dir)
              chosen (when-let [sel (or (p :session) (p :resume) (p :fork))]
                       (if (p :session) sel (launch/find-session rows sel cwd)))
              id (cond
                   (p :fork) ((runtime/fork rt chosen) :id)
                   chosen chosen
                   (or (when (p :continue) (previous-session (in-session-dir ((catalog/page (rt :store)) :rows) session-dir) cwd))
                       (new-session-id)))]
          [true id (runtime/open-session rt id {:create true :cwd cwd :model model :env env :script (load-script p)
                                                 :kept-nowhere (p :no-session)
                                                 :launch launch
                                                 :key-overrides (launch/key-overrides p model)})])
        ([err] (eprint "Error: " err) [false])))
    (if (not opened)
      1
      (do
        # json: the session's header, then each prompt's run as the TS
        # session events (src/engine/agent_events.janet), written as the
        # engine's events come.
        (var stream nil)
        (when json-mode
          (print (json/encode (first (session/transcript-rows (rt :store) id))))
          (def s (entry :session))
          (def emit (s :on-event))
          (put s :on-event (fn [e] (when stream ((stream :event) e)) (emit e))))
        (var code 0)
        (var last-text nil)
        # Sub-agents still running when a turn ends hold the session's
        # continuation, and their settling runs it as a follow-up task
        # (engine/turn's take-owed-continuation): the run waits for those too.
        (def tasks (bus/subscribe (rt :bus) (string "agent/" id "/tasks")))
        (eachp [i text] prompts
          (when (zero? code)
            (when json-mode
              (def s (entry :session))
              (set stream (agent-events/make-stream |(s :messages) (models/find-model (s :model-id))
                                                    |(print (json/encode $))))
              ((stream :begin)))
            (var done (runtime/wait-task rt ((runtime/prompt rt id text nil :images (when (zero? i) images)) :id) 3600))
            (def s (entry :session))
            (def follow-ups @{})
            (while (and (= (done :status) "done")
                        (do
                          (while (pos? (ev/count (tasks :chan)))
                            (def t ((ev/take (tasks :chan)) :data))
                            (when (= (t :kind) "follow-up")
                              (if (index-of (t :status) ["queued" "running"])
                                (put follow-ups (t :id) true)
                                (do (put follow-ups (t :id) nil) (set done t)))))
                          (or (get-in s [:goal :owed-for-rlm-work]) (get-in s [:autonomous :awaits-rlm-work])
                              (s :owed-submitting) (not (empty? follow-ups)))))
              (ev/sleep 0.02))
            (when stream ((stream :finish)) (flush))
            (if (= (done :status) "done")
              (set last-text (get-in done [:result :text]))
              (do (eprint "prime-agent: " (or (done :error) (done :status))) (set code 1)))))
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
  (def routed (commands/handle args :env env :cwd cwd :interactive stdin-tty :launch (launch-command)))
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
  (def conf (settings/open dir :cwd session-cwd :profile (p :profile)))
  (defn expand-path [path]
    (def home (get env "HOME" ""))
    (def expanded (cond (= path "~") home (string/has-prefix? "~/" path) (string home (string/slice path 1)) path))
    (if (string/has-prefix? "/" expanded) expanded (string cwd "/" expanded)))
  # --daemon-socket, else PRIME_AGENT_DAEMON_SOCKET: where the daemon's
  # endpoint files are (daemon/endpoint-files).
  (def endpoint (when-let [e (or (p :daemon-socket) (let [v (get env daemon/socket-var "")] (unless (empty? v) v)))]
                  (expand-path e)))
  (def continuing (or (p :continue) (p :resume) (p :resume-bare) (p :fork) (p :session)))
  (def default-model (when-let [m (settings/get-setting conf "defaultModel")]
                       (if-let [provider (settings/get-setting conf "defaultProvider")] (string provider "/" m) m)))
  (def [model-ok selection] (protect (launch/model-selection p :continuing continuing :default-model default-model)))
  (unless model-ok (eprint "Error: " selection) (break 1))
  (def model (selection :model))
  (def session-dir (launch/session-dir p cwd env (settings/get-setting conf "sessionDir")))
  (def unpinned (launch/launch-options p session-cwd env :selection selection :session-dir session-dir))
  # The named credential a new session is pinned to (its profile's, else --credential).
  (def [pin-ok pin] (protect (auth/new-session-pin dir :profile (unpinned :profile) :credential (p :credential)
                                                   :provider (or (when model (string ((models/find-model model) :provider))) (p :provider)))))
  (unless pin-ok (eprint "Error: " pin) (break 1))
  (def launch-opts (table/to-struct (merge unpinned {:credential-pin pin})))
  (case mode
    "daemon"
    (if (get env keeper/keeper-env)
      (keeper/run dir [;(launch-command) "--mode" "daemon" "--agent-dir" dir ;(if endpoint ["--daemon-socket" endpoint] [])] env)
      (do
        # A stop signal while the daemon boots is its drain, not a death: it
        # is heard from the start and acted on once the boot is done.
        (var d nil)
        (var stop-asked false)
        (defn stop [] (if d ((d :stop)) (set stop-asked true)))
        (os/sigaction :term stop true)
        (os/sigaction :int stop true)
        # A boot that fails ends the process (its fibers would keep it up).
        (def [booted started] (protect (daemon/start dir :launch-env env :endpoint endpoint)))
        (unless booted (eprint "Error: " started) (break 1))
        (set d started)
        (when stop-asked ((d :stop)))
        (while (not (d :finished)) (ev/sleep 0.05))
        0))
    "rpc"
    (let [rt (runtime/make-runtime dir :launch-env env :execution-mode "rpc")
          import (own-boot-import rt dir env :serving true)]
      (rpc/run-stdio rt (os/open "/dev/stdin" :r) (os/open "/dev/stdout" :w))
      # The imports end before the store closes (the next run need not copy again).
      (boot-import/await import :done)
      (runtime/shutdown rt)
      0)
    "acp"
    # --no-session: the editor's new sessions live in a scratch runtime's
    # store, removed after, and keep nothing, as the Rust ACP mode's
    # ephemeral sessions; a session/load still opens a saved one.
    (let [rt (runtime/make-runtime dir :launch-env env :execution-mode "acp")
          import (own-boot-import rt dir env :serving true)
          scratch (when (p :no-session) (scratch-dir env))
          scratch-rt (when scratch (runtime/make-runtime dir :launch-env env :execution-mode "acp"
                                                         :store-path (string scratch "/agent.wal") :kept-nowhere true))]
      (defer (when scratch (runtime/shutdown scratch-rt) (remove-scratch scratch))
        (rpc/run-acp rt (os/open "/dev/stdin" :r) (os/open "/dev/stdout" :w) :launch-env env :scratch scratch-rt)
        (boot-import/await import :done)
        (runtime/shutdown rt))
      0)
    "interactive"
    (let [tty-env (try (native (string (natives/native-dir) "/tty.so")) ([_] nil))
          [files-ok files] (protect (launch/files (p :file-args) session-cwd
                                                  :auto-resize (settings/get-setting conf "images.autoResize")))]
      (unless files-ok (eprint files) (break 1))
      # --no-session: the TUI drives a runtime of its own over a scratch
      # store, never the daemon, and keeps nothing.
      (def scratch (when (p :no-session) (scratch-dir env)))
      (def own-rt (when scratch (runtime/make-runtime dir :launch-env env :execution-mode "interactive"
                                                      :store-path (string scratch "/agent.wal") :kept-nowhere true)))
      # The TUI reads :session once connected, so --continue and --resume
      # resolve the session after the first paint, on the connecting fiber.
      (def info @{:cwd session-cwd :model model :session (p :session) :env env :script (load-script p) :agent-dir dir
                  # A launch that names its model draws no prepainted tray (src/tui/prepaint.janet).
                  :names-model (truthy? (or (p :model) (p :provider)))
                  :launch launch-opts
                  :key-overrides (launch/key-overrides p model)
                  :initial-prompts (launch/prompts (p :messages) (files :text) nil)
                  :initial-images (files :images)
                  :theme-paths (map expand-path (p :themes)) :no-themes (p :no-themes)
                  # A connection the daemon's death ended: polled for, and a
                  # daemon started once when none comes back (src/tui/reconnect.janet).
                  :reconnect (unless own-rt (fn [] (daemon/connect dir endpoint)))
                  # /update runs this program's `update` (src/tui/update_command.janet).
                  :update-command [;(launch-command) "update"]
                  # A daemon whose keeper still owns the dir is its keeper's to restart.
                  :ensure-daemon (unless own-rt
                                   (fn [] (unless (os/stat (string dir "/" keeper/owner-file)) (ensure-daemon dir env endpoint))))
                  # A bare --resume (and `agents`) opens the sessions picker.
                  :open-screen (when (p :resume-bare) "sessions")
                  :theme (settings/get-setting conf "theme")
                  :enable-skill-commands (settings/get-setting conf "enableSkillCommands")
                  :telemetry (tm/build-client dir env "interactive")
                  :terminal (tabseq [k :in [:showImages :fullscreenMouse :notifyOnTurnEnd :showTerminalProgress]]
                              k (settings/get-setting conf (string "terminal." k)))
                  # The first-run row for a model nothing signs in (read on the
                  # connecting fiber, after first paint; never a refresh): on the
                  # very first run, the welcome screen in its place.
                  :onboarding (fn [model-id]
                                (def m (try (models/find-model model-id) ([_] nil)))
                                (def vars (if m (get models/key-env-vars (m :provider) []) []))
                                (def [ok stored] (protect (auth/load (auth/auth-path dir))))
                                (cond
                                  (not ok) [(string stored) :error]
                                  (and m (not (empty? vars)) (nil? (get stored (string (m :provider))))
                                       (nil? (models/env-key {:env env} (m :provider))))
                                  (if (settings/onboarding-shown conf)
                                    (notices/onboarding-row model-id (string (m :provider)) vars)
                                    {:onboarding {:model model-id :provider (string (m :provider))
                                                  :name (get provider-sign-in/names (string (m :provider)))}})))})
      (defer (when own-rt (runtime/shutdown own-rt) (remove-scratch scratch))
      (tui/run (fn []
                 (def c (if own-rt (local-client/connect own-rt) (ensure-daemon dir env endpoint)))
                 (when-let [_ (or (p :continue) (p :resume) (p :fork))
                            _ (nil? (p :session))
                            rows (in-session-dir (((c :call) "sessions.summaries" {}) :sessions) session-dir)]
                   (def picked (cond
                                 (p :continue) (previous-session rows session-cwd)
                                 (launch/find-session rows (or (p :resume) (p :fork)) session-cwd)))
                   (put info :session (if (p :fork) (((c :call) "session.fork" {:id picked}) :id) picked)))
                 c)
               info
               :tty-lib (when tty-env (fn [name] (get-in tty-env [(symbol name) :value]))))))
    # print and json
    (let [[files-ok files] (protect (launch/files (p :file-args) session-cwd
                                                  :auto-resize (settings/get-setting conf "images.autoResize")))]
      (unless files-ok (eprint files) (break 1))
      (print-run p :dir dir :env env :cwd session-cwd :json-mode (= mode "json") :model model
                 :launch launch-opts :session-dir session-dir :images (files :images)
                 :prompts (launch/prompts (p :messages) (files :text) (launch/read-piped-stdin env))))))
