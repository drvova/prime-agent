# OMP's prompt inputs, discovered from disk as OMP discovers them (discovery/*.ts,
# capability/*.ts, docs/context-files.md, docs/skills.md, docs/slash-command-internals.md):
# context files (AGENTS.md, CLAUDE.md, ...), skills, rules and slash commands / prompt
# templates. Each kind is a list of providers in OMP's priority order (native .omp 100,
# claude 80, agents .agent/.agents 70, standalone files 10); within a kind the first item of
# a key wins, so a higher provider shadows a lower one.
#
# The user agent directory is ~/.omp/agent: PI_CODING_AGENT_DIR relocates it, a profile
# (OMP_PROFILE or PI_PROFILE) selects ~/.omp/profiles/<name>/agent. The project is the
# directory walk from cwd up to the git repository root (or the home directory without
# one); home, /tmp, /var/tmp and $TMPDIR are never project directories.
#
# Not read (OMP gaps here): plugins and marketplaces, opencode/codex/cursor sources,
# contextFiles.extra, disabledProviders/disabledExtensions settings, SYSTEM.md overrides.

# ---------------------------------------------------------------------------- paths

(defn- home-dir [] (or (os/getenv "HOME") "/"))

(defn- expand-tilde [p]
  (cond (= p "~") (home-dir)
        (string/has-prefix? "~/" p) (string (home-dir) (string/slice p 1))
        p))

(defn- path-join [dir & names]
  (reduce (fn [acc n] (if (string/has-suffix? "/" acc) (string acc n) (string acc "/" n))) dir names))

(defn- parent-dir [p]
  (def i (last (string/find-all "/" p)))
  (cond (or (nil? i) (= p "/")) "/" (zero? i) "/" (string/slice p 0 i)))

(defn- base-name [p] (last (string/split "/" p)))

# An absolute path without ".", ".." or repeated slashes (lexical, like path.resolve).
(defn- resolve-path [base p]
  (def full (if (string/has-prefix? "/" p) p (path-join base p)))
  (def parts @[])
  (each part (string/split "/" full)
    (case part "" nil "." nil ".." (array/pop parts) (array/push parts part)))
  (string "/" (string/join parts "/")))

(defn omp-agent-dir []
  (if-let [dir (os/getenv "PI_CODING_AGENT_DIR")]
    (resolve-path (home-dir) (expand-tilde dir))
    (if-let [profile (or (os/getenv "OMP_PROFILE") (os/getenv "PI_PROFILE"))]
      (path-join (home-dir) ".omp/profiles" profile "agent")
      (path-join (home-dir) ".omp/agent"))))

(defn- file-text [p]
  (when (= :file (os/stat p :mode)) (try (string (slurp p)) ([_] nil))))

(defn- dir? [p] (= :directory (os/stat p :mode)))

(defn- entries [dir] (if (dir? dir) (sort (os/dir dir)) @[]))

(defn- non-empty-dir? [p] (and (dir? p) (not (empty? (os/dir p)))))

(defn- same-path? [a b] (= (resolve-path "/" a) (resolve-path "/" b)))

(defn- within? [parent child]
  (or (same-path? parent child) (string/has-prefix? (string (resolve-path "/" parent) "/") child)))

# The nearest directory holding .git (a checkout or a linked worktree), or nil.
(defn repo-root [cwd]
  (var dir cwd)
  (var found nil)
  (forever
    (when (os/stat (path-join dir ".git")) (set found dir) (break))
    (when (= dir "/") (break))
    (set dir (parent-dir dir)))
  found)

(defn- ceilings []
  (def tmp (when-let [t (os/getenv "TMPDIR")] (resolve-path "/" t)))
  (filter truthy? [(home-dir) "/tmp" "/var/tmp" tmp]))

# Discovery context: {:cwd :home :repo :agent}.
(defn discovery-context [cwd]
  (def cwd (resolve-path "/" cwd))
  {:cwd cwd :home (resolve-path "/" (home-dir)) :repo (repo-root cwd) :agent (omp-agent-dir)})

