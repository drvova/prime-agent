# Rust's settings file (pa-core settings/: types.rs, load.rs, merge.rs, manager.rs,
# storage.rs; models/allowlist.rs; session_engine/compaction.rs; pa-cli print_runtime.rs
# select_model and resolve_thinking_level): the global <agent dir>/settings.json, read
# natively once at startup (settings.odin, native/settings), and the project's
# <cwd>/.prime/agent/settings.json, read here for each session's working directory. The
# effective settings are the global ones deep-merged with the project's (objects merge key
# by key, anything else replaces, null is unset), as Rust's layered(global, project).
#
# Loading is Rust's lenient load: each top-level key is taken or dropped on its own; a value
# of the wrong type (a whole "compaction" object when one of its typed fields is wrong)
# behaves as unset, a thresholdPercent outside 1-100 is unset without dropping its object.
# A document that is not strict JSON, or not a JSON object, loads as empty. None of it ever
# fails a command; what is ignored is said once, in one warning.
#
# What the port takes, and from where (a command-line option or daemon request field always
# wins over a setting):
#   defaultProvider, defaultModel, defaultThinkingLevel (both scopes, as in Rust): the
#     session's model and thinking level (session-choice).
#   compaction.enabled/thresholdPercent/reserveTokens/keepRecentTokens (both scopes): the
#     context budget (context-limits); compaction.strategy and backgroundPercent, and
#     auxiliaryModel (both scopes): how the session compacts (compaction-choice).
#   allowedModels (global only, as Rust: a project cannot widen it): the model allowlist,
#     checked for every model a session or rlm-query uses (agent/assembly.janet); a global
#     document that failed to load, or an allowedModels that is not a list of strings,
#     refuses every model (Rust fails closed).
#   mcpServers (global only, as Rust): read natively with mcp.json (settings.odin), the one
#     MCP configuration (agent/mcp.janet load-mcp).
#   webSearchProvider (global only): "auto" or "duckduckgo", what the port searches with.
# Everything else (Rust's other settings, keys Rust does not know, the keys Rust reads from
# the global scope only when a project file sets them, a PRIME_AGENT_PROFILE overlay) is
# ignored and named in the one warning.

(def project-settings-file ".prime/agent/settings.json")
(def- max-project-bytes (* 4 1024 1024)) # Rust MAX_PROJECT_SETTINGS_BYTES

(defn- u64? [x] (and (int? x) (>= x 0)))
(defn- percent? [x] (and (number? x) (>= x 1) (<= x 100))) # pa-types is_valid_threshold_percent

# Rust's CompactionSettings fields: [check ported?]. A field that fails its check fails the
# whole object (serde), except the lenient percentages, which only become unset.
(def- compaction-fields
  {:enabled [boolean? true] :thresholdPercent [:percent true] :reserveTokens [u64? true]
   :keepRecentTokens [u64? true] :agentCallable [boolean? false]
   :strategy [|(index-of $ ["summary" "stub"]) true] :backgroundPercent [:percent true]
   :native [boolean? false]})

(defn- compaction-value [v]
  (when (dictionary? v)
    (def out @{})
    (var ok true)
    (eachp [k x] v
      (when-let [[check] (compaction-fields k)]
        (cond
          (= check :percent) (when (or (percent? x) (and (= k :backgroundPercent) (= x 0))) (put out k x))
          (check x) (put out k x)
          (set ok false))))
    (when ok out)))

# The keys the port takes: key -> [the value's check (nil: unset), global only?].
(def- supported
  {:defaultProvider [|(when (string? $) $) false]
   :defaultModel [|(when (string? $) $) false]
   :defaultThinkingLevel [|(when (and (string? $) (index-of (keyword $) thinking-ladder)) $) false]
   :compaction [compaction-value false]
   :auxiliaryModel [|(when (string? $) $) false]
   :allowedModels [|(when (and (indexed? $) (all string? $)) $) true]
   :mcpServers [|(when (dictionary? $) $) true]
   :webSearchProvider [|(when (string? $) $) true]})

