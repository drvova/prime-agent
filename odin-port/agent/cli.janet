# Command-line projection: `prime-odin <command> ...` calls (cli-main args).
#   run --provider id --model m [--session name] [--steps n] [--context-budget tokens] [--thinking level]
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
# State lives under $PRIME_DATA (default ~/.local/share/prime): sessions/<name>.jdn
# (durable history), mcp.json ({"mcpServers": {...}}, as in the Rust settings), generations/ (versioned behaviour) and an optional providers.jdn:
# extra provider cells, e.g. a local endpoint, as a JDN list of provider declarations (each
# started as a lifecycle cell, like the built-in ones). Their
# credentials are still only sent to origins bound in native policy. A declaration of
# only {:id :models} adds model metadata (agent/catalog.janet) to an existing provider:
#   {:id :ollama :models {"qwen3" {:reasoning true :context 32768 :max-output 8192}}}

(def- usage-text
  `usage:
  prime-odin run --provider ID --model M [--session NAME] [--steps N] [--context-budget TOKENS]
                 [--thinking off|minimal|low|medium|high|xhigh|max]
                 [--access none|read|write|shell] [--web yes|no] [--restore-checkpoints yes|no]
                 [--untrusted SOURCE] PROMPT...
  prime-odin chat --provider ID --model M [run's options]
  prime-odin serve [--socket PATH] [--question-timeout SECONDS]
  prime-odin ask [--socket PATH] --provider ID --model M [--session NAME] [--steps N] [--context-budget TOKENS]
                 [--access A] [--web yes|no] [--restore-checkpoints yes|no] [--untrusted SOURCE] PROMPT...
  prime-odin sessions [--socket PATH]
  prime-odin tui [--socket PATH] --provider ID --model M [--session NAME] [--access A] [--web yes|no]
                 [--restore-checkpoints yes|no]
  prime-odin models --provider ID
  prime-odin import [--session NAME] RUST-SESSION-FILE|SESSION-ID
  prime-odin generations list | show ID | approve ID | activate ID | rollback CELL | prune
  prime-odin mcp login SERVER | logout SERVER`)

(defn- open-store [] (open-generations (data-dir "generations")))

# The standard runtime (agent/cells/providers.janet) with a cell for each provider
# providers.jdn declares, then the model metadata it adds to existing providers.
(defn- load-runtime []
  (def file (string (data-dir) "/providers.jdn"))
  (def declarations (if (os/stat file) (parse (slurp file)) []))
  (assert (indexed? declarations) "providers.jdn must be a list of provider declarations")
  (defn models-only? [d] (and (d :models) (nil? (d :protocol))))
  (def runtime (standard-runtime (filter |(not (models-only? $)) declarations)))
  (each d (filter models-only? declarations)
    (define-models (runtime :registry) (d :id) (d :models)))
  runtime)

# The shared configuration of every agent this process opens.
(defn- base-config []
  (def runtime (load-runtime))
  (def store (open-store))
  (restore-active store runtime)
  {:registry (runtime :registry) :store store :runtime runtime :mcp (load-mcp (string (data-dir) "/mcp.json"))
   :sessions-dir (data-dir "sessions") :checkpoints-dir (data-dir "checkpoints")
   :worktrees (data-dir "worktrees")})

(defn- with-local-agent [options f]
  (def turn (turn-config options))
  (def base (base-config))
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
  (defn runtime [] (def rt (load-runtime)) (restore-active store rt) rt)
  (case action
    "list" (do
             (each id (sort (filter |(peg/match '(* (some (+ (range "az" "09") "-")) -1) $)
                                    (os/dir (store :root))))
               (def m (read-generation store id))
               (print id "  " (m :status) "  " (m :cell) "  " (m :rationale)))
             (each [cell stack] (pairs (active-history store))
               (print "active " cell ": " (or (last stack) "none")))
             0)
    "show" (do (print (approval-summary store target)) 0)
    "approve" (if (= :approved ((approve-generation store target :by (or (os/getenv "USER") "operator")) :status))
                (do (print "approved " target) 0)
                (do (print "declined") 1))
    "activate" (do (activate-generation store (runtime) target) (print "active " target) 0)
    "rollback" (do (rollback-generation store (runtime) (keyword target)) (print "rolled back " target) 0)
    "prune" (do (each id (prune-generations store) (print "removed " id)) 0)
    (do (eprint usage-text) 2)))

(defn- mcp-command [[action server]]
  (unless (and (index-of action ["login" "logout"]) server)
    (eprint usage-text)
    (break 2))
  (if (= action "login")
    (let [r (native/oauth-login-terminal (mcp-login-begin (load-mcp (string (data-dir) "/mcp.json")) server))]
      (print (r :message))
      (if (= "logged_in" (r :status)) 0 1))
    (do (print (if (native/oauth-logout (string "mcp:" server))
                 (string "Logged out of " server ".")
                 (string "No login is stored for " server ".")))
      0)))

(defn cli-main [args]
  (try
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
      "mcp" (mcp-command (array/slice args 1))
      (do (eprint usage-text) 2))
    ([err] (eprint "error: " err) 1)))
