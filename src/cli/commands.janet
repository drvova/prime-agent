# Public command routing (pa-cli `public_command.rs`, `global_flags.rs`):
# which argument is the command, help and its suggestions, the removed
# commands' guidance, each command's argument checks, and dispatch to the
# modules that run them. An invocation that is not a command (a prompt, a
# mode) is handed back to the modes.

(import ./registry :as registry)
(import ./report :as report)
(import ./agents :as agents)
(import ./services :as services)
(import ./mcp_servers :as mcp-servers)
(import ./package_commands :as package-commands)
(import ./telemetry_switch :as telemetry-switch)
(import ./sign_in :as sign-in)
(import ./model_list :as model-list)
(import ./session_store :as session-store)
(import ./self_update :as self-update)
(import ./reuse_command :as reuse-command)
(import ./config_command :as config-command)
(import ./incident :as incident)
(import ../std/natives :as natives)
(import ../prompt_command :as prompt-command)
(import ../runtime/rpc :as rpc)
(import ../runtime/daemon :as daemon)
(import ../agent_dir :as agent-dir)
(import ./legacy_daemon :as legacy-daemon)
(import ./legacy_restart :as legacy-restart)

(def value-flags "Global flags that take the next argument as their value (pa-cli `global_flags.rs`, and the port's own)."
  ["--mode" "--daemon-socket" "--provider" "--model" "--api-key" "--cwd" "--system-prompt"
   "--append-system-prompt" "--fork" "--session-dir" "--models" "--thinking" "--skill" "--prompt-template"
   "--theme" "--autonomous-gate" "--autonomous-gate-retries" "--autonomous-gate-timeout-ms"
   "--autonomous-max-continuations" "--autonomous-max-turns" "--autonomous-max-tokens"
   "--autonomous-timeout-ms" "--agent-dir" "--script" "--session"])

(def boolean-flags "Global flags that take no value."
  ["--help" "-h" "--version" "-v" "--continue" "-c" "--print" "-p" "--no-session" "--no-skills"
   "--no-prompt-templates" "--no-themes" "--no-context-files" "--autonomous" "--verbose" "--offline"])

(defn agent-dir
  ```The agent dir: the --agent-dir flag's, else $PRIME_AGENT_CODING_AGENT_DIR,
  else $PRIME_AGENT_DIR, else ~/.prime/agent (src/agent_dir.janet).```
  [flag env]
  (agent-dir/resolve flag env))

(defn- consumes-next? [args i]
  (def next (get args (inc i)))
  (def arg (args i))
  (and next (not= next "--")
       (cond (index-of arg value-flags) (not (string/has-prefix? "-" next))
             (index-of arg ["--resume" "-r"]) (not (string/has-prefix? "-" next))
             (index-of arg ["--print" "-p"]) false
             (and (string/has-prefix? "--" arg) (not (string/find "=" arg)) (not (index-of arg boolean-flags)))
             (not (string/has-prefix? "-" next)))))

(defn first-positional
  "The first argument that is not a flag or a flag's value: [index value after-separator], or nil."
  [args]
  (var i 0)
  (var found nil)
  (while (and (nil? found) (< i (length args)))
    (def a (args i))
    (cond
      (= a "--") (do (when (< (inc i) (length args)) (set found [(inc i) (args (inc i)) true])) (break))
      (string/has-prefix? "-" a) (+= i (if (consumes-next? args i) 2 1))
      (set found [i a false])))
  found)

(defn rotate-global-flags
  ```Move global flags written before a command behind it (and before its
  `--`), so `--agent-dir d list` runs `list --agent-dir d`. One-shot prompt
  runs and --version keep their order.```
  [args]
  (def p (first-positional args))
  (if (or (nil? p) (zero? (p 0)) (p 2)
          (not (or (index-of (p 1) (registry/public-command-names)) (index-of (p 1) registry/removed-command-names)))
          (some |(index-of $ ["--print" "-p" "--version" "-v"]) (slice args 0 (p 0))))
    args
    (let [moved (slice args 0 (p 0))
          rest (slice args (inc (p 0)))
          sep (index-of "--" rest)]
      (if sep
        [(p 1) ;(slice rest 0 sep) ;moved ;(slice rest sep)]
        [(p 1) ;rest ;moved]))))