(defn- depth-of [ctx dir]
  (- (length (string/split "/" (ctx :cwd))) (length (string/split "/" dir))))

# cwd and its ancestors through the repo root (or home), never a ceiling (builtin.ts
# getProjectAncestorDirs): native .omp project directories.
(defn- project-ancestors [ctx]
  (def stop (or (ctx :repo) (ctx :home)))
  (def roots (ceilings))
  (def out @[])
  (var dir (ctx :cwd))
  (forever
    (when (find |(same-path? $ dir) roots) (break))
    (array/push out dir)
    (when (or (same-path? dir stop) (= dir "/")) (break))
    (set dir (parent-dir dir)))
  out)

# cwd and its ancestors through the repo root (or home), skipping home itself
# (helpers.ts getProjectPathCandidates): .agent/.agents and .claude project directories.
(defn- walk-to-root [ctx]
  (def stop (or (ctx :repo) (ctx :home)))
  (def out @[])
  (var dir (ctx :cwd))
  (forever
    (unless (same-path? dir (ctx :home)) (array/push out dir))
    (when (or (same-path? dir stop) (= dir "/")) (break))
    (set dir (parent-dir dir)))
  out)

# The nearest non-empty .omp directory of the project walk, with its depth.
(defn- nearest-omp-dir [ctx]
  (when-let [dir (find |(non-empty-dir? (path-join $ ".omp")) (project-ancestors ctx))]
    {:dir (path-join dir ".omp") :depth (depth-of ctx dir)}))

# builtin.ts getConfigDirs: <cwd>/.omp (unless cwd is home) then the agent dir, each when
# non-empty: where native commands and rules live.
(defn- native-config-dirs [ctx]
  (def out @[])
  (def project (path-join (ctx :cwd) ".omp"))
  (when (and (not (same-path? (ctx :cwd) (ctx :home))) (non-empty-dir? project))
    (array/push out [project :project]))
  (when (non-empty-dir? (ctx :agent)) (array/push out [(ctx :agent) :user]))
  out)

(defn- agents-dirs [ctx & segments]
  [;(mapcat (fn [dir] (map |(path-join dir $ ;segments) [".agent" ".agents"])) (walk-to-root ctx))])

(defn- agents-user-dirs [ctx & segments]
  (map |(path-join (ctx :home) $ ;segments) [".agent" ".agents"]))

# Markdown files of a directory (non-hidden; recursive gives paths relative to dir).
(defn- markdown-files [dir extensions &opt recursive]
  (def out @[])
  (defn scan [sub]
    (each name (entries (if (empty? sub) dir (path-join dir sub)))
      (unless (string/has-prefix? "." name)
        (def rel (if (empty? sub) name (path-join sub name)))
        (def full (path-join dir rel))
        (cond
          (and recursive (dir? full)) (scan rel)
          (and (= :file (os/stat full :mode))
               (find |(string/has-suffix? (string "." $) name) extensions))
          (array/push out rel)))))
  (scan "")
  out)

(defn- strip-extension [name] (string/slice name 0 (last (string/find-all "." name))))

# sort-by that keeps the order of equal keys.
(defn- stable-sort-by [f xs]
  (map |($ 1) (sort-by |[(f ($ 1)) ($ 0)] (seq [i :range [0 (length xs)]] [i (xs i)]))))

(defn- first-of-each [items key]
  (def seen @{})
  (seq [item :in items :let [k (key item)] :unless (seen k)] (put seen k true) item))

# ----------------------------------------------------------- prompt text comparison

