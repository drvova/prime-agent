# Settings (pa_core::settings): the global file `<agent dir>/settings.json`,
# the active profile's overlay and the project's
# `<cwd>/.prime/agent/settings.json`, layered global < profile < project.
#
# Loading is lenient, as the Rust release's: a known field whose value has the
# wrong type loads as unset (an object field that holds one wrong-typed member
# loads as unset whole), unknown keys are kept, and legacy shapes are migrated
# first. A project's file cannot select a process, an installer, packages or
# MCP servers; a few settings are read from the global file only. A file that
# cannot be read or parsed is a load error, recorded per scope, and a scope
# that failed to load is never written back. Writes change only the fields
# this manager set, under the Rust lock protocol, over the document as it is
# on disk then.

(import ./std/json :as json)
(import ./std/glob :as glob)
(import ./ai/models :as models)
(import ./locked_file :as locked)
(import ./profiles :as profiles)

(def config-dir "The project's settings directory, relative to its root." ".prime/agent")
(def- max-project-bytes (* 4 1024 1024))

# ------------------------------------------------------------------
# The schema: one spec per known field.
#
#   :bool :string :number :any   the JSON type
#   :uint :u32                   a non-negative integer (u64, u32)
#   :queue-mode                  "all" | "one-at-a-time" (also "oneAtATime")
#   :percent                     1-100, anything else unset (never a failure)
#   :background-percent          0 or 1-100, anything else unset
#   [:enum "a" ...]  [:or spec ...]  [:array spec]  [:map spec]
#   {:field spec}                an object; unknown members dropped
#   [:req spec]                  (inside an object) a required member

(def thinking-levels ["off" "minimal" "low" "medium" "high" "xhigh" "max"])
(def web-search-providers
  ["auto" "serper" "eco" "brave" "tavily" "exa" "kagi" "perplexity" "parallel" "jina"
   "firecrawl" "searxng" "duckduckgo" "startpage" "mojeek" "ecosia" "hackernews" "public"])
(def- limit [:or :number :string])