(defn help-path
  "The command path a `help` request names (flags and their values skipped); nil on `--` or a bare --help."
  [args from]
  (def path @[])
  (var i from)
  (var result :pending)
  (while (and (= result :pending) (< i (length args)))
    (def a (args i))
    (cond
      (= a "--") (set result nil)
      (index-of a ["--help" "-h"]) (set result (unless (empty? path) path))
      (string/has-prefix? "-" a) (+= i (if (consumes-next? args i) 2 1))
      (do (array/push path a) (++ i))))
  (if (= result :pending) path result))

(defn- removed [args]
  (def command (first args))
  (def hint (case command
              "daemon" "Run \"prime-agent help\" to see the agent commands."
              "app" (when (= (get args 1) "update") "Use \"prime-agent update\".")
              "install" "Use \"prime-agent package install\"."
              "remove" "Use \"prime-agent package remove\"."
              "uninstall" "Use \"prime-agent package remove\"."
              "manage" "Use \"prime-agent agents\"."))
  (report/fail (string "Unknown command: " (string/join (take 2 args) " ")) hint))

(defn- print-help [path]
  (cond
    (empty? path) (do (print (registry/top-level-help)) 0)
    (index-of (first path) registry/removed-command-names) (removed path)
    (if-let [h (registry/command-help path)]
      (do (print h) 0)
      (let [parent (slice path 0 -2)
            s (registry/find-suggestion (last path) (map |(last ($ :path)) (registry/child-specs parent)))]
        (report/fail (string "Unknown command: " (string/join path " "))
                     (when s (string "Did you mean \"prime-agent help " (string/join [;parent s] " ") "\"?")))))))

(defn- usage-of [command] (string "Usage: prime-agent " ((registry/command-spec [command]) :usage)))

(defn- operands-ok?
  "Whether `args` hold between `lo` and `hi` operands besides --json; reports the usage when not."
  [args lo hi command]
  (def operands (filter |(not= $ "--json") args))
  (if (and (not (some |(string/has-prefix? "-" $) operands))
           (<= lo (length operands)) (or (nil? hi) (<= (length operands) hi)))
    true
    (do (report/fail (usage-of command)) false)))

(defn- boolean-options [args allowed command]
  (if-let [bad (find |(not (index-of $ allowed)) args)]
    (do (report/fail (string "Unknown option for " command ": " bad)
                     (string "Run \"prime-agent help " command "\" for usage."))
      nil)
    args))

(defn- schedule-args-ok? [args]
  (case (first args)
    "list" (let [operands (filter |(not (index-of $ ["--all" "-a" "--json"])) (slice args 1))]
             (or (and (<= (length operands) 1) (not (some |(string/has-prefix? "-" $) operands)))
                 (do (report/fail "Usage: prime-agent schedule list [--all] [agent] [--json]") false)))
    "cancel" (let [operands (filter |(not= $ "--json") (slice args 1))]
               (or (and (= 1 (length operands)) (not (string/has-prefix? "-" (first operands))))
                   (do (report/fail "Usage: prime-agent schedule cancel <job-id>") false)))
    true))

(defn- paste-lines
  ```A channel of the lines typed on standard input, closed at its end (a
  sign-in reads a closed paste channel as the user giving up).```
  []
  (def ch (ev/chan 8))
  (def next-line (rpc/line-reader (os/open "/dev/stdin" :r)))
  (ev/go (fn [] (while (def line (next-line)) (ev/give ch line)) (ev/chan-close ch)) nil (ev/chan 1))
  ch)

