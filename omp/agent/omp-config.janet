# OMP's user data layout and configuration, read as OMP reads it (oh-my-pi
# packages/utils/src/dirs.ts, coding-agent/src/config/settings.ts, models-config.ts):
#
#   config root   ~/.omp ($PI_CONFIG_DIR names it instead of .omp, still under HOME), or
#                 ~/.omp/profiles/<name> for $OMP_PROFILE (else $PI_PROFILE)
#   agent dir     <root>/agent; $PI_CODING_AGENT_DIR replaces it for the default profile
#                 (omp-dirs is the one resolver; no `~` expansion, as OMP)
#   data dirs     sessions/, blobs/, agent.db under the agent dir, or under $XDG_DATA_HOME/omp
#                 (profiles: .../omp/profiles/<name>) when that directory exists and the agent
#                 dir is the default one; $PI_CODING_AGENT_SESSION_DIR names the session
#                 directory itself
#   settings      <agent>/config.yml (or config.yaml; legacy settings.json), then the
#                 project's <cwd>/.omp/config.yml and .omp/settings.json over it
#   models        <agent>/models.yml (or models.yaml; legacy models.json)
#
# Nothing here writes. Self-contained apart from json.janet, paths.janet and yaml.janet: the
# host evaluates the four in a scratch environment at startup to learn which models.yml
# providers name a key (omp-startup-credentials), before any agent code runs.

# This build's version (`omp --version`; OMP's VERSION in its user agent omp/<version>).
(def omp-version "0.1.0-native")

(defn- env-reader [env]
  (cond (nil? env) os/getenv
        (or (function? env) (cfunction? env)) env
        (fn [name] (get env name))))

(def- profile-peg (peg/compile ~(* (range "az" "09") (between 0 63 (+ (range "az" "09") (set "._-"))) -1)))
# Windows device names (CON, PRN, AUX, NUL, COM0-9, LPT0-9, also with an extension): OMP
# refuses them as profile names on every platform.
(def- reserved-profile-peg
  (peg/compile ~(* (+ "con" "prn" "aux" "nul" (* (+ "com" "lpt") (range "09"))) (+ -1 (* "." (any 1))))))

(defn- profile-name [raw]
  (def name (string/trim (or raw "")))
  (cond
    (or (empty? name) (= name "default")) nil
    (and (peg/match profile-peg name) (not (string/has-suffix? "." name))
         (not (peg/match reserved-profile-peg name))) name
    (error (string "invalid OMP profile " (string/format "%j" raw)
                   ": profile names must match ^[a-z0-9][a-z0-9._-]{0,63}$, cannot end with \".\""
                   " and cannot be a Windows device name (CON, PRN, AUX, NUL, COM0-9, LPT0-9)"))))

# The profile OMP_PROFILE (even when empty) or PI_PROFILE selects; nil for the default.
# An invalid name is an error (cli-main reports it before doing anything else).
(defn omp-profile [&opt env]
  (def getenv (env-reader env))
  (profile-name (let [omp (getenv "OMP_PROFILE")] (if (nil? omp) (getenv "PI_PROFILE") omp))))

(defn- join [& parts] (string/join parts "/"))

# Every directory and file OMP's data lives in, for one environment and working directory:
# the one resolver of OMP's directories (packages/utils/src/dirs.ts DirResolver). The
# discovery, LSP/DAP, task and session code take their agent dir from here, and so does
# the host: omp_data.odin evaluates this file at startup for agent.db, models.yml and the
# MCP files. The rules, as OMP's:
#   - base root: path.join(HOME, $PI_CONFIG_DIR or ".omp"); PI_CONFIG_DIR is always under
#     HOME (an absolute value too) and `~` in it is not expanded;
#   - a profile (omp-profile) roots at <base>/profiles/<name>;
#   - agent dir: <root>/agent, or $PI_CODING_AGENT_DIR resolved against the process cwd
#     (no `~` expansion) for the default profile only. A PI_CODING_AGENT_DIR equal to
#     $PI_PROFILE's agent dir (exported by a parent's profile, bypassed by an empty
#     OMP_PROFILE) is not an override.
# env: nil (the process environment), a table of variables, or a lookup function.
(defn omp-dirs [&named env cwd]
  (def getenv (env-reader env))
  (def home (let [h (getenv "HOME")] (if (or (nil? h) (empty? h)) (error "HOME is not set") h)))
  (def cwd (or cwd (os/cwd)))
  (def profile (omp-profile getenv))
  (def base-root (normalize-path "/" (join home (let [n (getenv "PI_CONFIG_DIR")] (if (or (nil? n) (empty? n)) ".omp" n)))))
  (defn profile-root [p] (if p (join base-root "profiles" p) base-root))
  (def config-root (profile-root profile))
  (def default-agent (join config-root "agent"))
  (def override
    (when (nil? profile)
      (def d (getenv "PI_CODING_AGENT_DIR"))
      (def pi-profile (try (profile-name (getenv "PI_PROFILE")) ([_] nil)))
      (when (and d (not (empty? d))
                 (not (and pi-profile (= d (join (profile-root pi-profile) "agent")))))
        (normalize-path (os/cwd) d))))
  (def agent-dir (or override default-agent))
  # XDG: only for the default agent dir, and only once the omp directory exists there.
  (def xdg-data
    (when (= agent-dir default-agent)
      (when-let [base (getenv "XDG_DATA_HOME")]
        (unless (empty? base)
          (def app (join base "omp"))
          (def candidate (if profile (join app "profiles" profile) app))
          (when (dir? candidate) candidate)))))
  (def data-dir (or xdg-data agent-dir))
  (def session-override (let [d (getenv "PI_CODING_AGENT_SESSION_DIR")] (when (and d (not (empty? d))) d)))
  @{:home home :cwd cwd :profile profile :base-root base-root :config-root config-root :agent-dir agent-dir
    :data-dir data-dir :sessions-root (join data-dir "sessions") :session-dir-override session-override
    :blobs-dir (join data-dir "blobs") :agent-db (join data-dir "agent.db")
    :history-db (join data-dir "history.db")
    :project-dir (join cwd ".omp") :tmp (or (getenv "TMPDIR") "/tmp")})