(def schema
  "Every known settings field and its spec."
  {:onboardingShown :bool :onboardingCompleted :bool :defaultProvider :string :defaultModel :string
   :subagentDefaultModel :string :subagentMaxConcurrent :u32 :recentModels [:array :string]
   :favoriteModels [:array :string] :auxiliaryModel :string
   :defaultThinkingLevel [:enum ;thinking-levels] :defaultServiceTier :string :rlmMaxDepth :uint
   :idleEvictionMinutes :any
   # The Rust names serialize WebSocket as "web-socket"; the same spellings load here.
   :transport [:enum "auto" "sse" "web-socket" "websocket-cached"]
   :steeringMode :queue-mode :followUpMode :queue-mode :theme :string
   :compaction {:enabled :bool :thresholdPercent :percent :reserveTokens :uint :keepRecentTokens :uint
                :agentCallable :bool :strategy [:enum "summary" "stub"]
                :backgroundPercent :background-percent :native :bool}
   :contextThinning {:enabled :bool :thresholdPercent :number :ceilingTokens :uint
                     :keepRecentRounds :uint :minChars :uint}
   :spendLine {:enabled :bool :maxCallsPerTurn :uint}
   :costLimits {:perSession :number :perDay :number}
   :contextEdits {:enabled :bool}
   :autoRefine {:enabled :bool :turnInterval :uint :compact :bool :cooldownMs :uint
                :everyTurn :bool :sharedPrefix :bool}
   :harnessRefinements :bool
   :agentTraces {:enabled :bool}
   :telemetry {:enabled :bool :noticeShown :bool :localMirror :bool}
   :branchSummary {:reserveTokens :uint :skipPrompt :bool}
   :retry {:enabled :bool :maxRetries :uint :baseDelayMs :uint
           :failover {:enabled :bool :maxRetries :uint :baseDelayMs :uint :maxDelayMs :uint}
           :provider {:timeoutMs :uint :maxRetryDelayMs :uint
                      :waitForUsage {:enabled :bool :baseDelayMs :uint :maxDelayMs :uint
                                     :maxAttempts :uint :maxWaitMs :uint :pauseUntilReset :bool
                                     :maxPauseMs :uint :maxParks :uint}}}
   :providerBackupModel :string :imageModel :string
   :pythonCellTimeoutMs :uint :kernelCellStepBudget :uint :kernelHostConcurrency :u32
   :kernelMergedJobNotices :bool :speculativeLaunch :bool :autoDelegateLargeReads :bool
   :autoDelegateLargeReadsTokens :uint
   :autonomous {:maxContinuations limit :maxTurns limit :maxTokens limit :timeoutMs limit}
   :shellPath :string :shell :string :transcriptStore :string :kernelBackend :string :daemon :string
   :quietStartup :bool :shellCommandPrefix :string :npmCommand [:array :string]
   :mcpServers [:map :any] :mcpCatalogSources [:array :string]
   :mcpPromptDocs [:enum "off" "catalog" "full"]
   :packages [:array :any] :skills [:array :string] :prompts [:array :string] :themes [:array :string]
   :enableSkillCommands :bool :bundledSkills {:websearch :bool}
   :webSearchProvider [:enum ;web-search-providers] :enableBuiltinSkills :bool
   :terminal {:showImages :bool :clearOnShrink :bool :showTerminalProgress :bool :fullscreenMouse :bool
              :notifyOnTurnEnd [:enum "off" "bell" "notification"]}
   :images {:autoResize :bool :blockImages :bool :maxInContext :uint}
   :enabledModels [:array :string] :allowedModels [:array :string] :treeFilterMode :string
   :chatDetail :string :thinkingBudgets {:minimal :uint :low :uint :medium :uint :high :uint}
   :editorPaddingX :uint :composerHintUses :uint :autocompleteMaxVisible :uint
   :showHardwareCursor :bool :emojiShortcodes :bool
   :markdown {:codeBlockIndent :string :mermaid [:enum "off" "final" "streaming"]}
   :warnings {:anthropicExtraUsage :bool}
   :sessionDir :string :requestTiming :bool :nestedContextFiles :bool :todoReminders :bool
   :todoRemindersMax :u32 :todoEager [:enum "default" "preferred" "always"]
   :cacheRetention [:enum "short" "long"] :cacheWarming [:enum "off" "active" "idle"]
   :geminiExplicitCache :bool :loopGuard {:enabled :bool :sensitivity [:enum "auto" "exact" "semantic"]}
   :replCanRestoreCheckpoints :bool :replCanChangeEffort :bool
   :providerLimits [:map {:maxConcurrent :u32}] :maskSecrets :bool
   :web {:crawl {:respectRobotsTxt :bool :userAgent :string :rotateUserAgent :bool
                 :headers [:map :string] :cookies :string :proxies [:array :string]
                 :stealth :bool :fingerprint :bool
                 :auth {:username [:req :string] :password [:req :string]}
                 :ai {:endpoint :string :model :string :keyFrom :string}}}
   # The Janet port's own session settings.
   :autoCompaction :bool :compactionThreshold :number :compactionKeepTokens :uint
   :cellTimeout :number :maxSteps :uint :catalogUrl :string :models [:array :any] :checkpoints :bool})

(def project-ignored
  "Fields a project's file may hold but never selects through an effective read."
  [:shellPath :shell :transcriptStore :kernelBackend :daemon :shellCommandPrefix :npmCommand
   :packages :mcpServers :mcpCatalogSources])

(def global-only
  "Fields read from the global file only: a repository cannot change them."
  [:allowedModels :costLimits :rlmMaxDepth :idleEvictionMinutes :harnessRefinements
   :webSearchProvider :composerHintUses :replCanRestoreCheckpoints :replCanChangeEffort
   :providerLimits :maskSecrets :web :subagentMaxConcurrent])

(defn valid-percent?
  "A compaction percentage: a finite number from 1 to 100."
  [x]
  (and (number? x) (<= 1 x 100)))

