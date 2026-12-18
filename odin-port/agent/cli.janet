# Command-line projection: `prime-odin <command> ...` calls (cli-main args).
#   run [--provider id] [--model m] [--session name] [--steps n] [--context-budget tokens] [--thinking level]
#       [--access none|read|write|shell] [--web yes|no] [--restore-checkpoints yes|no] prompt...
#     Cells reach the working directory with the given access (default shell, as the
#     owner of the Rust release has); the policy is enforced natively. Checkpoints a cell
#     takes are kept under $PRIME_DATA/checkpoints/<session>; restoring one needs
#     --restore-checkpoints yes and the user's yes on the terminal.
#     --untrusted SOURCE runs the turn as outside content from SOURCE (Rust's trust gate:
#     reads only; agent/assembly.janet), e.g. for a relayed webhook body.
#   chat (same options as run, no prompt): an interactive session; Ctrl-C stops a turn
#   serve [--socket path] [--question-timeout seconds]: the daemon (agent/daemon.janet),
#     default $PRIME_DATA/daemon.sock; a cell's questions (checkpoint restore, ask) go to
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
#     (agent/import.janet); an id is looked up as Rust's --resume does (this directory's
#     sessions first) in the Rust agent dir's agent.db (read-only) and sessions/ files
#   mcp login <server> | logout <server>: the user's OAuth login to an HTTP MCP server with
#     "oauth": true (agent/mcp.janet, oauth.odin): its address is shown here, the browser's
#     redirect (or the pasted address) completes it; logout forgets the stored login
#   generations list | show <id> | approve <id> | activate <id> | rollback <cell> | prune
#     (prune removes rejected and declined generations no activation history names)
# Settings: Rust's settings.json, global (<agent dir>/settings.json, the agent dir being
# $PRIME_AGENT_CODING_AGENT_DIR or ~/.prime/agent) and the project's
# (<cwd>/.prime/agent/settings.json): defaultProvider, defaultModel and defaultThinkingLevel
# stand in for --provider/--model/--thinking, compaction sets the context budget, and the
# global allowedModels, mcpServers and webSearchProvider apply (agent/settings.janet; the
# rest is ignored with a warning).
# State lives under $PRIME_DATA (default ~/.local/share/prime): sessions/<name>.jdn
# (durable history), mcp.json ({"mcpServers": {...}}, as in the Rust settings; merged over
# the global settings' mcpServers), generations/ (versioned behaviour) and an optional providers.jdn:
# extra provider cells, e.g. a local endpoint, as a JDN list of provider declarations (each
# started as a lifecycle cell, like the built-in ones). Their
# credentials are still only sent to origins bound in native policy. A declaration of
# only {:id :models} adds model metadata (agent/catalog.janet) to an existing provider:
#   {:id :ollama :models {"qwen3" {:reasoning true :context 32768 :max-output 8192}}}

# The usage text; set from the command table (`commands`, at the end) with dispatch.
(var- usage-text "")

# providers.jdn: [provider cell declarations, model-only declarations].
(defn- provider-config []
  (def file (string (data-dir) "/providers.jdn"))
  (def declarations (if (os/stat file) (parse (slurp file)) []))
  (assert (indexed? declarations) "providers.jdn must be a list of provider declarations")
  (defn models-only? [d] (and (dictionary? d) (d :models) (nil? (d :protocol))))
  [(filter |(not (models-only? $)) declarations) (filter models-only? declarations)])

# The generation store, knowing providers.jdn's cells (validation starts candidates over
# them, and the reviewer is told when one is replaced).
(defn- open-store []
  (open-generations (data-dir "generations") :providers (first (provider-config))))

# The standard runtime (agent/cells/providers.janet) with a cell for each provider
# providers.jdn declares, then the model metadata it adds to existing providers.
(defn- load-runtime []
  (def [cells models] (provider-config))
  (def runtime (standard-runtime cells))
  (each d models
    (define-models (runtime :registry) (d :id) (d :models)))
  runtime)

