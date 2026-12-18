# Command-line projection: `prime-odin <command> ...` calls (cli-main args).
#   run --provider id --model m [--session name] [--steps n] [--context-budget tokens]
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
#     questions are answered with a line on stdin
#   sessions [--socket path]: the daemon's open sessions
#   tui (run's options) [--socket path]: full-screen client of an in-process daemon, or with
#     --socket attached to a running `serve` (agent/tui.janet)
#   models --provider id
#   import [--session name] <rust-session.jsonl | session id>: a Rust prime-agent session as
#     the durable session `name` (default rust-<id>), with a report of what was not migrated
#     (agent/import.janet); an id is looked up under the Rust agent dir's sessions/
#   generations list | show <id> | approve <id> | activate <id> | rollback <cell> | prune
#     (prune removes rejected and declined generations no activation history names)
# State lives under $PRIME_DATA (default ~/.local/share/prime): sessions/<name>.jdn
# (durable history), mcp.json ({"mcpServers": {...}}, as in the Rust settings), generations/ (versioned behaviour) and an optional providers.jdn:
# extra provider cells, e.g. a local endpoint, as a JDN list of declarations. Their
# credentials are still only sent to origins bound in native policy. A declaration of
# only {:id :models} adds model metadata (agent/catalog.janet) to an existing provider:
#   {:id :ollama :models {"qwen3" {:reasoning true :context 32768 :max-output 8192}}}

(def- usage-text
  `usage:
  prime-odin run --provider ID --model M [--session NAME] [--steps N] [--context-budget TOKENS]
                 [--access none|read|write|shell] [--web yes|no] [--restore-checkpoints yes|no]
                 [--untrusted SOURCE] PROMPT...
  prime-odin chat --provider ID --model M [run's options]
  prime-odin serve [--socket PATH] [--question-timeout SECONDS]
  prime-odin ask [--socket PATH] --provider ID --model M [--session NAME] [--access A] [--web yes|no]
                 [--restore-checkpoints yes|no] [--untrusted SOURCE] PROMPT...
  prime-odin sessions [--socket PATH]
  prime-odin tui [--socket PATH] --provider ID --model M [--session NAME] [--access A] [--web yes|no]
                 [--restore-checkpoints yes|no]
  prime-odin models --provider ID
  prime-odin import [--session NAME] RUST-SESSION-FILE|SESSION-ID
  prime-odin generations list | show ID | approve ID | activate ID | rollback CELL | prune`)

(defn- data-dir [& parts]
  (def base (or (os/getenv "PRIME_DATA")
                (string (assert (os/getenv "HOME") "HOME or PRIME_DATA required") "/.local/share/prime")))
  (def dir (string/join [base ;parts] "/"))
  (var prefix "")
  (each part (string/split "/" dir)
    (set prefix (string prefix part "/"))
    (os/mkdir prefix))
  dir)

# --name value options followed by positional words.
(defn- parse-options [args names]
  (def options @{})
  (var i 0)
  (while (and (< i (length args)) (string/has-prefix? "--" (args i)))
    (def name (keyword (string/slice (args i) 2)))
    (assert (index-of name names) (string "unknown option " (args i)))
    (assert (< (+ i 1) (length args)) (string "missing value for " (args i)))
    (put options name (args (+ i 1)))
    (+= i 2))
  [options (array/slice args i)])

(defn- integer-option [options name default]
  (def value (if-let [v (options name)] (scan-number v) default))
  (assert (and (int? value) (pos? value)) (string "--" name " must be a positive integer"))
  value)

(defn- open-store [] (open-generations (data-dir "generations")))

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

# Shows a turn's protocol messages (agent/daemon.janet event-message): the answer on
# stdout, tool activity and the summary on stderr.
(defn- show [message]
  (case (message :type)
    "text" (do (prin (tui-sanitize (message :delta))) (flush))
    "tool" (eprint "\n[" (tui-sanitize (message :name)) "]")
    "tool-result" (let [text (or (message :text) "")
                        short (if (> (length text) 400) (string (string/slice text 0 400) " …") text)]
                    (eprint "[" (tui-sanitize (message :name)) (if (message :error) " failed" "") "] "
                            (tui-sanitize short)))
    "done" (let [u (message :usage)]
             (print)
             (def cost (get-in u [:cost :total]))
             (eprint "[" (message :status) "; tokens in " (u :input) " out " (u :output)
                     " cache " (u :cache-read) "/" (u :cache-write)
                     (if cost (string/format "; cost $%.4f" cost) "") "]")
             (when (message :error) (eprint "error: " (tui-sanitize (message :error)))))
    "error" (eprint "error: " (tui-sanitize (message :error)))
    # A daemon question (agent/daemon.janet): answered with one line on stdin; end of
    # input answers nothing (no_user for a confirmation, declined for an ask).
    "question" (do
                 (eprint "\n" (tui-sanitize (message :text))
                         (if-let [choices (message :choices)] (string "\nchoices: " (tui-sanitize (string/join choices " | "))) "")
                         (if (= "confirm" (message :kind)) "\nType yes to approve: " "\nAnswer: "))
                 (def line (file/read stdin :line))
                 ((message :send) {:type "answer" :id (message :id)
                                   :answer (when (and line (not (empty? line))) (string/trimr line "\r\n"))}))
    "question-closed" (unless (= "answered" (message :status)) (eprint "[question " (message :status) "]"))
    "answer-refused" (eprint "answer refused: " (tui-sanitize (string (message :error))))
    nil))

