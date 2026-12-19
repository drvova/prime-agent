# Command-line projection: `omp <verb> ...` or OMP's launch, `omp [flags] [prompt...]`
# (cli-main args). The verbs are declared once, in `verbs` below: dispatch and the usage
# text derive from it.
#   serve [--socket path] [--question-timeout seconds]: the daemon (agent/daemon.janet),
#     default $OMP_DATA/daemon.sock; a cell's questions (checkpoint restore, ask) go to
#     the client whose turn runs, unanswered ones time out (default 300 s). It runs the
#     MCP servers configured where it starts (a checkout's .mcp.json too); only sessions
#     with :shell access are offered their tools
#   ask [--socket path] --provider id --model m [--session id] [--steps n] [--context-budget tokens]
#       [--access none|read|write|shell] [--web yes|no] [--restore-checkpoints yes|no]
#       [--untrusted SOURCE] prompt...: one turn on a daemon session; its questions are
#     answered with a line on stdin. --steps and --context-budget apply to this turn; the
#     other options when the prompt creates the session. --untrusted runs the turn as
#     outside content from SOURCE (reads only; agent/assembly.janet).
#   sessions [--socket path]: the daemon's open sessions
#   (ask and sessions are agent/client.janet: the host loads only that for them.)
#   tui (ask's options) [--socket path]: full-screen client of an in-process daemon, or with
#     --socket attached to a running `serve` (agent/tui.janet)
#   generations ...: /generations (agent/daemon.janet) on this terminal
#   migrate [--apply] [rust-session ...]: Prime-era data into OMP's formats (agent/migrate.janet)
#   models [search] | models --provider id (asks the provider) | config | sessions-list
#   login PROVIDER [--api-key] / logout PROVIDER: OMP's credential store (agent.db), natively
# Every daemon here has the same base (session-base): OMP's sessions, OMP's model registry
# (catalog, models.yml) and the same cells. A daemon session named by an OMP session id
# continues that session (of the request's cwd); any other name starts a new one.
# Native state lives under $OMP_DATA (default ~/.omp/native): checkpoints/, worktrees/,
# generations/ (versioned behaviour) and mcp.json ({"mcpServers": {...}}, read after OMP's
# own MCP files, agent/config.janet mcp-files).

(defn- open-store [] (open-generations (data-dir "generations")))

# The MCP config files the host read at startup (OMP's, then $OMP_DATA/mcp.json).
(defn- mcp-config-files []
  (def files (native/mcp-config-files))
  (if (empty? files) [(string (data-dir) "/mcp.json")] files))

# Every model a session can use: OMP's catalog and models.yml, with the keys the host
# bound natively.
(defn- provider-registry [dirs]
  (def r (standard-registry))
  (apply-custom-providers r (load-models dirs))
  r)

# Runs (f daemon base) on a daemon with the one base every command shares: the registry,
# the generations store, one cell runtime, MCP, OMP sessions; extra adds launch's
# options (:registry :no-session :can-ask :tools ...). Its cells (agent/user-cells.janet load-cells)
# load after the daemon's core cell: the active generations, the user's extension
# cells of dirs and, only when cell-options has :mcp true, the configured MCP servers;
# cell-options {:extensions :no-extensions} are launch's flags, and false loads no cell.
# A server runs a command (a project's .mcp.json's too), which only :shell may: the entry
# points with shell access opt in (the launch and the in-process tui when their access is
# shell, and serve: a daemon started in a checkout runs its configured servers, whose tools
# only :shell sessions are offered); generations never does. Each refusal is reported, the
# rest run.
(defn- with-daemon [dirs extra cell-options f]
  (def registry (or (get extra :registry) (provider-registry dirs)))
  (def base (merge {:registry registry :store (open-store) :runtime (new-runtime registry)
                    :mcp (load-mcp-files (mcp-config-files) :user (string (dirs :agent-dir) "/mcp.json"))
                    :checkpoints-dir (data-dir "checkpoints") :worktrees (data-dir "worktrees")}
                   extra))
  (def daemon (new-daemon base))
  (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
    (unless (= false cell-options)
      (def state (load-cells (base :runtime) (merge (or cell-options {})
                                                     {:dirs dirs :store (base :store)
                                                      :mcp (when (get cell-options :mcp) (base :mcp))})))
      (each r (state :refusals)
        (eprint "cell " (or (r :id) (r :path)) " refused: " (refusal-note r))))
    (f daemon base)))

