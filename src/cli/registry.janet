# The `prime-agent` command registry (pa-cli `command_registry.rs`): every
# public command's usage, summary, description, options and examples, the
# top-level option groups, the help texts built from them, and the
# nearest-command suggestion. Wording is the Rust release's for each command
# the port keeps; commands whose subject the port does not have (the agents
# view, incident logs, HTML export, the TUI config selector) are not listed.

(def command-name "The command users type." "prime-agent")

(def version "The product version this port tracks." "0.10.3")

(defn- spec [path usage summary &named description options examples]
  {:path path :usage usage :summary summary :description description
   :options (or options []) :examples (or examples [])})

(def command-specs
  "Every public command spec, in registry order."
  [(spec ["help"] "help [command]" "Show command help")
   (spec ["list"] "list [--all] [--json]" "List agents"
         :options ["-a, --all  Include saved agents" "--json      Print JSON"])
   (spec ["sessions"] "sessions [--all] [--json]" "Show agent status, activity, and usage"
         :options ["-a, --all  Include saved agents" "--json      Print JSON"])
   (spec ["attach"] "attach <agent>" "Attach the interactive UI to an agent")
   (spec ["stop"] "stop <agent> [--json]" "Stop an agent")
   (spec ["rename"] "rename <agent> <name> [--json]" "Rename an agent")
   (spec ["send"] "send [--from <agent>] <agent> <message>" "Send a message to an agent"
         :options ["--from <agent>  Identify the sending agent"
                   "--steer         Deliver as steering when the agent is busy"
                   "--follow-up     Queue the message after the current turn"
                   "--json          Print JSON"])
   (spec ["schedule"] "schedule <list|add|cancel>" "Manage prompts that run later or on a recurring schedule")
   (spec ["schedule" "list"] "schedule list [--all] [agent] [--json]" "List scheduled prompts")
   (spec ["schedule" "add"] "schedule add <agent> <schedule> -- <message>" "Schedule a prompt"
         :description "The schedule may be a cron expression or a supported one-time schedule."
         :examples ["schedule add worker \"0 9 * * 1-5\" -- \"Check open work\""])
   (spec ["schedule" "cancel"] "schedule cancel <job-id>" "Cancel a scheduled prompt")
   (spec ["status"] "status [--json]" "Show background service status")
   (spec ["telemetry"] "telemetry [status|on|off]" "Show or change usage telemetry"
         :description "Prime Agent sends pseudonymous usage and performance metrics, never prompts, responses, tool content, file paths, or repository data. status (the default) shows whether telemetry is on and why, where it sends, and the installation id; on and off save the choice in settings.")
   (spec ["doctor"] "doctor [--fix] [--json]" "Inspect and safely clean up background services"
         :options ["--fix   Remove stale sockets and stop idle orphaned services" "--json  Print JSON"])
   (spec ["import-sessions"] "import-sessions" "Import the saved sessions of a Rust Prime Agent install"
         :description "The daemon copies the sessions a Rust release of Prime Agent saved in the agent dir (agent.db through the sqlite3 program when it is on PATH, then the JSONL session files under sessions/) into its store once, in the background, when it starts. This command runs that import again now, in the foreground: it copies only what is missing and never overwrites a session already there.")
   (spec ["export-jsonl"] "export-jsonl (--session <id> | --all) --out <dir>" "Write saved sessions out as JSONL session files"
         :description "Sessions are kept in one store (agent.wal in the agent dir). This writes them out as JSONL session files, byte for byte what is stored: a session imported from a JSONL file and not continued comes back as that file. --session takes a session id or the start of one; --all keeps the agent dir's layout under --out (sessions outside it go under other/). A file already at a destination is never overwritten."
         :options ["--session <id>  Export the session with this id (or id prefix)"
                   "--all           Export every saved session"
                   "--out <dir>     Where to write the files"]
         :examples ["export-jsonl --all --out ~/sessions-backup"])
   (spec ["shutdown"] "shutdown [--force] [--json]" "Stop every agent and background service"
         :description "Without --force, an interactive confirmation is required. --force also kills unresponsive workers."
         :options ["--force  Skip confirmation and kill unresponsive processes" "--json   Print JSON"])
   (spec ["login"] "login <provider> [--device]" "Sign in to a models.json OAuth provider"
         :description "Signs in to a models.json provider whose \"auth\" block declares the \"oauth\" strategy: in the browser, or with a device code when the provider has a device endpoint and no browser can open here (SSH). The URL or code is always printed."
         :options ["--device  Use the device-code sign-in"])
   (spec ["logout"] "logout <provider>" "Remove a provider's stored credential")
   (spec ["mcp"] "mcp <add|list|get|remove>" "Manage user MCP servers")
   (spec ["mcp" "add"] "mcp add <name> --url <url> [--bearer-token-env-var <env>|--oauth] [--force]"
         "Add an HTTP or stdio MCP server"
         :description "For stdio, use: mcp add <name> [--cwd <dir>] [--env CHILD=SOURCE] -- <command> [args...]")
   (spec ["mcp" "list"] "mcp list" "List user MCP servers")
   (spec ["mcp" "get"] "mcp get <name>" "Show a user MCP server")
   (spec ["mcp" "remove"] "mcp remove <name>" "Remove a user MCP server")
   (spec ["package"] "package <install|remove|list|update>" "Manage capability packages"
         :description "Packages can provide skills, prompts, and themes.")
   (spec ["package" "install"] "package install <source> [--local]" "Install a capability package"
         :options ["--local  Install into the current project instead of the user configuration"])
   (spec ["package" "remove"] "package remove <source> [--local]" "Remove a capability package"
         :options ["--local  Remove from the current project configuration"])
   (spec ["package" "list"] "package list" "List installed capability packages")
   (spec ["package" "update"] "package update [source]" "Update capability packages")
   (spec ["update"] "update [--check]" "Update to the latest version (sessions preserved)"
         :description "`prime-agent update` reads the release channel, downloads this platform's archive, checks its SHA-256 against the channel manifest and the release's SHA256SUMS, checks that the new binary runs, and swaps it in place of the installed one; the version it replaced is kept for --rollback. Your sessions and configuration are never touched. Restart prime-agent after the update to run the new build."
         :options ["--check  Print the latest release vs the running version, without installing"
                   "--force     Reinstall the latest release"
                   "--rollback  Restore the previous version the last update kept"
                   "--archive <path>  Install a local release archive"])
   (spec ["model"] "model list [search]" "Inspect available models")
   (spec ["model" "list"] "model list [search]" "List available models")
   (spec ["prompt"] "prompt [--model <selector>] [--cwd <dir>] [--json]"
         "Print the assembled system prompt with its layer breakdown"
         :description "Assembles the effective system prompt the way a fresh root session does and prints the per-layer breakdown (cached static layers, then the dynamic tail) followed by the full prompt text."
         :options ["--model <selector>  Preview the per-model additions (model-prompts.toml) for a selector"
                   "--cwd <dir>         Assemble for this working directory (default: current)"
                   "--json              Print segments and prompt as JSON"])])