(defn- uint? [x max]
  (and (number? x) (= x (math/floor x)) (>= x 0) (<= x max)))

(defn- coerce
  ```The value conformed to `spec`: [value] (value nil when it loads as
  unset), or nil when it has the wrong type.```
  [spec v]
  (cond
    (= spec :any) [v]
    (= spec :bool) (when (boolean? v) [v])
    (= spec :string) (when (string? v) [v])
    (= spec :number) (when (number? v) [v])
    (= spec :uint) (when (uint? v 18446744073709551615) [v])
    (= spec :u32) (when (uint? v 4294967295) [v])
    (= spec :queue-mode) (case v
                           "all" ["all"]
                           "one-at-a-time" ["one-at-a-time"]
                           "oneAtATime" ["one-at-a-time"])
    (= spec :percent) [(when (valid-percent? v) v)]
    (= spec :background-percent) [(when (or (= v 0) (valid-percent? v)) v)]
    (dictionary? spec)
    (when (dictionary? v)
      (def out @{})
      (var ok true)
      (eachp [k s] spec
        (def required (and (indexed? s) (= (first s) :req)))
        (def x (get v k))
        (if (or (nil? x) (= x :null))
          (when required (set ok false))
          (if-let [r (coerce (if required (s 1) s) x)]
            (when (not (nil? (r 0))) (put out k (r 0)))
            (set ok false))))
      (when ok [(table/to-struct out)]))
    (case (first spec)
      :enum (when (index-of v (slice spec 1)) [v])
      :or (some |(coerce $ v) (slice spec 1))
      :array (when (indexed? v)
               (def items (map |(coerce (spec 1) $) v))
               (when (all |(and $ (not (nil? ($ 0)))) items)
                 [(tuple/slice (map first items))]))
      :map (when (dictionary? v)
             (def out @{})
             (var ok true)
             (eachp [k x] v
               (def r (if (= (spec 1) :any) [x] (coerce (spec 1) x)))
               (if (and r (not (nil? (r 0)))) (put out k (r 0)) (set ok false)))
             (when ok [(table/to-struct out)]))
      (errorf "settings: unknown spec %v" spec))))

(defn lenient
  ```A settings document (decoded JSON) as settings: each known field conformed
  independently (a wrong-typed one, or null, is unset), unknown keys kept.
  Anything but an object is no settings.```
  [doc]
  (if (dictionary? doc)
    (table/to-struct
      (tabseq [[k v] :pairs doc
               :unless (= v :null)
               :let [spec (schema k)
                     r (if spec (coerce spec v) [v])]
               :when (and r (not (nil? (r 0))))]
        k (r 0)))
    {}))

(defn migrate
  ```Rewrite an earlier release's shapes in a raw document (a table): queueMode,
  websockets, the skills object, retry.maxDelayMs, a boolean telemetry and a
  markdown that is not an object. Returns the table.```
  [document]
  (when-let [q (document :queueMode)]
    (put document :queueMode nil)
    (unless (has-key? document :steeringMode) (put document :steeringMode q)))
  (unless (has-key? document :transport)
    (def w (document :websockets))
    (put document :websockets nil)
    (when (boolean? w) (put document :transport (if w "websocket" "sse"))))
  (when (has-key? document :skills)
    (def skills (document :skills))
    (put document :skills nil)
    (if (dictionary? skills)
      (do
        (when (and (has-key? skills :enableSkillCommands) (nil? (document :enableSkillCommands)))
          (put document :enableSkillCommands (skills :enableSkillCommands)))
        (def dirs (skills :customDirectories))
        (when (and (indexed? dirs) (not (empty? dirs)))
          (put document :skills dirs)))
      (put document :skills skills)))
  (when (dictionary? (document :retry))
    (def retry (merge @{} (document :retry)))
    (def delay (retry :maxDelayMs))
    (put retry :maxDelayMs nil)
    (when (number? delay)
      (def provider (if (dictionary? (retry :provider)) (merge @{} (retry :provider)) @{}))
      (unless (has-key? provider :maxRetryDelayMs) (put provider :maxRetryDelayMs delay))
      (put retry :provider (table/to-struct provider)))
    (put document :retry (table/to-struct retry)))
  (def telemetry (document :telemetry))
  (cond
    (boolean? telemetry) (put document :telemetry {:enabled telemetry})
    (and (not (nil? telemetry)) (not (dictionary? telemetry))) (put document :telemetry nil))
  (when (and (has-key? document :markdown) (not (dictionary? (document :markdown))))
    (put document :markdown nil))
  document)