# One scope's document: {:settings {key value} :ignored [key] :invalid [key]}.
(defn- lenient [document scope]
  (def settings @{})
  (def ignored @[])
  (def invalid @[])
  (eachp [k v] (if (dictionary? document) document {})
    (if-let [[check global-only] (supported k)]
      (cond
        (and global-only (= scope :project)) (array/push ignored (string k " (global settings only)"))
        (nil? (check v)) (array/push invalid (string k))
        (put settings k (check v)))
      (array/push ignored (string k))))
  (when-let [c (settings :compaction)]
    (eachp [k _] (document :compaction)
      (unless (get-in compaction-fields [k 1]) (array/push ignored (string "compaction." k))))
    (when (and (get-in document [:compaction :thresholdPercent]) (nil? (c :thresholdPercent)))
      (array/push invalid "compaction.thresholdPercent")))
  # The port searches DuckDuckGo only.
  (when-let [engine (settings :webSearchProvider)]
    (unless (index-of engine ["auto" "duckduckgo"])
      (array/push ignored (string "webSearchProvider \"" engine "\" (prime-odin searches DuckDuckGo only)"))))
  {:settings settings :ignored (sort ignored) :invalid (sort invalid)})

(defn- realpath [p] (try (os/realpath p) ([_] nil)))

# A project's document, as Rust's FileSettingsStorage reads it: the file (after links) must
# stay inside the project root and be at most 4 MiB; here it must also be a regular file (a
# FIFO would block). A dangling link is no file. {:text t} or {:error e}; nil when absent.
(defn- read-project [cwd]
  (def path (string cwd "/" project-settings-file))
  (when-let [_ (os/lstat path)
             target (realpath path)]
    (def root (or (realpath cwd) cwd))
    (cond
      (not (string/has-prefix? (string root "/") target))
      {:error (string "Project settings path " path " resolves outside the project root " root)}
      (not= :file (os/stat target :mode)) {:error (string path " is not a regular file")}
      (let [text (with [f (file/open target :rb)] (file/read f (+ 1 max-project-bytes)))]
        (if (> (length (or text "")) max-project-bytes)
          {:error (string "Project settings file exceeds " max-project-bytes " bytes")}
          {:text (string (or text ""))})))))

# {:doc object?} or {:error e}: a document that is not a JSON object loads as empty.
(defn- decode [source]
  (cond
    (nil? source) {}
    (source :error) {:error (source :error)}
    (let [parsed (try (json-decode (source :text)) ([_] :bad))]
      (cond
        (= :bad parsed) {:error "not valid JSON"}
        (dictionary? parsed) {:doc parsed}
        {:error "not a JSON object"}))))

# Rust's deep_merge: objects merge key by key, anything else replaces.
(defn- deep-merge [base over]
  (def out (merge base))
  (eachp [k v] over
    (put out k (if (and (dictionary? v) (dictionary? (out k))) (deep-merge (out k) v) v)))
  out)

# Warnings already given by this process: each is said once.
(def- warned @{})

(defn warn-once [text]
  (unless (warned text)
    (put warned text true)
    (eprint "warning: " text)))

# The global scope as read at startup: {:path p :doc object? :error e?}.
(var- global-scope nil)
(defn- global-settings []
  (unless global-scope
    (def native (native/settings))
    (def path (string (native :dir) "/settings.json"))
    (def loaded (decode (if (native :error)
                          {:error (native :error)}
                          (when (native :text) {:text (native :text)}))))
    (set global-scope (merge loaded {:path path
                                     :error (when (loaded :error)
                                              (if (native :error) (loaded :error) (string path ": " (loaded :error))))})))
  global-scope)

# The model allowlist (models/allowlist.rs load_model_allowlist; global scope only): nil
# (unrestricted), {:patterns [..]} or {:unreadable why}. It fails closed on an unreadable
# global document or a present but malformed allowedModels; a list that trims to empty is
# unrestricted.
(defn model-allowlist []
  (def global (global-settings))
  (def raw (get-in global [:doc :allowedModels]))
  (cond
    (global :error) {:unreadable (global :error)}
    (nil? raw) nil
    (not (and (indexed? raw) (all string? raw)))
    {:unreadable "allowedModels is present but is not an array of strings"}
    (let [patterns (filter |(not (empty? $)) (map string/trim raw))]
      (unless (empty? patterns) {:patterns patterns}))))

