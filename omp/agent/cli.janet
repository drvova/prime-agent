# Command-line projection: `omp <command> ...` calls (cli-main args).
#   run --provider id --model m [--session name] [--steps n] [--context-budget tokens]
#       [--access none|read|write|shell] [--web yes|no] [--restore-checkpoints yes|no] prompt...
#     Cells reach the working directory with the given access (default shell, as the
#     owner of the Rust release has); the policy is enforced natively. Checkpoints a cell
#     takes are kept under $OMP_DATA/checkpoints/<session>; restoring one needs
#     --restore-checkpoints yes and the user's yes on the terminal.
#     --untrusted SOURCE runs the turn as outside content from SOURCE (Rust's trust gate:
#     reads only; agent/assembly.janet), e.g. for a relayed webhook body.
#   chat (same options as run, no prompt): an interactive session; Ctrl-C stops a turn
#   serve [--socket path] [--question-timeout seconds]: the daemon (agent/daemon.janet),
#     default $OMP_DATA/daemon.sock; a cell's questions (checkpoint restore, ask) go to
#     the client whose turn runs, unanswered ones time out (default 300 s)
#   ask [--socket path] (run's options) prompt...: one turn on a daemon session; its
#     questions are answered with a line on stdin. --steps and --context-budget apply to
#     this turn; the other options when the prompt creates the session.
#   sessions [--socket path]: the daemon's open sessions
#   (ask and sessions are agent/client.janet: the host loads only that for them.)
#   tui (run's options) [--socket path]: full-screen client of an in-process daemon, or with
#     --socket attached to a running `serve` (agent/tui.janet)
#   models --provider id
#   import [--session name] <rust-session.jsonl | session id>: a Rust prime-agent session as
#     the durable session `name` (default rust-<id>), with a report of what was not migrated
#     (agent/import.janet); an id is looked up under the Rust agent dir's sessions/
#   generations [list] | show <id> | diff <id> | evaluate <id> | approve <id> | activate <id>
#     | rollback <cell> | prune: /generations (agent/daemon.janet) on this terminal (prune
#     removes rejected and declined generations no activation history names)
#   login PROVIDER [--api-key] / logout PROVIDER: OMP's credential store (agent.db), natively
# State lives under $OMP_DATA (default ~/.omp/native): sessions/<name>.jdn
# (durable history), mcp.json ({"mcpServers": {...}}, as in the Rust settings; read after
# OMP's own MCP files, agent/omp-config.janet omp-mcp-files), generations/ (versioned behaviour) and an optional providers.jdn:
# extra provider cells, e.g. a local endpoint, as a JDN list of declarations. Their
# credentials are still only sent to origins bound in native policy. A declaration of
# only {:id :models} adds model metadata (agent/catalog.janet) to an existing provider:
#   {:id :ollama :models {"qwen3" {:reasoning true :context 32768 :max-output 8192}}}

(def- usage-text
  `usage:
  omp run --provider ID --model M [--session NAME] [--steps N] [--context-budget TOKENS]
                 [--access none|read|write|shell] [--web yes|no] [--restore-checkpoints yes|no]
                 [--untrusted SOURCE] PROMPT...
  omp chat --provider ID --model M [run's options]
  omp serve [--socket PATH] [--question-timeout SECONDS]
  omp ask [--socket PATH] --provider ID --model M [--session NAME] [--steps N] [--context-budget TOKENS]
                 [--access A] [--web yes|no] [--restore-checkpoints yes|no] [--untrusted SOURCE] PROMPT...
  omp sessions [--socket PATH]
  omp tui [--socket PATH] --provider ID --model M [--session NAME] [--access A] [--web yes|no]
                 [--restore-checkpoints yes|no]
  omp models --provider ID
  omp import [--session NAME] RUST-SESSION-FILE|SESSION-ID
  omp generations [list] | show ID | diff ID | evaluate ID | approve ID | activate ID | rollback CELL | prune`)

(defn- open-store [] (open-generations (data-dir "generations")))

