# OMP's directories, settings and models.yml (agent/config.janet), and the keys the
# host binds natively from agent.db and models.yml (omp_data.odin, sqlite.odin), checked
# in a child host whose HOME is a fixture OMP install.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/omp-config-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(defn mkdirs [p]
  (unless (os/stat p)
    (mkdirs (string/slice p 0 (last (string/find-all "/" p))))
    (os/mkdir p)))

(defer (remove-tree base)
  (def home (string base "/home"))
  (mkdirs home)

  # --- directories ---------------------------------------------------------------------
  (def d (data-dirs :env {"HOME" home} :cwd "/work/p"))
  (assert (= (string home "/.omp/agent") (d :agent-dir)))
  (assert (= (string home "/.omp/agent/agent.db") (d :agent-db)))
  (assert (= (string home "/.omp/agent/sessions") (d :sessions-root)))
  (assert (= "/work/p/.omp" (d :project-dir)))
  (def named (data-dirs :env {"HOME" home "OMP_PROFILE" "work" "PI_PROFILE" "other"
                             "PI_CODING_AGENT_DIR" "/ignored"} :cwd "/w"))
  (assert (= (string home "/.omp/profiles/work/agent") (named :agent-dir)) "profiles ignore PI_CODING_AGENT_DIR")
  (assert (= "other" ((data-dirs :env {"HOME" home "PI_PROFILE" "other"} :cwd "/w") :profile)))
  (assert (nil? ((data-dirs :env {"HOME" home "OMP_PROFILE" "" "PI_PROFILE" "other"} :cwd "/w") :profile))
          "an empty OMP_PROFILE selects the default profile")
  (assert (try (do (data-dirs :env {"HOME" home "OMP_PROFILE" "Bad Name"}) false) ([_] true)))
  (assert (= "/custom/agent" ((data-dirs :env {"HOME" home "PI_CODING_AGENT_DIR" "/custom/agent"} :cwd "/w") :agent-dir)))
  (assert (= (string home "/.pi/agent") ((data-dirs :env {"HOME" home "PI_CONFIG_DIR" ".pi"} :cwd "/w") :agent-dir)))
  # One resolver, OMP's rules (dirs.ts): PI_CONFIG_DIR is joined under HOME even when
  # absolute, `~` is never expanded, PI_CODING_AGENT_DIR resolves against the process cwd.
  (defn agent-dir [env] ((data-dirs :env (merge {"HOME" home} env) :cwd "/w") :agent-dir))
  (assert (= (string home "/abs/agent") (agent-dir {"PI_CONFIG_DIR" "/abs"})))
  (assert (= (string home "/~/.x/agent") (agent-dir {"PI_CONFIG_DIR" "~/.x"})))
  (assert (= (string home "/.pi/profiles/work/agent") (agent-dir {"PI_CONFIG_DIR" ".pi" "OMP_PROFILE" "work"})))
  (assert (= (string (os/cwd) "/~/agent") (agent-dir {"PI_CODING_AGENT_DIR" "~/agent"})) "no ~ expansion")
  (assert (= (string (os/cwd) "/rel") (agent-dir {"PI_CODING_AGENT_DIR" "./rel/"})))
  (assert (= (string home "/.omp/agent") (agent-dir {"PI_CODING_AGENT_DIR" ""})))
  (assert (= (string home "/.omp/agent")
             (agent-dir {"OMP_PROFILE" "" "PI_PROFILE" "work"
                         "PI_CODING_AGENT_DIR" (string home "/.omp/profiles/work/agent")}))
          "a profile-derived PI_CODING_AGENT_DIR is not an override")
  (assert (= "/custom" (agent-dir {"OMP_PROFILE" "" "PI_PROFILE" "work" "PI_CODING_AGENT_DIR" "/custom"})))
  (assert (nil? (config-profile {"OMP_PROFILE" " default "})))
  (assert (= "a.b-c_1" (config-profile {"OMP_PROFILE" " a.b-c_1 "})))
  (each bad ["Work" "-x" "x." ".." "con" "nul.txt" "com1" "lpt9.a" (string/repeat "a" 65) "a/b"]
    (assert (try (do (config-profile {"OMP_PROFILE" bad}) false) ([_] true)) (string "rejects profile " bad)))
  (assert (= "console" (config-profile {"OMP_PROFILE" "console"})) "only whole device names are reserved")
  (assert (try (do (data-dirs :env {"HOME" ""}) false) ([_] true)) "an empty HOME is not a home")
  (assert (= "/s" ((data-dirs :env {"HOME" home "PI_CODING_AGENT_SESSION_DIR" "/s"} :cwd "/w") :session-dir-override)))
  (assert (= "/s" (session-dir (data-dirs :env {"HOME" home "PI_CODING_AGENT_SESSION_DIR" "/s"} :cwd "/w"))))
  # XDG data relocation only once $XDG_DATA_HOME/omp exists.
  (def xdg (string base "/xdg"))
  (mkdirs xdg)
  (assert (= (string home "/.omp/agent/agent.db") ((data-dirs :env {"HOME" home "XDG_DATA_HOME" xdg}) :agent-db)))
  (os/mkdir (string xdg "/omp"))
  (def relocated (data-dirs :env {"HOME" home "XDG_DATA_HOME" xdg} :cwd "/w"))
  (assert (= (string xdg "/omp/agent.db") (relocated :agent-db)))
  (assert (= (string xdg "/omp/sessions") (relocated :sessions-root)))
  (assert (= (string home "/.omp/agent") (relocated :agent-dir)) "configuration stays in the agent dir")

  # --- settings ------------------------------------------------------------------------
  (def agent (string home "/.omp/agent"))
  (def project (string base "/project"))
  (mkdirs agent)
  (mkdirs (string project "/.omp"))
  (spit (string agent "/config.yml") ``
theme: dark
compaction:
  enabled: true
  thresholdPercent: 80
modelRoles:
  default: anthropic/claude-sonnet-4-5
"tools.bash.timeout": 30
``)
  (spit (string project "/.omp/settings.json") `{"compaction": {"thresholdPercent": 60}, "legacy": true}`)
  (spit (string project "/.omp/config.yml") "compaction:\n  thresholdPercent: 70\nmodelRoles:\n  smol: openai/gpt-5-mini\n")
  (def dirs (data-dirs :env {"HOME" home} :cwd project))
  (def s (load-settings dirs {"theme" "light"}))
  (assert (empty? (s :errors)))
  (assert (= 3 (length (s :sources))))
  (assert (= "light" (setting s "theme")) "overrides win")
  (assert (= true (setting s "compaction.enabled")) "maps merge deeply")
  (assert (= 70 (setting s "compaction.thresholdPercent")) "project config.yml over project settings.json over global")
  (assert (= true (setting s "legacy")))
  (assert (= "anthropic/claude-sonnet-4-5" (setting s "modelRoles.default")))
  (assert (= "openai/gpt-5-mini" (setting s "modelRoles.smol")))
  (assert (= 30 (setting s "tools.bash.timeout")) "a key written with dots")
  (assert (= 5 (setting s "missing.key" 5)))
  (spit (string project "/.omp/config.yml") "compaction: [unclosed\n")
  (def broken (load-settings dirs))
  (assert (= 1 (length (broken :errors))) "a file that does not parse is reported")
  (assert (= 60 (setting broken "compaction.thresholdPercent")) "and skipped")

  # --- models.yml ----------------------------------------------------------------------
  (def port (+ 3 (scan-number (or (os/getenv "OMP_TEST_PORT") "18471"))))
  (spit (string agent "/models.yml") (string ``
providers:
  local-llm:
    baseUrl: http://127.0.0.1:`` port ``/v1
    apiKey: LOCAL_LLM_KEY
    api: openai-completions
    headers:
      X-Team: core
    models:
      - id: qwen3-coder
        reasoning: true
        contextWindow: 131072
        maxTokens: 8192
        cost: {input: 0.5, output: 1.5, cacheRead: 0.1, cacheWrite: 0}
  env-provider:
    baseUrl: https://env.example.com/v1
    apiKey: OMP_FIXTURE_ENV_KEY
    api: anthropic-messages
  literal-provider:
    baseUrl: https://literal.example.com
    apiKey: sk-literal-123
    api: openai-responses
  unset-provider:
    baseUrl: https://unset.example.com
    apiKey: UNSET_FIXTURE_VARIABLE
    api: openai-completions
  command-provider:
    baseUrl: https://command.example.com
    apiKey: "!echo secret"
    api: openai-completions
  plain-http:
    baseUrl: http://remote.example.com
    apiKey: sk-plain
    api: bedrock-converse-stream
``))
  (def models (load-models dirs))
  (assert (empty? (models :errors)))
  (assert (= 6 (length (models :providers))))
  # Read natively: Janet gets each apiKey as the credential name its key is bound to.
  (assert (= "omp:literal-provider" (get-in models [:providers "literal-provider" "apiKey"])))
  (assert (= "omp:command-provider" (get-in models [:providers "command-provider" "apiKey"])))
  (each written ["sk-literal-123" "sk-plain" "LOCAL_LLM_KEY" "OMP_FIXTURE_ENV_KEY" "echo secret"]
    (assert (not (string/find written (string/format "%q" models))) (string written " reached Janet")))
  (assert (string/find "models.yml" (try (native/read-models (string agent "/agent.db")) ([e] e)))
          "native/read-models reads only a models file")
  (def declarations (custom-provider-declarations models))
  (def local (find |(= :local-llm ($ :id)) declarations))
  (assert (= (string "http://127.0.0.1:" port "/v1") (local :endpoint)))
  (assert (= :openai-chat (local :protocol)))
  (assert (= "omp:local-llm" (local :credential)))
  (assert (deep= {"x-team" "core"} (table/to-struct (local :headers))))
  (assert (deep= {:reasoning true :context 131072 :max-output 8192 :cost @[0.5 1.5 0.1 0]}
                 (get-in local [:models "qwen3-coder"])))
  (assert (nil? (find |(= :plain-http ($ :id)) declarations)) "an api this runtime does not speak")
  # The declarations define providers in a registry as they are.
  (def registry (standard-registry))
  (each decl declarations (define-provider registry decl))
  (assert (= 131072 (get-in (provider-model registry :local-llm "qwen3-coder") [:context])))
  # Applied with what the host bound: the key OMP stores is the one sent.
  (def applied (apply-custom-providers (standard-registry) models
                                    (fn [name &opt url]
                                      (when (index-of name ["omp:local-llm" "omp:anthropic"]) {:source "agent.db"}))))
  (assert (= "omp:local-llm" (get-in applied [:providers :local-llm :credential])))
  (assert (nil? (get-in applied [:providers :env-provider :credential])) "no key bound: none named")
  (assert (= :anthropic-messages (get-in applied [:providers :env-provider :protocol])))
  (assert (= "ANTHROPIC_API_KEY" (get-in applied [:providers :anthropic :credential]))
          "a standard provider switches only where the host bound its OMP key")

  # --- the native binding of OMP's keys --------------------------------------------------
  (spit (string agent "/agent.db") (slurp "tests/fixtures/omp/agent.db"))
  (def script (string base "/credentials.janet"))
  # One top-level form: the request suspends its fiber.
  (spit script (string/format ``
(do
(def port %d)
(def names ["anthropic" "command-provider" "env-provider" "literal-provider" "local-llm" "openai" "groq" "github-copilot"
            "mystery" "unset-provider" "plain-http"])
(def c (tabseq [n :in names :let [info (native/credential-info (string "omp:" n))] :when info] n info))
(def fail @[])
(defn check [ok what] (unless ok (array/push fail what)))
(check (= %j (get-in c ["anthropic" :store])) "agent-db path")
(check (deep= @["anthropic" "command-provider" "env-provider" "literal-provider" "local-llm"] (sort (seq [[n i] :pairs c :when (i :source)] n)))
       (string/format "providers %%j" (keys c)))
(check (= "agent.db" (get-in c ["anthropic" :source])) "anthropic from agent.db")
(check (= 1 (get-in c ["anthropic" :row])) "the first row")
(check (= "api_key" (get-in c ["anthropic" :kind])) "a key")
(check (deep= @["https://api.anthropic.com:443"] (get-in c ["anthropic" :origins])) "standard origin")
(check (= "agent.db" (get-in c ["local-llm" :source])) "agent.db wins over models.yml")
(check (= "models.yml" (get-in c ["env-provider" :source])) "env-provider")
(check (get (credential-info "omp:anthropic" "https://api.anthropic.com/v1/messages") :bound) "bound to anthropic")
(check (not (get (credential-info "omp:anthropic" "https://evil.example.com/") :bound)) "not elsewhere")
(check (get (credential-info "omp:env-provider" "https://env.example.com/v1/messages") :bound) "env provider bound")
(check (get (credential-info "omp:literal-provider" "https://literal.example.com/x") :bound) "literal bound")
(check (nil? (os/getenv "OMP_FIXTURE_ENV_KEY")) "the variable is scrubbed")
(def reasons (tabseq [[n info] :pairs c g :in (or (info :gaps) [])] (string n "/" (or (g :row) 0)) (g :reason)))
(check (string/find "sealed" (reasons "openai/3")) "sealed row")
(check (string/find "disabled: revoked" (reasons "groq/4")) "disabled row")
(check (string/find "oauth" (reasons "github-copilot/5")) "oauth row")
(check (string/find "another api_key" (reasons "anthropic/2")) "second row")
(check (string/find "no endpoint" (reasons "mystery/7")) "unknown provider")
(check (string/find "UNSET_FIXTURE_VARIABLE is not set" (reasons "unset-provider/0")) "unset variable")
(check (= "models.yml" (get-in c ["command-provider" :source])) "a !command key is run natively")
(check (get (credential-info "omp:command-provider" "https://command.example.com/v1") :bound) "command provider bound")
(check (string/find "neither HTTPS" (reasons "plain-http/0")) "plain http elsewhere")
(check (not (string/find "sk-" (string/format "%%j" c))) "no secret in the metadata")
# The transport injects the agent.db key for the provider's endpoint.
(def seen @[])
(def server (net/server "127.0.0.1" port
  (fn [conn]
    (def buf @"")
    (while (and (not (string/find "\r\n\r\n" buf)) (:read conn 4096 buf)))
    (each line (string/split "\r\n" buf)
      (when (string/has-prefix? "authorization:" (string/ascii-lower line)) (array/push seen line)))
    (:write conn "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
    (:close conn))))
(def result (http-stream {:url (string "http://127.0.0.1:" port "/v1/models") :method "GET"
                          :credential "omp:local-llm" :auth {:header "authorization" :prefix "Bearer "}}
                         (fn [_ _] nil)))
(:close server)
(check (= 200 (result :status)) (string/format "status %%j" result))
(check (deep= @["authorization: Bearer sk-local"] seen) (string/format "header %%j" seen))
# The stored keys never reach Janet: neither host Janet nor a cell (even one whose root holds
# the OMP data, e.g. omp in ~) reads agent.db itself.
(def agent-db (get-in c ["anthropic" :store]))
(check (not ((protect (slurp agent-db)) 0)) "host Janet reads agent.db")
# models.yml holds literal keys: Janet reads it only through native/read-models, redacted.
(def models-file (string/slice agent-db 0 -10))
(check (not ((protect (slurp (string models-file "/models.yml"))) 0)) "host Janet reads models.yml")
(def m (load-models (data-dirs)))
(check (= 6 (length (m :providers))) "the agent still reads models.yml")
(check (not (string/find "sk-" (string/format "%%q" m))) "no literal key in the agent's models.yml")
(check (= "omp:literal-provider" (get-in m [:providers "literal-provider" "apiKey"])) "named, not held")
(def cell (open-eval-session :timeout 20 :limits {:root models-file :access :read}))
(each request [`(cap/call "lines" "agent.db" "1" "")` `(cap/call "search" "sk-" "agent.db" "" "" "" "5")`]
  (def reply (eval-in-session cell request))
  (check (and (not (reply :ok)) (string/find "credential store" (reply :error))) (string/format "cell reads agent.db: %%j" reply)))
(close-eval-session cell)
(unless (empty? fail) (eprint "failed: " (string/join fail ", ")) (os/exit 1)))
`` port (string agent "/agent.db")))
  (def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
  (def env @{"PATH" (os/getenv "PATH") "HOME" home "OMP_FIXTURE_ENV_KEY" "sk-env" "TMPDIR" base})
  (assert (= 0 (os/execute [(os/getenv "OMP_BIN") ;modules script] :e env)) "native OMP credentials")

  # The host's startup read and the agent resolve OMP's dirs the same way (one data-dirs).
  (def agree (string base "/agree.janet"))
  (def profile-agent (string home "/.cfg/profiles/work/agent"))
  (each d [(string home "/.cfg") (string home "/.cfg/profiles") (string home "/.cfg/profiles/work") profile-agent] (os/mkdir d))
  (spit (string profile-agent "/agent.db") (slurp "tests/fixtures/omp/agent.db"))
  (spit agree (string/format ``(def store (get (native/credential-info "omp:anthropic") :store))
(unless (and (= store ((data-dirs) :agent-db)) (= store %j) (= (current-agent-dir) %j))
  (eprint "host " store " agent " ((data-dirs) :agent-db)) (os/exit 1))``
                             (string profile-agent "/agent.db") profile-agent))
  (assert (= 0 (os/execute [(os/getenv "OMP_BIN") ;modules agree]
                           :e (merge env {"PI_CONFIG_DIR" ".cfg" "OMP_PROFILE" "work" "PI_CODING_AGENT_DIR" "/ignored"})))
          "host and agent agree on a profile under PI_CONFIG_DIR")

  # Sealed or not, nothing breaks without an OMP install.
  (def bare-env @{"PATH" (os/getenv "PATH") "HOME" (string base "/nowhere")})
  (def bare (string base "/bare.janet"))
  (spit bare `(when (some |(native/credential-info (string "omp:" $)) ["anthropic" "openai" "local-llm"]) (os/exit 1))`)
  (assert (= 0 (os/execute [(os/getenv "OMP_BIN") ;modules bare] :e bare-env)) "no OMP data"))
