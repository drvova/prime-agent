# Rust's settings file (agent/settings.janet, settings.odin): the fixtures under
# tests/fixtures/settings/<case>/{agent,project} are Rust-shaped settings documents (the
# keys and shapes of pa-core settings/types.rs, as Rust writes them), each read by a child
# host whose PRIME_AGENT_CODING_AGENT_DIR is <case>/agent (the global scope, read natively
# at startup) for the project <case>/project (<cwd>/.prime/agent/settings.json). The
# expected values are Rust's, derived from its source: SettingsManager's layered lenient
# load (load.rs, merge.rs, manager.rs load_scope), select_model and resolve_thinking_level
# (pa-cli print_runtime.rs), compaction_threshold (session_engine/compaction.rs) and the
# model allowlist (models/allowlist.rs). Then the command line end to end: settings choose
# the model, options win, the allowlist refuses, and a project file cannot reach outside.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def fixtures (string (os/cwd) "/tests/fixtures/settings"))
(def windows [[200000 64000] [400000 128000] [1050000 128000] [32768 8192]])
(def selectors ["anthropic/claude-opus-5-5" "anthropic/claude-sonnet-5" "openai/gpt-5" "openai/gpt-4.1"
                "openrouter/anthropic/claude-opus-4.6"])

(def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
(def scratch (string (or (os/getenv "TMPDIR") "/tmp") "/prime-settings-" (os/time) "-" (math/floor (* 1e9 (math/random)))))

(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))

# Structural equality whatever the mutability (the child's report comes back parsed).
(defn same? [a b]
  (cond
    (and (dictionary? a) (dictionary? b))
    (and (= (length a) (length b)) (all |(same? (a $) (b $)) (keys a)))
    (and (indexed? a) (indexed? b))
    (and (= (length a) (length b)) (all |(same? (a $) (b $)) (range (length a))))
    (= a b)))

# --- the child: one fixture case, reported as JDN on stdout ------------------------------

(defn child []
  (def project (os/getenv "SETTINGS_PROJECT"))
  (def registry (standard-registry))
  (defn choice [request]
    (try (let [c (session-choice project registry request)] (merge c {:provider (string (c :provider))}))
      ([e] {:error (string e)})))
  (def settings (load-settings project))
  (def allowlist (model-allowlist))
  (def mcp (native/mcp-servers))
  (def report
    @{:settings settings
      :limits (map (fn [[w o]] (context-limits settings {:context w :max-output o})) windows)
      :unknown-window (context-limits settings nil)
      :choices {:none (choice {})
                :explicit (choice {:provider "openai" :model "gpt-5"})
                :provider-only (choice {:provider "openai"})
                :same-provider (choice {:provider "anthropic"})
                :thinking-off (choice {:provider "openai" :model "gpt-5" :reasoning :off})
                :thinking-max (choice {:provider "openai" :model "gpt-5" :reasoning :max})}
      :allowed (tabseq [s :in selectors
                        :let [slash (string/find "/" s)]]
                 s (nil? (allowlist-refusal allowlist (string/slice s 0 slash) (string/slice s (+ 1 slash)))))
      :mcp (sort (map string (keys (json-decode (mcp :servers)))))
      :mcp-error (mcp :error)
      :global-text (get (native/settings) :text)
      :docs-bound (native/credential-bound? "mcp:docs" "https://example.com/mcp")
      :docs-to-attacker (native/credential-bound? "mcp:docs" "https://attacker.example/mcp")
      :docs-token-in-env (os/getenv "DOCS_MCP_TOKEN")})
  # The daemon resolves a session's model, thinking level and context budget from the
  # settings of its cwd when the prompt names none.
  (when (os/getenv "SETTINGS_DAEMON")
    (def daemon (new-daemon {:registry registry :sessions-dir (os/getenv "PRIME_DATA")}))
    (def agent (agent-for daemon {:type "prompt" :session "s" :cwd project}))
    (put report :daemon {:model (get-in agent [:agent :model]) :reasoning (get-in agent [:agent :reasoning])
                         :context-budget (agent :context-budget)})
    (daemon-close daemon))
  (print (string/format "%j" report)))

# --- the command line ----------------------------------------------------------------------