# The MCP config files the host read at startup (OMP's, then $OMP_DATA/mcp.json).
(defn- mcp-config-files []
  (def files (native/mcp-config-files))
  (if (empty? files) [(string (data-dir) "/mcp.json")] files))

(defn- load-registry []
  (def r (standard-registry))
  (def file (string (data-dir) "/providers.jdn"))
  (when (os/stat file)
    (def declarations (parse (slurp file)))
    (assert (indexed? declarations) "providers.jdn must be a list of provider declarations")
    (each d declarations
      (if (and (d :models) (nil? (d :protocol)))
        (define-models r (d :id) (d :models))
        (define-provider r d))))
  r)

# The shared configuration of every agent this process opens. Its runtime's cells load
# with load-base-cells (after the daemon's core cell, when there is a daemon).
(defn- base-config [&opt registry]
  (def registry (or registry (load-registry)))
  {:registry registry :store (open-store) :runtime (new-runtime registry)
   :mcp (load-mcp-files (mcp-config-files) :user (try (string ((omp-dirs) :agent-dir) "/mcp.json") ([_] nil)))
   :sessions-dir (data-dir "sessions") :checkpoints-dir (data-dir "checkpoints")
   :worktrees (data-dir "worktrees")})

# The cells of this process (agent/user-cells.janet load-cells): the active generations,
# and with options {:dirs :extensions :no-extensions} the user cells (by default only the
# generations); each refusal is reported, the rest run.
(defn- load-base-cells [base &opt options]
  (def state (load-cells (base :runtime)
                         (merge (or options {:dirs (try (omp-dirs) ([_] nil)) :no-extensions true})
                                {:store (base :store)})))
  (each r (state :refusals)
    (eprint "cell " (or (r :id) (r :path)) " refused: " (r :error)
            (if (r :kept) " (the previous version keeps running)" "")))
  state)

(defn- with-local-agent [options f]
  (def turn (turn-config options))
  (def base (base-config))
  (load-base-cells base)
  (def agent (open-agent (merge base turn {:root (os/cwd)
                                           :log (string (base :sessions-dir) "/" (turn :session) ".jdn")
                                           :checkpoints (string (base :checkpoints-dir) "/" (turn :session))
                                           :worktree-session (turn :session)
                                           :restore-checkpoints (= "yes" (options :restore-checkpoints))})))
  (defer (do ((agent :close)) (mcp-close (base :mcp)))
    (f agent)))

(defn- local-turn [agent prompt &opt untrusted]
  (def result ((agent :run) prompt |(when-let [m (event-message $)] (show m)) untrusted))
  (show {:type "done" :status (string (result :status)) :usage (result :usage)
         :error (get-in result [:failure :message])})
  result)

(defn- run-command [args]
  (def [options words] (parse-options args [;local-option-names :untrusted]))
  (assert (not (empty? words)) "prompt required")
  (with-local-agent options
    (fn [agent] (if (= :complete ((local-turn agent (string/join words " ") (options :untrusted)) :status)) 0 1))))

(defn- chat-command [args]
  (def [options _] (parse-options args local-option-names))
  (with-local-agent options
    (fn [agent]
      (eprint "omp — session " (or (options :session) "default") ". /exit to leave, Ctrl-C stops a turn.")
      (forever
        (def line (getline "> "))
        (when (or (nil? line) (empty? line)) (break))
        (def prompt (string/trim line))
        (cond
          (= prompt "/exit") (break)
          (empty? prompt) nil
          (local-turn agent prompt)))
      0)))

(defn- serve-command [args]
  (def [options _] (parse-options args [:socket :question-timeout]))
  (def base (base-config))
  (def daemon (new-daemon (merge base {:question-timeout (integer-option options :question-timeout 300)})))
  (load-base-cells base)
  (def path (socket-path options))
  (eprint "serving on " path)
  (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
    (daemon-serve daemon path))
  0)

