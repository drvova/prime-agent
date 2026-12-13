# The prime-agent commands (W11): the registry's help texts, routing and its
# suggestions, each command's argument rules and output, and the agent
# commands against a real daemon.

(use ./harness)
(import ../src/std/json :as json)
(import ../src/std/deadline :as deadline)
(import ../src/cli/registry :as registry)
(import ../src/cli/args :as args)
(import ../src/cli/launch :as launch)
(import ../src/attach :as attach)
(import ../src/cli/reuse_command :as reuse-command)
(import ../src/cli/commands :as commands)
(import ../src/cli/agents :as agents)
(import ../src/cli/services :as services)
(import ../src/cli/mcp_servers :as mcp-servers)
(import ../src/cli/model_list :as model-list)
(import ../src/cli/sign_in :as sign-in)
(import ../src/auth :as auth)
(import ../src/lease :as lease)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/runtime/daemon :as daemon)
(import ../src/telemetry/platform :as platform)
(import ../src/export_html :as export-html)
(import ../src/transcript :as transcript)
(import ../src/ai/oauth :as oauth)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-cli-cmd-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def bin (string (os/cwd) "/bin/prime-agent"))

(defn run-cli
  "Run bin/prime-agent with `args` and the agent dir `dir`: {:code :out :err}."
  [args dir &opt extra-env]
  (def p (os/spawn [(or (dyn *executable*) "janet") bin ;args] :pe
                   (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp} (or extra-env {})
                          {:out :pipe :err :pipe :in :pipe})))
  (:close (p :in))
  (def out (ev/read (p :out) :all))
  (def err (ev/read (p :err) :all))
  {:code (os/proc-wait p) :out (string out) :err (string err)})

# ------------------------------------------------------------------
# Help and routing

(def rust-help
  ```The Rust release's help texts: `prime-agent --help` and every command's,
  printed by pa-cli `command_registry.rs` itself (format_top_level_help,
  format_command_help over COMMAND_SPECS).```
  (json/decode (slurp "test/fixtures/rust_command_help.json")))

(def janet-worded
  ```The commands whose help is the port's own, because the Rust text names a
  fact of the Rust build: the store's file, the import's source and the
  update's mechanism.```
  [["export-jsonl"] ["import-sessions"] ["update"]])

(deftest every-command-help-is-the-rust-release-text
  (def paths (map |(tuple ;($ :path)) (rust-help :commands)))
  (is= (sort (map |(tuple ;($ :path)) registry/command-specs)) (sort paths))
  (each c (rust-help :commands)
    (def path (tuple ;(c :path)))
    (unless (index-of path janet-worded)
      (is= (c :help) (registry/command-help path))))
  (is= nil (registry/command-help ["bogus"])))

(defn- help-sections
  "A top-level help split into its text outside the options and the options' {heading [[flag summary] ...]}."
  [text]
  (def [before rest] (string/split "Options:\n" text 0 2))
  (def [options after] (string/split "\n\nCommands:\n" rest 0 2))
  {:outside (string before "Options:\n…\n\nCommands:\n" after)
   :groups (seq [block :in (string/split "\n\n" options)]
             (def lines (string/split "\n" block))
             [(first lines)
              (seq [l :in (slice lines 1)]
                (def m (peg/match ~(* "  " (capture (some (if-not "  " 1))) (some " ") (capture (any 1))) l))
                [(m 0) (m 1)])])})

(deftest top-level-help-is-the-rust-release-text-for-the-flags-it-takes
  (def rust (help-sections (rust-help :top)))
  (def ours (help-sections (registry/top-level-help)))
  # Outside the options, the kernel's language and import-sessions' summary differ.
  (is= (->> (rust :outside)
            (string/replace "Scheme kernel tool" "Janet kernel tool")
            (string/replace "Import the chats of the official Prime Agent (distribution builds)"
                            ((registry/command-spec ["import-sessions"]) :summary)))
       (ours :outside))
  (is= (map first (rust :groups)) (map first (ours :groups)))
  # Each group lists the Rust flags in the Rust words and order.
  (is= (rust :groups) (ours :groups)))

(deftest suggestions-use-the-rust-thresholds
  (is= "schedule" (registry/find-suggestion "schedul" ["schedule" "list"]))
  # Short tokens allow one edit only, so "tmp" is not "mcp".
  (is= nil (registry/find-suggestion "tmp" ["mcp"]))
  (is= nil (registry/find-suggestion "bogus" ["list"]))
  (is= @[true false true true] (map registry/help-request? [["schedule" "bogus"] ["bogus"] [] ["daemon"]])))

# ------------------------------------------------------------------
# Top-level arguments (pa-cli args.rs's tests)

(defn- last-error [args] (last ((args/parse args) :diagnostics)))

(deftest unknown-options-are-errors
  (is= "Unknown option: -x" (last-error ["-x"]))
  (is= "Unknown option: --bogus-flag" (last-error ["--bogus-flag" "value"])))

(deftest print-takes-the-next-word-as-a-message
  (def p (args/parse ["-p" "hello" "world"]))
  (is= [true @["hello" "world"]] [(p :print) (p :messages)]))

(deftest resume-takes-a-selector-bare-and-with-equals
  (is= "abc" ((args/parse ["-r" "abc"]) :resume))
  (is ((args/parse ["--resume" "--verbose"]) :resume-bare))
  (is= "abc" ((args/parse ["--resume=abc"]) :resume))
  (is ((args/parse ["--resume="]) :resume-bare))
  (is ((args/parse ["-r" "-x"]) :resume-bare)))

(deftest the-separator-ends-the-options
  (is= @["-x" "--mode"] ((args/parse ["--" "-x" "--mode"]) :messages)))

(deftest removed-flags-name-their-command
  (is= "--export was removed. Use \"prime-agent session export <file> [output]\"." (last-error ["--export" "foo"]))
  (is= "--list-models was removed. Use \"prime-agent model list [search]\"." (last-error ["--list-models"])))

(deftest a-goal-budget-needs-a-goal
  (is= "--goal-token-budget requires --goal" (last-error ["--goal-token-budget" "5"])))

(deftest positive-integers-are-checked-against-the-field
  (def u32-refusal "--autonomous-max-turns must be a positive integer between 1 and u32::MAX (4294967295)")
  (is= @[u32-refusal u32-refusal u32-refusal]
       (map last-error [["--autonomous-max-turns" "0"] ["--autonomous-max-turns" "abc"]
                        ["--autonomous-max-turns" "4294967296"]]))
  (is= 4294967296 ((args/parse ["--autonomous-timeout-ms" "4294967296"]) :autonomous-timeout-ms)))

(deftest autonomous-flags-make-the-run-configuration
  (is= nil (args/autonomous-config (args/parse ["-p" "x"])))
  (is= {:enabled true :maxTurns 4 :gates {:commands ["make test"] :maxRetries 2}}
       (args/autonomous-config (args/parse ["--autonomous-gate" "make test" "--autonomous-gate-retries" "2"
                                            "--autonomous-max-turns" "4"]))))

