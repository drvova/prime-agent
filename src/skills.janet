# Skills on disk (the skill contract): a directory holding SKILL.md, whose
# YAML front matter names and describes it, and optionally Janet source
# (janet/*.janet by file name, then skill.janet) the session's kernel loads
# so its functions are callable from a cell. Also loose markdown skills at a
# skills root, prompt templates (/name args), and the prompt's inventory.

(import ./std/yaml :as yaml)
(import ./std/gitignore :as gitignore)
(import ./settings :as settings)

(def max-name-length 64)
(def max-description-length 1024)

(defn- normalize-newlines [text]
  (def t (string text))
  (def t (if (string/has-prefix? "\xEF\xBB\xBF" t) (string/slice t 3) t))
  (string/replace-all "\r" "\n" (string/replace-all "\r\n" "\n" t)))

(defn parse-frontmatter
  ```[front-matter body] of a markdown file's text: the YAML between leading
  `---` lines as a struct with string keys ({} when absent, empty or not a
  mapping YAML can read) and the rest, trimmed.```
  [content]
  (def text (normalize-newlines content))
  (def end (and (string/has-prefix? "---" text) (string/find "\n---" text 3)))
  (def yaml-text (and end (> end 3) (string/slice text 4 end)))
  (if (or (not yaml-text) (empty? yaml-text))
    [{} text]
    [(let [v (try (yaml/decode yaml-text) ([_] nil))] (if (dictionary? v) v {}))
     (string/trim (string/slice text (min (length text) (+ end 4))))]))

(defn- file? [path] (= :file (os/stat path :mode)))
(defn- dir? [path] (= :directory (os/stat path :mode)))
(defn- basename [path] (last (string/split "/" path)))
(defn- dirname [path] (string/join (slice (string/split "/" path) 0 -2) "/"))
(defn- markdown-name? [name] (and (string/has-suffix? ".md" name) (> (length name) 3)))

(defn janet-source-files
  "The Janet source files of the skill in `dir`, in load order."
  [dir]
  (def sub (string dir "/janet"))
  (array/concat
    (sort (seq [name :in (if (dir? sub) (os/dir sub) [])
                :let [p (string sub "/" name)]
                :when (and (string/has-suffix? ".janet" name) (file? p))] p))
    (if (file? (string dir "/skill.janet")) [(string dir "/skill.janet")] [])))

(defn validate-name
  "The problems with a skill `name` whose directory is `parent`."
  [name parent]
  (def errors @[])
  (unless (= name parent)
    (array/push errors (string/format "name %j does not match parent directory %j" name parent)))
  (when (> (length name) max-name-length)
    (array/push errors (string/format "name exceeds %d characters (%d)" max-name-length (length name))))
  (when (or (empty? name) (not (peg/match ~(* (any (+ (range "az" "09") "-")) -1) name)))
    (array/push errors "name contains invalid characters (must be lowercase a-z, 0-9, hyphens only)"))
  (when (or (string/has-prefix? "-" name) (string/has-suffix? "-" name))
    (array/push errors "name must not start or end with a hyphen"))
  (when (string/find "--" name) (array/push errors "name must not contain consecutive hyphens"))
  errors)

(defn validate-description [description]
  (cond
    (empty? (string/trim description)) @["description is required"]
    (> (length description) max-description-length)
    @[(string/format "description exceeds %d characters (%d)" max-description-length (length description))]
    @[]))

(defn load-skill-file
  ```[skill-or-nil diagnostics] for one markdown file from `source` ("user",
  "project", "path"). A skill is {:name :description :file :base-dir :source
  :disable-model-invocation :kind :markdown|:janet}; one without a description
  is not loaded. Diagnostics are {:type :warning :message :path}.```
  [file source]
  (def diags @[])
  (defn warn [msg] (array/push diags {:type :warning :message msg :path file}))
  (match (protect (slurp file))
    [false e] (do (warn (string e)) [nil diags])
    [true raw]
    (let [[fm _] (parse-frontmatter raw)
          dir (dirname file)
          parent (basename dir)
          description (let [d (get fm "description")] (if (string? d) d ""))
          name (let [n (get fm "name")] (if (and (string? n) (not (empty? n))) n parent))]
      (each e (validate-description description) (warn e))
      (each e (validate-name name parent) (warn e))
      (if (empty? (string/trim description))
        [nil diags]
        [{:name name :description description :file file :base-dir dir :source source
          :disable-model-invocation (= true (get fm "disable-model-invocation"))
          :kind (if (and (= "SKILL.md" (basename file)) (not (empty? (janet-source-files dir)))) :janet :markdown)}
         diags]))))

