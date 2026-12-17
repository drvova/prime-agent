# Command-line projection: `prime-odin <command> ...` calls (cli-main args).
#   run --provider id --model m [--session name] [--steps n] [--context-budget tokens]
#       [--access none|read|write|shell] [--web yes|no] prompt...
#     Cells reach the working directory with the given access (default shell, as the
#     owner of the Rust release has); the policy is enforced natively.
#   models --provider id
#   generations list | show <id> | approve <id> | activate <id> | rollback <cell>
# State lives under $PRIME_DATA (default ~/.local/share/prime): sessions/<name>.jdn
# (durable history), mcp.json ({"mcpServers": {...}}, as in the Rust settings), generations/ (versioned behaviour) and an optional providers.jdn:
# extra provider cells, e.g. a local endpoint, as a JDN list of declarations. Their
# credentials are still only sent to origins bound in native policy.

(def- usage-text
  `usage:
  prime-odin run --provider ID --model M [--session NAME] [--steps N] [--context-budget TOKENS]
                 [--access none|read|write|shell] [--web yes|no] PROMPT...
  prime-odin models --provider ID
  prime-odin generations list | show ID | approve ID | activate ID | rollback CELL`)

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
    (each d declarations (define-provider r d)))
  r)

(defn- print-event [event]
  (case (event :type)
    :text (do (prin (event :delta)) (flush))
    :tool-call (when (event :name) (eprin "\n[tool " (event :name) "]\n"))
    nil))

(defn- run-command [args]
  (def [options words] (parse-options args [:provider :model :session :steps :context-budget :access :web]))
  (def web (not= "no" (options :web)))
  (def access (keyword (or (options :access) "shell")))
  (assert (index-of access [:none :read :write :shell]) "--access must be none, read, write or shell")
  (def provider (keyword (assert (options :provider) "--provider required")))
  (def model (assert (options :model) "--model required"))
  (assert (not (empty? words)) "prompt required")
  (def session-name (or (options :session) "default"))
  (assert (peg/match '(* (some (+ (range "az" "09") "-")) -1) session-name)
          "session names use lowercase letters, digits and dashes")
  (def registry (load-registry))
  (def store (open-store))
  (def runtime (new-runtime registry))
  (restore-active store runtime)
  (def mcp (load-mcp (string (data-dir) "/mcp.json")))
  (def agent (open-agent {:mcp mcp :registry registry :provider provider :model model :store store :runtime runtime
                          :log (string (data-dir "sessions") "/" session-name ".jdn")
                          :root (os/cwd) :access access :web web
                          :steps (integer-option options :steps 24)
                          :context-budget (integer-option options :context-budget 100000)}))
  (defer (do ((agent :close)) (mcp-close mcp))
    (def result ((agent :run) (string/join words " ") print-event))
    (print)
    (def u (result :usage))
    (eprint "[" (result :status) "; " (result :steps) " steps; tokens in " (u :input)
            " out " (u :output) " cache " (u :cache-read) "/" (u :cache-write) "]")
    (when-let [failure (result :failure)] (eprint "error: " (failure :message)))
    (if (= :complete (result :status)) 0 1)))

(defn- models-command [args]
  (def [options _] (parse-options args [:provider]))
  (def models (provider-list-models (load-registry) (keyword (assert (options :provider) "--provider required"))))
  (if (models :failure)
    (do (eprint "error: " (get-in models [:failure :message])) 1)
    (do (each m (models :models) (print (if (dictionary? m) (m :id) m))) 0)))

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
    (do (eprint usage-text) 2)))

(defn cli-main [args]
  (try
    (case (first args)
      "run" (run-command (array/slice args 1))
      "models" (models-command (array/slice args 1))
      "generations" (generations-command (array/slice args 1))
      (do (eprint usage-text) 2))
    ([err] (eprint "error: " err) 1)))