# The effective settings for a working directory: {:default-provider :default-model
# :default-thinking :compaction {..}}. The warnings (unreadable files, ignored keys, invalid
# values) go to stderr, once each per process.
(defn load-settings [cwd]
  (def global (global-settings))
  (def project-path (string cwd "/" project-settings-file))
  (def project (decode (try (read-project cwd) ([e] {:error (string e)}))))
  (when (global :error)
    (warn-once (string "settings: " (global :error) "; the global settings are ignored")))
  (when (project :error)
    (warn-once (string "settings: "
                       (if (string/has-prefix? "Project" (project :error)) "" (string project-path ": "))
                       (project :error) "; the project settings are ignored")))
  (def scopes [[(global :path) (lenient (global :doc) :global)]
               [project-path (lenient (project :doc) :project)]])
  (def notes @[])
  (when-let [profile (os/getenv "PRIME_AGENT_PROFILE")]
    (unless (empty? profile)
      (array/push notes (string "the profile " profile " (PRIME_AGENT_PROFILE; profiles are not ported)"))))
  (each [path loaded] scopes
    (unless (empty? (loaded :ignored))
      (array/push notes (string "in " path ": " (string/join (loaded :ignored) ", "))))
    (unless (empty? (loaded :invalid))
      (array/push notes (string "invalid, so unset, in " path ": " (string/join (loaded :invalid) ", ")))))
  (unless (empty? notes)
    (warn-once (string "settings prime-odin does not use are ignored: " (string/join notes "; "))))
  (def merged (deep-merge (get-in scopes [0 1 :settings]) (get-in scopes [1 1 :settings])))
  {:default-provider (merged :defaultProvider)
   :default-model (merged :defaultModel)
   :default-thinking (when-let [level (merged :defaultThinkingLevel)] (keyword level))
   :compaction (or (merged :compaction) {})
   :auxiliary-model (when-let [m (merged :auxiliaryModel)]
                      (let [m (string/ascii-lower (string/trim m))] (unless (empty? m) m)))})

# --- the model ------------------------------------------------------------------------

(defn- same? [a b] (= (string/ascii-lower (string a)) (string/ascii-lower (string b))))

# [provider model] for a session (pa-cli print_runtime.rs select_model): --model wins, with
# --provider (the port does not infer a provider from a model id, and an explicit model
# never inherits the saved provider, as in Rust); without --model the settings'
# defaultModel applies unless --provider names another provider than defaultProvider
# (compared ignoring case), looked up in --provider, else defaultProvider. With neither, a
# defaultModel "provider/id" names a provider the registry knows, else the one provider
# whose catalog has that id. A defaultProvider alone chooses nothing, as in Rust (which then
# picks a preferred model; the port asks for --model). Within a provider, a defaultModel
# written "provider/id" is that id (Rust matches the id or provider/id).
(defn model-choice [settings registry provider model]
  (def saved-provider (settings :default-provider))
  (def saved-model (settings :default-model))
  (def known (keys (get registry :providers {})))
  (defn provider-named [name] (or (find |(same? $ name) known) (keyword (string/ascii-lower name))))
  (defn within [scope]
    (def prefix (string scope "/"))
    [scope (if (string/has-prefix? (string/ascii-lower prefix) (string/ascii-lower saved-model))
             (string/slice saved-model (length prefix))
             saved-model)])
  (cond
    model [provider model]
    (nil? saved-model) [provider nil]
    provider (if (and saved-provider (same? provider saved-provider)) (within provider) [provider nil])
    saved-provider (within (provider-named saved-provider))
    (let [slash (string/find "/" saved-model)
          prefix (when slash (find |(same? $ (string/slice saved-model 0 slash)) known))
          holders (filter |(find (fn [id] (same? id saved-model)) (keys (get-in registry [:models $] {}))) known)]
      (cond
        prefix (within prefix)
        (one? (length holders)) [(first holders) saved-model]
        [nil saved-model]))))

# The thinking level a session starts with (resolve_thinking_level): --thinking, else
# defaultThinkingLevel, else nil (Rust's default is medium; the port's is none, the
# provider's own default). :off stays :off here.
(defn thinking-choice [settings level] (or level (settings :default-thinking)))

# --- the model allowlist (models/allowlist.rs) ------------------------------------------