# The user agent dir (omp-dirs :agent-dir) for the process environment.
(defn omp-agent-dir [] ((omp-dirs) :agent-dir))

# --- files ---------------------------------------------------------------------------

(defn- first-existing [& paths] (find |(os/stat $) paths))

# A configuration file's data: {:value v :path p} or {:error msg :path p}; nil when absent.
(defn omp-read-config-file [path]
  (when (os/stat path)
    (try
      (let [text (slurp path)]
        {:path path :value (if (string/has-suffix? ".json" path) (json-decode text) (yaml-parse text))})
      ([err] {:path path :error (string err)}))))

# --- settings ------------------------------------------------------------------------

(defn- deep-merge [base over]
  (if (and (dictionary? base) (dictionary? over))
    (let [out (merge base @{})]
      (eachp [k v] over (put out k (deep-merge (get base k) v)))
      out)
    over))

# A JSON-decoded settings.json has keyword keys; YAML has string keys. Settings use strings.
(defn- string-keys [x]
  (cond
    (dictionary? x) (tabseq [[k v] :pairs x] (if (keyword? k) (string k) k) (string-keys v))
    (indexed? x) (map string-keys x)
    x))

(defn- layer [files]
  (var value @{})
  (def sources @[])
  (def errors @[])
  (each f files
    (when f
      (if (f :error)
        (array/push errors f)
        (do (array/push sources (f :path))
          (set value (deep-merge value (string-keys (or (f :value) @{}))))))))
  {:value value :sources sources :errors errors})

# OMP's settings, lowest precedence first: global (config.yml, else config.yaml, else the
# legacy settings.json), project (.omp/config.yml and .omp/settings.json, the YAML over the
# JSON), then overrides (a map in the same nesting, e.g. CLI flags). Maps merge deeply;
# anything else replaces. A file that does not parse is reported in :errors and skipped.
(defn omp-settings [dirs &opt overrides]
  (def agent (dirs :agent-dir))
  (def project (dirs :project-dir))
  (def global (layer [(omp-read-config-file (or (first-existing (join agent "config.yml") (join agent "config.yaml")
                                                                (join agent "settings.json"))
                                                (join agent "config.yml")))]))
  (def local (layer [(omp-read-config-file (join project "settings.json"))
                     (omp-read-config-file (or (first-existing (join project "config.yml") (join project "config.yaml"))
                                               (join project "config.yml")))]))
  (def merged (deep-merge (deep-merge (global :value) (local :value)) (string-keys (or overrides @{}))))
  @{:global (global :value) :project (local :value) :merged merged
    :sources [;(global :sources) ;(local :sources)]
    :errors [;(global :errors) ;(local :errors)]})

# One setting by its dotted path ("compaction.enabled"): the nested value, else a key
# written with the dots in it, else default.
(defn setting [settings path &opt default]
  (def root (or (get settings :merged) settings))
  (def parts (string/split "." path))
  (var at root)
  (each p parts (set at (when (dictionary? at) (get at p))))
  (cond
    (not (nil? at)) at
    (not (nil? (get root path))) (get root path)
    default))

# --- models.yml ----------------------------------------------------------------------

# OMP's custom providers: {:path :providers {id {"baseUrl" "apiKey" "api" "headers" "models" ...}}
# :errors [...]}. Provider ids are strings, as in the file. The agent never reads the file
# itself: (native/omp-models path) reads it natively and hands back omp-models-redacted's
# view, each "apiKey" (a literal key, a variable's name or a "!command") replaced by the
# credential name its key is bound to natively ("omp:<id>", omp_data.odin). Only the startup
# reader (omp-startup-credentials, in the host's scratch environment) sees the keys.
(defn- models-path [dirs]
  (def agent (dirs :agent-dir))
  (or (first-existing (join agent "models.yml") (join agent "models.yaml") (join agent "models.json"))
      (join agent "models.yml")))