(defn- prefixed-rule
  "An ignore-file line rewritten relative to the discovery root (`prefix` is
  the file's directory under it), or nil for a blank or comment line."
  [line prefix]
  (def t (string/trim line))
  (unless (or (empty? t) (and (string/has-prefix? "#" t) (not (string/has-prefix? `\#` t))))
    (var p line)
    (var negated false)
    (cond (string/has-prefix? "!" p) (do (set negated true) (set p (string/slice p 1)))
          (string/has-prefix? `\!` p) (set p (string/slice p 1)))
    (when (string/has-prefix? "/" p) (set p (string/slice p 1)))
    (gitignore/rule (string (if negated "!" "") prefix p))))

(defn load-skills-from-dir
  ```{:skills :diagnostics} from a skills root: a directory with SKILL.md is
  that one skill (nothing below it is searched); otherwise its entries are
  walked by name, skipping dot-entries, node_modules and what the
  .gitignore, .ignore and .fdignore files on the way ignore, and loose .md
  files count only at the root.```
  [root source]
  (def skills @[])
  (def diags @[])
  (defn walk [dir include-root-files rules]
    (when (dir? dir)
      (def rel-dir (if (= dir root) "" (string (string/slice dir (inc (length root))) "/")))
      (def rules (array/slice rules))
      (each f [".gitignore" ".ignore" ".fdignore"]
        (when-let [text (try (slurp (string dir "/" f)) ([_] nil))]
          (each line (string/split "\n" (string text))
            (when-let [r (prefixed-rule line rel-dir)] (array/push rules r)))))
      (def skill-md (string dir "/SKILL.md"))
      (if (os/stat skill-md)
        (when (and (file? skill-md) (not (gitignore/ignored? rules (string rel-dir "SKILL.md") false)))
          (def [s d] (load-skill-file skill-md source))
          (when s (array/push skills s))
          (array/concat diags d))
        (each name (sort (os/dir dir))
          (def path (string dir "/" name))
          (def mode (os/stat path :mode))
          (unless (or (string/has-prefix? "." name) (= name "node_modules") (nil? mode)
                      (gitignore/ignored? rules (string rel-dir name) (= mode :directory)))
            (cond
              (= mode :directory) (walk path false rules)
              (and (= mode :file) include-root-files (markdown-name? name))
              (let [[s d] (load-skill-file path source)]
                (when s (array/push skills s))
                (array/concat diags d))))))))
  (walk root true @[])
  {:skills skills :diagnostics diags})

(defn- expand-home [path home]
  (def t (string/trim path))
  (cond (= t "~") home
        (string/has-prefix? "~/" t) (string home (string/slice t 1))
        (string/has-prefix? "~" t) (string home "/" (string/slice t 1))
        t))

(defn- real [path] (or (try (os/realpath path) ([_] nil)) path))

(defn- under? [target root]
  (def r (real root))
  (def t (real target))
  (or (= t r) (string/has-prefix? (string r "/") t)))