(deftest launch-checks-refuse-what-the-rust-release-refuses
  (def env {})
  (defn refusal [argv mode] (launch/check (args/parse argv) mode tmp env))
  (is= "--fork cannot be combined with --continue, --no-session" (refusal ["--fork" "a" "-c" "--no-session"] "print"))
  (is= "--resume without a session selector requires an interactive terminal" (refusal ["-r"] "print"))
  (is= "@file arguments are not supported in RPC, daemon, or ACP mode" (refusal ["@a.txt"] "rpc"))
  (is= "profile 'nope' does not exist; /profile new nope saves one" (refusal ["--profile" "nope"] "print"))
  (is= nil (refusal ["-p" "--thinking" "high" "hi"] "print")))

(deftest provider-and-model-name-one-model
  (def warnings @[])
  (defn selected [argv &named continuing]
    ((launch/model-selection (args/parse argv) :continuing continuing :warn |(array/push warnings $)) :model))
  # A model the provider does not list is built on its default, with the warning.
  (is= "anthropic/claude-x" (selected ["--provider" "anthropic" "--model" "claude-x"]))
  (is= @["Warning: Model \"claude-x\" not found for provider \"anthropic\". Using custom model id."] warnings)
  (is= "faux" (selected ["--model" "faux"]))
  (is= "anthropic/claude-x" (selected ["--provider" "Anthropic" "--model" "claude-x"]))
  (is= {:model "anthropic/claude-sonnet-5-5" :thinking "high"}
       (launch/model-selection (args/parse ["--model" "sonnet-5-5:high"])))
  # --models: the scope's first entry, unless the run continues a session.
  (is= {:model "faux/faux" :thinking "low" :scoped [{:model {:provider "faux" :id "faux"} :thinkingLevel "low"}]}
       (launch/model-selection (args/parse ["--models" "faux:low"])))
  (is= nil (selected ["--models" "faux" "-c"] :continuing true))
  # A pattern that matches nothing is warned of as Rust's eprintln does.
  (array/clear warnings)
  (is= nil (selected ["--models" "nothing-like-it"]))
  (is= @["Warning: No models match pattern \"nothing-like-it\""] warnings)
  (throws (launch/model-selection (args/parse ["--provider" "nowhere"]))
          "Unknown provider \"nowhere\". Use \"prime-agent model list\" to see available providers/models.")
  (is= {"anthropic" "k"} (launch/key-overrides (args/parse ["--provider" "anthropic" "--api-key" "k"]) nil)))

(deftest the-first-prompt-joins-stdin-files-and-the-first-message
  (is= ["stdin text\n\nfile text\n\nhello" "world"] (launch/prompts ["hello" "world"] "file text" "stdin text"))
  (is= [] (launch/prompts [] "" nil))
  (def f (string tmp "/notes.md"))
  (spit f "the content")
  (is= {:text (string "<file name=\"" f "\">\nthe content\n</file>\n") :images @[]} (launch/files ["notes.md"] tmp))
  (throws (launch/files ["missing.md"] tmp) "Error: File not found:"))

(deftest an-image-file-argument-attaches-as-base64
  # A 1x1 PNG: its header is enough for the sniff.
  (def png (string "\x89PNG\r\n\x1a\n" "\0\0\0\x0dIHDR" "\0\0\0\x01\0\0\0\x01" "\x08\x06\0\0\0"))
  (def f (string tmp "/dot.png"))
  (spit f png)
  (is= {:text (string "<file name=\"" f "\"></file>\n") :images @[{:data (attach/base64 png) :mime "image/png"}]}
       (launch/files ["dot.png"] tmp)))

(deftest a-session-is-found-by-path-id-or-prefix
  (def rows [{:id "session_aa11" :path "/x/a.jsonl"} {:id "session_aa22" :path "/x/b.jsonl"}])
  (is= "session_aa22" (launch/find-session rows "session_aa22" tmp))
  (is= "session_aa11" (launch/find-session rows "session_aa1" tmp))
  (throws (launch/find-session rows "session_aa" tmp) "is the start of several session ids")
  (throws (launch/find-session rows "nope" tmp) "No session found matching 'nope'"))

(deftest global-flags-rotate-behind-the-command
  (is= ["status" "--agent-dir" "d"] (commands/rotate-global-flags ["--agent-dir" "d" "status"]))
  (is= ["-p" "status"] (commands/rotate-global-flags ["-p" "status"]))
  (is= ["--version" "status"] (commands/rotate-global-flags ["--version" "status"]))
  (is= ["status" "--model" "status"] (commands/rotate-global-flags ["--model" "status" "status"]))
  (is= ["send" "a" "--agent-dir" "d" "--" "--x"] (commands/rotate-global-flags ["--agent-dir" "d" "send" "a" "--" "--x"]))
  (is= ["--" "status"] (commands/rotate-global-flags ["--" "status"])))

(deftest help-paths-skip-flag-values
  (is= @["status"] (commands/help-path ["help" "--model" "m" "status"] 1))
  (is= @[] (commands/help-path ["help" "--resume" "status"] 1))
  (is= nil (commands/help-path ["help" "--" "status"] 1))
  (is= nil (commands/help-path ["help" "--help"] 1)))

(deftest the-binary-routes-help-removed-commands-and-typos
  (def dir (string tmp "/route"))
  (def help (run-cli ["help" "schedule" "add"] dir))
  (is= 0 (help :code))
  (is= (string (registry/command-help ["schedule" "add"]) "\n") (help :out))
  (is= (help :out) ((run-cli ["schedule" "add" "--help"] dir) :out))
  (is= (string (registry/top-level-help) "\n") ((run-cli ["--help"] dir) :out))
  (is= (string registry/version "\n") ((run-cli ["--version"] dir) :out))
  (is= {:code 1 :out "" :err "Error: Unknown command: install x\nUse \"prime-agent package install\".\n"}
       (run-cli ["install" "x"] dir))
  (is= {:code 1 :out "" :err "Error: Unknown command: schedul\nDid you mean \"prime-agent help schedule\"?\n"}
       (run-cli ["help" "schedul"] dir))
  (is= {:code 1 :out "" :err "Error: Unknown schedule command: lis\nDid you mean \"prime-agent schedule list\"?\n"}
       (run-cli ["schedule" "lis"] dir))
  (is= {:code 1 :out "" :err "Error: Usage: prime-agent schedule cancel <job-id>\n"}
       (run-cli ["schedule" "cancel"] dir))
  (is= {:code 1 :out "" :err "Error: Usage: prime-agent stop <agent> [--json]\n"} (run-cli ["stop"] dir))
  (is= {:code 1 :out "" :err "Error: Unknown option for status: --bogus\nRun \"prime-agent help status\" for usage.\n"}
       (run-cli ["status" "--bogus"] dir))
  (is= {:code 1 :out "" :err (string "Error: Failed to connect to the Prime Agent daemon: no daemon is running for " dir "\n")}
       (run-cli ["list"] dir)))