(def- turn-option-names [:provider :model :session :steps :context-budget :access :web])
(def- local-option-names [;turn-option-names :restore-checkpoints])
# The fields of a daemon prompt request from these options.
(defn- prompt-fields [turn options]
  {:cwd (os/cwd) :provider (string (turn :provider)) :model (turn :model)
   :access (string (turn :access)) :web (turn :web)
   :restore-checkpoints (= "yes" (options :restore-checkpoints))})

(defn- turn-config [options]
  (def access (keyword (or (options :access) "shell")))
  (assert (index-of access [:none :read :write :shell]) "--access must be none, read, write or shell")
  (def session-name (or (options :session) "default"))
  (assert (peg/match '(* (some (+ (range "az" "09") "-")) -1) session-name)
          "session names use lowercase letters, digits and dashes")
  {:provider (keyword (assert (options :provider) "--provider required"))
   :model (assert (options :model) "--model required")
   :session session-name :access access :web (not= "no" (options :web))
   :steps (integer-option options :steps 24)
   :context-budget (integer-option options :context-budget 100000)})

# The shared configuration of every agent this process opens.
(defn- base-config []
  (def registry (load-registry))
  (def store (open-store))
  (def runtime (new-runtime registry))
  (restore-active store runtime)
  {:registry registry :store store :runtime runtime :mcp (load-mcp (string (data-dir) "/mcp.json"))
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
    (fn [agent] (if (= :complete ((local-turn agent (string/join words " ") (options :untrusted)) :status)) 0 1))))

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

(defn- socket-path [options] (or (options :socket) (string (data-dir) "/daemon.sock")))

(defn- serve-command [args]
  (def [options _] (parse-options args [:socket :question-timeout]))
  (def base (base-config))
  (def daemon (new-daemon (merge base {:question-timeout (integer-option options :question-timeout 300)})))
  (def path (socket-path options))
  (eprint "serving on " path)
  (defer (do (daemon-close daemon) (mcp-close (base :mcp)))
    (daemon-serve daemon path))
  0)

(defn- ask-command [args]
  (def [options words] (parse-options args [:socket :untrusted ;local-option-names]))
  (assert (not (empty? words)) "prompt required")
  (def turn (turn-config options))
  (def last (daemon-request (socket-path options)
                            (merge (prompt-fields turn options)
                                   {:type "prompt" :session (turn :session) :text (string/join words " ")
                                    :untrusted (options :untrusted)})
                            show))
  (if (and (= "done" (last :type)) (= "complete" (last :status))) 0 1))

(defn- sessions-command [args]
  (def [options _] (parse-options args [:socket]))
  (def reply (daemon-request (socket-path options) {:type "sessions"} show))
  (each s (or (reply :sessions) []) (print (tui-sanitize (string/format "%s  %s  %s" (s :name) (s :model) (s :cwd)))))
  (if (= "sessions" (reply :type)) 0 1))

# Without --socket the daemon runs in this process: cells block its event loop, so during a
# turn Ctrl-C raises SIGINT, which cancels it natively. With --socket the TUI attaches to a
# running `serve`: Ctrl-C sends a cancel request and questions are answered inline.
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
  (print "Continue it with: prime-odin chat --session " name " --provider ID --model M"
         (if (report :cwd) (string "  (from " (report :cwd) ")") ""))
  0)

(defn- generations-command [[action target]]
  (def store (open-store))
  (defn runtime [] (def rt (new-runtime (load-registry))) (restore-active store rt) rt)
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

(defn cli-main [args]
  (try
    (case (first args)
      "run" (run-command (array/slice args 1))
      "chat" (chat-command (array/slice args 1))
      "serve" (serve-command (array/slice args 1))
      "ask" (ask-command (array/slice args 1))
      "sessions" (sessions-command (array/slice args 1))
      "tui" (tui-command (array/slice args 1))
      "models" (models-command (array/slice args 1))
      "import" (import-command (array/slice args 1))
      "generations" (generations-command (array/slice args 1))
      (do (eprint usage-text) 2))
    ([err] (eprint "error: " err) 1)))