(defn load-skills
  ```{:skills :diagnostics} for a session: the user's <agent-dir>/skills, the
  project's <cwd>/.prime/agent/skills (when :include-defaults, the default),
  then each of :paths (a directory or a .md file, `~` the :home). The first
  skill of a name wins; a later one is a collision diagnostic
  ({:type :collision :name :winner :loser}); one file reached twice counts once.```
  [&named cwd agent-dir paths include-defaults home]
  (default include-defaults true)
  (default paths [])
  (def skills @[])
  (def winners @{})
  (def seen @{})
  (def diags @[])
  (def collisions @[])
  (defn add [s]
    (def rp (real (s :file)))
    (unless (seen rp)
      (if-let [winner (winners (s :name))]
        (array/push collisions {:type :collision :message (string/format "name %j collision" (s :name))
                                :path (s :file) :name (s :name) :winner winner :loser (s :file)})
        (do (put seen rp true) (put winners (s :name) (s :file)) (array/push skills s)))))
  (def user-dir (string agent-dir "/skills"))
  (def project-dir (string cwd "/" settings/config-dir "/skills"))
  (when include-defaults
    (each [dir source] [[user-dir "user"] [project-dir "project"]]
      (def r (load-skills-from-dir dir source))
      (array/concat diags (r :diagnostics))
      (each s (r :skills) (add s))))
  (each raw paths
    (def p (let [e (expand-home raw (or home ""))] (if (string/has-prefix? "/" e) e (string cwd "/" e))))
    (def source (cond include-defaults "path" (under? p user-dir) "user" (under? p project-dir) "project" "path"))
    (def mode (os/stat p :mode))
    (cond
      (nil? mode) (array/push diags {:type :warning :message "skill path does not exist" :path p})
      (= mode :directory) (let [r (load-skills-from-dir p source)]
                            (array/concat diags (r :diagnostics))
                            (each s (r :skills) (add s)))
      (and (= mode :file) (string/has-suffix? ".md" p))
      (let [[s d] (load-skill-file p source)]
        (array/concat diags d)
        (when s (add s)))
      (array/push diags {:type :warning :message "skill path is not a markdown file" :path p})))
  {:skills skills :diagnostics (array/concat diags collisions)})

(defn- escape-xml [s]
  (->> s (string/replace-all "&" "&amp;") (string/replace-all "<" "&lt;") (string/replace-all ">" "&gt;")
       (string/replace-all `"` "&quot;") (string/replace-all "'" "&apos;")))

(defn inventory-block
  ```One skill's block in the prompt's skills inventory; `mark` is its reuse
  standing ("reused", "used-once", "unused"), or nil for none.```
  [skill &opt mark]
  (string/join ["  <skill>"
                (string "    <name>" (escape-xml (skill :name)) "</name>")
                (string "    <type>" (skill :kind) "</type>")
                ;(if mark [(string "    <reuse>" mark "</reuse>")] [])
                (string "    <description>" (escape-xml (skill :description)) "</description>")
                (string "    <location>" (escape-xml (skill :file)) "</location>")
                "  </skill>"] "\n"))

(defn format-for-prompt
  ```The skills inventory for the system prompt (empty when no skill is
  visible to the model). `standings` (skill name -> the reuse ledger's
  standing) marks each skill whose reuse is known with a `<reuse>` element;
  a skill it does not name, or names as "new", is unmarked.```
  [skills &opt standings]
  (def visible (filter |(not ($ :disable-model-invocation)) skills))
  (def marks (map |(let [m (get standings ($ :name))] (unless (= m "new") m)) visible))
  (if (empty? visible)
    ""
    (string/join
      ["\n\nThe following skills provide specialized instructions for specific tasks."
       "Read a skill's file when the task matches its description: `(print (fs-read \"<location>\"))`."
       "A skill of type janet defines Janet functions you can call from `eval`; its file describes them."
       "When a skill file references a relative path, resolve it against the skill directory (parent of SKILL.md / dirname of the path) and use that absolute path in tool commands."
       ;(if (some identity marks)
          ["`<reuse>` says how sessions other than the one that made a skill used it: `reused` (two or more), `used-once`, or `unused` (listed in 3 or more, read by none); `(reuse-report)` has the counts and each skill's prompt cost."]
          [])
       ""
       "<available_skills>"
       ;(map inventory-block visible marks)
       "</available_skills>"]
      "\n")))

(defn parse-slash-command
  "[name args] of a `/name args` input, or nil when it does not start with `/`."
  [text]
  (when (string/has-prefix? "/" text)
    (def rest (string/slice text 1))
    (def cuts (filter identity (map |(string/find $ rest) [" " "\t" "\n" "\r"])))
    (if (empty? cuts)
      [rest ""]
      (let [i (min ;cuts)] [(string/slice rest 0 i) (string/trim (string/slice rest i))]))))

