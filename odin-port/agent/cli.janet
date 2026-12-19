# Command-line projection: `prime-odin <command> ...` calls (cli-main args). The commands,
# their options and the usage text all come from `commands` at the end (each option's
# metavar, check and meaning from agent/client.janet option-table); an unknown command
# prints the usage. Settings: agent/settings.janet. State lives under $PRIME_DATA (default
# ~/.local/share/prime): sessions/, checkpoints/, worktrees/, generations/, mcp.json and
# providers.jdn (README.md).

# The usage text; set from the command table (`commands`, at the end) with dispatch.
(var- usage-text "")

# $PRIME_DATA/providers.jdn: extra provider cells, e.g. a local endpoint, as a JDN list of
# provider declarations (each started as a lifecycle cell, like the built-in ones; their
# credentials are still only sent to origins bound in native policy). A declaration of
# only {:id :models} adds model metadata (agent/catalog.janet) to an existing provider:
#   {:id :ollama :models {"qwen3" {:reasoning true :context 32768 :max-output 8192}}}
# Rust's models.json (agent/catalog.janet models-json) adds its declarations after them, and
# its model layer. Returns [provider cell declarations, model-only declarations, models.json
# model layer].
(defn- provider-config []
  (def file (string (data-dir) "/providers.jdn"))
  (def declarations (if (os/stat file) (parse (slurp file)) []))
  (assert (indexed? declarations) "providers.jdn must be a list of provider declarations")
  (defn models-only? [d] (and (dictionary? d) (d :models) (nil? (d :protocol))))
  (def custom (models-json (tabseq [d :in provider-declarations] (d :id) d)))
  [[;(filter |(not (models-only? $)) declarations) ;(custom :declarations)]
   (filter models-only? declarations)
   (custom :layer)])

# The generation store, knowing providers.jdn's and models.json's cells (validation starts
# candidates over them, and the reviewer is told when one is replaced).
(defn- open-store []
  (open-generations (data-dir "generations") :providers (first (provider-config))))

# The standard runtime (agent/cells/providers.janet) with a cell for each provider
# providers.jdn or models.json declares, then the model metadata providers.jdn adds to
# existing providers, then the model catalog (runtime :catalog): the cached live catalog's
# rows and models.json's model layer (agent/catalog.janet).
(defn- load-runtime []
  (def [cells models layer] (provider-config))
  (def runtime (standard-runtime cells))
  (each d models
    (define-models (runtime :registry) (d :id) (d :models)))
  (put runtime :catalog (open-model-catalog (runtime :registry) :templates builtin-templates :custom layer
                                            :dir ((native/settings) :dir)))
  runtime)

# The shared configuration of every agent this process opens (subagents share its runtime).
# Each active generation runs only once the human approves it on the terminal now
# (restore-active); without a terminal, the cells it would replace run. The catalog's layers
# are laid again over the providers active generations replaced.
(defn- base-config []
  (def runtime (load-runtime))
  (def store (open-store))
  (restore-active store runtime)
  (apply-catalog (runtime :catalog))
  {:registry (runtime :registry) :store store :runtime runtime :mcp (load-mcp)
   :catalog (runtime :catalog)
   :sessions-dir (data-dir "sessions") :checkpoints-dir (data-dir "checkpoints")
   :worktrees (data-dir "worktrees")})

# The session service in this process (agent/daemon.janet): run, chat and tui are its
# clients, as ask and `tui --socket` are serve's. Turns open their session over the settings
# of the working directory (agent/settings.janet session-choice, in the daemon). The
# long-lived ones (chat, tui; serve too) refresh the model catalog (:refresh-catalog); a run
# reads the cached one.
(defn- with-local-daemon [config f]
  (def base (base-config))
  (def daemon (new-daemon (merge base config)))
  (unless (= false (config :refresh-catalog)) (start-catalog-refresh (base :catalog)))
  (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
    (f daemon base)))

# One prompt of a line client in process (run, chat), shown as `ask` shows a served one; its
# questions are answered on stdin and Ctrl-C during one cancels the turn (line-display).
# Returns the turn's last message: done, or an error.
(defn- local-prompt [daemon turn fields]
  (def cancel |(daemon-local daemon {:type "cancel" :session (turn :session)} (fn [_] nil)))
  (def show (line-display :cancel cancel))
  (var last nil)
  (daemon-local daemon (merge (prompt-fields turn) {:type "prompt" :session (turn :session)} fields)
                (fn [m]
                  (when (and (nil? last) (index-of (m :type) ["done" "error"])) (set last m))
                  (show m)))
  last)