# ------------------------------------------------------------------
# Agent command arguments and rendering

(deftest daemon-command-options-and-the-separator
  (is= {:json true :positionals @["-a"] :help false} (agents/parse-daemon-command "list" ["--json" "-a"]))
  (is= @["target" "--" "hi" "there"] ((agents/parse-daemon-command "send" ["target" "--" "hi" "there"]) :positionals))
  (is= @["-a"] ((agents/parse-daemon-command "list" ["--" "-a"]) :positionals))
  (is ((agents/parse-daemon-command "list" ["-h"]) :help)))

(deftest send-arguments-follow-the-rust-usage
  (is= {:target "target" :message "hello there" :from "me"}
       (agents/parse-send-args ["--from" "me" "target" "hello" "there"]))
  (is= {:target "target" :message "queued"} (agents/parse-send-args ["target" "--message" "queued"]))
  (is= {:target "target" :message "hello" :delivery "steer"} (agents/parse-send-args ["--steer" "target" "hello"]))
  (is= {:target "target" :message "hello" :delivery "follow_up"} (agents/parse-send-args ["target" "--follow-up" "hello"]))
  (throws (agents/parse-send-args ["target" "--message" "queued" "extra"]) "Usage: prime-agent send")
  (throws (agents/parse-send-args ["target" "--bogus"]) "Unknown option for send: --bogus")
  (throws (agents/parse-send-args ["--message" "text"]) "--message must appear after the target session"))

(deftest list-rows-render-as-the-rust-table
  (def row {:id "b72ad7009b11" :sessionId "b72ad7009b11" :sessionName "research" :lifecycle "resident"
            :activity "idle" :attachedClients 0 :messageCount 3 :modified "2026-09-16T18:30:26.272Z"
            :model {:id "z-ai/glm-5.3" :provider "prime-inference"}})
  (def lines (string/split "\n" (agents/format-list-table [row] 1789583426272)))
  (is= "name      id            status  age  model                         messages  clients" (lines 0))
  (is= "research  b72ad7009b11  idle    0s   prime-inference/z-ai/glm-5.3  3         0      " (lines 1))
  (def sorted (string/split "\n" (agents/format-list-table [(merge row {:lifecycle "archived"})
                                                            (merge row {:activity "working"}) row] 0)))
  (is= @["working" "idle" "archived"] (map |(get (filter |(not (empty? $)) (string/split " " $)) 2) (slice sorted 1)))
  (is= "5db0e6ff35ae" (agents/display-id "01a0ab7c-0239-74b8-97ba-5db0e6ff35ae"))
  (is= "short" (agents/display-id "short"))
  (is (agents/matches-id-suffix? "01a0ab7c-0239-74b8-97ba-5db0e6ff35ae" "5db0e6ff35ae"))
  (is (not (agents/matches-id-suffix? "worker-abc" "abc")))
  (is= @["0s" "1m" "1h" "1d" "1w" ""]
       (map |(agents/format-age $ 1789583426272)
            ["2026-09-16T18:30:26.272Z" "2026-09-16T18:29:26.272Z" "2026-09-16T17:30:26.272Z"
             "2026-09-15T18:30:26.272Z" "2026-09-09T18:30:26.272Z" nil])))

(deftest a-cron-job-line-matches-the-captured-golden
  (is= "0451e5a9-951c-457b-ae76-ea3142ea5d25 active next=9/16/2026, 6:36:59 PM last=- runs=0 schedule=\"every 5 minutes\" prompt=\"do the thing\""
       (agents/format-cron-job {:id "0451e5a9-951c-457b-ae76-ea3142ea5d25" :status "active"
                                :nextRunAt "2026-09-16T18:36:59.287Z" :runCount 0
                                :schedule {:expression "every 5 minutes"} :prompt "do   the thing"})))

(deftest the-daemon-table-and-uptime-buckets
  (is= @["" "59s" "1m" "1h" "1d" "1w"] (map services/format-uptime [nil 59 60 3700 90000 700000]))
  (is= (string "socket            pid  version  status   sessions  uptime\n"
               "/d/daemon.port *  42            current  2         1h    \n\n* default background service")
       (services/format-daemon-table [{:socketPath "/d/daemon.port" :pid 42 :status "current" :sessionCount 2
                                       :uptimeSeconds 3700 :isDefault true}])))

# ------------------------------------------------------------------
# mcp, telemetry, models, sign-in

(deftest mcp-add-arguments-and-urls
  (is= ["x" {"type" "http" "url" "https://e.com/mcp" "bearerTokenEnvVar" "MY_TOKEN"} false]
       (mcp-servers/parse-add-args ["x" "--url" "https://e.com/mcp" "--bearer-token-env-var" "MY_TOKEN"]))
  (is= ["s" {"type" "stdio" "command" "prog" "args" ["a"] "env" {"A" {"env" "B"}}} true]
       (mcp-servers/parse-add-args ["s" "--env" "A=B" "--force" "--" "prog" "a"]))
  (throws (mcp-servers/parse-add-args ["linear" "--url" "https://e.com"]) "reserved for a built-in integration")
  (throws (mcp-servers/parse-add-args ["x" "--url" "https://e.com" "--" "p"]) "Stdio MCP servers cannot use HTTP options.")
  (throws (mcp-servers/parse-add-args ["x" "--cwd" "/"]) "--cwd and --env require a stdio command after --.")
  (throws (mcp-servers/parse-add-args ["x" "--url" "https://e.com" "--oauth" "--bearer-token-env-var" "T"])
          "--oauth and --bearer-token-env-var cannot be combined.")
  (is= @[true true false false false true]
       (map mcp-servers/valid-server-name? ["a" "A-b_9" "" "-abc" (string/repeat "a" 65) (string/repeat "a" 64)]))
  (is= "https://example.com/mcp" (mcp-servers/validate-http-url "https://example.com/mcp"))
  (is= "http://path/" (mcp-servers/validate-http-url "http:///path"))
  (throws (mcp-servers/validate-http-url "notaurl") "Invalid MCP URL: notaurl")
  (throws (mcp-servers/validate-http-url "https:///") "Invalid MCP URL: https:///")
  (throws (mcp-servers/validate-http-url "ftp://example.com") "without embedded credentials")
  (throws (mcp-servers/validate-http-url "http://u:p@example.com") "without embedded credentials"))