(defn- models-of [file]
  (cond
    (nil? file) @{:providers @{} :errors []}
    (file :error) @{:path (file :path) :providers @{} :errors [file]}
    (let [value (string-keys (file :value))
          providers (get value "providers")]
      @{:path (file :path) :providers (if (dictionary? providers) providers @{})
        :errors (if (or (nil? providers) (dictionary? providers)) []
                  [{:path (file :path) :error "providers must be a map"}])})))

# The models.yml text at path as the agent sees it (called natively, in the scratch
# environment, by native/omp-models): parsed, every apiKey replaced by its credential name.
(defn omp-models-redacted [path text]
  (def models (models-of (try {:path path :value (if (string/has-suffix? ".json" path) (json-decode text) (yaml-parse text))}
                           ([err] {:path path :error (string err)}))))
  (eachp [id p] (models :providers)
    (when (and (table? p) (not (nil? (get p "apiKey")))) (put p "apiKey" (string "omp:" id))))
  models)

(defn omp-models [dirs]
  (or (native/omp-models (models-path dirs)) (models-of nil)))

# OMP api names -> this runtime's protocols, and the options of an api that is a dialect of
# one (agent/protocols/openai-responses.janet's Codex dialect).
(def omp-apis
  {"openai-completions" :openai-chat "openai-responses" :openai-responses
   "openai-codex-responses" :openai-responses
   "anthropic-messages" :anthropic-messages "google-generative-ai" :gemini})
(def omp-api-options {"openai-codex-responses" {:codex true}})

# The credential name a provider's OMP key is bound to natively (omp_data.odin).
(defn omp-credential-name [provider] (string "omp:" provider))

# What the host needs from models.yml before any agent code runs: the agent.db path, the
# models file and, per provider, its baseUrl and apiKey reference, read here (only here)
# as written. A flat list of strings (the host reads it without the agent's vocabulary):
# [agent-db models-path id base-url api-key ...], "" for none.
(defn omp-startup-credentials []
  (def dirs (try (omp-dirs) ([_] nil)))
  (if (nil? dirs)
    @["" ""]
    (let [path (models-path dirs)
          out @[(dirs :agent-db) path]
          models (try (models-of (omp-read-config-file path)) ([_] {:providers {}}))]
      (eachp [id p] (models :providers)
        (when (and (string? id) (dictionary? p))
          (def base (get p "baseUrl"))
          (def key (get p "apiKey"))
          (array/push out id (if (string? base) base "") (if (string? key) key ""))))
      out)))

# OMP's MCP config files for a working directory, in OMP's precedence (discovery
# builtin.ts, then the mcp-json fallback): the project's .omp/mcp.json and .omp/.mcp.json,
# the agent dir's mcp.json and .mcp.json, then the project's standalone mcp.json and
# .mcp.json. The first file defining a server wins. The host reads these at startup
# (omp-startup-mcp-files) for credential bindings and adds $OMP_DATA/mcp.json last; the
# agent loads the same list ((native/mcp-config-files), agent/mcp.janet load-mcp-files).
(defn omp-mcp-files [dirs]
  (def cwd (dirs :cwd))
  [(join cwd ".omp" "mcp.json") (join cwd ".omp" ".mcp.json")
   (join (dirs :agent-dir) "mcp.json") (join (dirs :agent-dir) ".mcp.json")
   (join cwd "mcp.json") (join cwd ".mcp.json")])

(defn omp-startup-mcp-files [cwd]
  (def dirs (try (omp-dirs :cwd cwd) ([_] nil)))
  (if dirs (omp-mcp-files dirs) @[]))

# Provider cell declarations (agent/providers.janet) for models.yml's providers whose api
# this runtime speaks: endpoint, credential "omp:<id>" (bound natively to the endpoint's
# origin when a key is known), headers with literal values, and model metadata.
(defn omp-provider-declarations [models]
  (def out @[])
  (eachp [id p] (models :providers)
    (def protocol (get omp-apis (get p "api")))
    (when (and protocol (string? (get p "baseUrl")))
      (def model-info @{})
      (each m (or (get p "models") [])
        (when (and (dictionary? m) (string? (get m "id")))
          (def info @{})
          (when (boolean? (get m "reasoning")) (put info :reasoning (m "reasoning")))
          (when (and (int? (get m "contextWindow")) (pos? (m "contextWindow"))) (put info :context (m "contextWindow")))
          (when (and (int? (get m "maxTokens")) (pos? (m "maxTokens"))) (put info :max-output (m "maxTokens")))
          (when-let [c (get m "cost")]
            (when (dictionary? c)
              (def prices (map |(get c $ 0) ["input" "output" "cacheRead" "cacheWrite"]))
              (when (all |(and (number? $) (>= $ 0)) prices) (put info :cost prices))))
          (put model-info (m "id") (table/to-struct info))))
      (def headers (tabseq [[k v] :pairs (or (get p "headers") {}) :when (string? v)] (string/ascii-lower k) v))
      (array/push out (merge {:id (keyword id) :protocol protocol :endpoint (string/trimr (p "baseUrl") "/")
                              :credential (omp-credential-name id) :models model-info}
                             (if-let [o (omp-api-options (p "api"))] {:options o} {})
                             (if (empty? headers) {} {:headers headers})))))
  out)