# A run's process ends with its turn, so it keeps no resident session (:roots false) nor a
# summary written in the background (:background-compaction false), and
# it settles the session first (Rust's print mode): its children finish and their notices run.
(defn- run-command [options words]
  (assert (not (empty? words)) "prompt required")
  (def turn (turn-config options))
  (with-local-daemon {:roots false :refresh-catalog false :background-compaction false}
    (fn [daemon _]
      (def last (local-prompt daemon turn {:text (string/join words " ") :untrusted (options :untrusted)
                                           :settle true}))
      (if (and last (= "done" (last :type)) (= "complete" (last :status))) 0 1))))

# Prompts are read without blocking the event loop, so the session's children run on
# while chat waits, and a notice wakes the session as in the TUI. A request the daemon
# refuses (the session cannot open) ends the chat; a turn that fails does not.
(defn- chat-command [options _]
  (def turn (turn-config options))
  (with-local-daemon {}
    (fn [daemon base]
      # A model the options and settings cannot choose fails here, before the first prompt.
      (session-choice (os/cwd) (base :registry) turn)
      (eprint "Prime Agent — session " (turn :session) ". /compact [instructions] compacts, /exit to leave, Ctrl-C stops a turn.")
      (var status 0)
      (prin "> ")
      (flush)
      (forever
        (def line (read-line))
        (when (nil? line) (break))
        (if (= :interrupt line)
          # Ctrl-C while the session's children ran on: they stop.
          (daemon-local daemon {:type "cancel" :session (turn :session)} (fn [_] nil))
          (let [prompt (string/trim line)]
            (when (= prompt "/exit") (break))
            (cond
              # Rust's /compact [instructions]: the session's history summarized now.
              (or (= prompt "/compact") (string/has-prefix? "/compact " prompt))
              (let [instructions (string/trim (string/slice prompt 8))
                    show (line-display)]
                (daemon-local daemon {:type "compact" :session (turn :session)
                                      :instructions (unless (empty? instructions) instructions)}
                              show))
              (not (empty? prompt))
              (when (= "error" ((local-prompt daemon turn {:text prompt}) :type))
                (set status 1)
                (break)))
            (prin "> ")
            (flush))))
      status)))

(defn- serve-command [options _]
  (def base (base-config))
  (def daemon (new-daemon (merge base {:question-timeout (options :question-timeout)})))
  (start-catalog-refresh (base :catalog))
  (def path (socket-path options))
  (eprint "serving on " path)
  (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
    (daemon-serve daemon path))
  0)

# Without --socket the daemon runs in this process: during a turn Ctrl-C raises SIGINT,
# which cancels it natively (except while a question is open); questions are answered
# inline either way. With --socket the TUI attaches to a running `serve`: Ctrl-C sends a
# cancel request.
(defn- tui-command [options _]
  (def turn (turn-config options))
  (defn saved-sessions [dir]
    (fn [] (seq [file :in (or (os/dir dir) [])
                 :let [name (string/slice file 0 (max 0 (- (length file) 4)))]
                 :when (and (string/has-suffix? ".jdn" file) (session-name? name))]
             name)))
  # The model shown and sent: the options over this directory's settings (the daemon applies
  # the settings' thinking level and context budget to the session it opens).
  (defn ui [registry]
    (def choice (session-choice (os/cwd) registry turn))
    {:session (turn :session) :provider (string (choice :provider)) :model (choice :model)
     :prompt (merge (prompt-fields turn) {:provider (string (choice :provider)) :model (choice :model)})})
  (if (options :socket)
    (tui-run (merge (ui ((load-runtime) :registry))
                    {:request (fn [request on-message] (daemon-request (options :socket) request on-message))
                     :saved-sessions (saved-sessions (data-dir "sessions"))}))
    (with-local-daemon {}
      (fn [daemon base]
        (tui-run (merge (ui (base :registry))
                        {:signals true
                         :request (fn [request on-message] (daemon-local daemon request on-message))
                         :saved-sessions (saved-sessions (base :sessions-dir))}))))))

(defn- models-command [options _]
  (def models (provider-list-models ((load-runtime) :registry) (keyword (options :provider))))
  (if (models :failure)
    (do (eprint "error: " (get-in models [:failure :message])) 1)
    (do (each m (models :models) (print (if (dictionary? m) (m :id) m))) 0)))