(deftest mcp-servers-are-kept-in-the-global-settings
  (def dir (string tmp "/mcp"))
  (os/mkdir dir)
  (spit (string dir "/settings.json") (json/encode {:defaultModel "faux"}))
  (auth/set-credential (auth/auth-path dir) "mcp:docs" {"type" "mcp_static_token" "bearer" "t"})
  (is= "No user-configured MCP servers." (mcp-servers/run ["list"] dir))
  (is= "Added MCP server \"docs\"." (mcp-servers/run ["add" "docs" "--url" "https://Docs.Example.com"] dir))
  # Adding drops the name's stored credential; the other settings stay.
  (is= nil ((auth/load (auth/auth-path dir)) "mcp:docs"))
  (is= {"defaultModel" "faux" "mcpServers" {"docs" {"type" "http" "url" "https://docs.example.com/"}}}
       (json/decode (slurp (string dir "/settings.json")) :string))
  (throws (mcp-servers/run ["add" "docs" "--url" "https://e.com"] dir) "already exists. Use --force to replace it.")
  (is= "Replaced MCP server \"docs\"." (mcp-servers/run ["add" "docs" "--force" "--" "srv"] dir))
  (is= "docs: stdio" (mcp-servers/run ["get" "docs"] dir))
  (is= "docs: stdio" (mcp-servers/run ["list"] dir))
  (is= "Removed MCP server \"docs\"." (mcp-servers/run ["remove" "docs"] dir))
  (throws (mcp-servers/run ["get" "docs"] dir) "MCP server \"docs\" was not found.")
  (throws (mcp-servers/run ["list" "x"] dir) "Usage: mcp list")
  # A settings file that does not parse is reported, not read as no servers.
  (spit (string dir "/settings.json") "{\"mcpServers\": {")
  (throws (mcp-servers/run ["list"] dir) "parsing settings.json"))

(deftest telemetry-switch-precedence-and-the-saved-choice
  (def dir (string tmp "/telemetry"))
  (os/mkdir dir)
  # The harness's PI_OFFLINE would force telemetry off; these runs clear it.
  # A checkout's run is a development build: it sends nowhere.
  (is= {:code 0 :err "" :out (string "Telemetry is off (forced off by DO_NOT_TRACK).\n"
                                     "Endpoint: nowhere (development build)\n"
                                     "Installation id: not created yet\n")}
       (run-cli ["telemetry" "status"] dir {"PI_OFFLINE" "" "DO_NOT_TRACK" "1" "PRIME_AGENT_TELEMETRY" "1"}))
  (def off (run-cli ["telemetry" "off"] dir {"PI_OFFLINE" ""}))
  (is= 0 (off :code))
  (is (string/has-prefix? "Telemetry turned off. Nothing more is sent; unsent events are dropped.\nTelemetry is off (turned off in settings)." (off :out)))
  (is= false (get-in (json/decode (slurp (string dir "/settings.json"))) [:telemetry :enabled]))
  (def forced (run-cli ["telemetry" "on"] dir {"DO_NOT_TRACK" "1" "PI_OFFLINE" ""}))
  (is (string/has-prefix? "Saved telemetry on in settings, but it stays off (forced off by DO_NOT_TRACK)." (forced :out)))
  (is= {:code 1 :out "" :err "Error: Usage: prime-agent telemetry [status|on|off]\n"} (run-cli ["telemetry" "maybe"] dir)))

(deftest model-list-shows-the-reachable-models
  (is= @["100" "128K" "163.8K" "1.3M" "1M" "4K"] (map model-list/format-token-count [100 128000 163840 1310720 1000000 4000]))
  (def dir (string tmp "/models"))
  (os/mkdir dir)
  (def none (run-cli ["model" "list"] dir {"ANTHROPIC_API_KEY" ""}))
  (def r (run-cli ["model" "list" "sonnet 5-5"] dir {"ANTHROPIC_API_KEY" "k"}))
  (is= 0 (r :code))
  (is= (string "provider   model              context  max-out  thinking  images\n"
               "anthropic  claude-sonnet-5-5  200K     64K      yes       yes   \n")
       (r :out))
  (is= "No models matching \"zzz-none\"\n" ((run-cli ["model" "list" "zzz-none"] dir {"ANTHROPIC_API_KEY" "k"}) :out))
  (is= {:code 1 :out "" :err "Error: Unknown model command: lst\nDid you mean \"prime-agent model list\"?\n"}
       (run-cli ["model" "lst"] dir)))

(deftest logout-removes-a-stored-credential
  (def dir (string tmp "/auth"))
  (os/mkdir dir)
  (auth/set-credential (auth/auth-path dir) "openai" {"type" "api_key" "key" "sk"})
  (is= {:code 0 :out "Logged out of openai.\n" :err ""} (run-cli ["logout" "openai"] dir))
  (is= nil ((auth/load (auth/auth-path dir)) "openai"))
  (is= {:code 0 :out "openai is not signed in.\n" :err ""} (run-cli ["logout" "openai"] dir))
  (is= {:code 2 :out "" :err "Usage: prime-agent logout <provider>\n"} (run-cli ["logout"] dir))
  (is= {:code 2 :out "" :err "Usage: prime-agent login <provider> [--device]\n"} (run-cli ["login" "--device"] dir))
  (is= {:code 1 :out "" :err (string "Error: could not sign in to mistral: " dir "/models.json could not be read\n")}
       (run-cli ["login" "mistral"] dir {"PI_OFFLINE" ""}))
  # The descriptor sign-in is reported, counts and enums only.
  (def tracked (seq [line :in (string/split "\n" (slurp (string dir "/telemetry.jsonl")))
                     :when (not (empty? line))
                     :let [e (json/decode line)] :when (= "agent provider oauth login" (e :name))]
                 (e :properties)))
  (is= [1 @["cli" "none" "failed"]]
       [(length tracked) (map |(get-in tracked [0 $]) [:surface :flow :outcome])]))

(deftest an-interactive-sign-in-ends-at-the-end-of-its-input
  # The Copilot sign-in first prompts for an Enterprise domain; standard
  # input ending there cancels it rather than waiting for a line forever.
  # The command runs in-process with :interactive true (a pipe is no
  # terminal), its input closed at once.
  (def dir (string tmp "/eof-login"))
  (def code (string "(import ./src/cli/commands :as c) (os/exit ((c/handle [\"login\" \"github-copilot\"]"
                    " :env (os/environ) :interactive true) 1))"))
  (def p (os/spawn [(or (dyn *executable*) "janet") "-e" code] :pe
                   (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp} {:out :pipe :err :pipe :in :pipe})))
  (:close (p :in))
  (def ended (deadline/within 30 (fn [] [(string (ev/read (p :out) :all)) (string (ev/read (p :err) :all))
                                         (os/proc-wait p)])))
  (is= ["GitHub Enterprise URL/domain (blank for github.com)\n"
        "Error: could not sign in to github-copilot: Login cancelled\n" 1]
       ended))