# OMP's post-render prompt normalization (pi-utils prompt.ts format), the parts these
# prompts need: trailing whitespace trimmed, runs of blank lines collapsed to one, no
# blank line before a closing XML tag or at either end; fenced code is left alone.
(defn prompt-format [text]
  (def out @[])
  (var fence false)
  (each raw (string/split "\n" text)
    (def line (string/trimr raw))
    (def lead (string/triml line))
    (cond
      (or (string/has-prefix? "```" lead) (string/has-prefix? "~~~" lead))
      (do (set fence (not fence)) (array/push out line))
      fence (array/push out line)
      (empty? line) (unless (or (empty? out) (= "" (last out))) (array/push out ""))
      (do
        (when (peg/match '(* "</" (some (+ (range "az" "AZ" "09") (set "-_:."))) ">") lead)
          (while (= "" (last out)) (array/pop out)))
        (array/push out line))))
  (while (= "" (last out)) (array/pop out))
  (string/join out "\n"))

# Paragraphs (blank-line separated outside fences) of normalized text.
(defn- paragraphs [text]
  (def blocks @[])
  (def current @[])
  (var fence false)
  (defn flush [] (def b (string/trim (string/join current "\n")))
    (unless (empty? b) (array/push blocks b)) (array/clear current))
  (each line (string/split "\n" (prompt-format (or text "")))
    (cond
      (peg/match '(* (any (set " \t")) (+ "```" "~~~")) line) (do (set fence (not fence)) (array/push current line))
      (and (not fence) (empty? (string/trim line))) (flush)
      (array/push current line)))
  (flush)
  blocks)

(defn- blocks-contain? [source rule]
  (and (not (empty? source)) (not (empty? rule)) (<= (length rule) (length source))
       (truthy? (some (fn [start] (all |(= (source (+ start $)) (rule $)) (range (length rule))))
                      (range (+ 1 (- (length source) (length rule))))))))

# Whether text holds every paragraph of part, contiguously (system-prompt.ts containment).
(defn text-contains? [text part] (blocks-contain? (paragraphs text) (paragraphs part)))

# ----------------------------------------------------------------------- @ imports

(def- max-import-depth 5)
(def- max-imports 256)

(defn- inside-inline-code? [line pos]
  (var in-span false)
  (var i 0)
  (while (and (< i pos) (< i (length line)))
    (if (= (line i) (chr "`"))
      (do (while (and (< i (length line)) (= (line i) (chr "`"))) (++ i)) (set in-span (not in-span)))
      (++ i)))
  in-span)

(def- import-token
  (peg/compile '(* "@" (<- (* (+ (range "az" "AZ" "09") (set "./~_-"))
                              (any (+ "\\ " (if-not (set " \t\r\n") 1))))) (position))))

(defn- trim-punctuation [token]
  (var end (length token))
  (while (and (pos? end) (string/find (string/from-bytes (token (- end 1))) ".,;:!?)]}\"'")) (-- end))
  (string/slice token 0 end))

(var- expand-imports nil)

(defn- expand-line [line base chain budget]
  (if (not (string/find "@" line))
    line
    (let [out @""]
      (var cursor 0)
      (var i 0)
      (while (< i (length line))
        (def m (and (= (line i) (chr "@"))
                    (or (zero? i) (= (line (- i 1)) (chr " ")) (= (line (- i 1)) (chr "\t")))
                    (not (inside-inline-code? line i))
                    (peg/match import-token line i)))
        (if (not m)
          (++ i)
          (let [token (trim-punctuation (m 0))]
            (if (empty? token)
              (++ i)
              (let [end (+ i 1 (length token))
                    target (string/replace-all "\\ " " " token)
                    path (resolve-path base (expand-tilde target))
                    text (when (and (pos? (budget :left)) (not (has-value? chain path))) (file-text path))]
                (buffer/push out (string/slice line cursor i))
                (if text
                  (do (-- (budget :left))
                    (buffer/push out (expand-imports text (parent-dir path) [;chain path] budget)))
                  (buffer/push out (string/slice line i end)))
                (set cursor end)
                (set i end))))))
      (buffer/push out (string/slice line cursor))
      (string out))))