(defn deep-merge
  ```The `over` settings layered on `base`: nested objects merge, arrays and
  scalars replace, an unset (nil or null) value never overrides.```
  [base over]
  (def out (merge @{} base))
  (eachp [k v] over
    (unless (or (nil? v) (= v :null))
      (def existing (out k))
      (put out k (if (and (dictionary? existing) (dictionary? v)) (deep-merge existing v) v))))
  (table/to-struct out))

# ------------------------------------------------------------------
# The manager

(defn- project-target
  ```The project's settings file, links resolved; refused when it resolves
  outside the project (a save would copy that file's content into it).```
  [cwd]
  (def path (string cwd "/" config-dir "/settings.json"))
  (def root (or (try (os/realpath cwd) ([_] nil)) cwd))
  (if-let [real (try (os/realpath path) ([_] nil))]
    (if (or (= real root) (string/has-prefix? (string root "/") real))
      real
      (errorf "Project settings path %s resolves outside the project root %s" path root))
    path))

(defn- scope-path [m scope]
  (case scope
    :global (string (m :dir) "/settings.json")
    # Without a working directory there is no project file.
    :project (when-let [cwd (m :cwd)] (project-target cwd))))

(defn- read-scope
  "A scope's text, nil when it has no file; raises when it cannot be read."
  [m scope]
  (def path (scope-path m scope))
  (when (and path (os/stat path))
    (def text (slurp path))
    (when (and (= scope :project) (> (length text) max-project-bytes))
      (errorf "Project settings file exceeds %d bytes" max-project-bytes))
    text))

(defn- load-scope
  "A scope as {:settings :raw :error}, recording a load error in (m :errors)."
  [m scope]
  (def loaded
    (try
      (if-let [text (read-scope m scope)]
        (let [raw (json/decode text)
              migrated (if (dictionary? raw) (table/to-struct (migrate (merge @{} raw))) raw)]
          {:settings (lenient migrated) :raw migrated})
        {:settings {}})
      ([err] {:settings {} :error (string err)})))
  (when-let [e (loaded :error)] (array/push (m :errors) {:scope scope :message e}))
  (if (= scope :project)
    (merge loaded {:settings (table/to-struct (tabseq [[k v] :pairs (loaded :settings)
                                                       :unless (index-of k project-ignored)]
                                                k v))})
    loaded))

(defn- load-profile-overlay [m]
  (if-let [name (m :profile)]
    (try
      (if-let [p (profiles/load-profile (m :dir) name)]
        (lenient (table/to-struct (migrate (merge @{} (p :settings)))))
        {})
      ([err] (array/push (m :errors) {:scope :global :message (string err)}) {}))
    {}))

(defn- relayer [m]
  (put m :merged (deep-merge (deep-merge (deep-merge (m :global) (m :profile-overlay)) (m :project))
                             (m :overrides))))

(defn reload
  "Read every scope again (pending changes are dropped)."
  [m]
  (array/clear (m :errors))
  (def g (load-scope m :global))
  (def p (load-scope m :project))
  (merge-into m {:global (g :settings) :global-raw (g :raw) :global-error (g :error)
                 :project (p :settings) :project-raw (p :raw) :project-error (p :error)
                 :profile-overlay (load-profile-overlay m) :pending @{}})
  (relayer m)
  m)

(defn open
  ```A settings manager for agent dir `dir`: the global file, the project of
  `cwd` (none without one) and the profile named `profile` (none when nil).
  Load problems are in (m :errors) as {:scope :message}.```
  [dir &named cwd profile]
  (reload @{:dir dir :cwd cwd :profile profile :errors @[] :overrides {}}))