(defn- import-command [options words]
  (assert (one? (length words)) "import takes one Rust session file or session id")
  (def source (rust-session-source (first words)))
  (def name (checked-session-name (or (options :session) (import-session-name (source :id)))))
  (def log (string (data-dir "sessions") "/" name ".jdn"))
  (assert (not (os/stat log)) (string "session " name " already exists; choose another with --session"))
  (def report (import-rust-session source log))
  (print (import-report-text report))
  (print "Continue it with: prime-odin chat --session " name " --provider ID --model M"
         (if (report :cwd) (string "  (from " (report :cwd) ")") ""))
  0)

(defn- generations-command [_ [action target]]
  (def store (open-store))
  # The active generations are not started here (none is approved in this process): list
  # marks them, and activate and rollback ask the human for the generation they start.
  (defn runtime [] (def rt (load-runtime)) (restore-active store rt :quiet true) rt)
  (case action
    "list" (do
             (each id (sort (generation-ids store))
               (def m (read-generation store id))
               (print id "  " (m :status) "  " (m :cell) "  " (one-line (m :rationale))))
             (def failed (if (empty? (active-history store)) {} ((runtime) :failed)))
             (each [cell stack] (pairs (active-history store))
               (print "active " cell ": " (or (last stack) "none")
                      (if-let [f (get failed cell)]
                        (if (f :unapproved)
                          " (runs once a human approves it when prime starts)"
                          (string " (failed to start: " (f :error) ")"))
                        "")))
             0)
    "show" (do (print (approval-summary store target)) 0)
    "approve" (if (= :approved ((approve-generation store target :by (or (os/getenv "USER") "operator")) :status))
                (do (print "approved " target) 0)
                (do (print "declined") 1))
    "activate" (let [rt (runtime)
                     replaced (replaced-description store rt ((read-generation store target) :cell))]
                 (activate-generation store rt target :ask true)
                 (print "active " target (if replaced (string " (replaces " replaced ")") ""))
                 0)
    "rollback" (let [now (rollback-generation store (runtime) (keyword target) :ask true)]
                 (print "rolled back " target ": " (if (= :base now) "the base cell runs" (string "generation " now " runs")))
                 0)
    "prune" (do (each id (prune-generations store) (print "removed " id)) 0)
    (do (eprint usage-text) 2)))

(defn- mcp-command [_ [action server]]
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

# The command table, the single source of dispatch, options and usage text: each command's
# :run (given its checked options and positional words), :options (agent/client.janet
# option-table), :required options and :operands as usage shows them. ask and sessions
# are agent/client.janet's client-commands (the host routes them there natively).
(def- commands
  [{:name "run" :run run-command :options [;turn-options :untrusted] :operands "PROMPT..."
    :doc "one turn (its subagents settle before it exits)"}
   {:name "chat" :run chat-command :options turn-options
    :doc "an interactive session; /exit leaves, Ctrl-C stops a turn"}
   {:name "serve" :run serve-command :options [:socket :question-timeout]
    :doc "the daemon (agent/daemon.janet) on a user-only socket; cells' questions go to the client whose turn runs"}
   ;client-commands
   {:name "tui" :run tui-command :options [:socket ;turn-options]
    :doc "full-screen client of an in-process daemon, or with --socket of a running serve"}
   {:name "models" :run models-command :options [:provider] :required [:provider] :doc "the provider's models"}
   {:name "import" :run import-command :options [:session] :operands "RUST-SESSION-FILE|SESSION-ID"
    :doc (string "a Rust session (an id is looked up as Rust's --resume does) as the durable session NAME"
                 " (default rust-<id>), with a report of what was not migrated")}
   {:name "generations" :run generations-command
    :operands "list | show ID | approve ID | activate ID | rollback CELL | prune"
    :doc "versioned behaviour; prune removes rejected and declined generations no activation names"}
   {:name "mcp" :run mcp-command :operands "login SERVER | logout SERVER"
    :doc "the user's OAuth login to an HTTP MCP server of mcp.json"}])

(set usage-text (commands-usage commands))

(defn cli-main [args]
  (try
    (if (find |(= (first args) ($ :name)) commands)
      (dispatch-command commands args)
      (do (eprint usage-text) 2))
    ([err] (eprint "error: " err) 1)))
