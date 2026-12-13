# The `prime-agent` command registry (pa-cli `command_registry.rs`): every
# public command's usage, summary, description, options and examples, the
# top-level option groups, the help texts built from them, and the
# nearest-command suggestion. The words are the Rust release's
# (test/fixtures/rust_command_help.json, taken from the Rust registry and
# checked by test/test-cli-commands.janet), except where the Rust text names
# a fact of the Rust build: the kernel's language, export-jsonl's store,
# import-sessions' source and update's mechanism.

(import ../version :as product)

(def command-name "The command users type." "prime-agent")

(def version "The product version (src/version.janet)." product/version)

(defn- spec [path usage summary &named description options examples]
  {:path path :usage usage :summary summary :description description
   :options (or options []) :examples (or examples [])})

(def command-specs
  "Every public command spec, in registry order."
  [(spec ["help"] "help [command]" "Show command help")
   (spec ["agents"] "agents" "Search and open sessions")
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
   (spec ["incident"] "incident [--since <time>] [--until <time>] [--session <id>]"
         "Reconstruct a daemon incident from its logs"
         :description "Summarizes the daemon logs for a time window into an operator timeline: supervisor and worker events, session anomalies, and recovery actions. Times without a timezone are read as UTC, matching the log; the default window is the last 24 hours."
         :options ["--since <time>  Window start (ISO date/time, date, or HH:MM today; default: 24h ago)"
                   "--until <time>  Window end (default: now)"
                   "--session <id>  Only events naming this session id, worker id, or session name (prefix match)"]
         :examples ["incident --since \"2026-09-16T20:02\" --until \"2026-09-16T20:21\""
                    "incident --session 2339fb7da605"])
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
                   "--archive <path>  Install a local release archive"
                   "--source <url>     The https:// origin recorded as the release's install source (managed installs; required there with --archive)"])
   (spec ["model"] "model list [search]" "Inspect available models")
   (spec ["model" "list"] "model list [search]" "List available models")
   (spec ["session"] "session export <file> [output]" "Manage saved sessions")
   (spec ["session" "export"] "session export <file> [output]" "Export a saved session to HTML")
   (spec ["config"] "config" "Configure package resources")
   (spec ["prompt"] "prompt [--model <selector>] [--cwd <dir>] [--json]"
         "Print the assembled system prompt with its layer breakdown"
         :description "Assembles the effective system prompt the way a fresh root session does and prints the per-layer breakdown (cached static layers, then the dynamic tail) followed by the full prompt text."
         :options ["--model <selector>  Preview the per-model additions (model-prompts.toml) for a selector"
                   "--cwd <dir>         Assemble for this working directory (default: current)"
                   "--json              Print segments and prompt as JSON"])
   (spec ["reuse"] "reuse <list|prune>" "Show which stored skills and memories later sessions reuse"
         :description "Every installed skill is listed in every session's prompt and every global harness entry a digest shows costs its line there, so an entry used only in the session that made it costs more than it saves. Counts leave out the session that created the entry. Nothing is removed unless you prune it.")
   (spec ["reuse" "list"] "reuse list [--cwd <dir>] [--json]"
         "List skills and global harness entries with their reuse and prompt cost"
         :description "Standing: reused (used in two or more later sessions), used-once, unused (offered to three or more later sessions, used by none), or new (too few to tell)."
         :options ["--cwd <dir>  List the skills a session in this directory sees (default: current)"
                   "--json       Print JSON"])
   (spec ["reuse" "prune"] "reuse prune <key>... [--cwd <dir>] [--json]"
         "Remove the skills and global harness entries you name"
         :description "Takes the keys `reuse list` prints (skill/<name>, harness/<kind>/<id>). A skill is removed only from your own skills directory; every key is checked before anything is removed."
         :options ["--cwd <dir>  Resolve skills as a session in this directory sees them"
                   "--json       Print JSON"]
         :examples ["reuse prune skill/old-deploy harness/memory/stale_port"])])

(def removed-command-names
  "Command names that once existed and now print removal guidance."
  ["app" "daemon" "install" "manage" "remove" "uninstall"])

(def option-groups
  ```The top-level options, grouped and worded as the Rust release's help
  shows them.```
  [["Run options"
    [["-p, --print" "Print a response and exit"]
     ["--mode <text|json|rpc|acp|daemon>" "Select the output mode (default: text)"]
     ["--cwd <dir>" "Use a specific working directory"]
     ["--offline" "Disable startup network operations"]
     ["--verbose" "Force verbose startup"]
     ["--daemon-socket <path>" "Use a specific daemon socket"]]]
   ["Model options"
    [["--provider <name>" "Select a model provider"]
     ["--model <id>" "Select a model"]
     ["--api-key <key>" "Use an API key for this run"]
     ["--credential <label|id>" "Pin a new session to a stored credential"]
     ["--profile <name>" "Use a stored profile for new sessions"]
     ["--models <patterns>" "Set comma-separated models for cycling"]
     ["--thinking <level>" "Set reasoning: off, minimal, low, medium, high, xhigh, max"]]]
   ["Session options"
    [["-c, --continue" "Continue the previous session"]
     ["-r, --resume [path|id]" "Open the agents view, or resume a saved session"]
     ["--fork <path|id>" "Fork a saved session into a new session"]
     ["--session-dir <dir>" "Use a custom session directory"]
     ["--no-session" "Do not save the session"]
     ["--goal <objective>" "Seed a persistent goal for a new root session"]
     ["--goal-token-budget <n>" "Set a positive token budget for --goal"]]]
   ["Resource options"
    [["--skill <path>" "Load a skill (repeatable)"]
     ["-ns, --no-skills" "Disable skill discovery"]
     ["--prompt-template <path>" "Load a prompt template (repeatable)"]
     ["-np, --no-prompt-templates" "Disable prompt template discovery"]
     ["--theme <path>" "Load a theme (repeatable)"]
     ["--no-themes" "Disable theme discovery"]
     ["-nc, --no-context-files" "Disable AGENTS.md and CLAUDE.md discovery"]]]
   ["Prompt options"
    [["--system-prompt <text>" "Replace the default system prompt"]
     ["--append-system-prompt <text>" "Append to the system prompt (repeatable)"]
     ["--" "Treat all following arguments as messages"]]]
   ["Autonomous options"
    [["--autonomous" "Continue until gates pass or a limit is reached"]
     ["--autonomous-gate <command>" "Run a completion gate (repeatable)"]
     ["--autonomous-gate-retries <n>" "Set positive retries per failed gate (default: 3)"]
     ["--autonomous-gate-timeout-ms <n>" "Set positive per-gate timeout in ms (default: 300000)"]
     ["--autonomous-max-continuations <n>" "Set positive follow-up limit (default: 3)"]
     ["--autonomous-max-turns <n>" "Set positive assistant-turn limit (default: 12)"]
     ["--autonomous-max-tokens <n>" "Set positive token limit (default: 80000)"]
     ["--autonomous-timeout-ms <n>" "Set positive wall-clock limit in ms (default: 1800000)"]]]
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
          "  " command-name " [options] [@files...] [message...]\n"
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