# {a,b} alternatives expanded (globset's alternation, not nested).
(defn- expand-braces [pattern]
  (if-let [open (string/find "{" pattern)
           close (string/find "}" pattern open)]
    (mapcat |(expand-braces (string (string/slice pattern 0 open) $ (string/slice pattern (+ 1 close))))
            (string/split "," (string/slice pattern (+ 1 open) close)))
    [pattern]))

# Glob tokens: a byte, :any (?), :star (*), or [negated ranges] for a [...] class; nil when
# the pattern is not a valid glob (an unclosed class or brace), which matches nothing.
(defn- glob-tokens [pattern]
  (def tokens @[])
  (var i 0)
  (var valid (not (or (string/find "{" pattern) (string/find "}" pattern))))
  (while (and valid (< i (length pattern)))
    (def c (pattern i))
    (cond
      (= c (chr "*")) (do (unless (= :star (last tokens)) (array/push tokens :star)) (++ i))
      (= c (chr "?")) (do (array/push tokens :any) (++ i))
      (= c (chr "\\")) (do (array/push tokens (get pattern (+ i 1) c)) (+= i 2))
      (= c (chr "["))
      (let [negated (index-of (get pattern (+ i 1)) [(chr "!") (chr "^")])
            start (+ i (if negated 2 1))
            close (string/find "]" pattern (+ start 1))]
        (if (nil? close)
          (set valid false)
          (let [body (string/slice pattern start close)
                ranges @[]]
            (var j 0)
            (while (< j (length body))
              (if (and (= (get body (+ j 1)) (chr "-")) (< (+ j 2) (length body)))
                (do (array/push ranges [(body j) (body (+ j 2))]) (+= j 3))
                (do (array/push ranges [(body j) (body j)]) (++ j))))
            (array/push tokens [(truthy? negated) ranges])
            (set i (+ close 1)))))
      (do (array/push tokens c) (++ i))))
  (when valid tokens))

(defn- glob-match? [tokens i s j]
  (if (= i (length tokens))
    (= j (length s))
    (let [t (tokens i)]
      (cond
        (= t :star) (or (glob-match? tokens (+ i 1) s j)
                        (and (< j (length s)) (glob-match? tokens i s (+ j 1))))
        (>= j (length s)) false
        (= t :any) (glob-match? tokens (+ i 1) s (+ j 1))
        (tuple? t) (let [[negated ranges] t
                         b (s j)
                         inside (truthy? (find (fn [[lo hi]] (<= lo b hi)) ranges))]
                     (and (not= negated inside) (glob-match? tokens (+ i 1) s (+ j 1))))
        (and (= t (s j)) (glob-match? tokens (+ i 1) s (+ j 1)))))))

# One pattern against a provider/model selector: case-insensitive, on the whole selector or
# the bare id; plain patterns match exactly, ones with * ? or [ as globs (globset: * also
# crosses /).
(defn- pattern-allows? [pattern selector]
  (def pattern (string/ascii-lower (string/trim pattern)))
  (def selector (string/ascii-lower selector))
  (def bare (if-let [slash (string/find "/" selector)] (string/slice selector (+ 1 slash)) selector))
  (cond
    (empty? pattern) false
    (not (some |(string/find $ pattern) ["*" "?" "["])) (or (= pattern selector) (= pattern bare))
    (some (fn [p] (when-let [tokens (glob-tokens p)]
                    (or (glob-match? tokens 0 selector 0) (glob-match? tokens 0 bare 0))))
          (expand-braces pattern))))

# nil when the allowlist lets provider/model through, else Rust's refusal.
(defn allowlist-refusal [allowlist provider model]
  (def selector (string provider "/" model))
  (cond
    (nil? allowlist) nil
    (allowlist :unreadable)
    (string "The daemon model allowlist could not be read (" (allowlist :unreadable) "); refusing to resolve model \""
            selector "\" — the daemon fails closed instead of bypassing the configured allowedModels policy. "
            "Fix settings.json and retry.")
    (some |(pattern-allows? $ selector) (allowlist :patterns)) nil
    (string "Model \"" selector "\" is blocked by the daemon model allowlist (settings \"allowedModels\"); "
            "the daemon never falls back to a different model. Allow it in the settings or pick an allowed model.")))

# Raises Rust's refusal unless the global allowlist lets provider/model through.
(defn assert-model-allowed [provider model]
  (when-let [refusal (allowlist-refusal (model-allowlist) provider model)] (error refusal)))