(deftest packages-install-list-and-remove-from-user-settings
  (def dir (string tmp "/pkg"))
  (def pkg (string tmp "/a-package"))
  (os/mkdir dir)
  (os/mkdir pkg)
  (is= {:code 0 :out "No packages installed.\n" :err ""} (run-cli ["package" "list"] dir))
  (is= {:code 0 :out (string "Installed " pkg "\n") :err ""} (run-cli ["package" "install" pkg] dir))
  (is= {:code 0 :out (string "User packages:\n  " pkg "\n    " pkg "\n") :err ""} (run-cli ["package" "list"] dir))
  (is= {:code 0 :out "Updated packages\n" :err ""} (run-cli ["package" "update"] dir))
  (is= {:code 0 :out (string "Removed " pkg "\n") :err ""} (run-cli ["package" "remove" pkg] dir))
  (is= {:code 1 :out "" :err (string "No matching package found for " pkg "\n")} (run-cli ["package" "remove" pkg] dir))
  (is= {:code 1 :out "" :err "Error: Project packages are not activated from repository settings. Install without --local to use your user settings.\n"}
       (run-cli ["package" "install" pkg "--local"] dir))
  (is= {:code 1 :out "" :err "Error: Unknown package command: instal\nDid you mean \"prime-agent package install\"?\n"}
       (run-cli ["package" "instal" pkg] dir))
  (is= {:code 1 :out "" :err "Error: Use \"prime-agent update\" to update Prime Agent.\n"}
       (run-cli ["package" "update" "self"] dir)))

(deftest package-list-shows-the-projects-packages-after-the-users
  # A project's entries follow the user's, a filtered one marked; `remove
  # --local` takes one out of the project's settings.
  (def dir (string tmp "/pkg-project"))
  (def project (string tmp "/pkg-project-cwd"))
  (def pkg (string tmp "/b-package"))
  (each d [dir project pkg (string project "/.prime") (string project "/.prime/agent")] (os/mkdir d))
  (spit (string project "/.prime/agent/settings.json")
        (string `{"packages": ["./vendored", {"source": "` pkg `", "skills": []}]}`))
  (run-cli ["package" "install" pkg] dir)
  (defn sh-cli [args]
    (def p (os/spawn ["sh" "-c" `cd "$0" && exec "$@"` project (or (dyn *executable*) "janet") bin ;args] :pe
                     (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp} {:out :pipe :err :pipe :in :pipe})))
    (:close (p :in))
    (def out (ev/read (p :out) :all))
    (def err (ev/read (p :err) :all))
    {:code (os/proc-wait p) :out (string out) :err (string err)})
  (is= {:code 0 :out (string "User packages:\n  " pkg "\n    " pkg "\n\nProject packages:\n  ./vendored\n  " pkg " (filtered)\n    " pkg "\n") :err ""}
       (sh-cli ["package" "list"]))
  (is= {:code 0 :out "Removed ./vendored\n" :err ""} (sh-cli ["package" "remove" "./vendored" "--local"]))
  (is= @[pkg] (map |(get $ "source") ((json/decode (slurp (string project "/.prime/agent/settings.json")) :string) "packages"))))

# ------------------------------------------------------------------
# The store without a daemon, and the session flags

(deftest import-and-export-run-on-the-store-when-no-daemon-answers
  (def dir (string tmp "/store"))
  (os/mkdir dir)
  (os/mkdir (string dir "/sessions"))
  (def fixture (string (slurp "test/fixtures/rust-session.jsonl")))
  (spit (string dir "/sessions/rust.jsonl") fixture)
  (def env {"PATH" "/nonexistent"})
  # A daemon that holds the agent dir but does not answer (yet) keeps the
  # store its own: the command is refused instead of writing beside it.
  (def held (lease/acquire dir (string dir "/daemon") "daemon"))
  (def refused (run-cli ["import-sessions"] dir env))
  (lease/release held)
  (is= [1 ""] [(refused :code) (refused :out)])
  (is (string/has-prefix? "Error: the agent dir's daemon holds the store but does not answer" (refused :err)) (refused :err))
  (is= {:code 0 :out "Imported 1 session(s) (0 already there, 0 failed).\n" :err ""}
       (run-cli ["import-sessions"] dir env))
  (is= {:code 0 :out "Imported 0 session(s) (1 already there, 0 failed).\n" :err ""}
       (run-cli ["import-sessions"] dir env))
  (def out (string tmp "/store-out"))
  (is= {:code 0 :out (string "Exported 1 session file(s) to " out " (0 already there, 0 failed).\n") :err ""}
       (run-cli ["export-jsonl" "--all" "--out" out] dir))
  (is= fixture (string (slurp (string out "/sessions/rust.jsonl"))))
  (is= {:code 2 :out "" :err "Usage: prime-agent export-jsonl (--session <id> | --all) --out <dir>\n"}
       (run-cli ["export-jsonl" "--all" "--session" "x" "--out" out] dir))
  (is= {:code 2 :out "" :err "Usage: prime-agent import-sessions\n"} (run-cli ["import-sessions" "x"] dir)))

(deftest a-print-run-waits-for-the-continuation-its-running-sub-agents-held
  # goal_driver's owed continuation, headless: the turn ends while the child
  # runs, and the run goes on with the goal's continuation once it settles.
  (def dir (string tmp "/held"))
  (def script (string tmp "/held.json"))
  (spit script (json/encode [{:code `(rlm-spawn "work" :background true)`} {:text "Waiting on the child."}
                             {:code `(goal :complete true)`} {:text "Shipped."}]))
  (is= {:code 0 :out "Shipped.\n" :err ""}
       (run-cli ["-p" "--model" "faux" "--cwd" tmp "--script" script "--goal" "ship it" "go"] dir
                {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode [{:delayMs 1000 :text "child done"}])})))

(deftest continue-reopens-the-newest-session-of-the-directory
  (def dir (string tmp "/continue"))
  (def work (string tmp "/continue-work"))
  (os/mkdir work)
  (def s1 (string tmp "/continue-1.json"))
  (def s2 (string tmp "/continue-2.json"))
  (spit s1 (json/encode [{:text "first answer"}]))
  (spit s2 (json/encode [{:text "second answer"}]))
  (is= {:code 0 :out "first answer\n" :err ""}
       (run-cli ["-p" "--model" "faux" "--cwd" work "--script" s1 "hello"] dir))
  (is= {:code 0 :out "second answer\n" :err ""}
       (run-cli ["-c" "-p" "--model" "faux" "--cwd" work "--script" s2 "again"] dir))
  # Both turns went to one transcript.
  (def out (string tmp "/continue-out"))
  (is= 0 ((run-cli ["export-jsonl" "--all" "--out" out] dir) :code))
  (def files (os/dir (string out "/sessions")))
  (is= 1 (length files))
  (def text (string (slurp (string out "/sessions/" (first files)))))
  (is= [true true] [(truthy? (string/find "hello" text)) (truthy? (string/find "again" text))])
  # A selector that names no session is the run's one-line error.
  (is= {:code 1 :out "" :err "Error: No session found matching 'nosuch'\n"}
       (run-cli ["-p" "--resume" "nosuch" "--model" "faux" "--cwd" work "hi"] dir))
  (is= {:code 1 :out "" :err "Error: attach cannot be combined with --resume, --continue, or --fork.\n"}
       (run-cli ["attach" "x" "--continue"] dir))
  (is= {:code 1 :out "" :err "Error: Usage: prime-agent attach <agent>\n"} (run-cli ["attach"] dir)))