(defn apply-overrides
  "Runtime overrides (CLI flags) layered on top; never written."
  [m overrides]
  (put m :overrides (deep-merge (m :overrides) overrides))
  (relayer m)
  m)

(defn- path-keys [path] (map keyword (string/split "." path)))

(defn- in-path [v ks] (reduce (fn [x k] (when (dictionary? x) (get x k))) v ks))

(defn- with-path
  "`st` with the value at keys `ks` set (nil removes it); parents made as needed."
  [st ks v]
  (def k (first ks))
  (if (= 1 (length ks))
    (table/to-struct (put (merge @{} st) k v))
    (let [child (get st k)]
      (table/to-struct (put (merge @{} st) k (with-path (if (dictionary? child) child {}) (slice ks 1) v))))))

(def defaults
  "The value a getter answers for a setting no scope sets (the Rust getters' defaults)."
  {"compaction.enabled" true "compaction.strategy" "summary" "steeringMode" "all"
   "followUpMode" "one-at-a-time" "transport" "auto" "requestTiming" false
   "nestedContextFiles" true "todoEager" "default" "cacheRetention" "short"
   "mcpPromptDocs" "catalog" "cacheWarming" "active" "geminiExplicitCache" true
   "markdown.codeBlockIndent" "  " "markdown.mermaid" "streaming" "terminal.fullscreenMouse" true
   "terminal.showImages" true "terminal.clearOnShrink" false "terminal.showTerminalProgress" false
   "terminal.notifyOnTurnEnd" "off" "branchSummary.skipPrompt" false "agentTraces.enabled" false
   "harnessRefinements" true "images.autoResize" true "images.blockImages" false
   "enableSkillCommands" true "enableBuiltinSkills" true "showHardwareCursor" false
   "emojiShortcodes" true "editorPaddingX" 0 "composerHintUses" 0 "autocompleteMaxVisible" 8
   "quietStartup" false "retry.enabled" true "webSearchProvider" "auto"
   "replCanRestoreCheckpoints" true "replCanChangeEffort" true "maskSecrets" true
   "contextEdits.enabled" true "spendLine.enabled" true "kernelMergedJobNotices" true
   "speculativeLaunch" true "autoDelegateLargeReads" false "autoDelegateLargeReadsTokens" 8000
   "kernelHostConcurrency" 8 "kernelCellStepBudget" 500000000000 "subagentMaxConcurrent" 16
   "todoReminders" true "contextThinning.enabled" false "loopGuard.enabled" true})

(defn get-setting
  ```The effective value at dotted `path` ("compaction.enabled"), else its
  default. A global-only field reads the global file.```
  [m path]
  (def ks (path-keys path))
  (def v (in-path (if (index-of (first ks) global-only) (m :global) (m :merged)) ks))
  (if (nil? v) (get defaults path) v))

(defn- settings-document
  "The scope's current document to write over; raises when it is malformed."
  [text]
  (def v (try (json/decode (or text "{}"))
           ([err] (errorf "parsing settings.json; settings not saved: %s" err))))
  (unless (dictionary? v) (error "settings.json must contain a JSON object; settings not saved"))
  (migrate (merge @{} v)))

(defn- label [scope] (if (= scope :global) "Global" "Project"))

(defn- save-global
  "Write the pending global fields over the file as it is now."
  [m]
  (relayer m)
  (if-let [e (m :global-error)]
    (array/push (m :errors) {:scope :global
                             :message (string "Global settings not saved: settings file failed to load: " e)})
    (let [path (scope-path m :global)]
      (locked/make-dirs (m :dir))
      (locked/with-lock path
        (fn []
          (var doc (table/to-struct (settings-document (when (os/stat path) (slurp path)))))
          (eachk field (m :pending)
            (def ks (path-keys field))
            (set doc (with-path doc ks (in-path (m :global) ks))))
          (locked/write-private path (locked/pretty-json doc))
          (put m :global-raw doc)))
      (put m :pending @{})))
  m)