(defn expand-skill-command
  ```[text skill-or-nil]: a `/skill:<name> [args]` input becomes the skill's
  <skill> block (its body, then the arguments); anything else, an unknown
  skill or an unreadable file passes through.```
  [text skills]
  (def parsed (parse-slash-command text))
  (def skill (when (and parsed (string/has-prefix? "skill:" (parsed 0)))
               (find |(= ($ :name) (string/slice (parsed 0) 6)) skills)))
  (def content (when skill (try (slurp (skill :file)) ([_] nil))))
  (if content
    (let [block (string/format "<skill name=\"%s\" location=\"%s\">\nReferences are relative to %s.\n\n%s\n</skill>"
                               (skill :name) (skill :file) (skill :base-dir)
                               (string/trim ((parse-frontmatter content) 1)))]
      [(if (empty? (parsed 1)) block (string block "\n\n" (parsed 1))) skill])
    [text nil]))

# ------------------------------------------------------------------
# Prompt templates

(defn parse-command-args
  "A command's arguments, split on whitespace with single and double quotes grouping."
  [text]
  (def args @[])
  (def cur @"")
  (var quote nil)
  (var quoted false)
  (each c text
    (cond
      quote (if (= c quote) (set quote nil) (buffer/push-byte cur c))
      (or (= c (chr `"`)) (= c (chr "'"))) (do (set quote c) (set quoted true))
      (index-of c [32 9 10 13]) (when (or (not (empty? cur)) quoted)
                                  (array/push args (string cur)) (buffer/clear cur) (set quoted false))
      (buffer/push-byte cur c)))
  (when (or (not (empty? cur)) quoted) (array/push args (string cur)))
  args)

(defn substitute-args
  "`content` with $1.., $@, $ARGUMENTS and ${@:start[:len]} replaced from `args`."
  [content args]
  (def all (string/join args " "))
  (def grammar
    ~{:slice (/ (* "${@:" (<- (some (range "09"))) (? (* ":" (<- (some (range "09"))))) "}")
                ,(fn [start &opt len]
                   (def from (max 0 (dec (scan-number start))))
                   (def rest (slice args (min from (length args))))
                   (string/join (if len (take (scan-number len) rest) rest) " ")))
      :all (/ (+ "$ARGUMENTS" "$@") ,all)
      :num (/ (* "$" (<- (some (range "09")))) ,|(get args (max 0 (dec (scan-number $))) ""))
      :main (% (any (+ :slice :all :num (<- 1))))})
  (first (peg/match grammar content)))

(defn- load-template [file source]
  (when-let [raw (try (slurp file) ([_] nil))]
    (def [fm body] (parse-frontmatter raw))
    (def described (let [d (get fm "description")] (if (string? d) d "")))
    (def first-line (find |(not (empty? $)) (map string/trim (string/split "\n" body))))
    {:name (string/slice (basename file) 0 -4)
     :description (if (and (empty? described) first-line)
                    (if (> (length first-line) 60) (string (string/slice first-line 0 60) "...") first-line)
                    described)
     :argument-hint (let [h (get fm "argument-hint")] (when (string? h) h))
     :content body :file file :source source}))

(defn load-prompt-templates
  ```The prompt templates (.md files) of <agent-dir>/prompts and
  <cwd>/.prime/agent/prompts (when :include-defaults, the default), then of
  each of :paths.```
  [&named cwd agent-dir paths include-defaults home]
  (default include-defaults true)
  (def out @[])
  (defn from-dir [dir source]
    (when (dir? dir)
      (each name (sort (os/dir dir))
        (def p (string dir "/" name))
        (when (and (markdown-name? name) (file? p))
          (when-let [t (load-template p source)] (array/push out t))))))
  (when include-defaults
    (from-dir (string agent-dir "/prompts") :user)
    (from-dir (string cwd "/" settings/config-dir "/prompts") :project))
  (each raw (or paths [])
    (def p (let [e (expand-home raw (or home ""))] (if (string/has-prefix? "/" e) e (string cwd "/" e))))
    (cond (dir? p) (from-dir p :temporary)
          (and (file? p) (string/has-suffix? ".md" p))
          (when-let [t (load-template p :temporary)] (array/push out t))))
  out)

(defn expand-prompt-template
  "A `/name args` input naming a template becomes its content with the arguments substituted."
  [text templates]
  (def parsed (parse-slash-command text))
  (if-let [t (and parsed (find |(= ($ :name) (parsed 0)) templates))]
    (substitute-args (t :content) (parse-command-args (parsed 1)))
    text))
