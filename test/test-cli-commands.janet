# The prime-agent commands (W11): the registry's help texts, routing and its
# suggestions, each command's argument rules and output, and the agent
# commands against a real daemon.

(use ./harness)
(import ../src/std/json :as json)
(import ../src/std/deadline :as deadline)
(import ../src/cli/registry :as registry)
(import ../src/cli/commands :as commands)
(import ../src/cli/agents :as agents)
(import ../src/cli/services :as services)
(import ../src/cli/mcp_servers :as mcp-servers)
(import ../src/cli/telemetry_switch :as telemetry-switch)
(import ../src/cli/model_list :as model-list)
(import ../src/cli/sign_in :as sign-in)
(import ../src/settings :as settings)
(import ../src/auth :as auth)
(import ../src/lease :as lease)
(import ../src/runtime/daemon :as daemon)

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

(deftest command-help-matches-the-rust-layout
  (is= (string "Usage:\n  prime-agent schedule add <agent> <schedule> -- <message>\n\nSchedule a prompt.\n\n"
               "The schedule may be a cron expression or a supported one-time schedule.\n\n"
               "Examples:\n  prime-agent schedule add worker \"0 9 * * 1-5\" -- \"Check open work\"")
       (registry/command-help ["schedule" "add"]))
  (is= (string "Usage:\n  prime-agent mcp <add|list|get|remove>\n\nManage user MCP servers.\n\nCommands:\n"
               "  add     Add an HTTP or stdio MCP server\n  list    List user MCP servers\n"
               "  get     Show a user MCP server\n  remove  Remove a user MCP server")
       (registry/command-help ["mcp"]))
  (is= nil (registry/command-help ["bogus"])))

(deftest top-level-help-lists-every-command-and-option-group
  (def help (registry/top-level-help))
  (each name (registry/public-command-names) (is (string/find (string "\n  " name " ") help) name))
  (each heading ["Run options:" "Model options:" "Session options:" "Prompt options:" "Help:"]
    (is (string/find heading help) heading))
  (is (string/find "  stop             Stop an agent\n" help))
  (is (string/has-suffix? "Run \"prime-agent help <command>\" for command details." help))
  (is (not (string/find " pi" help))))

(deftest suggestions-use-the-rust-thresholds
  (is= "schedule" (registry/find-suggestion "schedul" ["schedule" "list"]))
  # Short tokens allow one edit only, so "tmp" is not "mcp".
  (is= nil (registry/find-suggestion "tmp" ["mcp"]))
  (is= nil (registry/find-suggestion "bogus" ["list"]))
  (is= @[true false true true] (map registry/help-request? [["schedule" "bogus"] ["bogus"] [] ["daemon"]])))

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
  (def m (settings/open dir :cwd tmp))
  (is= {:enabled true :by :default :reason "on by default"} (telemetry-switch/switch {} m))
  (is= {:enabled false :by :env :reason "forced off by DO_NOT_TRACK"}
       (telemetry-switch/switch {"DO_NOT_TRACK" "1" "PRIME_AGENT_TELEMETRY" "1"} m))
  (is= {:enabled true :by :env :reason "forced on by PRIME_AGENT_TELEMETRY=1"}
       (telemetry-switch/switch {"PRIME_AGENT_TELEMETRY" "yes"} m))
  # The harness's PI_OFFLINE would force telemetry off; these runs clear it.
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
  (def other (run-cli ["login" "mistral"] dir))
  (is= 1 (other :code))
  (is (string/has-prefix? "Error: could not sign in to mistral: mistral has no sign-in in this build" (other :err))))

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
  (is= {:code 1 :out "" :err "Error: attach cannot be combined with --resume, --continue, or --fork.\n"}
       (run-cli ["attach" "x" "--continue"] dir))
  (is= {:code 1 :out "" :err "Error: Usage: prime-agent attach <agent>\n"} (run-cli ["attach"] dir)))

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
    (def rows ((json/decode ((run-cli ["list" "--json"] dir) :out)) :sessions))
    (is= ["worker" true "resident"] [((first rows) :sessionName) ((first rows) :open) ((first rows) :lifecycle)])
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
    (def ops (run-cli ["sessions"] dir))
    (is (string/has-prefix? "name    status  activity  last heard  error  usage\nworker  idle" (ops :out)) (ops :out))
    (def status (run-cli ["status"] dir))
    (is (string/find "  current  1  " (status :out)) (status :out))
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

(report)