(defn set-global
  ```Set the global setting at dotted `path` to `v` (nil clears it) and save:
  only that field changes in the file. Raises when `v` is not a value the
  field takes, or the file cannot be written.```
  [m path v]
  (def ks (path-keys path))
  (unless (nil? v)
    (def spec (reduce (fn [s k] (when (dictionary? s) (get s k))) schema ks))
    (unless spec (errorf "settings: unknown setting %s" path))
    (def r (coerce spec v))
    (unless (and r (not (nil? (r 0)))) (errorf "settings: %s: %j is not a valid value" path v)))
  (put m :global (with-path (m :global) ks v))
  (put (m :pending) path true)
  (save-global m))

(defn persist-field
  ```Write top-level `field` of `scope`'s file (:global or :project) to `v`,
  over the document as it is now; a failure is recorded in (m :errors), never
  raised. Project packages are kept in the file but never take effect.```
  [m scope field v]
  (if-let [e (m (if (= scope :global) :global-error :project-error))]
    (array/push (m :errors) {:scope scope
                             :message (string (label scope) " settings not saved: settings file failed to load: " e)})
    (try
      (let [path (scope-path m scope)]
        (unless path (error "Project settings not saved: no project directory"))
        (locked/make-dirs (locked/parent-dir path))
        (locked/with-lock path
          (fn []
            (def doc (settings-document (when (os/stat path) (slurp path))))
            (put doc field v)
            (def text (locked/pretty-json doc))
            (when (and (= scope :project) (> (length text) max-project-bytes))
              (errorf "Project settings file exceeds %d bytes" max-project-bytes))
            (locked/write-private path text))))
      ([err] (array/push (m :errors) {:scope scope :message (string err)}))))
  (def key (if (= scope :global) :global :project))
  (unless (and (= scope :project) (index-of field project-ignored))
    (put m key (with-path (m key) [field] v)))
  (when (= scope :project)
    (put m :project-raw (with-path (if (dictionary? (m :project-raw)) (m :project-raw) {}) [field] v)))
  (relayer m))

(defn record-model-use
  "Put `provider/model` first in recentModels (at most 20), pending the next save."
  [m provider model]
  (def key (string provider "/" model))
  (def recent (take 20 (distinct [key ;(get-in m [:global :recentModels] [])])))
  (put m :global (with-path (m :global) [:recentModels] (tuple/slice recent)))
  (put (m :pending) "recentModels" true))

(defn set-default-model-and-provider
  "Persist the default provider and model, and record the model's use."
  [m provider model]
  (put m :global (with-path (with-path (m :global) [:defaultProvider] provider) [:defaultModel] model))
  (record-model-use m provider model)
  (put (m :pending) "defaultProvider" true)
  (put (m :pending) "defaultModel" true)
  (save-global m))

# ------------------------------------------------------------------
# Getters with rules beyond a default

(defn compaction-threshold-percent
  "compaction.thresholdPercent, 95 when unset or invalid."
  [m]
  (def v (get-in m [:merged :compaction :thresholdPercent]))
  (if (valid-percent? v) v 95))

(defn set-compaction-threshold-percent
  "Persist compaction.thresholdPercent; refuses a value outside 1-100."
  [m percent]
  (unless (and (valid-percent? percent) (not (nan? percent)))
    (error "Auto-compact threshold must be a number from 1 to 100 percent"))
  (set-global m "compaction.thresholdPercent" percent))

(defn compaction-background-percent
  "compaction.backgroundPercent: 85 when unset, nil when turned off (0)."
  [m]
  (def v (get-in m [:merged :compaction :backgroundPercent]))
  (cond (nil? v) 85 (valid-percent? v) v nil))

(defn idle-eviction
  ```idleEvictionMinutes (global): [:minutes n] for a positive whole number,
  :off for "off" or "none", else :adaptive.```
  [m]
  (def v (get-in m [:global :idleEvictionMinutes]))
  (cond
    (index-of v ["off" "none"]) :off
    (and (number? v) (pos? v) (= v (math/floor v))) [:minutes v]
    :adaptive))