(defn- serve-command [args]
  (def [options _] (parse-options args [:socket :question-timeout]))
  (with-daemon (data-dirs) {:question-timeout (integer-option options :question-timeout 300)} {:mcp true}
    (fn [daemon _]
      (def path (socket-path options))
      (eprint "serving on " path)
      (daemon-serve daemon path)
      0)))

# Without --socket the daemon runs in this process: during a turn Ctrl-C raises SIGINT,
# which cancels it natively (except while a question is open); questions are answered
# inline either way (main.odin routes them to the host for `tui`). With --socket the TUI
# attaches to a running `serve`: Ctrl-C sends a cancel request.
(defn- tui-command [args]
  (def [options _] (parse-options args [:socket ;local-option-names]))
  (def turn (turn-config options))
  (def dirs (data-dirs))
  (def ui {:session (turn :session) :provider (string (turn :provider)) :model (turn :model) :omp true
           :prompt (prompt-fields turn options)
           :saved-sessions (fn [] (map |($ :id) (list-sessions dirs)))})
  (if (options :socket)
    (tui-run (merge ui {:request (fn [request on-message] (daemon-request (options :socket) request on-message))}))
    (with-daemon dirs {} {:mcp (= :shell (turn :access))}
      (fn [daemon _]
        (tui-run (merge ui {:signals true
                            :request (fn [request on-message] (daemon-local daemon request on-message))}))))))

(defn- models-command [args]
  (def dirs (data-dirs))
  (if (= "--provider" (first args))
    (let [[options _] (parse-options args [:provider])
          models (provider-list-models (provider-registry dirs) (keyword (assert (options :provider) "--provider required")))]
      (if (models :failure)
        (do (eprint "error: " (get-in models [:failure :message])) 1)
        (do (each m (models :models) (print (if (dictionary? m) (m :id) m))) 0)))
    (do (print (format-models (list-models (provider-registry dirs) :search (first args)))) 0)))

# `omp generations ...` is /generations (agent/daemon.janet), run on this terminal: its
# approval asks here, natively, as it does for the in-process TUI. Cells load only for a
# verb that runs them (daemon.janet generation-verbs), so a cell that hangs or fails on
# start does not block the verbs that inspect, approve or prune the store.
(defn- generations-command [args]
  (with-daemon (data-dirs) {} (if (generation-verb-runs-cells? (get args 0 "list")) nil false)
    (fn [daemon _]
      (def result (daemon-command daemon (string/join ["/generations" ;args] " ")
                                  |(when (= "text" ($ :type)) (print ($ :delta)))))
      (if (= :complete (result :status)) 0
        (do (eprint "error: " (get-in result [:failure :message])) 1)))))

(defn- config-command [[action key]]
  (def dirs (data-dirs :cwd (os/cwd)))
  (case action
    "path" (do (print (dirs :agent-dir) "/config.yml") 0)
    "get" (do (print (json-encode (setting (load-settings dirs) (assert key "config get KEY")))) 0)
    "list" (do (print (json-encode (load-settings dirs))) 0)
    (do (eprint "usage: omp config list | get KEY | path") 2)))