(deftest a-new-session-keeps-its-launch-options
  (def dir (string tmp "/launch"))
  (os/mkdir dir)
  (def st (log/open (string dir "/agent.wal")))
  (def opts (launch/launch-options (args/parse ["--system-prompt" "You are the launch test." "--append-system-prompt" "Tail one."
                                                "--thinking" "high" "--goal" "ship it" "--autonomous-max-turns" "2"])
                                   tmp {}))
  (def s (session/open st "l1" {:dir dir :create true :cwd tmp :model "faux" :launch opts}))
  (is= [true true :high "ship it" 2]
       [(string/has-prefix? "You are the launch test." (s :system)) (truthy? (string/find "Tail one." (s :system)))
        (s :thinking-level) (get-in s [:goal :objective]) (get-in s [:autonomous :limits :maxTurns])])
  (session/close s)
  # A later open builds the prompt the same way; the level and goal were the first open's.
  (def s2 (session/open st "l1" {:dir dir}))
  (is= [true nil] [(string/has-prefix? "You are the launch test." (s2 :system)) (s2 :thinking-level)])
  (session/close s2)
  (log/close st))

(deftest print-runs-take-stdin-files-json-and-no-session
  (def dir (string tmp "/print"))
  (def script (string tmp "/print-script.json"))
  (spit script (json/encode [{:text "one"} {:text "two"}]))
  (spit (string tmp "/attached.txt") "attached text")
  (defn run-with-stdin [argv input]
    (def p (os/spawn [(or (dyn *executable*) "janet") bin ;argv] :pe
                     (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp} {:out :pipe :err :pipe :in :pipe})))
    (ev/write (p :in) input)
    (:close (p :in))
    (def out (ev/read (p :out) :all))
    (def err (ev/read (p :err) :all))
    {:code (os/proc-wait p) :out (string out) :err (string err)})
  # Each message is a turn of its own; the last answer is printed.
  (is= {:code 0 :out "two\n" :err ""}
       (run-with-stdin ["--model" "faux" "--script" script "--cwd" tmp "@attached.txt" "first" "second"] "piped text"))
  (def out (string tmp "/print-out"))
  (run-cli ["export-jsonl" "--all" "--out" out] dir)
  (def rows (map json/decode (filter |(not (empty? $)) (string/split "\n" (slurp (string out "/sessions/" (first (os/dir (string out "/sessions")))))))))
  (def users (map |(let [c (get-in $ [:message :content])] (if (string? c) c (get-in c [0 :text]))) (filter |(= "user" (get-in $ [:message :role])) rows)))
  (is= @[(string "piped text\n\n<file name=\"" tmp "/attached.txt\">\nattached text\n</file>\n\n\nfirst") "second"] users)
  # A socket as stdin (a harness's; /dev/stdin cannot reopen it) is read as
  # a pipe is.
  (def server (net/listen "127.0.0.1" "0"))
  (def client (net/connect "127.0.0.1" ((net/localname server) 1)))
  (def conn (net/accept server))
  (ev/write client "socket text")
  (net/shutdown client :w)
  (def p (os/spawn [(or (dyn *executable*) "janet") bin "--no-session" "--model" "faux" "--script" script "-p"] :pe
                   (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp} {:out :pipe :err :pipe :in conn})))
  (is= {:code 0 :out "one\n" :err ""}
       {:out (string (ev/read (p :out) :all)) :err (string (ev/read (p :err) :all)) :code (os/proc-wait p)})
  (each s [conn client server] (:close s))
  # A run with --no-session leaves no session behind, and no checkpoint of
  # its workspace (the test's working directory).
  (def fresh (string tmp "/print-fresh"))
  (is= {:code 0 :out "one\n" :err ""} (run-cli ["-p" "--no-session" "--model" "faux" "--script" script "hi"] fresh))
  (is= nil (os/stat (string fresh "/checkpoints")))
  (is= {:code 0 :out "one\n" :err ""} (run-cli ["-p" "--no-session" "--model" "faux" "--script" script "hi"] dir))
  (is= 1 (length (os/dir (string out "/sessions"))))
  (is (string/has-prefix? "Exported 1 " ((run-cli ["export-jsonl" "--all" "--out" (string tmp "/print-out2")] dir) :out)))
  # json: the session header, then the run's TS session events.
  (def lines (map json/decode (string/split "\n" (string/trim ((run-cli ["--mode" "json" "--model" "faux" "--script" script "hi"] dir) :out)))))
  (is= ["session" "agent_start" "agent_end"] [((first lines) :type) ((lines 1) :type) ((last lines) :type)]))

(deftest an-acp-run-with-no-session-keeps-nothing
  # An editor's session under --no-session (runtime_daemon_e2e acp_calls.rs's
  # ephemeral session): created and prompted, then nothing of it is kept,
  # neither in the agent dir's store nor in the scratch store under TMPDIR.
  # A saved session still loads (acp sessions.rs: a load is resident).
  (def dir (string tmp "/acp-no-session"))
  (def scratch-parent (string tmp "/acp-tmpdir"))
  (os/mkdir scratch-parent)
  (def script (string tmp "/acp-saved.json"))
  (spit script (json/encode [{:text "saved"}]))
  (is= 0 ((run-cli ["-p" "--model" "faux" "--script" script "--session" "acp-saved" "hi"] dir) :code))
  (def p (os/spawn [(or (dyn *executable*) "janet") bin "--mode" "acp" "--no-session"] :pe
                   (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp "TMPDIR" scratch-parent} {:out :pipe :in :pipe})))
  (def buf @"")
  (defn answer [id]
    (def r (deadline/within 60 (fn []
                                 (var found nil)
                                 (while (not found)
                                   (if-let [at (string/find "\n" buf)]
                                     (let [msg (json/decode (string (buffer/slice buf 0 at)))
                                           rest (buffer/slice buf (inc at))]
                                       (buffer/clear buf)
                                       (buffer/push buf rest)
                                       (when (= id (msg :id)) (set found msg)))
                                     (assert (ev/read (p :out) 4096 buf) "the acp mode ended")))
                                 found)))
    (when (= r :timed-out) (errorf "no acp answer %d within 60 s" id))
    r)
  (defn send [msg] (ev/write (p :in) (string (json/encode (merge {:jsonrpc "2.0"} msg)) "\n")))
  (send {:id 1 :method "initialize" :params {:protocolVersion 1}})
  (answer 1)
  (send {:id 2 :method "session/new" :params {:cwd tmp :mcpServers []}})
  (def sid (get-in (answer 2) [:result :sessionId]))
  (send {:id 3 :method "session/prompt" :params {:sessionId sid :prompt [{:type "text" :text "hello"}]}})
  (answer 3)
  (send {:id 4 :method "session/load" :params {:sessionId "acp-saved" :cwd tmp :mcpServers []}})
  (def loaded (answer 4))
  (:close (p :in))
  (def code (os/proc-wait p))
  (def st (log/open (string dir "/agent.wal")))
  (def ids (defer (log/close st) (map |($ :id) (session/list-sessions st))))
  (is= [0 {:jsonrpc "2.0" :id 4 :result :null} @["acp-saved"] @[]]
       [code loaded ids (os/dir scratch-parent)]))