(defn telemetry-enabled
  "Telemetry is on only when every scope (and the overrides) leaves it on."
  [m]
  (all |(not= false (get-in m [$ :telemetry :enabled])) [:global :project :overrides]))

(defn todo-reminders-max
  "todoRemindersMax (3 when unset), 0 when todoReminders is off."
  [m]
  (if (= false (get-in m [:merged :todoReminders])) 0 (get-in m [:merged :todoRemindersMax] 3)))

(defn tree-filter-mode
  "treeFilterMode, user-only when unset or not a known mode."
  [m]
  (def v (get-in m [:merged :treeFilterMode]))
  (if (index-of v ["default" "no-tools" "user-only" "labeled-only" "all"]) v "user-only"))

(defn chat-detail
  "chatDetail, overview unless it is details or all."
  [m]
  (def v (get-in m [:merged :chatDetail]))
  (if (index-of v ["details" "all"]) v "overview"))

(defn onboarding-shown
  "onboardingShown, with the earlier onboardingCompleted as its fallback."
  [m]
  (def v (get-in m [:merged :onboardingShown]))
  (if (nil? v) (= true (get-in m [:merged :onboardingCompleted])) v))

(defn model-ref
  "A model reference setting (subagentDefaultModel, imageModel) trimmed; nil when blank."
  [m field]
  (when-let [v (get-in m [:merged field])]
    (def t (string/trim v))
    (unless (empty? t) t)))

(defn service-tier
  "defaultServiceTier as one of auto default flex scale priority (default otherwise)."
  [m]
  (def v (when-let [t (get-in m [:merged :defaultServiceTier])] (string/ascii-lower (string/trim t))))
  (if (index-of v ["auto" "flex" "scale" "priority" "default"]) v "default"))

(defn loop-guard
  "The loop guard level: :off when disabled, :exact or :semantic when named, nil (the family's default) otherwise."
  [m]
  (def lg (get-in m [:merged :loopGuard] {}))
  (cond
    (= false (lg :enabled)) :off
    (= "exact" (lg :sensitivity)) :exact
    (= "semantic" (lg :sensitivity)) :semantic
    nil))

(defn session-dir
  "sessionDir with a leading ~ expanded against `home`; nil when unset."
  [m home]
  (when-let [d (get-in m [:merged :sessionDir])]
    (cond
      (= d "~") home
      (string/has-prefix? "~/" d) (string home (string/slice d 1))
      d)))

(defn model-allowlist
  ```The model allowlist (global allowedModels): [:unrestricted],
  [:allowed patterns], or [:unreadable reason] when the global file failed to
  load or holds an allowedModels that is not a list of strings (a guardrail
  fails closed).```
  [m]
  (def raw (m :global-raw))
  (def present (and (dictionary? raw) (get raw :allowedModels)))
  (cond
    (m :global-error) [:unreadable (m :global-error)]
    (and (not (nil? raw)) (not (dictionary? raw))) [:unreadable "the global settings document is not a JSON object"]
    (and present (not= present :null)
         (not (and (indexed? present) (all string? present))))
    [:unreadable "allowedModels is present but is not an array of strings"]
    (let [patterns (filter |(not (empty? $)) (map string/trim (get-in m [:global :allowedModels] [])))]
      (if (empty? patterns) [:unrestricted] [:allowed (tuple/slice patterns)]))))

(defn model-allowed?
  ```Whether `selector` ("provider/id") is allowed by `patterns`: a pattern
  equals the selector or its bare id, or (with * ? [) globs either, ignoring
  case.```
  [selector patterns]
  (def sel (string/ascii-lower selector))
  (def bare (if-let [cut (string/find "/" sel)] (string/slice sel (inc cut)) sel))
  (truthy?
    (some (fn [pattern]
            (def p (string/ascii-lower (string/trim pattern)))
            (cond
              (empty? p) false
              (not (some |(string/find $ p) ["*" "?" "["])) (or (= p sel) (= p bare))
              (try (let [g (glob/compile p :literal-separator false)] (or (g sel) (g bare)))
                ([_] false))))
          patterns)))