(defn handle
  ```Route `args` (without the program name). Returns [:done exit-code] for
  a command, or [:continue args] (attach's rewritten into a resume) for the
  modes to run. `env` and `cwd` are the launch environment and directory;
  :interactive says whether standard input is a terminal; :launch is the
  command that starts this program again (a coordinated update starts its
  daemon with it).```
  [args &named env cwd interactive launch]
  # Installers from before the kernel was built in run the release binary
  # with this one flag after extracting it; nothing is left to prepare.
  (when (and (= 1 (length args)) (= (first args) "--prime-agent-bootstrap"))
    (print "kernel: built in, nothing to prepare")
    (break [:done 0]))
  # install.sh retires an earlier product's daemon with the binary it just
  # published: `--internal-stop-legacy-daemon <ts|ours> <socket>` prints
  # the verdict (src/cli/legacy_daemon.janet).
  (when (and (= 3 (length args)) (= (first args) "--internal-stop-legacy-daemon")
             (index-of (args 1) ["ts" "ours"]))
    (print (legacy-daemon/stop (args 2) (args 1)))
    (break [:done 0]))
  (def args (rotate-global-flags args))
  (when (= (first args) "help")
    (when-let [path (help-path args 1)]
      (when (registry/help-request? path) (break [:done (print-help path)]))))
  (def command (first args))
  (cond
    (nil? command) (break [:continue args])
    (index-of command registry/removed-command-names) (break [:done (removed args)])
    (not (index-of command (registry/public-command-names))) (break [:continue args]))
  (def sep (index-of "--" args))
  (when-let [h (find-index |(index-of $ ["--help" "-h"]) (slice args 1 (or sep (length args))))]
    # The help is the longest command path the words before --help spell.
    (def path @[])
    (var j 0)
    (while (and (<= j h) (registry/command-spec [;path (args j)]))
      (array/push path (args j))
      (++ j))
    (break [:done (print-help path)]))
  # The global --agent-dir and --daemon-socket are taken out before the
  # command's own arguments.
  (var dir-flag nil)
  (var socket-flag nil)
  (def rest @[])
  (var i 1)
  (while (< i (length args))
    (def a (args i))
    (cond
      (and (= a "--agent-dir") (or (nil? sep) (< i sep)) (< (inc i) (length args))) (do (set dir-flag (args (inc i))) (+= i 2))
      (and (string/has-prefix? "--agent-dir=" a) (or (nil? sep) (< i sep))) (do (set dir-flag (string/slice a 12)) (++ i))
      (and (= a "--daemon-socket") (or (nil? sep) (< i sep)) (< (inc i) (length args))) (do (set socket-flag (args (inc i))) (+= i 2))
      (and (string/has-prefix? "--daemon-socket=" a) (or (nil? sep) (< i sep))) (do (set socket-flag (string/slice a 16)) (++ i))
      (do (array/push rest a) (++ i))))
  (def dir (agent-dir dir-flag env))
  # The daemon's endpoint (daemon/endpoint-files) for every daemon command:
  # --daemon-socket, else PRIME_AGENT_DAEMON_SOCKET, `~` expanded and a
  # relative path taken from `cwd`; nil is the default endpoint.
  (def endpoint (when-let [e (or socket-flag (let [v (get env daemon/socket-var "")] (unless (empty? v) v)))]
                  (def home (get env "HOME" ""))
                  (def expanded (cond (= e "~") home (string/has-prefix? "~/" e) (string home (string/slice e 1)) e))
                  (if (or (string/has-prefix? "/" expanded) (nil? cwd)) expanded (string cwd "/" expanded))))
  (def passed-flags [;(if dir-flag ["--agent-dir" dir-flag] []) ;(if socket-flag ["--daemon-socket" socket-flag] [])])
  (def code
    (case command
      # `help` naming no command is a message, as in the Rust release.
      "help" (break [:continue args])
      # The agents view: the TUI opened on its sessions picker.
      "agents" (if (some |(not (string/has-prefix? "-" $)) rest)
                 (report/fail "Usage: prime-agent agents")
                 (break [:continue ["--resume" "" ;rest ;passed-flags]]))
      "list" (agents/run "list" rest dir endpoint)
      "sessions" (agents/run "sessions" rest dir endpoint)
      "stop" (if (operands-ok? rest 1 1 "stop") (agents/run "kill" rest dir endpoint) 1)
      "rename" (if (operands-ok? rest 2 nil "rename") (agents/run "rename" rest dir endpoint) 1)
      "send" (agents/run "send" rest dir endpoint)
      "schedule"
      (let [children (map |(last ($ :path)) (registry/child-specs ["schedule"]))
            sub (first rest)]
        (cond
          (nil? sub) (report/fail "Missing schedule command." "Run \"prime-agent help schedule\" for usage.")
          (not (index-of sub children))
          (report/fail (string "Unknown schedule command: " sub)
                       (if-let [s (registry/find-suggestion sub children)]
                         (string "Did you mean \"prime-agent schedule " s "\"?")
                         "Run \"prime-agent help schedule\" for usage."))
          (not (schedule-args-ok? rest)) 1
          (agents/run "cron" rest dir endpoint)))
      "attach"
      (let [agent (first rest)]
        (cond
          (or (nil? agent) (string/has-prefix? "-" agent) (some |(not (string/has-prefix? "-" $)) (slice rest 1)))
          (report/fail "Usage: prime-agent attach <agent>")
          (some |(index-of $ ["--resume" "-r" "--continue" "-c" "--session"]) rest)
          (report/fail "attach cannot be combined with --resume, --continue, or --fork.")
          (break [:continue ["--session" agent ;(slice rest 1) ;passed-flags]])))
      "status" (if-let [o (boolean-options rest ["--json"] "status")]
                 (services/status dir (index-of "--json" o) :endpoint endpoint) 1)
      "doctor" (if-let [o (boolean-options rest ["--fix" "--json"] "doctor")]
                 (if (index-of "--fix" o)
                   (services/doctor-fix dir (index-of "--json" o) :endpoint endpoint)
                   (services/status dir (index-of "--json" o) :endpoint endpoint))
                 1)
      "shutdown" (if-let [o (boolean-options rest ["--force" "--json"] "shutdown")]
                   (services/shutdown dir (truthy? (index-of "--json" o)) (truthy? (index-of "--force" o))
                                      :interactive interactive :endpoint endpoint)
                   1)
      "telemetry" (telemetry-switch/run rest dir cwd env)
      "export-jsonl" (session-store/export-jsonl rest dir cwd :endpoint endpoint)
      "import-sessions" (session-store/import-sessions rest dir env :endpoint endpoint)
      "login" (sign-in/login rest dir env (when interactive (paste-lines)))
      "logout" (sign-in/logout rest dir)
      "mcp" (let [[ok r] (protect (mcp-servers/run rest dir))]
              (if ok (do (print r) 0) (report/fail r)))
      "package" (package-commands/run rest dir cwd (get env "HOME" ""))
      "model" (cond
                (nil? (first rest)) (report/fail "Missing model command." "Run \"prime-agent help model\" for usage.")
                (not= (first rest) "list")
                (report/fail (string "Unknown model command: " (first rest))
                             (if (registry/find-suggestion (first rest) ["list"])
                               "Did you mean \"prime-agent model list\"?"
                               "Run \"prime-agent help model\" for usage."))
                (> (length rest) 2) (report/fail "Usage: prime-agent model list [search]")
                (model-list/run (slice rest 1) dir env))
      "session" (cond
                  (nil? (first rest)) (report/fail "Missing session command." "Run \"prime-agent help session\" for usage.")
                  (not= (first rest) "export")
                  (report/fail (string "Unknown session command: " (first rest))
                               (if (registry/find-suggestion (first rest) ["export"])
                                 "Did you mean \"prime-agent session export\"?"
                                 "Run \"prime-agent help session\" for usage."))
                  (session-store/export-html (slice rest 1) dir cwd env :endpoint endpoint))
      "prompt" (prompt-command/run rest cwd dir :home (get env "HOME" ""))
      "reuse" (reuse-command/run rest dir cwd env :endpoint endpoint)
      "incident" (incident/run rest dir (math/floor (* 1000 (os/clock :realtime))) env)
      "config" (config-command/run rest dir cwd (get env "HOME" "")
                                   (when-let [t (try (native (string (natives/native-dir) "/tty.so")) ([_] nil))]
                                     (fn [name] (get-in t [(symbol name) :value]))))
      # Only the release binary (csrc/standalone.c) is an installed one.
      # A TypeScript release's handoff of its daemon's sessions
      # (src/cli/legacy_restart.janet); `launch` starts this build.
      "update" (if (index-of legacy-restart/flag rest)
                 (legacy-restart/run rest :socket endpoint :dir dir :launch launch :env env)
                 (self-update/run rest :env env :agent-dir dir :endpoint endpoint
                                :executable (when (dyn :prime-agent-standalone) (dyn *executable*))))))
  [:done code])
