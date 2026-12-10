# What a run starts from (pa-cli `lib.rs`, `mode.rs`, `initial_message.rs`,
# `file_processor.rs`, `piped_stdin.rs`): the execution mode, the checks the
# flags must pass together, the session a run opens, the model its
# --provider/--model name, the launch options a new session keeps, and the
# first prompt built from piped stdin, @file arguments and the first message.

(import ../ai/models :as models)
(import ../ai/resolver :as resolver)
(import ../profiles :as profiles)
(import ./args :as args)
(import ../attach :as attach)

(defn app-mode
  ```The execution mode: --mode's daemon, rpc, acp or json; else print with
  -p or when standard input is not a terminal; else the interactive TUI.```
  [parsed stdin-tty]
  (def m (parsed :mode))
  (cond
    (index-of m ["daemon" "rpc" "acp" "json"]) m
    (or (parsed :print) (not stdin-tty)) "print"
    "interactive"))

(defn check
  ```The refusal a parsed run gets before it starts (as `Error: <text>`), or
  nil: flag combinations the Rust release refuses, and the profile, which
  must exist.```
  [parsed mode agent-dir env]
  (cond
    (and (parsed :resume-bare) (not= mode "interactive"))
    "--resume without a session selector requires an interactive terminal"
    (and (index-of mode ["rpc" "daemon" "acp"]) (not (empty? (parsed :file-args))))
    "@file arguments are not supported in RPC, daemon, or ACP mode"
    (parsed :fork)
    (let [conflicts (filter truthy? [(when (parsed :continue) "--continue")
                                     (when (or (parsed :resume) (parsed :resume-bare)) "--resume")
                                     (when (parsed :no-session) "--no-session")])]
      (unless (empty? conflicts) (string "--fork cannot be combined with " (string/join conflicts ", "))))
    (and (parsed :api-key) (nil? (parsed :model)) (nil? (parsed :provider)) (nil? (parsed :models)))
    "--api-key requires a model to be specified via --model, --provider/--model, or --models"
    (when-let [name (or (parsed :profile) (let [v (get env profiles/env-var "")] (unless (empty? (string/trim v)) v)))]
      (def [ok r] (protect (profiles/load-profile agent-dir name)))
      (cond (not ok) (string r)
            (nil? r) (string "profile '" name "' does not exist; /profile new " name " saves one")))))

(defn model-selection
  ```The model a run asks for, as {:model ref :thinking level :entry custom
  :scoped [...]}: --model resolved with --provider by
  pa-core's resolve_cli_model (src/ai/resolver.janet: patterns, a
  `:<level>` suffix, a custom id for a known provider, registered in the
  catalog as :entry with its warning passed to `warn`); --provider alone
  takes the provider's first catalog model; else, unless the run continues
  a session (`continuing`), the --models scope's entry for `default-model`
  ("provider/id", the settings' default) or its first. :scoped is the
  --models list in session.set_scoped_models's shape. :model nil: the
  settings' default. Raises the resolver's refusal.```
  [parsed &named continuing default-model warn]
  (def warn (or warn eprint))
  (def scope (when (parsed :models)
               (resolver/resolve-scope (parsed :models) models/catalog |(warn (string "Warning: " $)))))
  (def scoped (when scope
                (tuple/slice (map |(table/to-struct @{:model {:provider (string (get-in $ [:model :provider])) :id (get-in $ [:model :id])}
                                         :thinkingLevel ($ :thinking)})
                     scope))))
  (def given (parsed :provider))
  (cond
    (parsed :model)
    (let [r (resolver/resolve-cli-model given (parsed :model) models/catalog)]
      (when (r :error) (error (r :error)))
      (when (r :warning) (warn (string "Warning: " (r :warning))))
      (def m (r :model))
      (def custom (not (find |(= $ m) models/catalog)))
      (table/to-struct
        # An exact reference is kept as written (a record names "faux" as given).
        @{:model (cond custom (models/adopt m)
                       (and (nil? given) (= m (try (models/find-model (parsed :model)) ([_] nil)))) (parsed :model)
                       (string (m :provider) "/" (m :id)))
          :thinking (r :thinking) :scoped scoped
          :entry (when custom (merge m {:provider (string (m :provider))}))}))
    given
    (let [entry (find |(= (string/ascii-lower (string ($ :provider))) (string/ascii-lower given)) models/catalog)]
      (unless entry
        (errorf "Unknown provider \"%s\". Use \"prime-agent model list\" to see available providers/models." given))
      {:model (string (entry :provider) "/" (entry :id)) :scoped scoped})
    (and scope (not (empty? scope)) (not continuing))
    (let [pick (or (find |(= default-model (string (get-in $ [:model :provider]) "/" (get-in $ [:model :id]))) scope)
                   (first scope))]
      (table/to-struct @{:model (string (get-in pick [:model :provider]) "/" (get-in pick [:model :id]))
                         :thinking (pick :thinking) :scoped scoped}))
    (table/to-struct @{:scoped scoped})))

