# The `prime-agent` command: the composition root. It reads the process's
# working directory and environment once, as the launch environment, and
# hands them to the modes as data; nothing below it reads process state.

(import ./std/cli :as cli)
(import ./std/json :as json)
(import ./runtime/runtime :as runtime)
(import ./runtime/rpc :as rpc)
(import ./runtime/daemon :as daemon)
(import ./runtime/keeper :as keeper)
(import ./std/natives :as natives)
(import ./tui :as tui)
(import ./catalog :as catalog)
(import ./transcript :as transcript)
(import ./cli/commands :as commands)
(import ./cli/registry :as registry)
(import ./telemetry :as tm)
(import ./settings :as settings)
(import ./auth :as auth)
(import ./ai/models :as models)
(import ./tui/notices :as notices)

(def spec
  {:name "prime-agent"
   :options {:mode {:kind :string :short "m" :default "text"
                    :choices ["text" "tui" "print" "daemon" "rpc" "acp"]}
             :print {:kind :flag :short "p"}
             :model {:kind :string}
             :cwd {:kind :string}
             :agent-dir {:kind :string}
             :session {:kind :string}
             :resume {:kind :string :short "r"}
             :continue {:kind :flag :short "c"}
             :script {:kind :string}
             :version {:kind :flag :short "v"}
             :help {:kind :flag :short "h"}}
   :positional [{:name :prompt :many true}]})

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

(defn run
  "Run the command with `args` (without the program name). Returns an exit code."
  [args &named env cwd]
  (def env (or env (os/environ)))
  (def cwd (or cwd (os/cwd)))
  (def routed (commands/handle args :env env :cwd cwd
                               :interactive (truthy? (os/isatty stdin))))
  (when (= :done (first routed)) (break (routed 1)))
  (def opts (try (cli/parse spec (routed 1))
              ([err] (eprint "Error: " err "\nRun \"prime-agent --help\" for usage.") (break 2))))
  (when (opts :help) (print (registry/top-level-help)) (break 0))
  (when (opts :version) (print registry/version) (break 0))
  (def dir (commands/agent-dir (opts :agent-dir) env))
  (def chosen (or (opts :session) (opts :resume)))
  (def mode (cond (opts :print) "print"
                  (and (index-of (opts :mode) ["text" "tui"]) (not (empty? (opts :prompt))) (not chosen)) "print"
                  (= (opts :mode) "text") "tui"
                  (opts :mode)))
  (def session-cwd (or (opts :cwd) cwd))
  (case mode
    "print"
    (let [rt (runtime/make-runtime dir :launch-env env :execution-mode "print")
          id (or chosen
                 (when (opts :continue) (previous-session ((catalog/page (rt :store)) :rows) session-cwd))
                 (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))]
      (defer (runtime/shutdown rt)
        (runtime/open-session rt id {:create true :cwd session-cwd :model (opts :model) :env env
                                     :script (load-script opts)})
        (def t (runtime/prompt rt id (string/join (opts :prompt) " ")))
        (def done (runtime/wait-task rt (t :id) 3600))
        (if (= (done :status) "done")
          (do (print (get-in done [:result :text])) 0)
          (do (eprint "prime-agent: " (or (done :error) (done :status))) 1))))
    "daemon"
    (if (get env keeper/keeper-env)
      (keeper/run dir [;(launch-command) "--mode" "daemon" "--agent-dir" dir] env)
      (let [d (daemon/start dir :launch-env env)
            stopped (ev/chan 1)]
        (os/sigaction :term (fn [] ((d :stop)) (ev/give stopped true)) true)
        (os/sigaction :int (fn [] ((d :stop)) (ev/give stopped true)) true)
        (while (not (d :stopped)) (ev/sleep 0.2))
        0))
    "rpc"
    (let [rt (runtime/make-runtime dir :launch-env env)]
      (rpc/run-stdio rt (os/open "/dev/stdin" :r) (os/open "/dev/stdout" :w))
      (runtime/shutdown rt)
      0)
    "acp"
    (let [rt (runtime/make-runtime dir :launch-env env)]
      (rpc/run-acp rt (os/open "/dev/stdin" :r) (os/open "/dev/stdout" :w) :launch-env env)
      (runtime/shutdown rt)
      0)
    "tui"
    (let [tty-env (try (native (string (natives/native-dir) "/tty.so")) ([_] nil))]
      # The TUI reads :session once connected, so --continue resolves the
      # previous session after the first paint, on the connecting fiber.
      (def conf (settings/open dir :cwd session-cwd))
      (def info @{:cwd session-cwd :model (opts :model) :session chosen :env env :script (load-script opts) :agent-dir dir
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
                 (when (and (opts :continue) (not chosen))
                   (put info :session (previous-session (((c :call) "sessions.summaries" {}) :sessions) session-cwd)))
                 c)
               info
               :tty-lib (when tty-env (fn [name] (get-in tty-env [(symbol name) :value])))))))
