# Debug adapters: OMP's debug tool (oh-my-pi, MIT: packages/coding-agent/src/tools/debug.ts,
# tools/details/debug.ts, src/dap/config.ts, session.ts, client.ts, defaults.json,
# prompts/tools/debug.md). One owner for the adapter registry, the DAP client and the tool.
#
# Registry: OMP's adapter table (dap-defaults below, OMP's defaults.json verbatim) under the
# user's and the project's dap.json/.dap.json/dap.yml/... files (the same places as lsp.*,
# lowest precedence first, a partial entry overriding the fields it names and merging its
# launchDefaults/attachDefaults). An adapter's command resolves through the project's local
# bin directories, then PATH. Launch picks the adapter as OMP's selectLaunchAdapter does (file
# type, then root markers, then gdb before lldb-dap for extensionless programs); attach follows
# the runtime of the process (node, python, dotnet, ruby, php) else gdb/lldb-dap.
#
# Client: adapters run with the user's authority (like language servers), so cells reach them
# only with :shell access, through the hosted operation "dap" (dap-handlers). The adapter is a
# native helper process (process.odin) speaking DAP in Content-Length frames over stdio,
# through the LSP client's framed-send/framed-pump and taking-turns (agent/lsp.janet). One
# debug session is active at a time per host (shared by subagents); every request has the
# call's deadline and the turn's cancel. Events are recorded as they arrive (output kept to
# its last 128 KB, stops, exits); a launch sends `launch`, completes the configurationDone
# handshake after `initialized`, then waits briefly for an initial stop (stopOnEntry).
#
# Tool: (tool/debug ...) in a cell (agent/cell-api.janet) and the model's `debug` tool
# (debug-tool) are one function; the texts are OMP's.
#
# Differences from OMP (gaps): adapters are spoken to over stdio only (connectMode socket/tcp,
# i.e. dlv and js-debug's server, are refused); no runInTerminal or startDebugging (child
# session trees, e.g. js-debug workers): the adapter is told it cannot ask for them; no
# instruction/data breakpoints, disassemble, read_memory/write_memory; no idle cleanup; the
# adapter's stderr is not captured.