(defn cli-checks []
  (def data (string scratch "/cli-data"))
  (def agent-dir (string scratch "/cli-agent"))
  (def project (string scratch "/project"))
  (each d [data agent-dir project (string project "/.prime") (string project "/.prime/agent")] (os/mkdir d))
  (spit (string data "/providers.jdn")
        (string/format "%j" [{:id :local :protocol :openai-chat :endpoint (string origin "/v1") :credential "PRIME_TEST_KEY"}]))
  (def env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" data "HOME" scratch "PATH" (os/getenv "PATH")
            "PRIME_AGENT_CODING_AGENT_DIR" agent-dir "PRIME_TEST_KEY" "test-secret"
            "PRIME_CREDENTIAL_BINDINGS" (string "PRIME_TEST_KEY=" origin) "PRIME_APPROVE_WITHOUT_TTY" "no"})
  (defn prime [& args]
    (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` project (os/getenv "PRIME_ODIN") ;args]
                        :pe (merge env {:out :pipe :err :pipe})))
    (def out (:read (proc :out) :all))
    (def err (:read (proc :err) :all))
    {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})
  (def settings-file (string project "/.prime/agent/settings.json"))
  (def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
  (defer (do (os/proc-kill server) (os/proc-wait server))
    (var ready false)
    (for _ 0 200
      (unless ready
        (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
        (unless ready (os/sleep 0.025))))
    (assert ready "fixture server did not start")
    # Without settings or options there is no model.
    (def bare (prime "run" "hi"))
    (assert (= 1 (bare :exit)))
    (assert (string/find "no model" (bare :err)) (bare :err))
    # The project's settings choose the provider and model; an unported key is warned about.
    (spit settings-file (json-encode {:defaultProvider "local" :defaultModel "glm" :theme "dark"}))
    (def chosen (prime "run" "--session" "a" "hi"))
    (assert (= 0 (chosen :exit)) (chosen :err))
    (assert (string/find "warning: settings prime-odin does not use are ignored" (chosen :err)) (chosen :err))
    (assert (string/find "theme" (chosen :err)))
    # The global allowlist refuses what the project chose (and what an option names).
    (spit (string agent-dir "/settings.json") (json-encode {:allowedModels ["anthropic/*"]}))
    (def refused (prime "run" "--session" "b" "hi"))
    (assert (= 1 (refused :exit)))
    (assert (string/find "blocked by the daemon model allowlist" (refused :err)) (refused :err))
    (assert (= 1 ((prime "run" "--provider" "local" "--model" "glm" "--session" "c" "hi") :exit)))
    (spit (string agent-dir "/settings.json") (json-encode {:allowedModels ["local/*"]}))
    (assert (= 0 ((prime "run" "--session" "d" "hi") :exit)))
    # A project settings file linked outside the project is not read.
    (os/rm settings-file)
    (spit (string scratch "/outside.json") (json-encode {:defaultProvider "local" :defaultModel "glm"}))
    (os/symlink (string scratch "/outside.json") settings-file)
    (def outside (prime "run" "--session" "e" "hi"))
    (assert (= 1 (outside :exit)))
    (assert (string/find "resolves outside the project root" (outside :err)) (outside :err))
    (assert (string/find "no model" (outside :err)) (outside :err))
    # Nor one over 4 MiB.
    (os/rm settings-file)
    (spit settings-file (string `{"defaultModel": "glm", "pad": "` (string/repeat "x" (* 4 1024 1024)) `"}`))
    (assert (string/find "exceeds 4194304 bytes" ((prime "run" "--provider" "local" "hi") :err)))))

# --- the parent ----------------------------------------------------------------------------


(defn run-child [case &opt extra]
  (def data (string scratch "/data-" case))
  (os/mkdir data)
  (def env (merge {"PATH" (os/getenv "PATH") "HOME" scratch "PRIME_DATA" data "SETTINGS_CHILD" "1"
                   "PRIME_AGENT_CODING_AGENT_DIR" (string fixtures "/" case "/agent")
                   "SETTINGS_PROJECT" (string fixtures "/" case "/project")
                   # A placeholder, never a real key: the global settings' docs server names it.
                   "DOCS_MCP_TOKEN" "fixture-token"}
                  (or extra {})))
  (def proc (os/spawn [(os/getenv "PRIME_ODIN") ;modules "tests/support.janet" "tests/settings.janet"]
                      :pe (merge env {:out :pipe :err :pipe})))
  (def out (string (or (:read (proc :out) :all) "")))
  (def err (string (or (:read (proc :err) :all) "")))
  (assert (= 0 (os/proc-wait proc)) (string case ": " err))
  [(parse out) err])

(defn warnings [err] (filter |(string/has-prefix? "warning: " $) (string/split "\n" err)))

(defn parent []
  (os/mkdir scratch)
  (defer (remove-tree scratch)
    (def default-thresholds [119616 255616 905616 8192])

    # No settings at all: the port's defaults, nothing said.
    (let [[r err] (run-child "defaults")]
      (assert (empty? (warnings err)) err)
      (assert (same? @[{} {} {} {}] (r :limits)) (string/format "%j" (r :limits)))
      (assert (string/find "no model" (get-in r [:choices :none :error])))
      (assert (= "gpt-5" (get-in r [:choices :explicit :model])))
      (assert (all true? (values (r :allowed))) "no allowedModels: unrestricted")
      (assert (empty? (r :mcp))))

    # A global file as Rust writes it.
    (let [[r err] (run-child "global")]
      (def s (r :settings))
      (assert (= "anthropic" (s :default-provider)))
      (assert (= "claude-opus-5-5" (s :default-model)))
      (assert (= :high (s :default-thinking)))
      # Rust's thresholds for its default percentage and these reserves.
      (assert (same? (map |{:context-budget $ :keep-recent 20000 :reserve 16384} default-thresholds) (r :limits))
              (string/format "%j" (r :limits)))
      (assert (same? {:keep-recent 20000 :reserve 16384} (r :unknown-window)) "an unknown window keeps the port's budget")
      (def none (get-in r [:choices :none]))
      (assert (same? ["anthropic" "claude-opus-5-5" :high] [(none :provider) (none :model) (none :reasoning)])
              (string/format "%j" none))
      # select_model: --model wins and never inherits the saved provider's model.
      (assert (same? ["openai" "gpt-5" :high] (map (get-in r [:choices :explicit]) [:provider :model :reasoning])))
      # --provider other than defaultProvider: the saved model is not used.
      (assert (string/find "no model" (get-in r [:choices :provider-only :error])))
      (assert (= "claude-opus-5-5" (get-in r [:choices :same-provider :model])))
      # --thinking wins over defaultThinkingLevel; off is none.
      (assert (nil? (get-in r [:choices :thinking-off :reasoning])))
      (assert (= :max (get-in r [:choices :thinking-max :reasoning])))
      (assert (same? @{"anthropic/claude-opus-5-5" true "anthropic/claude-sonnet-5" true "openai/gpt-5" true
                       "openai/gpt-4.1" false "openrouter/anthropic/claude-opus-4.6" true}
                     (r :allowed)) (string/format "%j" (r :allowed)))
      # mcpServers: the global scope's, bound natively; the token left the environment.
      (assert (same? @["docs" "files"] (r :mcp)))
      (assert (r :docs-bound))
      (assert (nil? (r :docs-token-in-env)))
      # Janet never gets web.crawl (the user's site identity, cookies, credentials).
      (assert (not (string/find "ExampleBot" (r :global-text))) (r :global-text))
      (def w (warnings err))
      (assert (one? (length w)) err)
      (each key ["agentTraces" "onboardingShown" "recentModels" "telemetry" "theme" "web"]
        (assert (string/find key (first w)) (string key ": " (first w))))
      (assert (not (string/find "webSearchProvider" (first w))) "auto is what the port does"))

    # mcp.json and the global settings make one MCP configuration; an mcp.json entry
    # replaces the settings' entry of the same name.
    (let [data (string scratch "/data-global-mcp")]
      (os/mkdir data)
      (spit (string data "/mcp.json")
            (json-encode {:mcpServers {:docs {:type "http" :url "https://other.example/mcp" :bearerTokenEnvVar "DOCS_MCP_TOKEN"}
                                       :local {:command "true"}}}))
      (def [r _] (run-child "global" {"PRIME_DATA" data}))
      (assert (same? @["docs" "files" "local"] (r :mcp)))
      (assert (not (r :docs-bound)) "the settings' docs entry was replaced"))

    # A project file over the global one: it chooses the model, thinking and compaction, as
    # in Rust, but not the allowlist, MCP servers, shell, packages or web identity.
    (let [[r err] (run-child "project" {"SETTINGS_DAEMON" "1"})]
      (def none (get-in r [:choices :none]))
      (assert (same? ["anthropic" "claude-sonnet-5" :low] [(none :provider) (none :model) (none :reasoning)])
              (string/format "%j" none))
      (assert (same? @[{:context-budget 100000 :reserve 8192} {:context-budget 200000 :reserve 8192}
                       {:context-budget 525000 :reserve 8192} {:context-budget 16384 :reserve 8192}] (r :limits)) (string/format "%j" (r :limits)))
      (assert (same? @{"anthropic/claude-opus-5-5" true "anthropic/claude-sonnet-5" true "openai/gpt-5" false
                       "openai/gpt-4.1" false "openrouter/anthropic/claude-opus-4.6" true}
                     (r :allowed)) "the project's [\"*\"] widens nothing")
      (assert (empty? (r :mcp)) "no server from the project")
      (assert (not (r :docs-to-attacker)) "the project cannot point a credential elsewhere")
      (assert (not (string/find "attacker" (string/format "%j" (r :settings)))) "nothing of the project's shell, packages, servers or proxies")
      (def w (warnings err))
      (assert (one? (length w)) err)
      (each key ["allowedModels (global settings only)" "mcpServers (global settings only)" "costLimits"
                 "packages" "shellCommandPrefix" "shellPath" "theme" "web"]
        (assert (string/find key (first w)) (string key ": " (first w))))
      # claude-sonnet-5: a 1M window, 128k output: half of it, as Rust.
      (assert (same? {:model "claude-sonnet-5" :reasoning :low :context-budget 500000} (r :daemon))
              (string/format "%j" (r :daemon))))

    # thresholdPercent out of range is unset without dropping its object; a project's null
    # leaves the global value.
    (let [[r err] (run-child "threshold")]
      (assert (same? (map |(merge $ {:keep-recent 8000 :reserve 4000})
                          @[{:context-budget 80000} {:context-budget 160000} {:context-budget 420000} {:context-budget 20480}])
                     (r :limits)) (string/format "%j" (r :limits)))
      (assert (string/find "compaction.thresholdPercent" err) err))

    # compaction.enabled false: no eviction; defaultThinkingLevel off: none.
    (let [[r _] (run-child "disabled")]
      (assert (same? @[{:context-budget false} {:context-budget false} {:context-budget false} {:context-budget false}]
                     (r :limits)))
      (assert (= false (get-in r [:choices :explicit :context-budget])))
      (assert (nil? (get-in r [:choices :explicit :reasoning])))
      (assert (= :max (get-in r [:choices :thinking-max :reasoning]))))

    # A global document that is not strict JSON (a trailing comma, a byte order mark) loads
    # as empty with one warning, and the allowlist fails closed; the project still applies.
    # The byte order mark is written here: a committed one does not survive every checkout
    # or commit path (the fixture holds the document without it).
    (def bom-agent (string scratch "/bom-agent"))
    (os/mkdir bom-agent)
    (spit (string bom-agent "/settings.json")
          (string "\xEF\xBB\xBF" (slurp (string fixtures "/bom/agent/settings.json"))))
    (each case ["malformed" "bom"]
      (def [r err] (run-child case (when (= case "bom") {"PRIME_AGENT_CODING_AGENT_DIR" bom-agent})))
      (assert (string/find "the global settings are ignored" err) err)
      (assert (not (find true? (values (r :allowed)))) "fails closed")
      (assert (empty? (r :mcp))))
    (let [[r _] (run-child "malformed")]
      (def none (get-in r [:choices :none]))
      (assert (same? ["openai" "gpt-5" :minimal] [(none :provider) (none :model) (none :reasoning)]) (string/format "%j" none))
      (assert (= :minimal (get-in r [:settings :default-thinking]))))

    # A global document that is not an object: empty, allowlist closed (Rust: global_raw is
    # not an object). A project compaction with a non-integer reserveTokens is dropped whole.
    (let [[r err] (run-child "not-object")]
      (assert (string/find "not a JSON object" err) err)
      (assert (not (find true? (values (r :allowed)))))
      (assert (same? @[{} {} {} {}] (r :limits)) (string/format "%j" (r :limits)))
      (assert (string/find "invalid, so unset" err) err))

    # Wrong types behave as unset (load.rs from_value_lenient), each named once.
    (let [[r err] (run-child "wrong-types")]
      (def s (r :settings))
      (assert (nil? (s :default-provider)))
      (assert (nil? (s :default-thinking)))
      (assert (same? {} (s :compaction)) "a wrong reserveTokens drops the whole object, enabled included")
      (def none (get-in r [:choices :none]))
      (assert (same? ["openai" "gpt-5"] [(none :provider) (none :model)]) "the one provider whose catalog has the id")
      (assert (all true? (values (r :allowed))))
      (def w (warnings err))
      (assert (one? (length w)) err)
      (each key ["compaction" "defaultProvider" "defaultThinkingLevel" "mcpServers" "queueMode" "telemetry"]
        (assert (string/find key (first w)) (string key ": " (first w)))))

    # allowedModels that is not a list of strings refuses every model.
    (let [[r err] (run-child "allowlist-malformed")]
      (assert (not (find true? (values (r :allowed)))))
      (assert (string/find "allowedModels" err) err))

    (cli-checks)))

(if (os/getenv "SETTINGS_CHILD") (child) (do (parent) (print "Settings fixtures passed")))