# Without --socket the daemon runs in this process: during a turn Ctrl-C raises SIGINT,
# which cancels it natively (except while a question is open); questions are answered
# inline either way (main.odin routes them to the host for `tui`). With --socket the TUI
# attaches to a running `serve`: Ctrl-C sends a cancel request.
(defn- tui-command [args]
  (def [options _] (parse-options args [:socket ;local-option-names]))
  (def turn (turn-config options))
  (defn saved-sessions [dir]
    (fn [] (seq [file :in (or (os/dir dir) [])
                 :let [name (string/slice file 0 (max 0 (- (length file) 4)))]
                 :when (and (string/has-suffix? ".jdn" file)
                            (peg/match '(* (some (+ (range "az" "09") "-")) -1) name))]
             name)))
  (def ui {:session (turn :session) :provider (string (turn :provider)) :model (turn :model)
           :prompt (prompt-fields turn options)})
  (if (options :socket)
    (tui-run (merge ui {:request (fn [request on-message] (daemon-request (options :socket) request on-message))
                        :saved-sessions (saved-sessions (data-dir "sessions"))}))
    (let [base (base-config)
          daemon (new-daemon base)]
      (load-base-cells base)
      (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
        (tui-run (merge ui {:signals true
                            :request (fn [request on-message] (daemon-local daemon request on-message))
                            :saved-sessions (saved-sessions (base :sessions-dir))}))))))

(var- omp-models-command nil)
(defn- models-command [args]
  (unless (= "--provider" (first args)) (break (omp-models-command args)))
  (def [options _] (parse-options args [:provider]))
  (def models (provider-list-models (load-registry) (keyword (assert (options :provider) "--provider required"))))
  (if (models :failure)
    (do (eprint "error: " (get-in models [:failure :message])) 1)
    (do (each m (models :models) (print (if (dictionary? m) (m :id) m))) 0)))

(defn- import-command [args]
  (def [options words] (parse-options args [:session]))
  (assert (one? (length words)) "import takes one Rust session file or session id")
  (def source (rust-session-path (first words)))
  (assert (os/stat source) (string "no such file: " source))
  (def id (assert (rust-session-id source) (string source " is not a Rust session file (no session header line)")))
  (def name (or (options :session) (import-session-name id)))
  (assert (peg/match '(* (some (+ (range "az" "09") "-")) -1) name)
          "session names use lowercase letters, digits and dashes")
  (def log (string (data-dir "sessions") "/" name ".jdn"))
  (assert (not (os/stat log)) (string "session " name " already exists; choose another with --session"))
  (def report (import-rust-session source log))
  (print (import-report-text report))
  (print "Continue it with: omp chat --session " name " --provider ID --model M"
         (if (report :cwd) (string "  (from " (report :cwd) ")") ""))
  0)

# `omp generations ...` is /generations (agent/daemon.janet), run on this terminal: its
# approval asks here, natively, as it does for the in-process TUI.
(defn- generations-command [args]
  (def base (base-config))
  (def daemon (new-daemon base))
  (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
    (load-base-cells base)
    (def result (daemon-command daemon (string/join ["/generations" ;args] " ")
                                |(when (= "text" ($ :type)) (print ($ :delta)))))
    (if (= :complete (result :status)) 0
      (do (eprint "error: " (get-in result [:failure :message])) 1))))


# --- omp [flags] [@file...] [prompt...]: OMP's launch command --------------------------
#
# One declaration per flag: [name aliases value? help]. Parsing and help derive from it.
(def- launch-flags
  [[:model ["-m"] "SELECTOR" "provider/id[:thinking]; fuzzy ids as OMP resolves them"]
   [:provider [] "ID" "provider of --model when the id alone is ambiguous"]
   [:thinking [] "LEVEL" "off|minimal|low|medium|high|xhigh|max (default: settings, else high)"]
   [:continue ["-c"] nil "continue the newest session of this directory"]
   [:resume ["-r"] "ID" "continue the session with this id (or id prefix, or .jsonl path)"]
   [:session [] "ID|PATH" "same as --resume"]
   [:no-session [] nil "keep nothing: an in-memory session"]
   [:cwd [] "DIR" "work in DIR"]
   [:print ["-p"] nil "one-shot: answer, print and exit (implied without a terminal)"]
   [:mode [] "text|json" "print mode output: text, or JSON lines of events"]
   [:tools [] "LIST" "comma-separated tools to offer (e.g. read,edit,bash); eval alone = the programmable runtime"]
   [:no-tools [] nil "offer no tools"]
   [:system-prompt [] "TEXT" "replace the system prompt"]
   [:append-system-prompt [] "TEXT" "append to the system prompt"]
   [:access [] "LEVEL" "none|read|write|shell: the native policy of tools (default shell)"]
   [:web [] "yes|no" "public web reads from tools (default yes)"]
   [:steps [] "N" "model requests per turn (default 24)"]
   [:extension ["-e"] "PATH" "load an extension cell (a .janet file or a directory; repeatable)"]
   [:no-extensions [] nil "load only -e cells, not .omp/extensions, ~/.omp/agent/extensions or `extensions:`"]
   [:version ["-v"] nil "print the version"]
   [:help ["-h"] nil "this help"]])

(defn- launch-help []
  (def rows (seq [[name aliases value help] :in launch-flags]
              [(string/join [;aliases (string "--" name)] ", ") (or value "") help]))
  (string "omp " omp-version " — native coding agent (Odin + Janet)\n\n"
          "usage: omp [flags] [@file...] [prompt...]\n"
          "       omp models [search] | config list|get KEY|path | sessions-list\n"
          "       omp login PROVIDER [--api-key] | logout PROVIDER (OMP's agent.db)\n"
          "       omp run|chat|serve|ask|sessions|tui|import|generations ... (native daemon commands)\n\nflags:\n"
          (string/join (map (fn [[f v h]] (string/format "  %-28s %s" (string f " " v) h)) rows) "\n")
          "\n\nIn the interactive session (and as a -p prompt): /help lists the commands, those extension\n"
          "cells add included; /<command> from .omp/commands, /skill:<name>."))

(defn- parse-launch [args]
  (def by-name @{})
  (each [name aliases value] launch-flags
    (put by-name (string "--" name) [name value])
    (each a aliases (put by-name a [name value])))
  (def options @{})
  (def words @[])
  (var i 0)
  (while (< i (length args))
    (def arg (args i))
    (if-let [[name value] (by-name arg)]
      (if value
        (do (assert (< (+ i 1) (length args)) (string "missing value for " arg))
          # --extension repeats; every other flag takes its last value.
          (put options name (if (= name :extension) [;(or (options name) []) (args (+ i 1))] (args (+ i 1))))
          (+= i 2))
        (do (put options name true) (++ i)))
      (do (assert (not (and (string/has-prefix? "-" arg) (> (length arg) 1) (empty? words)))
                  (string "unknown flag " arg " (omp --help)"))
        (array/push words arg) (++ i))))
  [options words])

# Words starting with @ attach files: their text leads the prompt, as OMP's file mentions.
(defn- launch-prompt [words]
  (def files @[])
  (def text @[])
  (each w words
    (if (and (string/has-prefix? "@" w) (> (length w) 1))
      (let [path (string/slice w 1)]
        (assert (= :file (os/stat path :mode)) (string "no such file: " path))
        (array/push files (string "<file path=\"" path "\">\n" (slurp path) "\n</file>")))
      (array/push text w)))
  (def prompt (string/join text " "))
  (cond (empty? files) prompt
        (empty? prompt) (string/join files "\n")
        (string (string/join files "\n") "\n\n" prompt)))

# Every model the session can use: the catalog, providers.jdn and OMP's models.yml with the
# keys the host bound natively.
(defn- omp-registry [dirs]
  (def r (load-registry))
  (omp-apply-providers r (omp-models dirs) (native/omp-credentials))
  r)

(defn- pick-model [registry settings options]
  (def selector (or (options :model) (setting settings "modelRoles.default")))
  (def picked (if selector
                (let [selector (if (and (options :provider) (not (string/find "/" selector)))
                                 (string (options :provider) "/" selector) selector)]
                  (or (resolve-model registry selector)
                      # A model the catalog does not list, of a provider it has (a new id,
                      # a custom endpoint): used as named, without metadata.
                      (when-let [[provider id] (peg/match ~(* (<- (to "/")) "/" (<- (some 1))) selector)]
                        (when (get-in registry [:providers (keyword provider)])
                          {:provider (keyword provider) :model id :info nil}))
                      (errorf "no model matches %s (omp models lists them)" selector)))
                (or (default-model registry)
                    (error "no model available: set a provider key (e.g. ANTHROPIC_API_KEY) or --model"))))
  (def level (or (options :thinking) (picked :thinking) (setting settings "defaultThinkingLevel")))
  (merge picked {:thinking (thinking-for (picked :info) (when level (keyword level)))}))

(defn- launch-command [args]
  (def [options words] (parse-launch args))
  (cond
    (options :version) (do (print "omp " omp-version) 0)
    (options :help) (do (print (launch-help)) 0)
    (do
      (when (options :cwd) (os/cd (options :cwd)))
      (def cwd (os/cwd))
      (def dirs (omp-dirs :cwd cwd))
      (def settings (omp-settings dirs))
      (def registry (omp-registry dirs))
      (def model (pick-model registry settings options))
      (def access (keyword (or (options :access) "shell")))
      (assert (index-of access [:none :read :write :shell]) "--access must be none, read, write or shell")
      (def resume (or (options :resume) (options :session)))
      (def session-file (cond resume (or (omp-session-file dirs resume) (errorf "no session %s in %s" resume cwd))
                              (options :continue) (omp-latest-session dirs)))
      # The daemon names sessions; an OMP session is named by its id.
      (def name (if session-file
                  (get-in (omp-read-session session-file) [:header :id])
                  (string "new-" (math/floor (os/time)))))
      (def tty (native/terminal-size))
      (def print-mode (or (options :print) (nil? tty)))
      (def prompt (launch-prompt words))
      (def base (merge (base-config registry)
                       {:omp (not (options :no-session))
                        :can-ask (not print-mode) :tools (if (= "eval" (options :tools)) :eval :omp)
                        :allow-tools (cond (options :no-tools) []
                                           (and (options :tools) (not= "eval" (options :tools)))
                                           (map string/trim (string/split "," (options :tools))))}))
      (when-let [system (options :system-prompt)] (put base :system system))
      (def daemon (new-daemon base))
      # Generations and extension cells, after the daemon's own commands.
      (load-base-cells base {:dirs dirs :extensions (options :extension) :no-extensions (options :no-extensions)})
      (when (options :no-session) (put base :sessions-dir nil))
      (def fields {:cwd cwd :provider (string (model :provider)) :model (model :model)
                   :thinking (when (model :thinking) (string (model :thinking)))
                   :pin-model (truthy? (options :model))
                   :access (string access) :web (not= "no" (options :web))
                   :steps (when (options :steps) (scan-number (options :steps)))})
      (when-let [extra (options :append-system-prompt)]
        (put base :append-system extra))
      (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
        (if print-mode
          (do
            (assert (not (empty? prompt)) "prompt required in print mode (omp -p \"...\")")
            (var status 1)
            (daemon-local daemon (merge fields {:type "prompt" :session name :text prompt})
                          (fn [m]
                            (if (= "json" (options :mode))
                              (print (json-encode (table/to-struct (tabseq [[k v] :pairs m :when (not (function? v))] k v))))
                              (show m))
                            (when (= "done" (m :type)) (set status (if (= "complete" (m :status)) 0 1)))))
            status)
          (tui-run {:session name :provider (string (model :provider)) :model (model :model)
                    :thinking (fields :thinking) :omp (not (options :no-session))
                    :theme {:dark (setting settings "theme.dark") :light (setting settings "theme.light")
                            :dir (string (dirs :agent-dir) "/themes")}
                    :prompt fields :signals true :initial (unless (empty? prompt) prompt)
                    :request (fn [request on-message] (daemon-local daemon request on-message))
                    :saved-sessions (fn [] (map |($ :id) (omp-list-sessions dirs)))}))))))

(set omp-models-command (fn omp-models-command [args]
  (def dirs (omp-dirs :cwd (os/cwd)))
  (def rows (list-models (omp-registry dirs) :search (first args)))
  (print (format-models rows))
  0))

(defn- config-command [[action key]]
  (def dirs (omp-dirs :cwd (os/cwd)))
  (case action
    "path" (do (print (dirs :agent-dir) "/config.yml") 0)
    "get" (do (print (json-encode (setting (omp-settings dirs) (assert key "config get KEY")))) 0)
    "list" (do (print (json-encode (omp-settings dirs))) 0)
    (do (eprint "usage: omp config list | get KEY | path") 2)))

(defn- sessions-list-command [_]
  (each s (omp-list-sessions (omp-dirs :cwd (os/cwd)))
    (print (s :id) "  " (s :timestamp) "  " (or (s :title) "")))
  0)

# --- omp login / logout: OMP's credential store (agent.db), written natively -------------
# The secret never passes through Janet: the host reads the pasted code or key from stdin,
# runs the loopback callback listener, exchanges the code and writes the row (oauth.odin).
(def- login-usage
  `usage: omp login PROVIDER            OAuth login (anthropic, openai-codex)
       omp login PROVIDER --api-key  store an API key read from stdin
       omp logout PROVIDER`)

(defn- login-command [args]
  (def provider (find |(not (string/has-prefix? "-" $)) args))
  (unless provider (eprint login-usage) (break 2))
  (if (has-value? args "--api-key")
    (do
      (eprint "Paste the API key for " provider " and press Enter:")
      (def stored (native/login-api-key provider))
      (print "Stored an API key for " provider)
      (print "Credentials saved to " (stored :agent-db))
      0)
    (do
      (def login (native/oauth-login-start provider))
      (print (login :name) " login")
      (print (login :instructions))
      (print "
Open this URL in your browser:
" (login :url) "
")
      (print (if (login :listening)
               (string "Waiting for the browser to return to " (login :redirect-uri)
                       " — or paste the final redirect URL or the code here:")
               "Paste the final redirect URL or the authorization code here:"))
      (flush)
      (def done (native/oauth-login-finish))
      (def who (or (done :email) (done :account)))
      (print "
Logged in to " (login :name) (if who (string " as " who) "")
             (if (done :org) (string " (" (done :org) ")") ""))
      (print "Credentials saved to " (done :agent-db))
      0)))

(defn- logout-command [args]
  (def provider (first args))
  (unless provider (eprint login-usage) (break 2))
  (def n (native/oauth-logout provider))
  (print (if (zero? n) (string "No stored credentials for " provider)
           (string "Removed " n " stored credential" (if (= n 1) "" "s") " for " provider)))
  0)

(defn cli-main [args]
  (try
    (do
      # An invalid OMP_PROFILE/PI_PROFILE is reported before anything runs (OMP's runCli).
      (omp-profile)
      (case (first args)
        "run" (run-command (array/slice args 1))
        "chat" (chat-command (array/slice args 1))
        "serve" (serve-command (array/slice args 1))
        "ask" (client-main args)
        "sessions" (client-main args)
        "tui" (tui-command (array/slice args 1))
        "models" (models-command (array/slice args 1))
        "import" (import-command (array/slice args 1))
        "generations" (generations-command (array/slice args 1))
        "config" (config-command (array/slice args 1))
        "sessions-list" (sessions-list-command (array/slice args 1))
        "login" (login-command (array/slice args 1))
        "logout" (logout-command (array/slice args 1))
        (launch-command args)))
    ([err fiber] (eprint "error: " err)
      (when (os/getenv "OMP_DEBUG") (debug/stacktrace fiber err ""))
      1)))