(def removed-command-names
  "Command names that once existed and now print removal guidance."
  ["app" "daemon" "install" "manage" "remove" "uninstall"])

(def option-groups
  ```The top-level options, grouped as the Rust release's help groups them:
  the flags the port takes, in the Rust wording where the flag is the Rust
  one.```
  [["Run options"
    [["-p, --print" "Print a response and exit"]
     ["--mode <text|rpc|acp|daemon>" "Select the output mode (default: text)"]
     ["--cwd <dir>" "Use a specific working directory"]
     ["--agent-dir <dir>" "Use a specific agent directory (default: $PRIME_AGENT_CODING_AGENT_DIR or ~/.prime/agent)"]
     ["--script <file>" "Answer from a faux-model script (JSON) for offline runs"]]]
   ["Model options"
    [["--model <id>" "Select a model"]]]
   ["Session options"
    [["-c, --continue" "Continue the previous session"]
     ["-r, --resume <id>" "Resume a saved session"]]]
   ["Prompt options"
    [["--" "Treat all following arguments as messages"]]]
   ["Help"
    [["-v, --version" "Show version and exit"]
     ["-h, --help" "Show this help"]]]])

(defn command-spec
  "The spec of command `path` (a list of words), or nil."
  [path]
  (find |(deep= (tuple/slice ($ :path)) (tuple/slice path)) command-specs))

