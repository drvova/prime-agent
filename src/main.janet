# The `prime-agent` command: the composition root. It reads the process's
# working directory and environment once, as the launch environment, and
# hands them to the modes as data; nothing below it reads process state.

(import ./std/cli :as cli)
(import ./std/json :as json)
(import ./runtime/runtime :as runtime)
(import ./runtime/rpc :as rpc)
(import ./runtime/daemon :as daemon)
(import ./runtime/keeper :as keeper)
(import ./kernel/worker :as worker)
(import ./tui :as tui)
(import ./prompt_command :as prompt-command)

(def spec
  {:name "prime-agent"
   :doc "A coding agent whose one tool is a persistent, sandboxed Janet kernel."
   :options {:mode {:kind :string :short "m" :default "tui"
                    :choices ["tui" "print" "daemon" "rpc" "acp" "status" "shutdown"]
                    :doc "how to run"}
             :print {:kind :flag :short "p" :doc "answer the prompt once and exit (same as --mode print)"}
             :model {:kind :string :doc "model id from the catalog (default: the settings' defaultModel)"}
             :cwd {:kind :string :doc "working directory for the session (default: here)"}
             :agent-dir {:kind :string :doc "state directory (default: $PRIME_AGENT_DIR or ~/.prime-agent)"}
             :session {:kind :string :doc "open this saved session"}
             :script {:kind :string :doc "faux-model script (JSON file) for offline runs"}
             :help {:kind :flag :short "h" :doc "show this help"}}
   :positional [{:name :prompt :many true}]})

(defn- agent-dir [opts env]
  (or (opts :agent-dir) (get env "PRIME_AGENT_DIR") (string (get env "HOME" "/tmp") "/.prime-agent")))

(defn- self-path []
  (def f (dyn :current-file))
  (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f)))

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
        (os/spawn [(or (dyn *executable*) "janet") (self-path) "--mode" "daemon" "--agent-dir" dir] :pde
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
  (when (= "prompt" (first args))
    (break (prompt-command/run (slice args 1) cwd
                               (agent-dir {} env)
                               :home (get env "HOME" ""))))
  (def opts (try (cli/parse spec args)
              ([err] (eprint "prime-agent: " err "\n\n" (cli/help spec)) (break 2))))
  (when (opts :help) (print (cli/help spec)) (break 0))
  (def dir (agent-dir opts env))
  (def mode (if (or (opts :print) (and (= (opts :mode) "tui") (not (empty? (opts :prompt))) (not (opts :session))))
              "print" (opts :mode)))
  (def session-cwd (or (opts :cwd) cwd))
  (case mode
    "print"
    (let [rt (runtime/make-runtime dir :launch-env env)
          id (or (opts :session) (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))]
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
      (keeper/run dir [(or (dyn *executable*) "janet") (self-path) "--mode" "daemon" "--agent-dir" dir] env)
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
    "status"
    (let [c (try (daemon/connect dir) ([_] nil))]
      (if c
        (do (each s ((c :call) "sessions.list" {})
              (print (s :id) (if (s :open) "  open" "") "  " (s :cwd)))
          ((c :close)) 0)
        (do (print "no daemon is running for " dir) 1)))
    "shutdown"
    (let [c (try (daemon/connect dir) ([_] nil))]
      (when c ((c :call) "daemon.shutdown" {}) ((c :close)))
      0)
    "tui"
    (let [tty-env (try (native (string (worker/native-dir) "/tty.so")) ([_] nil))]
      (tui/run (fn [] (ensure-daemon dir env))
               {:cwd session-cwd :model (opts :model) :session (opts :session) :env env
                :script (load-script opts)}
               :tty-lib (when tty-env (fn [name] (get-in tty-env [(symbol name) :value])))))))