(defn key-overrides
  ```The run's --api-key, as the provider -> key table a session holds in
  memory: for --provider, else the provider of the model it names. nil
  without --api-key.```
  [parsed model]
  (when-let [k (parsed :api-key)]
    (def provider (or (parsed :provider) (string ((models/find-model model) :provider))))
    {provider k}))

(defn launch-options
  ```The launch options a new session keeps (src/session.janet `open`), from
  parsed flags: the profile (else PRIME_AGENT_PROFILE in `env`), prompt and
  resource flags resolved against `cwd`, the reasoning level (--thinking,
  else a `:<level>` the model selection named), the autonomous run, the
  goal, and from `selection` (`model-selection`) a custom model's entry
  and the --models scope; `pin` is the named credential the session is
  pinned to (`credential-pin`) and `session-dir` where its transcript is
  addressed (`session-dir`).```
  [parsed cwd env &named selection pin session-dir]
  (defn local [p] (if (or (string/has-prefix? "/" p) (string/has-prefix? "~" p)
                          (some |(string/has-prefix? $ p) ["npm:" "git:" "github:" "http:" "https:" "ssh:"]))
                    p (string cwd "/" p)))
  (def profile (or (parsed :profile) (let [v (get env profiles/env-var "")] (unless (empty? (string/trim v)) v))))
  (table/to-struct
    @{:profile profile
      :system-prompt (parsed :system-prompt)
      :append-prompt (unless (empty? (parsed :append-system-prompt)) (tuple ;(parsed :append-system-prompt)))
      :skill-paths (unless (empty? (parsed :skills)) (tuple ;(map local (parsed :skills))))
      :prompt-paths (unless (empty? (parsed :prompt-templates)) (tuple ;(map local (parsed :prompt-templates))))
      :no-skills (parsed :no-skills) :no-prompt-templates (parsed :no-prompt-templates)
      :no-context-files (parsed :no-context-files)
      :thinking (or (parsed :thinking) (get selection :thinking))
      :model-entry (get selection :entry)
      :scoped-models (get selection :scoped)
      :credential-pin pin
      :session-dir session-dir
      :autonomous (args/autonomous-config parsed)
      :goal (parsed :goal) :goal-token-budget (parsed :goal-token-budget)}))

(def session-dir-vars
  "The variables that name the sessions directory, in order (the second the legacy one)."
  ["PRIME_AGENT_SESSION_DIR" "PRIME_AGENT_CODING_AGENT_SESSION_DIR"])

(defn session-dir
  ```The directory a run's sessions are addressed under (their
  `<dir>/<id>.jsonl` locators; the store keeps the lines), or nil for the
  agent dir's sessions/: --session-dir, else the variables
  `session-dir-vars`, else the settings' sessionDir (`configured`), a
  leading ~ expanded against HOME and a relative path against `cwd`.```
  [parsed cwd env configured]
  (def home (get env "HOME" ""))
  (def raw (or (parsed :session-dir)
               (some |(let [v (get env $ "")] (unless (empty? v) v)) session-dir-vars)
               configured))
  (when raw
    (def expanded (cond (= raw "~") home
                        (string/has-prefix? "~/" raw) (string home (string/slice raw 1))
                        raw))
    (if (string/has-prefix? "/" expanded) expanded (string cwd "/" expanded))))