(defn child-specs
  "The specs one word below `path`."
  [path]
  (filter |(and (= (length ($ :path)) (inc (length path)))
                (deep= (tuple/slice ($ :path) 0 (length path)) (tuple/slice path)))
          command-specs))

(defn public-command-names "The top-level command names." []
  (map |(first ($ :path)) (child-specs [])))

(defn find-suggestion
  ```The candidate nearest `input` by edit distance, when it is close enough:
  one edit for an input of three characters or fewer, else a third of its
  length (at least two). nil otherwise.```
  [input candidates]
  (var best nil)
  (each c candidates
    (var row (range (inc (length c))))
    (eachp [i x] input
      (def next-row @[(inc i)])
      (eachp [j y] c
        (array/push next-row (min (+ (row j) (if (= x y) 0 1)) (inc (row (inc j))) (inc (last next-row)))))
      (set row next-row))
    (def d (last row))
    (when (or (nil? best) (< d (best 1))) (set best [c d])))
  (def threshold (if (<= (length input) 3) 1 (max 2 (div (length input) 3))))
  (when (and best (<= (best 1) threshold)) (best 0)))

(defn help-request?
  "Whether `help <path>` asks for help rather than being a message."
  [path]
  (or (empty? path)
      (truthy? (command-spec path))
      (truthy? (index-of (first path) removed-command-names))
      (truthy? (command-spec [(first path)]))
      (truthy? (find-suggestion (last path) (map |(last ($ :path)) (child-specs (slice path 0 -2)))))))

(defn- pad-end [s width] (string s (string/repeat " " (max 0 (- width (length s))))))

(defn top-level-help
  "The full `--help` text."
  []
  (def commands (child-specs []))
  (def command-width (max ;(map |(length (first ($ :path))) commands)))
  (def groups
    (map (fn [[heading options]]
           (def width (max ;(map |(length (first $)) options)))
           (string heading ":\n"
                   (string/join (map (fn [[o s]] (string "  " (pad-end o width) "  " s)) options) "\n")))
         option-groups))
  (string command-name " - AI coding assistant with a Janet kernel tool\n"
          "\n"
          "Usage:\n"
          "  " command-name " [options] [message...]\n"
          "  " command-name " <command> [args...]\n"
          "\n"
          "Options:\n"
          (string/join groups "\n\n") "\n"
          "\n"
          "Commands:\n"
          (string/join (map |(string "  " (pad-end (first ($ :path)) command-width) "  " ($ :summary)) commands) "\n")
          "\n"
          "\n"
          "Run \"" command-name " help <command>\" for command details."))

(defn command-help
  "The help text of command `path`, or nil when there is no such command."
  [path]
  (when-let [s (command-spec path)]
    (def children (child-specs path))
    (def lines @[(string "Usage:\n  " command-name " " (s :usage)) "" (string (s :summary) ".")])
    (when-let [d (s :description)] (array/push lines "" d))
    (unless (empty? children)
      (def width (max ;(map |(length (last ($ :path))) children)))
      (array/push lines "" "Commands:")
      (each c children (array/push lines (string "  " (pad-end (last (c :path)) width) "  " (c :summary)))))
    (unless (empty? (s :options))
      (array/push lines "" "Options:")
      (each o (s :options) (array/push lines (string "  " o))))
    (unless (empty? (s :examples))
      (array/push lines "" "Examples:")
      (each e (s :examples) (array/push lines (string "  " command-name " " e))))
    (string/join lines "\n")))