# OMP's src/dap/defaults.json, verbatim.
(def dap-defaults-json
``{
	"gdb": {
		"command": "gdb",
		"args": ["-i", "dap"],
		"languages": ["c", "cpp", "rust"],
		"fileTypes": [".c", ".cc", ".cpp", ".cxx", ".h", ".hh", ".hpp", ".hxx", ".rs"],
		"rootMarkers": ["Makefile", "CMakeLists.txt", "Cargo.toml", "compile_commands.json"],
		"launchDefaults": {
			"request": "launch",
			"stopOnEntry": true,
			"stopAtBeginningOfMainSubprogram": true
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"lldb-dap": {
		"command": "lldb-dap",
		"args": [],
		"languages": ["c", "cpp", "objc", "swift", "rust", "zig"],
		"fileTypes": [".c", ".cc", ".cpp", ".cxx", ".m", ".mm", ".swift", ".rs", ".zig"],
		"rootMarkers": ["Package.swift", "Cargo.toml", "Makefile", "CMakeLists.txt", "build.zig"],
		"launchDefaults": {
			"request": "launch",
			"stopOnEntry": true
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"codelldb": {
		"command": "codelldb",
		"args": ["--port", "0"],
		"languages": ["c", "cpp", "rust", "zig"],
		"fileTypes": [".c", ".cc", ".cpp", ".cxx", ".rs", ".zig"],
		"rootMarkers": ["Cargo.toml", "CMakeLists.txt", "Makefile", "compile_commands.json", "build.zig"],
		"launchDefaults": {
			"request": "launch",
			"stopOnEntry": true
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"debugpy": {
		"command": "python",
		"args": ["-m", "debugpy.adapter"],
		"languages": ["python"],
		"fileTypes": [".py"],
		"rootMarkers": ["pyproject.toml", "setup.py", "requirements.txt", "Pipfile"],
		"launchDefaults": {
			"request": "launch",
			"justMyCode": false,
			"stopOnEntry": true
		},
		"attachDefaults": {
			"request": "attach",
			"justMyCode": false
		}
	},
	"dlv": {
		"command": "dlv",
		"args": ["dap"],
		"connectMode": "socket",
		"languages": ["go"],
		"fileTypes": [".go"],
		"rootMarkers": ["go.mod", "go.sum", "go.work"],
		"acceptsDirectoryProgram": true,
		"launchDefaults": {
			"request": "launch",
			"mode": "debug",
			"stopOnEntry": true
		},
		"attachDefaults": {
			"request": "attach",
			"mode": "local"
		}
	},
	"js-debug-adapter": {
		"command": "js-debug-adapter",
		"args": [],
		"languages": ["javascript", "typescript"],
		"fileTypes": [".js", ".jsx", ".ts", ".tsx", ".mjs", ".cjs"],
		"rootMarkers": ["package.json", "tsconfig.json", "jsconfig.json"],
		"launchDefaults": {
			"request": "launch",
			"type": "pwa-node",
			"stopOnEntry": true
		},
		"attachDefaults": {
			"request": "attach",
			"type": "pwa-node"
		}
	},
	"netcoredbg": {
		"command": "netcoredbg",
		"args": ["--interpreter=vscode"],
		"languages": ["csharp", "fsharp"],
		"fileTypes": [".cs", ".csx", ".fs", ".fsx"],
		"rootMarkers": ["*.sln", "*.csproj", "*.fsproj", "global.json"],
		"launchDefaults": {
			"request": "launch",
			"stopAtEntry": true
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"kotlin-debug-adapter": {
		"command": "kotlin-debug-adapter",
		"args": [],
		"languages": ["kotlin"],
		"fileTypes": [".kt", ".kts"],
		"rootMarkers": ["build.gradle", "build.gradle.kts", "pom.xml", "settings.gradle", "settings.gradle.kts"],
		"launchDefaults": {
			"request": "launch",
			"mainClass": "",
			"projectRoot": ""
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"rdbg": {
		"command": "rdbg",
		"args": ["--open", "--command", "--"],
		"languages": ["ruby"],
		"fileTypes": [".rb", ".rake", ".gemspec"],
		"rootMarkers": ["Gemfile", "Rakefile", ".ruby-version"],
		"launchDefaults": {
			"request": "launch",
			"type": "rdbg"
		},
		"attachDefaults": {
			"request": "attach",
			"type": "rdbg"
		}
	},
	"php-debug-adapter": {
		"command": "php-debug-adapter",
		"args": [],
		"languages": ["php"],
		"fileTypes": [".php", ".phtml"],
		"rootMarkers": ["composer.json", "composer.lock"],
		"launchDefaults": {
			"request": "launch",
			"stopOnEntry": true
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"bash-debug-adapter": {
		"command": "bash-debug-adapter",
		"args": [],
		"languages": ["bash", "shell"],
		"fileTypes": [".sh", ".bash"],
		"rootMarkers": [".git"],
		"launchDefaults": {
			"request": "launch",
			"type": "bashdb",
			"pathBashdb": "bashdb",
			"pathBash": "bash"
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"dart-debug-adapter": {
		"command": "dart",
		"args": ["debug_adapter"],
		"languages": ["dart"],
		"fileTypes": [".dart"],
		"rootMarkers": ["pubspec.yaml", "pubspec.lock"],
		"launchDefaults": {
			"request": "launch",
			"stopOnEntry": true
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"flutter-debug-adapter": {
		"command": "dart",
		"args": ["debug_adapter", "--flutter-sdk-path", ""],
		"languages": ["dart"],
		"fileTypes": [".dart"],
		"rootMarkers": ["pubspec.yaml", "android", "ios", "lib/main.dart"],
		"launchDefaults": {
			"request": "launch"
		},
		"attachDefaults": {
			"request": "attach"
		}
	},
	"elixir-ls-debugger": {
		"command": "elixir-ls-debugger",
		"args": [],
		"languages": ["elixir"],
		"fileTypes": [".ex", ".exs", ".heex", ".eex"],
		"rootMarkers": ["mix.exs", "mix.lock"],
		"launchDefaults": {
			"request": "launch",
			"type": "mix_task",
			"task": "run",
			"stopOnEntry": true
		},
		"attachDefaults": {
			"request": "attach"
		}
	}
}
``)

(def dap-default-timeout 30)
(def dap-min-timeout 5)
(def dap-max-timeout 300)
(def- stop-capture-seconds 5)
(def- max-output-bytes (* 128 1024))
(def- shutdown-seconds 2)
(def- extensionless-order ["gdb" "lldb-dap"])

(def dap-actions ["launch" "attach" "set_breakpoint" "remove_breakpoint" "continue" "step_over" "step_in"
                  "step_out" "pause" "evaluate" "stack_trace" "threads" "scopes" "variables" "modules"
                  "loaded_sources" "custom_request" "output" "terminate" "sessions"])

# ---------------------------------------------------------------------------
# Registry (dap/config.ts)

(defn- strings-of [x] (if (indexed? x) (filter |(and (string? $) (not (empty? $))) x) @[]))
(defn- object-of [x] (if (dictionary? x) (lsp-plain x) @{}))

(defn- normalize-adapter
  "OMP's normalizeAdapterConfig: nil without a command."
  [raw]
  (when (and (dictionary? raw) (string? (raw :command)) (not (empty? (raw :command))))
    @{:command (raw :command) :args (strings-of (raw :args)) :languages (strings-of (raw :languages))
      :fileTypes (map string/ascii-lower (strings-of (raw :fileTypes))) :rootMarkers (strings-of (raw :rootMarkers))
      :launchDefaults (object-of (raw :launchDefaults)) :attachDefaults (object-of (raw :attachDefaults))
      :acceptsDirectoryProgram (= true (raw :acceptsDirectoryProgram))
      :connectMode (when (index-of (raw :connectMode) ["socket" "tcp"]) (raw :connectMode))}))

(defn- raw-adapters [value]
  (def value (if (dictionary? value) value {}))
  (def adapters (let [a (get value :adapters (get value "adapters"))] (if (dictionary? a) a value)))
  (tabseq [[name raw] :pairs adapters :when (dictionary? raw)]
    (string name) (tabseq [[k v] :pairs raw] (keyword k) (if (dictionary? v) (lsp-plain v) v))))

(defn dap-load-config
  "Adapters for cwd by name: OMP's defaults under the user's and project's dap.* files.
  {:adapters {name adapter} :errors [..]}."
  [cwd &named home agent-dir]
  (def home (or home (os/getenv "HOME") "/"))
  (def agent-dir (or agent-dir (try ((omp-dirs :cwd cwd) :agent-dir) ([_] (string home "/.omp/agent")))))
  (def adapters @{})
  (def errors @[])
  (defn layer [raws]
    (eachp [name raw] raws
      (def existing (adapters name))
      (def candidate (if existing
                       (merge existing raw
                              {:launchDefaults (merge (existing :launchDefaults) (object-of (raw :launchDefaults)))
                               :attachDefaults (merge (existing :attachDefaults) (object-of (raw :attachDefaults)))})
                       raw))
      (if-let [adapter (normalize-adapter candidate)]
        (put adapters name adapter)
        (array/push errors (string "Ignoring invalid DAP adapter config: " name)))))
  (layer (raw-adapters (json-decode dap-defaults-json)))
  (each path (reverse (lsp-config-files cwd home agent-dir "dap"))
    (when-let [file (omp-read-config-file path)]
      (if (file :error) (array/push errors (string path ": " (file :error))) (layer (raw-adapters (file :value))))))
  {:adapters adapters :errors errors})

(defn- extension [path]
  (def name (last (string/split "/" path)))
  (def i (last (string/find-all "." name)))
  (if (and i (pos? i)) (string/ascii-lower (string/slice name i)) ""))

(defn- parent-dir [path] (def i (last (string/find-all "/" path))) (if (and i (pos? i)) (string/slice path 0 i) "/"))

(defn dap-resolve-adapter
  "The adapter name of configs as it runs from cwd (command resolved through local-roots'
  and cwd's local bins, then PATH), or nil when its command does not resolve."
  [name configs cwd &opt local-roots]
  (when-let [config (get configs name)]
    (def command (config :command))
    (def resolved (if (string/find "/" command)
                    (lsp-resolve-command command cwd)
                    (some |(lsp-resolve-command command $) [;(or local-roots []) cwd])))
    (when resolved
      (merge config {:name name :resolved resolved :connectMode (or (config :connectMode) "stdio")}))))

(defn dap-available-adapters "The adapters of configs whose commands resolve from cwd, by name." [configs cwd]
  (keep |(dap-resolve-adapter $ configs cwd) (sort (keys configs))))

# The nearest directory from the program's (its own for a directory) up holding a marker.
(defn- launch-root [program kind markers]
  (unless (empty? markers)
    (var dir (if (= kind :directory) program (parent-dir program)))
    (var found nil)
    (while (and (nil? found) dir)
      (if (lsp-has-markers? dir markers) (set found dir) (set dir (if (= dir "/") nil (parent-dir dir)))))
    found))

(defn- resolve-for-launch [name configs cwd root]
  (dap-resolve-adapter name configs cwd (when (and root (not= root cwd)) [root cwd])))

(defn- rank [name] (or (index-of name extensionless-order) 1e9))

(defn- sort-for-launch [program kind adapters]
  (def ext (extension program))
  (defn key [a] [(if (and (not (empty? ext)) (index-of ext (a :fileTypes))) 0 1)
                 (if (launch-root program kind (a :rootMarkers)) 0 1)
                 (rank (a :name)) (a :name)])
  (sorted-by key adapters))

(defn dap-select-launch-adapter
  "OMP's selectLaunchAdapter: [:adapter a], [:unavailable name command] or [:none]."
  [program cwd adapter-name kind configs]
  (defn unavailable [name] (if-let [c (configs name)] [:unavailable name (c :command)] [:none]))
  (if adapter-name
    (if-let [config (configs adapter-name)]
      (if-let [a (resolve-for-launch adapter-name configs cwd (launch-root program kind (config :rootMarkers)))]
        [:adapter a]
        [:unavailable adapter-name (config :command)])
      [:none])
    (do
      (def names (sort (keys configs)))
      (def ext (extension program))
      (var picked nil)
      (unless (empty? ext)
        (def configured @[])
        (def available @[])
        (each name names
          (def config (configs name))
          (when (index-of ext (config :fileTypes))
            (def root (launch-root program kind (config :rootMarkers)))
            (array/push configured [name root])
            (when-let [a (resolve-for-launch name configs cwd root)] (array/push available a))))
        (if-let [a (first (sort-for-launch program kind available))]
          (set picked [:adapter a])
          (when-let [c (or (find |($ 1) configured) (first configured))] (set picked (unavailable (c 0))))))
      (or picked
          (do
            (def available @[])
            (def root-matches @[])
            (def directory-matches @[])
            (each name names
              (def config (configs name))
              (def root (launch-root program kind (config :rootMarkers)))
              (when root
                (array/push root-matches name)
                (when (config :acceptsDirectoryProgram) (array/push directory-matches name)))
              (when (or root (index-of name extensionless-order))
                (when-let [a (resolve-for-launch name configs cwd root)] (array/push available a))))
            (if (and (= kind :directory) (not (empty? directory-matches)))
              (if-let [a (first (sort-for-launch program kind (filter |(and ($ :acceptsDirectoryProgram) (index-of ($ :name) directory-matches)) available)))]
                [:adapter a]
                (unavailable (first directory-matches)))
              (let [dirs (if (= kind :directory) (filter |($ :acceptsDirectoryProgram) available) available)
                    candidates (if (empty? dirs) available dirs)]
                (if-let [a (first (sort-for-launch program kind candidates))]
                  [:adapter a]
                  (if (empty? root-matches) [:none] (unavailable (first root-matches)))))))))))

(def- runtime-adapters
  [['(* (+ "nodejs" "node" "deno" "electron") (? ".exe") -1) "js-debug-adapter"]
   ['(* "python" (any (+ :d ".")) (? ".exe") -1) "debugpy"]
   ['(* "dotnet" (? ".exe") -1) "netcoredbg"]
   ['(* "ruby" (? ".exe") -1) "rdbg"]
   ['(* "php" (? ".exe") -1) "php-debug-adapter"]])

(defn- process-image [pid]
  (when-let [exe (try (os/readlink (string "/proc/" pid "/exe")) ([_] nil))]
    (string/ascii-lower (last (string/split "/" exe)))))

(defn dap-select-attach-adapter
  "OMP's selectAttachAdapter (without the V8 inspector probe of a port)."
  [cwd adapter-name target configs]
  (if adapter-name
    (dap-resolve-adapter adapter-name configs cwd)
    (do
      (def available (dap-available-adapters configs cwd))
      (defn by-name [n] (find |(= n ($ :name)) available))
      (def pid (target :pid))
      (or (when (and (int? pid) (< 0 pid 0x7fffffff))
            (when-let [image (process-image pid)
                       hit (find |(peg/match ($ 0) image) runtime-adapters)]
              (by-name (hit 1))))
          (when (target :port) (by-name "debugpy"))
          (some by-name extensionless-order)
          (first available)))))

# ---------------------------------------------------------------------------
# Formats (tools/debug.ts, tools/details/debug.ts)

(defn- num [n] (if (and (number? n) (= n (math/floor n))) (string/format "%d" n) (string n)))

(defn dap-format-location [snapshot]
  (when (and (get-in snapshot [:source :path]) (snapshot :line))
    (string (get-in snapshot [:source :path]) ":" (num (snapshot :line))
            (if (nil? (snapshot :column)) "" (string ":" (num (snapshot :column)))))))

(defn dap-snapshot-lines
  "formatSessionSnapshot: the session's summary lines."
  [s]
  (def lines @[(string "Session " (s :id)) (string "Adapter: " (s :adapter)) (string "Status: " (s :status))
               (string "CWD: " (s :cwd))])
  (when (s :program) (array/push lines (string "Program: " (s :program))))
  (when (s :stopReason) (array/push lines (string "Stop reason: " (s :stopReason))))
  (when (s :frameName) (array/push lines (string "Frame: " (s :frameName))))
  (when (s :instructionPointerReference) (array/push lines (string "Instruction pointer: " (s :instructionPointerReference))))
  (when-let [l (dap-format-location s)] (array/push lines (string "Location: " l)))
  (when (s :needsConfigurationDone)
    (array/push lines "Configuration: pending configurationDone; set breakpoints, then continue."))
  (unless (nil? (s :exitCode)) (array/push lines (string "Exit code: " (num (s :exitCode)))))
  lines)

(defn- listing [title rows empty-text]
  (string/join [title ;(if (empty? rows) [empty-text] rows)] "\n"))

(defn- bp-suffix [b]
  (string (if (b :verified) "verified" "pending")
          (if (b :condition) (string " if " (b :condition)) "")
          (if (b :message) (string " (" (b :message) ")") "")))

(defn dap-format-breakpoints [path breakpoints]
  (listing (string "Breakpoints for " path ":") (map |(string "- line " (num ($ :line)) ": " (bp-suffix $)) breakpoints) "(none)"))

(defn dap-format-function-breakpoints [breakpoints]
  (listing "Function breakpoints:" (map |(string "- " ($ :name) ": " (bp-suffix $)) breakpoints) "(none)"))

(defn dap-format-stack-frames [frames]
  (listing "Stack trace:"
           (map |(string "- #" (num ($ :id)) " " ($ :name) " @ "
                         (or (get-in $ [:source :path]) "<unknown>") ":" (num ($ :line)) ":" (num ($ :column)))
                frames)
           "(empty)"))

(defn dap-format-threads [threads]
  (listing "Threads:" (map |(string "- " (num ($ :id)) ": " ($ :name)) threads) "(none)"))

(defn dap-format-scopes [scopes]
  (listing "Scopes:"
           (map |(string "- " ($ :name) ": ref=" (num ($ :variablesReference)) ", expensive=" (if ($ :expensive) "yes" "no")
                         (if ($ :presentationHint) (string ", hint=" ($ :presentationHint)) ""))
                scopes)
           "(none)"))

(defn dap-format-variables [variables]
  (listing "Variables:"
           (map |(string "- " ($ :name) " = " ($ :value) (if ($ :type) (string " (" ($ :type) ")") "")
                         (if (> (or ($ :variablesReference) 0) 0) (string " [ref=" (num ($ :variablesReference)) "]") ""))
                variables)
           "(none)"))

(defn dap-format-evaluation [e]
  (string/join [(string "Result: " (e :result))
                ;(if (e :type) [(string "Type: " (e :type))] [])
                ;(if (> (or (e :variablesReference) 0) 0) [(string "Variables ref: " (num (e :variablesReference)))] [])]
               "\n"))

(defn- format-table [headers rows]
  (def widths (seq [i :range [0 (length headers)]] (max (length (headers i)) ;(map |(length (or ($ i) "")) rows))))
  (defn row [cells] (string/join (seq [[i c] :pairs cells] (string c (string/repeat " " (- (widths i) (length (or c ""))))))
                                 "  "))
  (string/join [(row headers) (row (map |(string/repeat "-" $) widths)) ;(map row rows)] "\n"))

(defn dap-format-modules [modules]
  (if (empty? modules)
    "Modules:\n(none)"
    (string "Modules:\n"
            (format-table ["ID" "Name" "Path" "Symbols" "Range"]
                          (map |[(num ($ :id)) (string ($ :name)) (or ($ :path) "") (or ($ :symbolStatus) "") (or ($ :addressRange) "")]
                               modules)))))

(defn dap-format-loaded-sources [sources]
  (listing "Loaded sources:"
           (map |(string "- " (or ($ :path) ($ :name) "<unknown>")
                         (if (nil? ($ :sourceReference)) "" (string " [ref=" (num ($ :sourceReference)) "]")))
                sources)
           "(none)"))

(defn dap-format-sessions [sessions]
  (if (empty? sessions)
    "No debug sessions."
    (string/join
      (seq [s :in sessions]
        (string/join [(string (s :id) ": " (s :status)) (string "  adapter=" (s :adapter)) (string "  cwd=" (s :cwd))
                      ;(if (s :program) [(string "  program=" (s :program))] [])
                      ;(if-let [l (dap-format-location s)] [(string "  location=" l)] [])
                      ;(if (s :stopReason) [(string "  reason=" (s :stopReason))] [])]
                     "\n"))
      "\n\n")))

(defn dap-outcome-text
  "buildOutcomeText: a resume's outcome ({:snapshot :state :timed-out})."
  [outcome seconds verb]
  (def lines (dap-snapshot-lines (outcome :snapshot)))
  (array/push lines
              (cond
                (outcome :timed-out) (string "Program is still running after " (num seconds) "s. Use pause to interrupt and inspect state.")
                (= :stopped (outcome :state)) (string verb " stopped at " (or (dap-format-location (outcome :snapshot)) "unknown location") ".")
                (= :terminated (outcome :state))
                (string "Program terminated" (if (nil? (get-in outcome [:snapshot :exitCode])) ""
                                               (string " with exit code " (num (get-in outcome [:snapshot :exitCode])))) ".")
                "Program is running."))
  (string/join lines "\n"))

# ---------------------------------------------------------------------------
# Client and sessions (dap/client.ts, dap/session.ts)

(defn new-dap
  "The host's debug sessions (one active at a time); options are for tests: :home and
  :agent-dir locate the user's dap files."
  [&named home agent-dir]
  @{:sessions @{} :order @[] :active nil :next 0 :turn (ev/chan 1) :home home :agent-dir agent-dir})

(defn- live? [s] (and (not (s :dead)) (not= "terminated" (s :status))))

(defn- summary [s]
  (def stop (s :stop))
  {:id (s :id) :adapter (get-in s [:adapter :name]) :cwd (s :cwd) :program (s :program) :status (s :status)
   :stopReason (stop :reason) :frameName (stop :frameName) :instructionPointerReference (stop :instructionPointerReference)
   :source (stop :source) :line (stop :line) :column (stop :column) :exitCode (s :exit-code)
   :needsConfigurationDone (and (s :needs-config) (not (s :config-done)))})

(defn- dispose [dap s]
  (unless (s :disposed)
    (put s :disposed true)
    (put s :dead true)
    (native/process-close (s :process))
    (put (dap :sessions) (s :id) nil)
    (array/remove (dap :order) (or (index-of (s :id) (dap :order)) (length (dap :order))))
    (when (= (dap :active) (s :id)) (put dap :active (last (dap :order))))))

(defn- keep-output [s text]
  (unless (or (nil? text) (empty? text))
    (def out (s :output))
    (buffer/push out text)
    (put s :output-bytes (+ (s :output-bytes) (length text)))
    (when (> (length out) max-output-bytes)
      (def kept (buffer/slice out (- (length out) max-output-bytes)))
      (buffer/clear out)
      (buffer/push out kept))))

(defn- respond [s request success &opt message]
  (def seq (++ (s :seq)))
  (framed-send (s :process)
               (json-encode (merge {:seq seq :type "response" :request_seq (request :seq) :command (request :command)
                                    :success success}
                                   (if message {:message message} {})))))

(defn- hear [dap s message]
  (def body (or (message :body) {}))
  (case (message :type)
    "response" (put (s :responses) (message :request_seq) message)
    "request" (respond s message false (string (message :command) " is not supported by this client"))
    "event"
    (case (message :event)
      "output" (keep-output s (body :output))
      "initialized" (do (put s :initialized true)
                      (when (and (not (s :config-done)) (= "launching" (s :status))) (put s :status "configuring")))
      "stopped" (do (put s :status "stopped")
                  (put s :stop @{:threadId (body :threadId) :reason (body :reason)
                                 :description (body :description) :text (body :text)})
                  (put dap :active (s :id)))
      "continued" (do (put s :status "running") (put s :stop @{:threadId (body :threadId)}))
      "exited" (do (put s :exit-code (body :exitCode)) (put s :status "terminated"))
      "terminated" (put s :status "terminated")))
  nil)

(defn- closed [s]
  (put s :dead true)
  (put s :status "terminated"))

# Reads (recording every message) until (ready?) holds: :ready, :timeout or :closed.
(defn- pump [dap s ready? until cancel]
  (def outcome (framed-pump (s :process) until cancel |(hear dap s $) ready?))
  (when (= outcome :closed) (closed s))
  outcome)

(defn- send-request [s command args]
  (def seq (++ (s :seq)))
  (case (framed-send (s :process) (json-encode (merge {:seq seq :type "request" :command command}
                                                      (if (nil? args) {} {:arguments args}))))
    true seq
    :cancelled (error "cancelled")
    :timeout (errorf "DAP adapter %s is not reading" (get-in s [:adapter :name]))
    :closed (do (closed s) (errorf "DAP connection closed: adapter %s exited" (get-in s [:adapter :name])))))

(defn- await-response [dap s command seq until cancel]
  (def outcome (pump dap s |(has-key? (s :responses) seq) until cancel))
  (def reply (get (s :responses) seq))
  (put (s :responses) seq nil)
  (cond
    reply (if (reply :success) (or (reply :body) @{}) (error (or (reply :message) (string "DAP request " command " failed"))))
    (= outcome :timeout) (errorf "DAP request %s timed out after %dms" command (math/round (* 1000 (max 0 (- until (s :sent-at))))))
    (errorf "DAP connection closed: adapter %s exited" (get-in s [:adapter :name]))))

(defn- request [dap s command args until cancel]
  (put s :sent-at (os/clock :monotonic))
  (def seq (send-request s command args))
  (try (await-response dap s command seq until cancel)
    ([err] (when (= err "cancelled")
             (when (get-in s [:capabilities :supportsCancelRequest])
               (try (send-request s "cancel" {:requestId seq}) ([_] nil))))
           (error err))))

(defn- ensure-configuration-done [dap s until cancel]
  (when (and (s :needs-config) (not (s :config-done)))
    (request dap s "configurationDone" {} until cancel)
    (put s :config-done true)
    (when (= "configuring" (s :status)) (put s :status "running"))))

(defn- request-with-config [dap s command args until cancel]
  (ensure-configuration-done dap s until cancel)
  (request dap s command args until cancel))

(defn- active-session [dap]
  (def s (get-in dap [:sessions (dap :active)]))
  (unless s (error "No active debug session. Launch or attach first."))
  s)

(defn- apply-top-frame [s frame]
  (when frame
    (merge-into (s :stop) {:frameId (frame :id) :frameName (frame :name)
                           :instructionPointerReference (frame :instructionPointerReference)
                           :source (frame :source) :line (frame :line) :column (frame :column)})))

(defn- fetch-top-frame [dap s until cancel]
  (when-let [thread (get-in s [:stop :threadId])]
    (try
      (apply-top-frame s (first (or ((request dap s "stackTrace" {:threadId thread :levels 1}
                                              (min until (+ (os/clock :monotonic) stop-capture-seconds)) cancel)
                                     :stackFrames) [])))
      ([err] (when (= err "cancelled") (error err))))))

(defn- thread-id [dap s until cancel]
  (or (get-in s [:stop :threadId])
      (get-in s [:threads 0 :id])
      (let [threads (or ((request dap s "threads" nil until cancel) :threads) @[])]
        (put s :threads threads)
        (or (get-in threads [0 :id]) (error "Debugger reported no threads.")))))

(defn- settled? [s] (or (= "stopped" (s :status)) (= "terminated" (s :status)) (s :dead)))

(defn- ensure-launch-slot [dap]
  (each id (array/slice (dap :order))
    (def s (get-in dap [:sessions id]))
    (unless (live? s) (dispose dap s)))
  (when-let [id (first (dap :order))]
    (errorf "Debug session %s is still active. Terminate it before launching another." id)))

(defn- initialize-arguments [adapter]
  {:clientID "omp" :clientName "omp" :adapterID (adapter :name) :locale "en-US" :linesStartAt1 true
   :columnsStartAt1 true :pathFormat "path" :supportsRunInTerminalRequest false
   :supportsStartDebuggingRequest false :supportsMemoryReferences true :supportsVariableType true
   :supportsInvalidatedEvent true})

# launch/attach: the start request, the configurationDone handshake, the start's answer,
# then a short wait for an initial stop.
(defn- start-session [dap s command args until cancel]
  (def start-seq (send-request s command args))
  (put s :sent-at (os/clock :monotonic))
  (if (s :needs-config)
    (do
      # Adapters answer the start request before or after the handshake; only its failure
      # ends the wait for `initialized` early.
      (pump dap s |(or (s :initialized) (settled? s)
                       (when-let [r (get (s :responses) start-seq)] (not (r :success))))
            until cancel)
      (when (and (s :initialized) (not (s :config-done)))
        (def failed-start (when-let [r (get (s :responses) start-seq)] (unless (r :success) r)))
        (try (do (request dap s "configurationDone" {} until cancel)
               (put s :config-done true)
               (when (= "configuring" (s :status)) (put s :status "running")))
          ([err] (if (and failed-start (not= err (failed-start :message)))
                   (errorf "DAP %s failed: %s\nDAP configurationDone also failed: %s" command
                           (or (failed-start :message) (string "DAP request " command " failed")) err)
                   (error err))))))
    (when (index-of (s :status) ["launching" "configuring"]) (put s :status "running")))
  (await-response dap s command start-seq until cancel)
  (def captured (pump dap s |(settled? s) (min until (+ (os/clock :monotonic) stop-capture-seconds)) cancel))
  (if (and (= "stopped" (s :status)) (not (s :dead)))
    (fetch-top-frame dap s until cancel)
    (when (and (not= captured :ready) (s :initialized) (= "launching" (s :status)))
      (put s :status (if (s :config-done) "running" "configuring")))))

(defn- open-session [dap adapter cwd program until cancel start]
  (ensure-launch-slot dap)
  (unless (= "stdio" (adapter :connectMode))
    (errorf "adapter '%s' connects over %s (connectMode %s), which is not supported here; only stdio adapters are."
            (adapter :name) (if (= "tcp" (adapter :connectMode)) "TCP" "a socket") (adapter :connectMode)))
  (def id (string "debug-" (++ (dap :next))))
  (def s @{:id id :adapter adapter :cwd cwd :program program :status "launching" :seq 0 :responses @{}
           :stop @{} :threads @[] :breakpoints @{} :function-breakpoints @[] :output @"" :output-bytes 0})
  (put s :process (native/process-open [(adapter :resolved) ;(adapter :args)] nil cwd))
  (put (dap :sessions) id s)
  (array/push (dap :order) id)
  (put dap :active id)
  (try
    (do
      (def caps (request dap s "initialize" (initialize-arguments adapter) until cancel))
      (put s :capabilities caps)
      (put s :needs-config (= true (caps :supportsConfigurationDoneRequest)))
      (start s)
      (summary s))
    ([err]
      (dispose dap s)
      (if (and (= "debugpy" (adapter :name)) (string? err) (string/has-prefix? "DAP connection closed" err))
        (error "adapter 'debugpy' is not available: install with 'pip install debugpy'")
        (error err)))))

(defn- source-breakpoints-except [dap path line]
  (def s (active-session dap))
  [s (filter |(not= line ($ :line)) (get-in s [:breakpoints path] @[]))])

(defn- sync-source-breakpoints [dap s path current until cancel]
  (def sorted (sorted-by |($ :line) current))
  (def response (request dap s "setBreakpoints"
                         {:source {:path path :name (last (string/split "/" path))}
                          :breakpoints (map |(if ($ :condition) {:line ($ :line) :condition ($ :condition)} {:line ($ :line)}) sorted)}
                         until cancel))
  (def answered (or (response :breakpoints) []))
  (def records (seq [[i b] :pairs sorted]
                 (def r (get answered i {}))
                 {:line (b :line) :condition (b :condition) :id (r :id) :verified (= true (r :verified)) :message (r :message)}))
  (put (s :breakpoints) path (unless (empty? records) records))
  records)

(defn- sync-function-breakpoints [dap s current until cancel]
  (def sorted (sorted-by |($ :name) current))
  (def response (request dap s "setFunctionBreakpoints"
                         {:breakpoints (map |(if ($ :condition) {:name ($ :name) :condition ($ :condition)} {:name ($ :name)}) sorted)}
                         until cancel))
  (def answered (or (response :breakpoints) []))
  (def records (seq [[i b] :pairs sorted]
                 (def r (get answered i {}))
                 {:name (b :name) :condition (b :condition) :id (r :id) :verified (= true (r :verified)) :message (r :message)}))
  (put s :function-breakpoints records)
  records)

(defn- step [dap command until cancel seconds]
  (def s (active-session dap))
  (def thread (thread-id dap s until cancel))
  (ensure-configuration-done dap s until cancel)
  (put s :stop @{})
  (put s :status "running")
  (request dap s command {:threadId thread} until cancel)
  (def outcome (pump dap s |(settled? s) until cancel))
  (when (and (= "stopped" (s :status)) (not (s :dead))) (fetch-top-frame dap s until cancel))
  {:snapshot (summary s)
   :state (case (s :status) "stopped" :stopped "terminated" :terminated :running)
   :timed-out (and (= outcome :timeout) (= "running" (s :status)))})

(defn- require-capability [dap capability description]
  (def s (active-session dap))
  (unless (= true (get-in s [:capabilities capability]))
    (errorf "Current adapter does not support %s" description))
  s)

(defn- terminate-session [dap s until cancel]
  (put s :status "terminated")
  (unless (s :dead)
    (def until (min until (+ (os/clock :monotonic) shutdown-seconds)))
    (when (get-in s [:capabilities :supportsTerminateRequest])
      (try (request dap s "terminate" nil until cancel) ([err] (when (= err "cancelled") (dispose dap s) (error err)))))
    (unless (s :dead)
      (try (request dap s "disconnect" {:terminateDebuggee true} until cancel) ([_] nil))))
  (dispose dap s))

(defn dap-close
  "Ends every debug session (terminate, disconnect, then the adapter's process group is killed)."
  [dap]
  (each id (array/slice (dap :order))
    (when-let [s (get-in dap [:sessions id])]
      (try (terminate-session dap s (+ (os/clock :monotonic) shutdown-seconds) nil) ([_] (dispose dap s))))))

(defn- program-kind [path]
  (case (os/stat path :mode) :directory :directory nil :missing :file))

(def- unavailable-messages
  {"debugpy" "adapter 'debugpy' is not available: python not found in PATH"
   "dlv" "adapter 'dlv' is not available: install with 'go install github.com/go-delve/delve/cmd/dlv@latest'"
   "rdbg" "adapter 'rdbg' is not available: install with 'gem install debug'"
   "js-debug-adapter" "adapter 'js-debug-adapter' is not available: download it from https://github.com/microsoft/vscode-js-debug"})
(def- canonical-commands {"debugpy" "python" "dlv" "dlv" "rdbg" "rdbg" "js-debug-adapter" "js-debug-adapter"})

(defn- installed [configs cwd]
  (def names (map |($ :name) (dap-available-adapters configs cwd)))
  (if (empty? names) "none" (string/join names ", ")))

(defn- adapter-unavailable [name command configs cwd]
  (if (not= command (get canonical-commands name name))
    (string "adapter '" name "' is not available: configured command '" command
            "' did not resolve. Check the DAP adapter config for this workspace.")
    (or (unavailable-messages name)
        (string "adapter '" name "' is not available. Installed adapters: " (installed configs cwd)))))

(defn- launch-overrides [adapter program kind]
  (if (= "dlv" (adapter :name))
    (cond (or (= kind :directory) (= ".go" (extension program))) {:mode "debug"}
          (= kind :file) {:mode "exec"}
          {})
    {}))

(defn- configs-for [dap cwd]
  ((dap-load-config cwd :home (dap :home) :agent-dir (dap :agent-dir)) :adapters))

(defn- run-action [dap root args until cancel seconds]
  (def action (args :action))
  (defn cwd-of [] (if (args :cwd) (lsp-normalize-path root (args :cwd)) root))
  (case action
    "launch"
    (do
      (unless (args :program) (error "program is required for launch"))
      (def cwd (cwd-of))
      (def program (lsp-normalize-path cwd (args :program)))
      (def kind (program-kind program))
      (def configs (configs-for dap cwd))
      (def selection (dap-select-launch-adapter program cwd (args :adapter) kind configs))
      (case (selection 0)
        :unavailable (error (adapter-unavailable (selection 1) (selection 2) configs cwd))
        :none (error (string "No debugger adapter available. Installed adapters: " (installed configs cwd))))
      (def adapter (selection 1))
      (when (and (= kind :directory) (not (adapter :acceptsDirectoryProgram)))
        (errorf "launch program resolves to a directory: %s/. Pass an executable file path or choose an adapter that supports package directories."
                (lsp-display-path cwd program)))
      (def launch-args (merge (adapter :launchDefaults) (launch-overrides adapter program kind)
                              {:program program :cwd cwd} (if (args :args) {:args (args :args)} {})))
      (string/join (dap-snapshot-lines
                     (open-session dap adapter cwd program until cancel
                                   (fn [s] (start-session dap s "launch" launch-args until cancel))))
                   "\n"))
    "attach"
    (do
      (when (and (nil? (args :pid)) (nil? (args :port)) (nil? (args :adapter))) (error "attach requires pid or port"))
      (def cwd (cwd-of))
      (def configs (configs-for dap cwd))
      (def adapter (dap-select-attach-adapter cwd (args :adapter) args configs))
      (unless adapter
        (if (args :adapter)
          (error (adapter-unavailable (args :adapter) (get-in configs [(args :adapter) :command] (args :adapter)) configs cwd))
          (error (string "No debugger adapter available. Installed adapters: " (installed configs cwd)))))
      (def attach-args (merge (adapter :attachDefaults) {:cwd cwd}
                              (if (args :pid) {:pid (args :pid) :processId (args :pid)} {})
                              (if (args :port) {:port (args :port)} {})
                              (if (args :host) {:host (args :host)} {})))
      (string/join (dap-snapshot-lines
                     (open-session dap adapter cwd nil until cancel
                                   (fn [s]
                                     (if (= true (get-in adapter [:attachDefaults "skipAttachRequest"]))
                                       (do (pump dap s |(or (s :initialized) (settled? s)) until cancel)
                                         (ensure-configuration-done dap s until cancel))
                                       (start-session dap s "attach" attach-args until cancel)))))
                   "\n"))
    "set_breakpoint"
    (if (args :function)
      (let [s (active-session dap)
            current [;(filter |(not= (args :function) ($ :name)) (s :function-breakpoints))
                     {:name (args :function) :condition (args :condition)}]]
        (dap-format-function-breakpoints (sync-function-breakpoints dap s current until cancel)))
      (do
        (when (or (nil? (args :file)) (nil? (args :line))) (error "set_breakpoint requires file+line or function"))
        (def path (lsp-normalize-path root (args :file)))
        (def [s current] (source-breakpoints-except dap path (args :line)))
        (dap-format-breakpoints path (sync-source-breakpoints dap s path [;current {:line (args :line) :condition (args :condition)}]
                                                              until cancel))))
    "remove_breakpoint"
    (if (args :function)
      (let [s (active-session dap)]
        (dap-format-function-breakpoints
          (sync-function-breakpoints dap s (filter |(not= (args :function) ($ :name)) (s :function-breakpoints)) until cancel)))
      (do
        (when (or (nil? (args :file)) (nil? (args :line))) (error "remove_breakpoint requires file+line or function"))
        (def path (lsp-normalize-path root (args :file)))
        (def [s current] (source-breakpoints-except dap path (args :line)))
        (dap-format-breakpoints path (sync-source-breakpoints dap s path current until cancel))))
    "continue" (dap-outcome-text (step dap "continue" until cancel seconds) seconds "Continue")
    "step_over" (dap-outcome-text (step dap "next" until cancel seconds) seconds "Step over")
    "step_in" (dap-outcome-text (step dap "stepIn" until cancel seconds) seconds "Step in")
    "step_out" (dap-outcome-text (step dap "stepOut" until cancel seconds) seconds "Step out")
    "pause"
    (let [s (active-session dap)]
      (unless (= "stopped" (s :status))
        (def thread (thread-id dap s until cancel))
        (try (request-with-config dap s "pause" {:threadId thread} until cancel)
          ([err] (if (and (string? err) (= "notStopped" (string/trim err)))
                   (error "The debug adapter refused to pause (notStopped): the target is still running.")
                   (error err))))
        (pump dap s |(settled? s) until cancel)
        (when (and (= "stopped" (s :status)) (not (s :dead))) (fetch-top-frame dap s until cancel)))
      (string/join [;(dap-snapshot-lines (summary s)) "Program paused."] "\n"))
    "evaluate"
    (let [s (active-session dap)]
      (unless (args :expression) (error "expression is required for evaluate"))
      (def frame (or (args :frame_id) (get-in s [:stop :frameId])))
      (dap-format-evaluation
        (request-with-config dap s "evaluate" (merge {:expression (args :expression) :context (or (args :context) "repl")}
                                                     (if frame {:frameId frame} {}))
                             until cancel)))
    "stack_trace"
    (let [s (active-session dap)
          thread (thread-id dap s until cancel)
          frames (or ((request-with-config dap s "stackTrace" (merge {:threadId thread} (if (args :levels) {:levels (args :levels)} {}))
                                           until cancel) :stackFrames) @[])]
      (apply-top-frame s (first frames))
      (dap-format-stack-frames frames))
    "threads"
    (let [s (active-session dap)
          threads (or ((request-with-config dap s "threads" nil until cancel) :threads) @[])]
      (put s :threads threads)
      (dap-format-threads threads))
    "scopes"
    (let [s (active-session dap)
          frame (or (args :frame_id) (get-in s [:stop :frameId]))]
      (unless frame (error "No active stack frame. Run stack_trace first or supply frame_id."))
      (dap-format-scopes (or ((request-with-config dap s "scopes" {:frameId frame} until cancel) :scopes) @[])))
    "variables"
    (let [s (active-session dap)
          ref (or (args :variable_ref) (args :scope_id))]
      (unless ref (error "variables requires variable_ref or scope_id"))
      (dap-format-variables (or ((request-with-config dap s "variables" {:variablesReference ref} until cancel) :variables) @[])))
    "modules"
    (let [s (require-capability dap :supportsModulesRequest "module introspection")]
      (dap-format-modules (or ((request-with-config dap s "modules" (merge (if (args :start_module) {:startModule (args :start_module)} {})
                                                                           (if (args :module_count) {:moduleCount (args :module_count)} {}))
                                                    until cancel) :modules) @[])))
    "loaded_sources"
    (let [s (require-capability dap :supportsLoadedSourcesRequest "loaded sources")]
      (dap-format-loaded-sources (or ((request-with-config dap s "loadedSources" nil until cancel) :sources) @[])))
    "custom_request"
    (let [s (active-session dap)]
      (unless (args :command) (error "command is required for custom_request"))
      (string (args :command) " response:\n"
              (lsp-pretty-json (request-with-config dap s (args :command) (args :arguments) until cancel))))
    "output"
    (let [s (active-session dap)]
      (if (empty? (s :output)) "(no output captured)" (string (s :output))))
    "terminate"
    (if-let [s (get-in dap [:sessions (dap :active)])]
      (let [snapshot (summary s)]
        (terminate-session dap s until cancel)
        (string/join [;(dap-snapshot-lines snapshot) "Debug session terminated."] "\n"))
      "No debug session to terminate.")
    "sessions" (dap-format-sessions (map |(summary (get-in dap [:sessions $])) (dap :order)))
    (errorf "Unsupported debug action: %s" action)))

(defn dap-operation
  "Runs one validated debug tool call for a session rooted at root within seconds: its text."
  [dap root args seconds &opt cancel]
  (def root (or (try (os/realpath root) ([_] nil)) root))
  (def budget (min (max dap-min-timeout (min dap-max-timeout (or (args :timeout) dap-default-timeout))) (max 1 (- seconds 1))))
  (def until (+ (os/clock :monotonic) budget))
  (taking-turns dap (fn [] (run-action dap root args until cancel budget))))

(defn dap-handlers
  "The hosted operation for eval cells (sessions with :shell access only): payloads and
  results travel as JSON; root is the session's, cancel the turn's."
  [dap root &opt cancel]
  {"dap" (fn [[payload] seconds] (json-encode {:text (dap-operation dap root (json-decode payload) seconds cancel)}))})

# ---------------------------------------------------------------------------
# The tool (the cell function and the model tool)

(def dap-params
  [[:action |(index-of $ dap-actions) true nil {:type "string" :enum dap-actions}]
   [:program :string false "debug target path; Delve accepts Go package directories"]
   [:args |(and (indexed? $) (all string? $)) false "program arguments" {:type "array" :items {:type "string"}}]
   [:adapter :string false "configured adapter id (gdb, lldb-dap, debugpy, dlv, rdbg, or dap.json entry)"]
   [:cwd :string false]
   [:file :string false "source file"]
   [:line :number false "source line"]
   [:function :string false "function name"]
   [:condition :string false "breakpoint condition"]
   [:expression :string false "expression to evaluate"]
   [:context :string false "evaluate context: watch | repl | hover | variables | clipboard"]
   [:frame_id :number false]
   [:scope_id :number false "scope variables reference"]
   [:variable_ref :number false "variable reference"]
   [:pid :number false "process id for attach"]
   [:port :number false "remote attach port"]
   [:host :string false "remote attach host"]
   [:levels :number false "max stack frames"]
   [:command :string false "custom dap request command"]
   [:arguments :object false "custom request arguments"]
   [:start_module :number false]
   [:module_count :number false]
   [:timeout :number false "per-request timeout seconds"]])

(def dap-description
  "Debugger access. Prefer over bash for program state, breakpoints, stepping, or thread inspection.
Only one active session at a time. `program` is a target path, not a shell command.
Directories need a directory-capable adapter (e.g. `dlv`).")

(defn omp-debug
  "OMP's debug tool: args checked against dap-params; request sends the payload to the
  host's DAP client (the hosted operation \"dap\") and returns its reply."
  [args request]
  (unless (index-of (args :action) dap-actions)
    (errorf "action must be one of: %s" (string/join dap-actions ", ")))
  ((request args) :text))

# A value as cell source reads it back: arrays and tables (a tuple would read as a call).
(defn- literal [v]
  (cond
    (indexed? v) (array ;(map literal v))
    (dictionary? v) (tabseq [[k x] :pairs v] k (literal x))
    v))

(defn debug-tool
  "The model's debug tool: runs (tool/debug ...) in the session through evaluate
  (fn [source timeout-seconds] text), like the lsp tool."
  [evaluate]
  {:name "debug" :description dap-description :params dap-params
   :run (fn [args]
          (evaluate (string "(tool/debug" (string/join (seq [[k v] :pairs args] (string/format " %j %j" k (literal v)))) ")")
                    (+ 15 (min dap-max-timeout (or (args :timeout) dap-default-timeout)))))})