(defn find-session
  ```The id of the saved session `selector` names among `rows` ({:id :path}):
  a session file's path (absolute or under `cwd`), an id, or the start of
  exactly one id. Raises otherwise.```
  [rows selector cwd]
  (def path (if (string/has-prefix? "/" selector) selector (string cwd "/" selector)))
  (def by-path (when (os/stat path) (find |(= ($ :path) path) rows)))
  (def exact (find |(= ($ :id) selector) rows))
  (def prefixed (filter |(string/has-prefix? selector ($ :id)) rows))
  (cond
    by-path (by-path :id)
    exact (exact :id)
    (= 1 (length prefixed)) ((first prefixed) :id)
    (empty? prefixed) (errorf "No session found matching '%s'" selector)
    (errorf "'%s' is the start of several session ids: %s" selector (string/join (sort (map |($ :id) prefixed)) ", "))))

(def max-inline-image-bytes "The largest base64 payload an @file image attaches under images.autoResize." 4500000)

(defn files
  ```The @file arguments as the first prompt's text and images
  (pa-cli `file_processor.rs`): {:text :images}. Each file resolves against
  `cwd`; an empty one is skipped; an image (PNG, JPEG, GIF, WebP) attaches
  as base64 ({:data :mime}) behind an empty `<file name="...">` block, or
  under `auto-resize` past `max-inline-image-bytes` is named as omitted;
  anything else is a `<file name="...">` block of its text. Raises
  `Error: File not found: <path>` for a missing file.```
  [file-args cwd &named auto-resize]
  (def out @"")
  (def images @[])
  (each arg file-args
    (def p (if (string/has-prefix? "/" arg) arg (string cwd "/" arg)))
    (unless (os/stat p) (errorf "Error: File not found: %s" p))
    (def bytes (slurp p))
    (def image (unless (empty? bytes) (attach/image-info bytes)))
    (cond
      (empty? bytes) nil
      (nil? image) (buffer/push out "<file name=\"" p "\">\n" bytes "\n</file>\n")
      (let [data (attach/base64 bytes)]
        (if (and auto-resize (> (length data) max-inline-image-bytes))
          (buffer/push out "<file name=\"" p "\">[Image omitted: could not be resized below the inline image size limit.]</file>\n")
          (do (array/push images {:data data :mime (image :mime)})
            (buffer/push out "<file name=\"" p "\"></file>\n"))))))
  {:text (string out) :images images})

(defn prompts
  ```The run's prompts in order: the first joins piped stdin, the @file text
  and the first message (by blank lines); each further message is a prompt
  of its own.```
  [messages files-text stdin-text]
  (def first-parts (filter |(and $ (not (empty? $))) [stdin-text files-text (first messages)]))
  (if (empty? first-parts)
    []
    [(string/join first-parts "\n\n") ;(slice messages (min 1 (length messages)))]))

(def stdin-timeout-var "The variable that sets piped stdin's idle window in ms (0 skips the read)." "PI_STDIN_TIMEOUT_MS")

(defn stdin-idle-ms
  "The idle window: 250 ms by default, 0 to skip, at most 30000."
  [env]
  (def raw (get env stdin-timeout-var ""))
  (def n (when (peg/match ~(* (some (range "09")) -1) raw) (scan-number raw)))
  (cond (nil? n) 250 (zero? n) 0 (min n 30000)))

(defn read-piped-stdin
  ```Piped standard input, trimmed (nil when there is none): a file's whole
  text; a pipe's until it closes or stays silent for the idle window (then
  a notice on stderr). A terminal is never read.```
  [env]
  (def idle (stdin-idle-ms env))
  (def text
    (when (pos? idle)
      (def kind (os/stat "/proc/self/fd/0" :mode))
      (cond
        (= kind :file) (string (file/read stdin :all))
        (index-of kind [:fifo :socket])
        (let [s (os/open "/dev/stdin" :r)
                    buf @""]
                (defer (:close s)
                  (var open true)
                  (while open
                    (def [ok r] (protect (ev/read s 65536 buf (/ idle 1000))))
                    (cond
                      (not ok) (do (eprint "stdin did not close within " idle
                                           "ms; continuing without waiting for more piped input")
                                 (set open false))
                      (nil? r) (set open false))))
                (string buf)))))
  (when text (let [t (string/trim text)] (unless (empty? t) t))))
