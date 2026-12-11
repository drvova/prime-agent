# A session's resources from disk: project context files (AGENTS.md and
# CLAUDE.md), the replacement and appended system prompts (SYSTEM.md,
# APPEND_SYSTEM.md), and the skills and prompt templates the configured
# packages, settings and the default directories provide.

(import ./skills :as skills)
(import ./packages :as packages)
(import ./settings :as settings)
(import ./auth :as auth)
(import ./web :as web)

(def context-file-names
  "The context file names a directory is searched for, in priority order."
  ["AGENTS.md" "AGENTS.MD" "CLAUDE.md" "CLAUDE.MD"])

(defn- context-file-in [dir]
  (some (fn [name]
          (def p (string dir "/" name))
          (when (= :file (os/stat p :mode))
            (when-let [text (try (slurp p) ([_] nil))] [p (string text)])))
        context-file-names))

(defn context-files
  ```The context files for a session in `cwd`: the agent dir's own first (none
  for a nil `agent-dir`), then those of cwd and its ancestors, root-most
  first, as [path content] pairs.```
  [cwd agent-dir]
  (def out @[])
  (def seen @{})
  (when-let [g (and agent-dir (context-file-in agent-dir))] (put seen (g 0) true) (array/push out g))
  (def ancestors @[])
  (var dir (string/trimr cwd "/"))
  (forever
    (when-let [f (context-file-in (if (empty? dir) "/" dir))]
      (unless (seen (f 0)) (put seen (f 0) true) (array/push ancestors f)))
    (when (empty? dir) (break))
    (set dir (string/join (slice (string/split "/" dir) 0 -2) "/")))
  (array/concat out (reverse ancestors)))

(defn- first-existing [& paths] (find |(os/stat $) paths))

(defn system-prompt-file
  "The SYSTEM.md that replaces the static layers: the project's, else the agent dir's."
  [cwd agent-dir]
  (first-existing (string cwd "/" settings/config-dir "/SYSTEM.md") (string agent-dir "/SYSTEM.md")))

(defn append-prompt-file
  "The APPEND_SYSTEM.md added at the prompt's end: the project's, else the agent dir's."
  [cwd agent-dir]
  (first-existing (string cwd "/" settings/config-dir "/APPEND_SYSTEM.md") (string agent-dir "/APPEND_SYSTEM.md")))

(defn- prompt-input
  "A --system-prompt style input: a file's text when it names one, else the text itself."
  [input]
  (if (= :file (os/stat input :mode)) (string (slurp input)) input))

(def builtin-skills-dir
  "The built-in skills shipped beside the sources (`src/builtin-skills`, the release's `skills/`)."
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string (string/slice abs 0 (- (length abs) (length "/resources.janet"))) "/builtin-skills")))

(defn load
  ```Everything a session reads from disk besides its settings: {:skills
  :diagnostics :prompts :context-files :system-prompt :append-prompt}.
  `m` is the settings manager (settings/open), whose cwd and agent dir
  these are. Options: :system-prompt and
  :append-prompt (text or a file, or a list of them joined by a blank line;
  else SYSTEM.md / APPEND_SYSTEM.md), :skill-paths and :prompt-paths (added
  first), :no-skills and :no-prompt-templates (nothing discovered: only the
  paths given), :no-context-files, :home, :env (the session's environment,
  read for a web search key), :bundled (the built-in skills directory,
  `builtin-skills-dir` by default; the `enableBuiltinSkills` setting turns
  them off). A project-scope skill's Janet
  source is never offered: a repository's code does not run in the kernel.```
  [m &named system-prompt append-prompt skill-paths prompt-paths no-skills no-prompt-templates no-context-files home env bundled]
  (def cwd (m :cwd))
  (def agent-dir (m :dir))
  # The built-in websearch skill: an explicit `bundledSkills.websearch`
  # wins; unset, it rides with a credential for the selected provider
  # (under "auto", any keyed one), a nonblank key in the session's
  # environment or a stored one in auth.json, so a keyless machine's prompt
  # never advertises a search that errors.
  (def websearch
    (let [explicit (get-in m [:global :bundledSkills :websearch])
          provider (or (get-in m [:global :webSearchProvider]) "auto")
          # An unreadable auth.json holds no key, as the Rust release reads it.
          [ok stored] (protect (auth/load (auth/auth-path agent-dir)))]
      (if (not= nil explicit)
        explicit
        (truthy? (some (fn [name]
                         (def key (web/search-keys name))
                         (or (and key (not (empty? (string/trim (get (or env {}) key "")))))
                             (and ok (get stored name))))
                       (if (= provider "auto") ["serper" "brave"] [provider]))))))
  (def resolved (packages/resolve m :home home :bundled (or bundled builtin-skills-dir) :websearch websearch))
  (def loaded (if (and no-skills (empty? (or skill-paths [])))
                {:skills @[] :diagnostics @[]}
                (skills/load-skills :cwd cwd :agent-dir agent-dir :include-defaults false :home home
                                    :paths [;(or skill-paths []) ;(if no-skills [] (resolved :skills))])))
  (def scope-of (resolved :scope-of))
  (def shipped (tabseq [r :in (get-in resolved [:all :skills]) :when (= :builtin (get-in r [:meta :source]))]
                 (r :path) true))
  (def loaded-skills
    (map (fn [s]
           (def scope (or (scope-of (s :file)) (scope-of (s :base-dir))))
           (merge s (if scope {:scope scope} {})
                  (if (shipped (s :file)) {:source "builtin"} {})
                  (if (= scope :project) {:kind :markdown} {})))
         (loaded :skills)))
  (def templates (skills/load-prompt-templates :cwd cwd :agent-dir agent-dir :include-defaults false :home home
                                               :paths [;(or prompt-paths []) ;(if no-prompt-templates [] (resolved :prompts))]))
  (def seen-template @{})
  {:skills loaded-skills
   :diagnostics (array/concat @[] (resolved :diagnostics) (loaded :diagnostics))
   :prompts (filter |(unless (seen-template ($ :name)) (put seen-template ($ :name) true)) templates)
   :context-files (if no-context-files @[] (context-files cwd agent-dir))
   :system-prompt (when-let [s (or system-prompt (system-prompt-file cwd agent-dir))] (prompt-input s))
   :append-prompt (let [given (if (indexed? append-prompt) append-prompt (filter truthy? [append-prompt]))]
                    (if (empty? given)
                      (when-let [s (append-prompt-file cwd agent-dir)] (prompt-input s))
                      (string/join (map prompt-input given) "\n\n")))})
