# What a run starts from (pa-cli `lib.rs`, `mode.rs`, `initial_message.rs`,
# `file_processor.rs`, `piped_stdin.rs`): the execution mode, the checks the
# flags must pass together, the session a run opens, the model its
# --provider/--model name, the launch options a new session keeps, and the
# first prompt built from piped stdin, @file arguments and the first message.

(import ../ai/models :as models)
(import ../profiles :as profiles)
(import ./args :as args)

(defn app-mode
  ```The execution mode: --mode's daemon, rpc, acp or json; else print with
  -p or when standard input is not a terminal; else the interactive TUI.```
  [parsed stdin-tty]
  (def m (parsed :mode))
  (cond
    (index-of m ["daemon" "rpc" "acp" "json"]) m
    (or (parsed :print) (not stdin-tty)) "print"
    "interactive"))

(def unsupported-flags
  ```The Rust release's flags this build does not take, each with what to
  use instead: the parser accepts them, the run refuses them by name.```
  {:daemon-socket ["--daemon-socket" "the daemon is found through the agent dir (--agent-dir or PRIME_AGENT_DIR)"]
   :credential ["--credential" "a profile pins credentials per provider (--profile)"]
   :models ["--models" "set enabledModels in settings"]
   :session-dir ["--session-dir" "sessions are kept in the agent dir's store"]
   :themes ["--theme" "put themes in the agent dir's themes/"]
   :no-themes ["--no-themes" "remove themes from the agent dir's themes/"]})

(defn check
  ```The refusal a parsed run gets before it starts (as `Error: <text>`), or
  nil: a flag this build does not take, flag combinations the Rust release
  refuses, and the profile, which must exist.```
  [parsed mode agent-dir env]
  (def given (find |(let [v (parsed $)] (and v (not (and (indexed? v) (empty? v))))) (sort (keys unsupported-flags))))
  (cond
    given (let [[flag instead] (unsupported-flags given)]
            (string flag " is not supported by this build; " instead))
    (and (parsed :resume-bare) (not= mode "interactive"))
    "--resume without a session selector requires an interactive terminal"
    (and (index-of mode ["rpc" "daemon" "acp"]) (not (empty? (parsed :file-args))))
    "@file arguments are not supported in RPC, daemon, or ACP mode"
    (parsed :fork)
    (let [conflicts (filter truthy? [(when (parsed :continue) "--continue")
                                     (when (or (parsed :resume) (parsed :resume-bare)) "--resume")
                                     (when (parsed :no-session) "--no-session")])]
      (unless (empty? conflicts) (string "--fork cannot be combined with " (string/join conflicts ", "))))
    (and (parsed :no-session) (= mode "interactive"))
    "--no-session needs a print run (-p or --mode json) in this build"
    (and (parsed :api-key) (nil? (parsed :model)) (nil? (parsed :provider)))
    "--api-key requires a model to be specified via --model, --provider/--model, or --models"
    (when-let [name (or (parsed :profile) (let [v (get env profiles/env-var "")] (unless (empty? (string/trim v)) v)))]
      (def [ok r] (protect (profiles/load-profile agent-dir name)))
      (cond (not ok) (string r)
            (nil? r) (string "profile '" name "' does not exist; /profile new " name " saves one")))))

(defn model-ref
  ```The model a run asks for from --provider and --model: "<provider>/<id>"
  when both are given (a model already naming its provider kept), the
  provider's first catalog model for --provider alone, else --model (nil:
  the settings' default). Raises for a provider the catalog does not have.```
  [parsed]
  (def given (parsed :provider))
  (def model (parsed :model))
  # The provider is matched without case, as the Rust resolver does.
  (def entry (when given (find |(= (string/ascii-lower (string ($ :provider))) (string/ascii-lower given)) models/catalog)))
  (when (and given (nil? entry))
    (errorf "Unknown provider \"%s\". Use \"prime-agent model list\" to see available providers/models." given))
  (def provider (when entry (string (entry :provider))))
  (cond
    (nil? provider) model
    model (if (string/has-prefix? (string provider "/") model) model (string provider "/" model))
    (string provider "/" (entry :id))))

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
  resource flags resolved against `cwd`, the reasoning level, the
  autonomous run and the goal.```
  [parsed cwd env]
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
      :thinking (parsed :thinking)
      :autonomous (args/autonomous-config parsed)
      :goal (parsed :goal) :goal-token-budget (parsed :goal-token-budget)}))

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

(def- image-magic
  [["\x89PNG\r\n\x1a\n" "image/png"] ["\xff\xd8\xff" "image/jpeg"] ["GIF87a" "image/gif"] ["GIF89a" "image/gif"]])

(defn file-text
  ```The @file arguments as the first prompt's text: each file (resolved
  against `cwd`) a `<file name="...">` block, an empty one skipped. An image
  is named without its content (this build sends prompts as text). Raises
  `Error: File not found: <path>` for a missing file.```
  [file-args cwd]
  (def out @"")
  (each arg file-args
    (def p (if (string/has-prefix? "/" arg) arg (string cwd "/" arg)))
    (unless (os/stat p) (errorf "Error: File not found: %s" p))
    (def bytes (slurp p))
    (unless (empty? bytes)
      (if (or (some |(string/has-prefix? ($ 0) bytes) image-magic)
              (and (string/has-prefix? "RIFF" bytes) (= "WEBP" (string/slice bytes 8 (min 12 (length bytes))))))
        (buffer/push out "<file name=\"" p "\">[Image omitted: image attachments are not supported by this build.]</file>\n")
        (buffer/push out "<file name=\"" p "\">\n" bytes "\n</file>\n"))))
  (string out))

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