# --- the context budget (session_engine/compaction.rs) ----------------------------------

(def- default-reserve-tokens 16384)
(def- default-keep-recent-tokens 20000)
(def- default-threshold-percent 95)
(def- combined-limit-headroom-floor 4096)

# Rust's compaction_threshold: the window's percentage, raised to what retention needs
# (the kept tail, two summary reserves, the carried user messages and re-read files) and
# capped so the output budget and a reserve still fit the window.
(defn compaction-threshold [window max-output compaction]
  (def percent (let [p (compaction :thresholdPercent)] (if (percent? p) p default-threshold-percent)))
  (def reserve (or (compaction :reserveTokens) default-reserve-tokens))
  (def keep (or (compaction :keepRecentTokens) default-keep-recent-tokens))
  (def sizing (if (zero? window) 128000 window))
  (def requested (math/floor (* window (/ percent 100))))
  (def retention (+ keep (* 2 reserve) (min 20000 (div sizing 10)) (* 4 (min 5000 (div sizing 40))) 1))
  (min (max requested retention)
       (max 0 (- window max-output (max reserve combined-limit-headroom-floor)))))

# What the settings make of the context budget for a model ({:context :max-output} from the
# catalog, or nil): {} when they set nothing (the port's defaults hold), {:context-budget
# false} when compaction is off (or Rust's threshold is 0: no eviction), else the budget
# Rust's threshold gives (only for a model whose window the catalog knows: Rust never
# compacts an unknown window, the port keeps its default budget there), keepRecentTokens
# as :keep-recent and reserveTokens as :reserve (the summary calls' output, agent/loop.janet).
(defn context-limits [settings info]
  (def c (settings :compaction))
  (def window (get info :context))
  (cond
    (= false (c :enabled)) {:context-budget false}
    (not (some c [:thresholdPercent :reserveTokens :keepRecentTokens])) {}
    (let [budget (when window (compaction-threshold window (or (get info :max-output) 0) c))]
      (merge (if budget {:context-budget (if (pos? budget) budget false)} {})
             (if (c :keepRecentTokens) {:keep-recent (c :keepRecentTokens)} {})
             (if (c :reserveTokens) {:reserve (c :reserveTokens)} {})))))

# How a session compacts (Rust's compaction settings beside the threshold): strategy
# (:summary, or :stub: no model call), background-percent (Rust's
# get_compaction_background_percent: unset 85, 0 off; none for the stub strategy or with
# compaction off) and auxiliary-model (auxiliaryModel, lowercased; agent/assembly.janet
# resolves it).
(def- default-background-percent 85)

(defn compaction-choice [settings]
  (def c (settings :compaction))
  (def strategy (if (= "stub" (c :strategy)) :stub :summary))
  (def background (let [p (c :backgroundPercent)] (cond (nil? p) default-background-percent (percent? p) p)))
  {:compaction-strategy strategy
   :background-percent (unless (or (= strategy :stub) (= false (c :enabled))) background)
   :auxiliary-model (settings :auxiliary-model)})

# --- one session's choice ---------------------------------------------------------------

# What a new session in cwd runs with, the request's fields (the command line's, or a daemon
# prompt's) over the settings: request {:provider? :model? :reasoning? (a thinking level,
# :off included)}. Returns {:provider :model :reasoning (nil for none) :context-budget
# (tokens, false for no eviction, nil for the caller's default) :keep-recent? :reserve?
# :compaction-strategy :background-percent? :auxiliary-model?}. Raises
# when no model is chosen; the allowlist is checked where sessions open (agent/assembly.janet).
(defn session-choice [cwd registry request]
  (def settings (load-settings cwd))
  (def [provider model] (model-choice settings registry (request :provider) (request :model)))
  (unless model
    (error "no model: pass --model (with --provider), or set defaultModel in settings.json"))
  (unless provider
    (error (string "no provider for model " model ": pass --provider, or set defaultProvider in settings.json")))
  (def provider (keyword provider))
  (def level (thinking-choice settings (request :reasoning)))
  (merge {:provider provider :model model :reasoning (unless (= :off level) level)}
         (context-limits settings (provider-model registry provider model))
         (compaction-choice settings)))