(set expand-imports
  (fn [content base chain budget]
    (if (>= (- (length chain) 1) max-import-depth)
      content
      (let [out @[]]
        (var fence nil)
        (each line (string/split "\n" content)
          (def lead (string/triml line " \t"))
          (def marks (peg/match '(+ (<- (some "`")) (<- (some "~"))) lead))
          (def mark (when (and marks (>= (length (marks 0)) 3)) (marks 0)))
          (cond
            (and mark (nil? fence)) (do (set fence mark) (array/push out line))
            fence (do (when (and mark (= (mark 0) (fence 0)) (>= (length mark) (length fence))) (set fence nil))
                    (array/push out line))
            (array/push out (expand-line line base chain budget))))
        (string/join out "\n")))))

# Inlines `@path` references of a context file (discovery/at-imports.ts): relative to the
# file's directory, `~/` from home; not inside code; up to five hops, cycles left literal.
(defn expand-at-imports [content file]
  (def file (resolve-path "/" file))
  (expand-imports content (parent-dir file) [file] @{:left max-imports}))

# ------------------------------------------------------------------- context files

(defn- standalone-files [ctx file-name priority]
  (def home (ctx :home))
  (def cwd (ctx :cwd))
  (def repo (ctx :repo))
  (def cwd-under-home (within? home cwd))
  (def repo-is-home (and repo (same-path? home repo)))
  (def scan-to-home (and repo cwd-under-home (within? home repo) (not repo-is-home)))
  (def boundary (if scan-to-home home (or repo (if cwd-under-home home "/"))))
  (def include-boundary (if (nil? repo) cwd-under-home (or (not (same-path? boundary home)) repo-is-home)))
  (def project-root (or repo cwd))
  (def out @[])
  (var dir cwd)
  (forever
    (def at-boundary (same-path? dir boundary))
    (unless (or (and scan-to-home (same-path? dir home))
                (and (string/has-prefix? "." (base-name dir)) (not (same-path? dir project-root)))
                (and at-boundary (not include-boundary)))
      (def path (path-join dir file-name))
      (def text (file-text path))
      (when (and text (not (empty? text)))
        (array/push out {:path path :content text :level :project :depth (depth-of ctx dir) :priority priority})))
    (when (or at-boundary (= dir "/")) (break))
    (set dir (parent-dir dir)))
  out)

(defn- context-candidates [ctx]
  (def out @[])
  # native (100): the agent dir's AGENTS.md; the nearest non-empty .omp's AGENTS.md.
  (def user (path-join (ctx :agent) "AGENTS.md"))
  (when-let [text (file-text user)] (unless (empty? text) (array/push out {:path user :content text :level :user :priority 100})))
  (when-let [omp (nearest-omp-dir ctx)
             path (path-join (omp :dir) "AGENTS.md")
             text (file-text path)]
    (unless (empty? text) (array/push out {:path path :content text :level :project :depth (omp :depth) :priority 100})))
  # claude (80): <cwd>/.claude/CLAUDE.md only.
  (def claude (path-join (ctx :cwd) ".claude/CLAUDE.md"))
  (when-let [text (file-text claude)] (array/push out {:path claude :content text :level :project :depth 0 :priority 80}))
  # agents (70): .agent/AGENTS.md and .agents/AGENTS.md up the project, then ~/.agent(s).
  (each path (agents-dirs ctx "AGENTS.md")
    (when-let [text (file-text path)]
      (unless (empty? text)
        (array/push out {:path path :content text :level :project :priority 70
                         :depth (depth-of ctx (parent-dir (parent-dir path)))}))))
  (each path (agents-user-dirs ctx "AGENTS.md")
    (when-let [text (file-text path)] (unless (empty? text) (array/push out {:path path :content text :level :user :priority 70}))))
  # agents-md and claude-md (10): standalone files walked to the repo root.
  (array/concat out (standalone-files ctx "AGENTS.md" 10) (standalone-files ctx "CLAUDE.md" 10))
  out)

# A farther file is dropped when a closer one holds all its paragraphs (user files count
# as farthest), then: user file first, project files farthest to nearest.
(defn- drop-contained [files]
  (def sorted (stable-sort-by |(- (if ($ :depth) ($ :depth) math/inf)) files))
  (def blocks (map |(paragraphs ($ :content)) sorted))
  (seq [i :range [0 (length sorted)]
        :unless (some |(blocks-contain? (blocks $) (blocks i)) (range (+ i 1) (length sorted)))]
    (sorted i)))

# The context files a session starts with: [{:path :content :level :depth?}], @ imports
# expanded, one user file and one project file per directory depth (the higher provider
# wins a slot), in injection order.
(defn context-files [ctx]
  (def winners (first-of-each (stable-sort-by |(- ($ :priority)) (context-candidates ctx))
                              |(if (= :user ($ :level)) :user (max 0 ($ :depth)))))
  (drop-contained (map |(merge $ {:content (expand-at-imports ($ :content) ($ :path))}) winners)))

# ------------------------------------------------------------------------- skills

(defn- scan-skills [root level require-description]
  (def out @[])
  (each name (entries root)
    (def path (path-join root name "SKILL.md"))
    (def text (and (not (string/has-prefix? "." name)) (file-text path)))
    (when (and text (not (empty? text)))
      (def {:frontmatter fm :body body} (parse-frontmatter text))
      (def raw-name (fm :name))
      (def skill-name (if (and (string? raw-name) (not (empty? (string/trim raw-name)))) (string/trim raw-name) name))
      (unless (or (= false (fm :enabled))
                  (and require-description (not (fm :description)))
                  (string/find "/" skill-name) (string/find "\\" skill-name))
        (array/push out {:name skill-name :description (if (string? (fm :description)) (fm :description) "")
                         :path path :dir (path-join root name) :body body :frontmatter fm :level level
                         :hide (or (= true (fm :hide)) (= true (fm :disableModelInvocation)))}))))
  (sort-by |(string/ascii-lower ($ :name)) out))

# Skills by name (OMP discovery/builtin.ts, claude.ts, agents.ts): <dir>/.omp/skills for
# each project directory, closest first, then <agent dir>/skills (these need a
# description); .claude/skills up the project; .agent(s)/skills up the project, then
# ~/.agent(s)/skills. Each is <root>/<name>/SKILL.md; frontmatter name, description,
# enabled, hide and disable-model-invocation (both hide it from the listing). Listed by name.
(defn discover-skills [ctx]
  (def found @[])
  (each dir (project-ancestors ctx) (array/concat found (scan-skills (path-join dir ".omp/skills") :project true)))
  (array/concat found (scan-skills (path-join (ctx :agent) "skills") :user true))
  (each dir (walk-to-root ctx) (array/concat found (scan-skills (path-join dir ".claude/skills") :project false)))
  (each root (agents-dirs ctx "skills") (array/concat found (scan-skills root :project false)))
  (each root (agents-user-dirs ctx "skills") (array/concat found (scan-skills root :user false)))
  (sort-by |(string/ascii-lower ($ :name)) (first-of-each found |($ :name))))

# The text a `skill://<name>` read returns (OMP internal-urls/skill-protocol.ts): the
# skill's SKILL.md body, or with `skill://<name>/<path>` a file inside its directory.
# nil when there is no such skill or file.
(defn skill-body [skills url]
  (def ref (if (string/has-prefix? "skill://" url) (string/slice url 8) url))
  (def [name rest] (let [i (string/find "/" ref)] (if i [(string/slice ref 0 i) (string/slice ref (+ 1 i))] [ref nil])))
  (when-let [skill (find |(= name ($ :name)) skills)]
    (if (or (nil? rest) (empty? rest))
      (skill :body)
      (let [path (resolve-path (skill :dir) rest)]
        (when (within? (skill :dir) path) (file-text path))))))

# -------------------------------------------------------------------------- rules

(defn- string-list [value]
  (def items (cond (string? value) [value] (indexed? value) (filter string? value) []))
  (def out (distinct (filter |(not (empty? $)) (map string/trim items))))
  (unless (empty? out) out))

# Scope tokens split at top-level commas (capability/rule.ts splitScopeTokens).
(defn- scope-tokens [value]
  (when-let [items (string-list value)]
    (def out @[])
    (each item items
      (def current @"")
      (var depth 0)
      (each c item
        (cond
          (has-value? (map chr ["(" "[" "{"]) c) (do (++ depth) (buffer/push-byte current c))
          (has-value? (map chr [")" "]" "}"]) c) (do (set depth (max 0 (- depth 1))) (buffer/push-byte current c))
          (and (= c (chr ",")) (zero? depth)) (do (array/push out (string current)) (buffer/clear current))
          (buffer/push-byte current c)))
      (array/push out (string current)))
    (def tokens (distinct (filter |(not (empty? $))
                                  (map |(string/trim (string/trim (string/trim $) `"'`)) out))))
    (unless (empty? tokens) tokens)))

# A condition that looks like a file glob scopes the rule to edit/write of those files.
(defn- file-glob? [token]
  (and (not (peg/match '(to (set "\\^$+|()")) token))
       (peg/match '(to (set "?*[]{}")) token)
       (or (string/find "/" token) (peg/match '(* "*." (some (if-not (set " \t/") 1)) -1) token))))

(defn- rule-of [name text path]
  (def {:frontmatter fm :body body} (parse-frontmatter text))
  (unless (= false (fm :enabled))
    (def conditions @[])
    (def inferred @[])
    (each token (or (string-list (or (fm :condition) (fm :ttsr_trigger) (fm :ttsrTrigger))) [])
      (if (file-glob? token)
        (each tool ["edit" "write"] (array/push inferred (string "tool:" tool "(" token ")")))
        (array/push conditions token)))
    (when (and (empty? conditions) (not (empty? inferred))) (array/push conditions ".*"))
    (def scope [;(or (scope-tokens (fm :scope)) []) ;inferred])
    (def pick (fn [v options] (when (has-value? options v) (keyword v))))
    {:name name :path path :content body
     :globs (string-list (fm :globs))
     :alwaysApply (= true (fm :alwaysApply))
     :description (when (string? (fm :description)) (fm :description))
     :condition (unless (empty? conditions) (distinct conditions))
     :scope (unless (empty? scope) (distinct scope))
     :interruptMode (pick (fm :interruptMode) ["never" "prose-only" "tool-only" "always"])
     :repeatMode (pick (fm :repeatMode) ["once" "after-gap" "always"])}))

(defn- rules-in [dir]
  (seq [file :in (markdown-files dir ["md" "mdc"])
        :let [rule (rule-of (strip-extension file) (file-text (path-join dir file)) (path-join dir file))]
        :when rule]
    rule))

# Rules by name (builtin.ts, agents.ts): <cwd>/.omp/rules then <agent dir>/rules (*.md,
# *.mdc), the sticky RULES.md of the agent dir (rule RULES) and of the nearest .omp (rule
# RULES@project), always applied; then .agent(s)/rules up the project and in home.
# A rule is {:name :path :content :globs? :alwaysApply :description? :condition? :scope?
# :interruptMode? :repeatMode?}; frontmatter enabled: false drops it.
(defn discover-rules [ctx]
  (def found @[])
  (each [dir _] (native-config-dirs ctx) (array/concat found (rules-in (path-join dir "rules"))))
  (each [path name] [[(path-join (ctx :agent) "RULES.md") "RULES"]
                     [(when-let [omp (nearest-omp-dir ctx)] (path-join (omp :dir) "RULES.md")) "RULES@project"]]
    (when-let [text (and path (file-text path))]
      (unless (empty? text)
        (when-let [rule (rule-of name text path)] (array/push found (merge rule {:alwaysApply true}))))))
  (each dir (agents-dirs ctx "rules") (array/concat found (rules-in dir)))
  (each dir (agents-user-dirs ctx "rules") (array/concat found (rules-in dir)))
  (first-of-each found |($ :name)))

# The text a `rule://<name>` read returns, or nil.
(defn rule-body [rules url]
  (def name (if (string/has-prefix? "rule://" url) (string/slice url 7) url))
  (when-let [rule (find |(= name ($ :name)) rules)] (rule :content)))

# ------------------------------------------------------- slash commands and templates

(defn- first-line-summary [body]
  (def line (find |(not (empty? (string/trim $))) (string/split "\n" body)))
  (cond (nil? line) "" (> (length line) 60) (string (string/slice line 0 60) "...") line))

(defn- command-of [name text path level]
  (def {:frontmatter fm :body body} (parse-frontmatter text))
  (def description (fm :description))
  {:name name :path path :level level :content body
   :description (if (and (string? description) (not (empty? description))) description (first-line-summary body))
   :argument-hint (when (string? (fm :argumentHint)) (fm :argumentHint))})

(defn- commands-in [dir level &opt recursive]
  (seq [file :in (markdown-files dir ["md"] recursive)]
    (command-of (strip-extension file) (file-text (path-join dir file)) (path-join dir file) level)))

# Slash commands by name (docs/slash-command-internals.md): <cwd>/.omp/commands/*.md,
# then <agent dir>/commands/*.md; <cwd>/.claude/commands/**/*.md (foo/bar.md is both
# `bar` and `foo:bar`); .agent(s)/commands/*.md up the project, then in home.
# A command is {:name :path :level :content :description :argument-hint?}.
(defn discover-commands [ctx]
  (def found @[])
  (each [dir level] (native-config-dirs ctx) (array/concat found (commands-in (path-join dir "commands") level)))
  (def claude (commands-in (path-join (ctx :cwd) ".claude/commands") :project true))
  (each c claude
    (def parts (string/split "/" (c :name)))
    (array/push found (merge c {:name (last parts)}))
    (when (> (length parts) 1) (array/push found (merge c {:name (string/join parts ":")}))))
  (each dir (agents-dirs ctx "commands") (array/concat found (commands-in dir :project)))
  (each dir (agents-user-dirs ctx "commands") (array/concat found (commands-in dir :user)))
  (first-of-each found |($ :name)))

# Prompt templates (config/prompt-templates.ts): <agent dir>/prompts/**/*.md, then
# <cwd>/.omp/prompts/**/*.md; the first of a name is used.
(defn discover-prompt-templates [ctx]
  (first-of-each [;(commands-in (path-join (ctx :agent) "prompts") :user true)
                  ;(commands-in (path-join (ctx :cwd) ".omp/prompts") :project true)]
                 |(last (string/split "/" ($ :name)))))

# Command arguments split at spaces and tabs (utils/command-args.ts): a quote delimits only
# where an argument starts or after `=`, so prose apostrophes stay literal.
(defn parse-command-args [text]
  (def args @[])
  (def current @"")
  (var started false)
  (var i 0)
  (while (< i (length text))
    (def c (text i))
    (cond
      (and (or (= c (chr `"`)) (= c (chr "'"))) (or (not started) (string/has-suffix? "=" current)))
      (let [close (do (var j (+ i 1)) (var found nil)
                    (while (< j (length text))
                      (when (and (= (text j) c) (or (= j (- (length text) 1)) (= (text (+ j 1)) (chr " "))
                                                    (= (text (+ j 1)) (chr "\t"))))
                        (set found j) (break))
                      (++ j))
                    found)]
        (if close
          (do (buffer/push current (string/slice text (+ i 1) close)) (set i close))
          (buffer/push-byte current c))
        (set started true))
      (or (= c (chr " ")) (= c (chr "\t")))
      (do (unless (empty? current) (array/push args (string current)))
        (buffer/clear current) (set started false))
      (do (buffer/push-byte current c) (set started true)))
    (++ i))
  (unless (empty? current) (array/push args (string current)))
  args)

(def- placeholder
  (peg/compile ~(* (+ (/ (* "$@[" (<- (some (range "09"))) (? (* ":" (<- (any (range "09"))))) "]") ,|[:slice ;$&])
                   (/ (* "$" (+ "ARGUMENTS" "@")) ,(fn [] [:all]))
                   (/ (* "$" (<- (some (range "09")))) ,|[:nth $]))
                   (position))))

# $1.., $@ and $ARGUMENTS (all arguments), $@[start] and $@[start:length] (1-based) in
# content; the arguments are appended after a blank line when content uses none.
(defn substitute-args [content args]
  (def out @"")
  (var used false)
  (var i 0)
  (while (< i (length content))
    (def m (and (= (content i) (chr "$")) (peg/match placeholder content i)))
    (if (not m)
      (do (buffer/push-byte out (content i)) (++ i))
      (let [[[kind a b] end] m]
        (set used true)
        (buffer/push out
                     (case kind
                       :all (string/join args " ")
                       :nth (or (get args (- (scan-number a) 1)) "")
                       :slice (let [start (scan-number a)
                                    len (when (and b (not (empty? b))) (scan-number b))]
                                (cond (< start 1) "" (> start (length args)) ""
                                      (nil? len) (string/join (array/slice args (- start 1)) " ")
                                      (<= len 0) ""
                                      (string/join (array/slice args (- start 1) (min (length args) (+ start -1 len))) " ")))))
        (set i end))))
  (def all (string/join args " "))
  (cond used (string out) (empty? all) (string out) (empty? out) all (string out "\n\n" all)))

(defn- skill-invocation [skill args]
  (string "[IMPORTANT: User invoked the \"" (skill :name) "\" skill; follow its instructions. Full skill below.]\n\n"
          (skill :body) "\n\n---\n\n[Skill directory: " (skill :dir) "]\n"
          "Resolve relative paths in this skill (e.g. `scripts/foo.js`, `templates/config.yaml`) against this absolute directory; read referenced assets and templates; run scripts with the terminal tool when skill instructions call for it."
          (if (empty? args) "" (string "\nUser: " args))))

# The prompt text a typed line becomes: `/skill:<name> args` the skill's invocation,
# `/<command> args` a file command, then a prompt template, expanded with the arguments.
# Any other line (and an unknown name) is returned unchanged.
# inputs: {:commands :templates :skills} as discover-prompt-inputs returns.
(defn expand-command [inputs text]
  (if (not (string/has-prefix? "/" text))
    text
    (let [space (string/find " " text)
          name (string/slice text 1 (or space (length text)))
          args (if space (string/slice text (+ 1 space)) "")]
      (cond
        (string/has-prefix? "skill:" name)
        (if-let [skill (find |(= (string/slice name 6) ($ :name)) (or (inputs :skills) []))]
          (skill-invocation skill (string/trim args))
          text)
        (find |(= name ($ :name)) (or (inputs :commands) []))
        (substitute-args ((find |(= name ($ :name)) (inputs :commands)) :content) (parse-command-args args))
        (find |(= name (last (string/split "/" ($ :name)))) (or (inputs :templates) []))
        (substitute-args ((find |(= name (last (string/split "/" ($ :name)))) (inputs :templates)) :content)
                         (parse-command-args args))
        text))))

# Everything a session's prompt is built from, discovered once for cwd.
(defn discover-prompt-inputs [cwd]
  (def ctx (discovery-context cwd))
  {:context ctx :context-files (context-files ctx) :skills (discover-skills ctx)
   :rules (discover-rules ctx) :commands (discover-commands ctx)
   :templates (discover-prompt-templates ctx)})