(deftest reuse-lists-and-prunes-skills-and-harness-entries
  (is= {:command :list :cwd "/p" :json true} (reuse-command/parse ["list" "--json" "--cwd" "/p"]))
  (is= {:command :prune :keys @["skill/a" "harness/memory/b"] :cwd nil :json false}
       (reuse-command/parse ["prune" "skill/a" "harness/memory/b"]))
  (is= {:error "Usage: prime-agent reuse prune <key>... [--cwd <dir>] [--json]"} (reuse-command/parse ["prune"]))
  (is= {:error "Unknown reuse command: lst (did you mean \"list\"?)"} (reuse-command/parse ["lst"]))
  (def dir (string tmp "/reuse"))
  (os/mkdir dir)
  (os/mkdir (string dir "/skills"))
  (os/mkdir (string dir "/skills/old-deploy"))
  (spit (string dir "/skills/old-deploy/SKILL.md") "---\nname: old-deploy\ndescription: Deploys the old way.\n---\nSteps.\n")
  # A link in the skill's directory is removed with it; what it points at is not.
  (os/mkdir (string dir "/elsewhere"))
  (spit (string dir "/elsewhere/kept.txt") "kept")
  (os/symlink (string dir "/elsewhere") (string dir "/skills/old-deploy/data"))
  (def st (log/open (string dir "/agent.wal")))
  (log/put-key st "harness/memory/stale_port" {:kind "memory" :name "stale_port" :text "port 8080" :at 0})
  (log/close st)
  (def listed (json/decode ((run-cli ["reuse" "list" "--json" "--cwd" tmp] dir) :out)))
  (is= @[["skill/old-deploy" "skill" "new" true] ["harness/memory/stale_port" "harness" "new" true]]
       (map |[($ :key) ($ :store) ($ :standing) ($ :removable)] listed))
  (def table ((run-cli ["reuse" "list" "--cwd" tmp] dir) :out))
  (is (string/has-prefix? "Counts leave out the session that created each entry.\nstanding   used/off   uses   own tokens  last used                 key\nnew             0/0      0     0" table) table)
  (is= {:code 1 :out "" :err "Error: \"harness/memo/gone\" is not a reuse key (skill/<name> or harness/<kind>/<id>)\n"}
       (run-cli ["reuse" "prune" "skill/old-deploy" "harness/memo/gone"] dir))
  (is (os/stat (string dir "/skills/old-deploy")) "nothing is removed when a key is refused")
  (is= {:code 0 :out (string "Removed skill/old-deploy (" dir "/skills/old-deploy)\nRemoved harness/memory/stale_port (" dir "/agent.wal)\n") :err ""}
       (run-cli ["reuse" "prune" "skill/old-deploy" "harness/memory/stale_port" "--cwd" tmp] dir))
  (is= [nil "kept"] [(os/lstat (string dir "/skills/old-deploy")) (string (slurp (string dir "/elsewhere/kept.txt")))])
  (is= {:code 0 :out "No installed skills or global harness entries.\n" :err ""} (run-cli ["reuse" "list" "--cwd" tmp] dir)))

# ------------------------------------------------------------------
# Against a daemon

(defn wait-for [pred what]
  (def deadline (+ (os/clock :monotonic) 30))
  (var v (pred))
  (while (and (not v) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.05)
    (set v (pred)))
  (or v (errorf "timed out waiting for %s" what)))

(deftest the-agent-commands-drive-a-running-daemon
  (def dir (string tmp "/daemon"))
  (os/mkdir dir)
  # An orphan port file is all doctor --fix removes.
  (spit (string dir "/daemon.port") "1")
  (is= {:code 0 :out (string "reaped " dir "/daemon.port: removed stale socket file\n") :err ""}
       (run-cli ["doctor" "--fix"] dir))
  (is= {:code 0 :out "No background services found.\n" :err ""} (run-cli ["status"] dir))
  (def d (os/spawn [(or (dyn *executable*) "janet") bin "--mode" "daemon" "--agent-dir" dir] :p
                   {:out :pipe :err :pipe}))
  # However the test ends, the daemon is stopped and waited for.
  (defer (do (run-cli ["shutdown" "--force"] dir) (os/proc-wait d))
    (def c (wait-for |(when (os/stat (string dir "/daemon.port")) (try (daemon/connect dir) ([_] nil))) "the daemon"))
    (def id ((c :call) "session.create" {:cwd tmp :model "faux" :script [{:text "first"} {:text "second"}]}))
    (def sid (id :id))
    (def listed (run-cli ["list"] dir))
    (is= 0 (listed :code))
    (is (string/find (string/slice sid (- (length sid) 12)) (listed :out)) (listed :out))
    (is= {:code 0 :out (string "Renamed " sid " to worker\n") :err ""} (run-cli ["rename" (string/slice sid -7) "worker"] dir))
    ((c :call) "session.attach" {:id sid})
    (def rows ((json/decode ((run-cli ["list" "--json"] dir) :out)) :sessions))
    (is= ["worker" true "resident" 1]
         [((first rows) :sessionName) ((first rows) :open) ((first rows) :lifecycle) ((first rows) :attachedClients)])
    ((c :call) "session.detach" {:id sid})
    (is= {:code 0 :out "Sent to worker\n" :err ""} (run-cli ["send" "worker" "hello" "there"] dir))
    (wait-for |(= 1 (length (filter |(= ($ :role) "assistant") ((c :call) "session.messages" {:id sid})))) "the sent turn")
    (is= "hello there" ((first ((c :call) "session.messages" {:id sid})) :text))
    (def added (run-cli ["schedule" "add" "worker" "every 5 minutes" "--" "check" "work"] dir))
    (is (string/has-prefix? "Scheduled " (added :out)) (added :err))
    (def job-id ((string/split " " (string/trim (added :out))) 1))
    (def jobs (run-cli ["schedule" "list"] dir))
    (is (string/has-prefix? (string job-id " active next=") (jobs :out)))
    (is (string/find "schedule=\"every 5 minutes\" prompt=\"check work\"" (jobs :out)))
    (is= {:code 0 :out (string "Cancelled " job-id "\n") :err ""} (run-cli ["schedule" "cancel" job-id] dir))
    (is= {:code 0 :out "No scheduled prompts.\n" :err ""} (run-cli ["schedule" "list"] dir))
    # The reply's row is saved while its turn still ends: wait for the session to settle.
    (var ops nil)
    # The usage column is padded to the reply's usage, so the header row ends in spaces.
    (wait-for |(let [lines (string/split "\n" ((set ops (run-cli ["sessions"] dir)) :out))]
                 (and (string/has-prefix? "name    status  activity  last heard  error  usage" (lines 0))
                      (string/has-prefix? "worker  idle" (get lines 1 ""))))
              "the session idle in the sessions table")
    (def status (run-cli ["status"] dir))
    # The row's columns after the socket, its star and the pid: the version
    # (padded to the column), the status and the session count.
    (is= [platform/version "current" "1"]
         (slice (filter |(not (empty? $)) (string/split " " ((string/split "\n" (status :out)) 1))) 3 6))
    (def out (string tmp "/exported"))
    (is= {:code 0 :out (string "Exported 1 session file(s) to " out " (0 already there, 0 failed).\n") :err ""}
         (run-cli ["export-jsonl" "--session" sid "--out" out] dir))
    (is (string/find "\"type\":\"session_info\"" (slurp (string out "/" sid ".jsonl"))))
    (is= {:code 0 :out "ok\n" :err ""} (run-cli ["stop" "worker"] dir))
    (is= {:code 0 :out "No active agents.\n" :err ""} (run-cli ["list"] dir))
    # A saved session is woken for a message.
    (is= {:code 0 :out "Sent to worker\n" :err ""} (run-cli ["send" "worker" "again"] dir))
    ((c :close))
    (is= {:code 1 :out ""
          :err "Error: Shutdown requires confirmation in an interactive terminal. Use \"prime-agent shutdown --force\".\n"}
         (run-cli ["shutdown"] dir))
    (def stopped (run-cli ["shutdown" "--force"] dir))
    (is= 0 (stopped :code))
    (is (string/has-prefix? (string "stopped " dir "/daemon.port: stopped the runtime daemon (pid ") (stopped :out)) (stopped :out))
    (is= {:code 0 :out "No background services found.\n" :err ""} (run-cli ["status"] dir))))