# ------------------------------------------------------------------
# The effective settings a session runs with

(def session-defaults
  "The Janet session's own settings when no file sets them."
  {:defaultModel "claude-sonnet-5-5" :autoCompaction true :compactionThreshold 0.8
   :compactionKeepTokens 20000 :cellTimeout 300 :maxSteps 50 :checkpoints true})

(defn load
  ```The effective settings for a session in `cwd` under agent dir `dir` (with
  profile `profile`): the layered settings, the session defaults, the Rust
  names of the compaction settings mapped onto the session's, the global
  allowedModels and the :model-allowlist. A file that fails to load is an
  error naming it.```
  [dir &opt cwd &named profile]
  (def m (open dir :cwd cwd :profile profile))
  (unless (empty? (m :errors))
    (def e (first (m :errors)))
    (errorf "settings: %s: %s" (scope-path m (e :scope)) (e :message)))
  (def s (merge session-defaults (m :merged)))
  (def compaction (get s :compaction {}))
  (put s :allowedModels (get-in m [:global :allowedModels]))
  (put s :model-allowlist (model-allowlist m))
  (unless (nil? (compaction :enabled)) (put s :autoCompaction (compaction :enabled)))
  (when-let [p (compaction :thresholdPercent)] (put s :compactionThreshold (/ p 100)))
  (when-let [k (compaction :keepRecentTokens)] (put s :compactionKeepTokens k))
  (table/to-struct s))

(defn shell-choice
  ```The shell `bash` runs on, from the global file only: {:kind :builtin},
  or {:kind :system :path program} when `"shell": "system"` says so or
  `shellPath` names a program (unless `"shell": "builtin"` says otherwise).
  The system shell is `shellPath`, else /bin/sh.```
  [dir]
  (def global (get (open dir) :global))
  (def path (global :shellPath))
  (case (global :shell)
    "builtin" {:kind :builtin}
    "system" {:kind :system :path (or path "/bin/sh")}
    nil (if path {:kind :system :path path} {:kind :builtin})
    (errorf "settings: %s/settings.json: shell must be \"builtin\" or \"system\", not %q" dir (global :shell))))

(defn cost-limits
  ```The spending caps, {:per-session dollars :per-day dollars}, read from the
  global file only (a repository cannot raise them); a cap that is not a
  positive number is no cap.```
  [dir]
  (def raw (get (open dir) :global))
  (defn positive [x] (when (and (number? x) (pos? x) (< x math/inf)) x))
  (table/to-struct @{:per-session (positive (get-in raw [:costLimits :perSession]))
                     :per-day (positive (get-in raw [:costLimits :perDay]))}))

(defn register-models
  "Add the settings' extra catalog entries not already known."
  [s]
  (each m (get s :models [])
    (def entry (models/model-spec! (merge m {:provider (keyword (get m :provider ""))})))
    (unless (find |(= ($ :id) (entry :id)) models/catalog) (models/register entry))))

(defn assert-model-allowed
  ```Raise unless the settings' allowlist allows `model-id` (matched as
  provider/id and as the bare id); returns the id.```
  [s model-id]
  (def model (models/find-model model-id))
  (def selector (string (model :provider) "/" model-id))
  (def allowlist (or (s :model-allowlist)
                     (if-let [a (s :allowedModels)] [:allowed a] [:unrestricted])))
  (case (allowlist 0)
    :unreadable
    (errorf "The daemon model allowlist could not be read (%s); refusing to resolve model \"%s\" — the daemon fails closed instead of bypassing the configured allowedModels policy. Fix settings.json and retry."
            (allowlist 1) selector)
    :allowed
    (unless (model-allowed? selector (allowlist 1))
      (errorf "Model \"%s\" is blocked by the daemon model allowlist (settings \"allowedModels\"); the daemon never falls back to a different model. Allow it in the settings or pick an allowed model."
              selector)))
  model-id)