# The shared configuration of every agent this process opens.
(defn- base-config []
  (def runtime (load-runtime))
  (def store (open-store))
  (restore-active store runtime)
  {:registry (runtime :registry) :store store :runtime runtime :mcp (load-mcp)
   :sessions-dir (data-dir "sessions") :checkpoints-dir (data-dir "checkpoints")
   :worktrees (data-dir "worktrees")})

# The options over the settings of this directory (agent/settings.janet session-choice).
(defn- with-local-agent [options f]
  (def turn (turn-config options))
  (def base (base-config))
  (def choice (session-choice (os/cwd) (base :registry) turn))
  (def agent (open-agent (merge base choice
                                {:access (turn :access) :web (turn :web) :steps (turn :steps)
                                 :context-budget (or (turn :context-budget) (choice :context-budget))
                                 :root (os/cwd)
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
    (fn [agent]
      (def status ((local-turn agent (string/join words " ") (options :untrusted)) :status))
      # Rust's print mode settles the session: its children finish and their notices run.
      (when-let [woken ((agent :settle) |(when-let [m (event-message $)] (show m)))]
        (show {:type "done" :status (string (woken :status)) :usage (woken :usage)
               :error (get-in woken [:failure :message])}))
      (if (= :complete status) 0 1))))

(defn- chat-command [args]
  (def [options _] (parse-options args local-option-names))
  (with-local-agent options
    (fn [agent]
      (eprint "Prime Agent — session " (or (options :session) "default") ". /exit to leave, Ctrl-C stops a turn.")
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
  # The model shown and sent: the options over this directory's settings (the daemon applies
  # the settings' thinking level and context budget to the session it opens).
  (def base (unless (options :socket) (base-config)))
  (def choice (session-choice (os/cwd) (if base (base :registry) ((load-runtime) :registry)) turn))
  (defn saved-sessions [dir]
    (fn [] (seq [file :in (or (os/dir dir) [])
                 :let [name (string/slice file 0 (max 0 (- (length file) 4)))]
                 :when (and (string/has-suffix? ".jdn" file)
                            (peg/match '(* (some (+ (range "az" "09") "-")) -1) name))]
             name)))
  (def ui {:session (turn :session) :provider (string (choice :provider)) :model (choice :model)
           :prompt (merge (prompt-fields turn options) {:provider (string (choice :provider)) :model (choice :model)})})
  (if (options :socket)
    (tui-run (merge ui {:request (fn [request on-message] (daemon-request (options :socket) request on-message))
                        :saved-sessions (saved-sessions (data-dir "sessions"))}))
    (let [daemon (new-daemon base)]
      (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
        (tui-run (merge ui {:signals true
                            :request (fn [request on-message] (daemon-local daemon request on-message))
                            :saved-sessions (saved-sessions (base :sessions-dir))}))))))

(defn- models-command [args]
  (def [options _] (parse-options args [:provider]))
  (def models (provider-list-models ((load-runtime) :registry) (keyword (assert (options :provider) "--provider required"))))
  (if (models :failure)
    (do (eprint "error: " (get-in models [:failure :message])) 1)
    (do (each m (models :models) (print (if (dictionary? m) (m :id) m))) 0)))

(defn- import-command [args]
  (def [options words] (parse-options args [:session]))
  (assert (one? (length words)) "import takes one Rust session file or session id")
  (def source (rust-session-source (first words)))
  (def name (or (options :session) (import-session-name (source :id))))
  (assert (peg/match '(* (some (+ (range "az" "09") "-")) -1) name)
          "session names use lowercase letters, digits and dashes")
  (def log (string (data-dir "sessions") "/" name ".jdn"))
  (assert (not (os/stat log)) (string "session " name " already exists; choose another with --session"))
  (def report (import-rust-session source log))
  (print (import-report-text report))
  (print "Continue it with: prime-odin chat --session " name " --provider ID --model M"
         (if (report :cwd) (string "  (from " (report :cwd) ")") ""))
  0)

(defn- generations-command [[action target]]
  (def store (open-store))
  # Starting the active generations here warns about none: list marks those that failed, and
  # rollback works whether or not the generation it leaves could start.
  (defn runtime [] (def rt (load-runtime)) (restore-active store rt :quiet true) rt)
  (case action
    "list" (do
             (each id (sort (filter |(peg/match '(* (some (+ (range "az" "09") "-")) -1) $)
                                    (os/dir (store :root))))
               (def m (read-generation store id))
               (print id "  " (m :status) "  " (m :cell) "  " (m :rationale)))
             (def failed (if (empty? (active-history store)) {} ((runtime) :failed)))
             (each [cell stack] (pairs (active-history store))
               (print "active " cell ": " (or (last stack) "none")
                      (if-let [f (get failed cell)]
                        (string " (failed to start: " (f :error) ")")
                        "")))
             0)
    "show" (do (print (approval-summary store target)) 0)
    "approve" (if (= :approved ((approve-generation store target :by (or (os/getenv "USER") "operator")) :status))
                (do (print "approved " target) 0)
                (do (print "declined") 1))
    "activate" (let [rt (runtime)
                     replaced (replaced-description store rt ((read-generation store target) :cell))]
                 (activate-generation store rt target)
                 (print "active " target (if replaced (string " (replaces " replaced ")") ""))
                 0)
    "rollback" (let [now (rollback-generation store (runtime) (keyword target))]
                 (print "rolled back " target ": " (if (= :base now) "the base cell runs" (string "generation " now " runs")))
                 0)
    "prune" (do (each id (prune-generations store) (print "removed " id)) 0)
    (do (eprint usage-text) 2)))

(defn- mcp-command [[action server]]
  (unless (and (index-of action ["login" "logout"]) server)
    (eprint usage-text)
    (break 2))
  (if (= action "login")
    (let [r (native/oauth-login-terminal (mcp-login-begin (load-mcp) server))]
      (print (r :message))
      (if (= "logged_in" (r :status)) 0 1))
    (do (print (if (native/oauth-logout (string "mcp:" server))
                 (string "Logged out of " server ".")
                 (string "No login is stored for " server ".")))
      0)))

# The command table: each command's usage and handler, the single source of dispatch and
# of the usage text. (ask and sessions are routed natively to agent/client.janet's
# client-main; they are here for the usage text and when cli-main gets them.)
(def- continued "\n                 ")
(def- commands
  [["run" run-command
    (string "run [--provider ID] [--model M] [--session NAME] [--steps N] [--context-budget TOKENS]" continued
            "[--thinking off|minimal|low|medium|high|xhigh|max]" continued
            "[--access none|read|write|shell] [--web yes|no] [--restore-checkpoints yes|no]" continued
            "[--untrusted SOURCE] PROMPT...")]
   ["chat" chat-command "chat [--provider ID] [--model M] [run's options]"]
   ["serve" serve-command "serve [--socket PATH] [--question-timeout SECONDS]"]
   ["ask" |(client-main ["ask" ;$])
    (string "ask [--socket PATH] [--provider ID] [--model M] [--session NAME] [--steps N] [--context-budget TOKENS]" continued
            "[--thinking LEVEL] [--access A] [--web yes|no] [--restore-checkpoints yes|no] [--untrusted SOURCE] PROMPT...")]
   ["sessions" |(client-main ["sessions" ;$]) "sessions [--socket PATH]"]
   ["tui" tui-command
    (string "tui [--socket PATH] [--provider ID] [--model M] [--session NAME] [--access A] [--web yes|no]" continued
            "[--thinking LEVEL] [--restore-checkpoints yes|no]")]
   ["models" models-command "models --provider ID"]
   ["import" import-command "import [--session NAME] RUST-SESSION-FILE|SESSION-ID"]
   ["generations" generations-command "generations list | show ID | approve ID | activate ID | rollback CELL | prune"]
   ["mcp" mcp-command "mcp login SERVER | logout SERVER"]])

(set usage-text (string "usage:\n" (string/join (map |(string "  prime-odin " ($ 2)) commands) "\n")))

(defn cli-main [args]
  (try
    (if-let [command (find |(= (first args) ($ 0)) commands)]
      ((command 1) (array/slice args 1))
      (do (eprint usage-text) 2))
    ([err] (eprint "error: " err) 1)))