(deftest shutdown-force-kills-a-daemon-that-does-not-answer
  # A process holding the daemon's lease beside a port nothing answers on.
  (def dir (string tmp "/unreachable"))
  (os/mkdir dir)
  (def ready (string dir "/ready"))
  (def holder (os/spawn [(or (dyn *executable*) "janet") "-e"
                         (string/format "(import ./src/lease :as lease) (lease/acquire %j %j \"daemon\") (spit %j \"1\") (spit %j \"\") (ev/sleep 600)"
                                        dir (string dir "/daemon") (string dir "/daemon.port") ready)]
                    :p {:out :pipe :err :pipe}))
  (defer (os/proc-close holder)
    (wait-for |(os/stat ready) "the lease holder")
    (def pid (holder :pid))
    # An endpoint with no files of its own is no trace of the dir's daemon: it is left running.
    (is= {:code 0 :out "No background services found.\n" :err ""}
         (run-cli ["shutdown" "--force" "--daemon-socket" (string dir "/elsewhere")] dir))
    (is= {:code 0 :out (string "stopped " dir "/daemon.port: killed unreachable background service (pid " pid ")\n") :err ""}
         (run-cli ["shutdown" "--force"] dir))
    (os/proc-wait holder)
    (is= {:code 0 :out "No background services found.\n" :err ""} (run-cli ["status"] dir))))


(deftest session-export-writes-the-html-viewer-of-a-session-file
  (def dir (string tmp "/export"))
  (os/mkdir dir)
  (def input (string dir "/fixture-session.jsonl"))
  (spit input (string `{"type":"session","id":"sess-1","version":3,"timestamp":"2026-01-01T00:00:00.000Z","cwd":"/tmp"}` "\n"
                      `{"type":"message","id":"e1","parentId":null,"timestamp":"2026-01-01T00:00:01.000Z","message":{"role":"user","content":"hello"}}` "\n"
                      `{"type":"message","id":"e2","parentId":"e1","timestamp":"2026-01-01T00:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"hi there"}]}}` "\n"))
  (def out (string dir "/out.html"))
  (is= {:code 0 :out (string "Exported to: " out "\n") :err ""} (run-cli ["session" "export" input out] dir))
  (def page (string (slurp out)))
  (is (string/find "<title>Session Export</title>" page))
  (is (string/find "--accent: #7c6faf;" page))
  (def marker `session-data" type="application/json">`)
  (def blob (string/trim (first (string/split "<" (string/slice page (+ (string/find marker page) (length marker)))))))
  (is= {"header" {"type" "session" "id" "sess-1" "version" 3 "timestamp" "2026-01-01T00:00:00.000Z" "cwd" "/tmp"}
        "entries" [{"type" "message" "id" "e1" "parentId" :null "timestamp" "2026-01-01T00:00:01.000Z"
                    "message" {"role" "user" "content" "hello"}}
                   {"type" "message" "id" "e2" "parentId" "e1" "timestamp" "2026-01-01T00:00:02.000Z"
                    "message" {"role" "assistant" "content" [{"type" "text" "text" "hi there"}]}}]
        "leafId" "e2"}
       (json/decode (oauth/base64url-decode (string/replace-all "/" "_" (string/replace-all "+" "-" (string/trimr blob "=")))) :string))
  # Without an output the file is named after the session file, in the working directory.
  (is= "prime-agent-session-fixture-session.html"
       (export-html/export (transcript/split-lines (slurp input)) input nil dir dir {}))
  (is (os/stat (string dir "/prime-agent-session-fixture-session.html")))
  (is= {:code 1 :out "" :err "Error: File not found: nope.jsonl\n"} (run-cli ["session" "export" "nope.jsonl"] dir)))

(deftest export-themes-resolve-like-the-rust-exporter
  (def prime (export-html/resolve-theme "prime" "/nonexistent-agent-dir" {}))
  (is= ["#050506" "#0d0d10" "#151518"] [(prime :body-bg) (prime :container-bg) (prime :info-bg)])
  (is (string/find "--accent: #7c6faf;" (prime :vars)))
  (is (string/find "--error: #cc6666;" ((export-html/resolve-theme "dark" "/nonexistent-agent-dir" {}) :vars)))
  (def dir (string tmp "/themes-agent"))
  (os/mkdir dir)
  (os/mkdir (string dir "/themes"))
  (spit (string dir "/themes/custom.json")
        `{"name": "custom", "vars": {"base": "#101010"}, "colors": {"accent": "base", "text": "", "deep": 196}, "export": {"pageBg": "base"}}`)
  (is= {:vars (string/join ["--accent: #101010;" "--deep: #ff0000;" "--refinementHeader: #9575cd;" "--refinementSummary: #b7a1d6;"
                            "--text: #e5e5e7;" "--exportPageBg: #101010;" "--exportCardBg: rgb(44, 45, 55);"
                            "--exportInfoBg: rgb(72, 68, 65);"] "\n      ")
        :body-bg "#101010" :container-bg "rgb(44, 45, 55)" :info-bg "rgb(72, 68, 65)"}
       (export-html/resolve-theme "custom" dir {}))
  (is= "light" (export-html/default-theme-name {"COLORFGBG" "0;15"}))
  (is= [false "Theme not found: missing"] (protect (export-html/resolve-theme "missing" dir {}))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