(defn- sessions-list-command [_]
  (each s (list-sessions (data-dirs :cwd (os/cwd)))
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

# The CLI's verbs, declared once: dispatch and the usage text derive from this table.
# :kind is what the host must know before Janet loads (main.odin VERB_KINDS restates the
# client and plain ones; tests/cli.janet checks the two agree): :client relays one request
# to a running daemon (the host loads only agent/client.janet and runs client-main),
# :plain opens no session, :session does (the host prebuilds the session worker image).
# Anything that is not a verb is OMP's launch, `omp [flags] [prompt...]`.
(def verbs
  [{:name "serve" :kind :session :args "[--socket PATH] [--question-timeout SECONDS]" :run serve-command}
   {:name "ask" :kind :client :run |(client-main ["ask" ;$])
    :args "[--socket PATH] --provider ID --model M [--session ID] [--steps N] [--context-budget TOKENS] [--access A] [--web yes|no] [--restore-checkpoints yes|no] [--untrusted SOURCE] PROMPT..."}
   {:name "sessions" :kind :client :args "[--socket PATH]" :run |(client-main ["sessions" ;$])}
   {:name "tui" :kind :session :args "[--socket PATH] --provider ID --model M [--session ID] [--access A] [--web yes|no] [--restore-checkpoints yes|no]" :run tui-command}
   {:name "models" :kind :plain :args "[SEARCH] | --provider ID" :run models-command}
   {:name "config" :kind :plain :args "list | get KEY | path" :run config-command}
   {:name "sessions-list" :kind :plain :args "" :run sessions-list-command}
   {:name "login" :kind :plain :args "PROVIDER [--api-key]" :run login-command}
   {:name "logout" :kind :plain :args "PROVIDER" :run logout-command}
   {:name "generations" :kind :plain :args "[list] | show ID | diff ID | evaluate ID | approve ID | activate ID | rollback CELL | prune" :run generations-command}
   {:name "migrate" :kind :plain :args "[--apply] [RUST-SESSION-FILE|ID ...]" :run migrate-command}])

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
  (string "omp " build-version " — native coding agent (Odin + Janet)\n\n"
          "usage: omp [flags] [@file...] [prompt...]\n"
          (string/join (seq [v :in verbs] (string/join ["       omp" (v :name) ;(if (empty? (v :args)) [] [(v :args)])] " ")) "\n")
          "\n"
          "\nflags:\n"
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

(defn- pick-model [registry settings options]
  (def configured (settings-read model-settings settings))
  (def selector (or (options :model) (configured :model-roles-default)))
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
  (def level (or (options :thinking) (picked :thinking) (configured :default-thinking-level)))
  (merge picked {:thinking (thinking-for (picked :info) (when level (keyword level)))}))

(defn- launch-command [args]
  (def [options words] (parse-launch args))
  (cond
    (options :version) (do (print "omp " build-version) 0)
    (options :help) (do (print (launch-help)) 0)
    (do
      (when (options :cwd) (os/cd (options :cwd)))
      (def cwd (os/cwd))
      (def dirs (data-dirs :cwd cwd))
      (def settings (load-settings dirs))
      (def registry (provider-registry dirs))
      (def model (pick-model registry settings options))
      (def access (keyword (or (options :access) "shell")))
      (assert (index-of access [:none :read :write :shell]) "--access must be none, read, write or shell")
      (def resume (or (options :resume) (options :session)))
      (def session-file (cond resume (or (find-session-file dirs resume) (errorf "no session %s in %s" resume cwd))
                              (options :continue) (latest-session dirs)))
      # The daemon names sessions; an OMP session is named by its id.
      (def name (if session-file
                  (get-in (read-session session-file) [:header :id])
                  (string "new-" (math/floor (os/time)))))
      (def tty (native/terminal-size))
      (def print-mode (or (options :print) (nil? tty)))
      (def prompt (launch-prompt words))
      (def fields {:cwd cwd :provider (string (model :provider)) :model (model :model)
                   :thinking (when (model :thinking) (string (model :thinking)))
                   :pin-model (truthy? (options :model))
                   :access (string access) :web (not= "no" (options :web))
                   :steps (when (options :steps) (scan-number (options :steps)))})
      (with-daemon dirs
        {:registry registry :no-session (options :no-session) :can-ask (not print-mode)
         :tools (if (= "eval" (options :tools)) :eval :omp)
         :allow-tools (cond (options :no-tools) []
                            (and (options :tools) (not= "eval" (options :tools)))
                            (map string/trim (string/split "," (options :tools))))
         :system (options :system-prompt) :append-system (options :append-system-prompt)}
        {:extensions (options :extension) :no-extensions (options :no-extensions)
         :mcp (= access :shell)}
        (fn [daemon _]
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
                      :theme (merge (settings-read tui-settings settings) {:dir (string (dirs :agent-dir) "/themes")})
                      :prompt fields :signals true :initial (unless (empty? prompt) prompt)
                      :request (fn [request on-message] (daemon-local daemon request on-message))
                      :saved-sessions (fn [] (map |($ :id) (list-sessions dirs)))})))))))

(defn cli-main [args]
  (try
    (do
      # An invalid OMP_PROFILE/PI_PROFILE is reported before anything runs (OMP's runCli).
      (config-profile)
      (if-let [verb (find |(= (first args) ($ :name)) verbs)]
        ((verb :run) (array/slice args 1))
        (launch-command args)))
    ([err fiber] (eprint "error: " err)
      (when (os/getenv "OMP_DEBUG") (debug/stacktrace fiber err ""))
      1)))
