# Packages: sources of skills, prompt templates and themes, configured in
# settings (`packages`, global only: a project file cannot install code) as
# a local path or a git URL, installed under the agent dir, and resolved with
# the settings' own `skills`/`prompts`/`themes` entries and the
# auto-discovered directories into the paths a session loads.
#
# A package's resources are its package.json `pi` manifest's entries, else
# its conventional skills/, prompts/ and themes/ directories. An entry list
# filters with patterns: `!glob` excludes, `+path` force-includes and
# `-path` force-excludes exactly, a bare glob includes. npm sources are
# parsed but not installed: the port ships no npm.

(import ./std/glob :as glob)
(import ./std/gitignore :as gitignore)
(import ./std/json :as json)
(import ./settings :as settings)

(def resource-types [:skills :prompts :themes])

# ------------------------------------------------------------------
# Sources

(defn- protocol-url? [url]
  (some |(string/has-prefix? $ (string/ascii-lower url)) ["https://" "http://" "ssh://" "git://"]))

(defn- split-protocol [url]
  (when-let [s (string/find "://" url)
             p (string/find "/" url (+ s 3))]
    [(string/slice url 0 p) (string/slice url p)]))

(defn- split-ref-after [path]
  (when-let [i (string/find "@" path)]
    (def [repo r] [(string/slice path 0 i) (string/slice path (inc i))])
    (unless (or (empty? repo) (empty? r)) [repo r])))

(defn- split-ref
  "[repo ref-or-nil] of a git URL written `repo@ref`."
  [url]
  (or
    (when (string/has-prefix? "git@" url)
      (when-let [c (string/find ":" url)]
        (if-let [[p r] (split-ref-after (string/slice url (inc c)))]
          [(string (string/slice url 0 (inc c)) p) r]
          [url nil])))
    (when-let [[prefix path] (split-protocol url)]
      (if-let [[p r] (split-ref-after (string/triml path "/"))]
        [(string prefix "/" p) r]
        [url nil]))
    (when-let [i (string/find "/" url)]
      (when-let [[p r] (split-ref-after (string/slice url (inc i)))]
        [(string (string/slice url 0 i) "/" p) r]))
    [url nil]))

(def- hosted-shortcuts [["github:" "github.com"] ["gitlab:" "gitlab.com"] ["bitbucket:" "bitbucket.org"]
                        ["gist:" "gist.github.com"]])
(def- hosted-domains {"github.com" "github.com" "www.github.com" "github.com" "git.github.com" "github.com"
                      "gist.github.com" "gist.github.com" "gitlab.com" "gitlab.com" "www.gitlab.com" "gitlab.com"
                      "bitbucket.org" "bitbucket.org" "www.bitbucket.org" "bitbucket.org"})

(defn- authority-host [prefix]
  (def authority (string/slice prefix (+ 3 (string/find "://" prefix))))
  (def at (last (string/find-all "@" authority)))
  (first (string/split ":" (if at (string/slice authority (inc at)) authority))))

(defn- user-project [path]
  (when-let [i (string/find "/" path)]
    (def [u p] [(string/slice path 0 i) (string/slice path (inc i))])
    (unless (or (empty? u) (empty? p))
      [u (if (string/has-suffix? ".git" p) (string/slice p 0 -5) p)])))

(defn- hosted [candidate]
  (def hash (string/find "#" candidate))
  (def url-part (if hash (string/slice candidate 0 hash) candidate))
  (def committish (when hash (string/slice candidate (inc hash))))
  (or
    (some (fn [[prefix domain]]
            (when (string/has-prefix? prefix url-part)
              (when-let [[u p] (user-project (string/slice url-part (length prefix)))]
                {:domain domain :user u :project p :committish committish})))
          hosted-shortcuts)
    (let [url (if (string/has-prefix? "git+" url-part) (string/slice url-part 4) url-part)]
      (when-let [[prefix path] (split-protocol url)
                 domain (hosted-domains (authority-host prefix))
                 [u p] (user-project (string/slice path 1))]
        {:domain domain :user u :project p :committish committish}))))

(defn parse-git-url
  "A git source {:type :git :repo :host :path :ref :pinned} for `source`, or nil."
  [source]
  (def trimmed (string/trim source))
  (def prefixed (string/has-prefix? "git:" trimmed))
  (def url (if prefixed (string/trim (string/slice trimmed 4)) trimmed))
  (when (or prefixed (protocol-url? url))
    (def [split-repo split-r] (split-ref url))
    (or
      (some (fn [candidate]
              (when-let [info (hosted candidate)]
                (unless (and split-r (string/find "@" (info :project)))
                  (def ref (or (info :committish) split-r))
                  {:type :git
                   :repo (if (some |(string/has-prefix? $ split-repo) ["http://" "https://" "ssh://" "git://" "git@"])
                           split-repo (string "https://" split-repo))
                   :host (info :domain) :path (string (info :user) "/" (info :project))
                   :ref ref :pinned (truthy? ref)})))
            (filter identity [(when split-r (string split-repo "#" split-r)) url]))
      # Any other git host: `git@host:path`, a protocol URL or `host/path`.
      (let [[repo r] (split-ref url)
            parts (cond
                    (string/has-prefix? "git@" repo)
                    (when-let [c (string/find ":" repo)] [(string/slice repo 4 c) (string/slice repo (inc c)) repo])
                    (protocol-url? repo)
                    (when-let [[prefix path] (split-protocol repo)] [(authority-host prefix) (string/triml path "/") repo])
                    (when-let [i (string/find "/" repo)]
                      (def host (string/slice repo 0 i))
                      (when (or (string/find "." host) (= host "localhost"))
                        [host (string/slice repo (inc i)) (string "https://" repo)])))]
        (when-let [[host path clone] parts]
          (def path (string/triml (if (string/has-suffix? ".git" path) (string/slice path 0 -5) path) "/"))
          (unless (or (empty? host) (empty? path) (< (length (string/split "/" path)) 2))
            {:type :git :repo clone :host host :path path :ref r :pinned (truthy? r)}))))))

(defn parse-npm-spec
  "[name version-or-nil] of an npm spec (`@scope/name@1.2`)."
  [spec]
  (def at (find |(= (spec $) (chr "@")) (range 1 (length spec))))
  (if (and at (< (inc at) (length spec))) [(string/slice spec 0 at) (string/slice spec (inc at))] [spec nil]))

(defn parse-source
  "A package source: {:type :npm :spec :name :pinned}, a git source, or {:type :local :path}."
  [source]
  (cond
    (string/has-prefix? "npm:" source)
    (let [spec (string/trim (string/slice source 4)) [name version] (parse-npm-spec spec)]
      {:type :npm :spec spec :name name :pinned (truthy? version)})
    (not (some |(string/has-prefix? $ (string/trim source)) ["npm:" "git:" "github:" "http:" "https:" "ssh:"]))
    {:type :local :path source}
    (or (parse-git-url source) {:type :local :path source})))

# ------------------------------------------------------------------
# Paths

(defn lexical-resolve
  "`input` against `base`, with `.` and `..` folded without reading the disk."
  [base input]
  (def joined (if (string/has-prefix? "/" input) input (string base "/" input)))
  (def out @[])
  (each part (string/split "/" joined)
    (case part "" nil "." nil ".." (array/pop out) (array/push out part)))
  (string "/" (string/join out "/")))

(defn- resolve-from [input base home]
  (def t (string/trim input))
  (cond (= t "~") home
        (string/has-prefix? "~/" t) (string home (string/slice t 1))
        (lexical-resolve base t)))

(defn- relative [from to]
  (def f (filter |(not (empty? $)) (string/split "/" from)))
  (def t (filter |(not (empty? $)) (string/split "/" to)))
  (var shared 0)
  (while (and (< shared (length f)) (< shared (length t)) (= (f shared) (t shared))) (++ shared))
  (string/join [;(map (fn [_] "..") (slice f shared)) ;(slice t shared)] "/"))

(defn git-install-path
  "Where a git source is cloned for `scope` (:user or :project)."
  [source scope cwd agent-dir]
  (string (if (= scope :project) (string cwd "/" settings/config-dir) agent-dir)
          "/git/" (source :host) "/" (source :path)))

(defn- base-dir [scope cwd agent-dir]
  (if (= scope :project) (string cwd "/" settings/config-dir) agent-dir))

# ------------------------------------------------------------------
# Discovery

(defn- mode [p] (os/stat p :mode))
(defn- extension? [name ext] (and (string/has-suffix? (string "." ext) name) (> (length name) (inc (length ext)))))

(defn- ignore-rules-of
  "`rules` plus the rules of `dir`'s ignore files, prefixed to be relative to `root`."
  [rules dir root]
  (def prefix (if (= dir root) "" (string (relative root dir) "/")))
  (def out (array/slice rules))
  (each f [".gitignore" ".ignore" ".fdignore"]
    (when-let [text (try (slurp (string dir "/" f)) ([_] nil))]
      (each line (string/split "\n" (string text))
        (def t (string/trim line))
        (unless (or (empty? t) (and (string/has-prefix? "#" t) (not (string/has-prefix? `\#` t))))
          (var p line)
          (var negated false)
          (cond (string/has-prefix? "!" p) (do (set negated true) (set p (string/slice p 1)))
                (string/has-prefix? `\!` p) (set p (string/slice p 1)))
          (when (string/has-prefix? "/" p) (set p (string/slice p 1)))
          (when-let [r (gitignore/rule (string (if negated "!" "") prefix p))] (array/push out r))))))
  out)

(defn- entries [dir] (sort (try (os/dir dir) ([_] @[]))))

(defn- collect-files
  "Every file with extension `ext` under `dir`, honouring ignore files."
  [dir ext]
  (def out @[])
  (defn walk [d rules]
    (def rules (ignore-rules-of rules d dir))
    (each name (entries d)
      (def p (string d "/" name))
      (def m (mode p))
      (unless (or (string/has-prefix? "." name) (= name "node_modules") (nil? m)
                  (gitignore/ignored? rules (relative dir p) (= m :directory)))
        (cond (= m :directory) (walk p rules)
              (and (= m :file) (extension? name ext)) (array/push out p)))))
  (when (mode dir) (walk dir @[]))
  out)

(defn- collect-skill-entries
  "The SKILL.md files under `dir` (a directory holding one is not searched
  further), and with `loose-md` the .md files at its root."
  [dir loose-md]
  (def out @[])
  (defn walk [d rules]
    (def rules (ignore-rules-of rules d dir))
    (def skill (string d "/SKILL.md"))
    (if (and (= :file (mode skill)) (not (gitignore/ignored? rules (relative dir skill) false)))
      (array/push out skill)
      (each name (entries d)
        (def p (string d "/" name))
        (def m (mode p))
        (unless (or (string/has-prefix? "." name) (= name "node_modules") (nil? m))
          (cond
            (and loose-md (= d dir) (= m :file) (extension? name "md")
                 (not (gitignore/ignored? rules (relative dir p) false)))
            (array/push out p)
            (and (= m :directory) (not (gitignore/ignored? rules (relative dir p) true)))
            (walk p rules))))))
  (when (mode dir) (walk dir @[]))
  out)

(defn- top-level-files [dir ext]
  (def rules (ignore-rules-of @[] dir dir))
  (seq [name :in (entries dir)
        :let [p (string dir "/" name) m (mode p)]
        :when (and (= m :file) (not (string/has-prefix? "." name)) (extension? name ext)
                   (not (gitignore/ignored? rules name false)))]
    p))

(defn- resource-files [dir type]
  (case type
    :skills (collect-skill-entries dir true)
    :prompts (collect-files dir "md")
    :themes (collect-files dir "json")))

(defn- files-from-paths [paths type]
  (mapcat |(case (mode $) :file [$] :directory (resource-files $ type) []) paths))

(defn read-manifest
  "The package.json `pi` manifest of a package root: {:skills :prompts :themes} entry lists, or nil."
  [root]
  (when-let [text (try (slurp (string root "/package.json")) ([_] nil))
             doc (try (json/decode text) ([_] nil))
             pi (and (dictionary? doc) (get doc :pi))]
    (when (dictionary? pi)
      (tabseq [t :in resource-types :when (indexed? (get pi t))]
        t (filter string? (get pi t))))))

# ------------------------------------------------------------------
# Patterns

(defn- override? [entry] (some |(string/has-prefix? $ entry) ["!" "+" "-"]))
(defn- glob? [entry] (or (string/find "*" entry) (string/find "?" entry)))
(defn- pattern? [entry] (or (override? entry) (glob? entry)))

(defn- candidates
  "The names a pattern is matched against for `file` under `base`: its
  relative path, name and full path, and for a SKILL.md its directory's."
  [file base]
  (def parts (string/split "/" file))
  (def own [(relative base file) (last parts) file])
  (if (= "SKILL.md" (last parts))
    (let [parent (string/join (slice parts 0 -2) "/")]
      [;own (relative base parent) (last (slice parts 0 -2)) parent])
    own))

(defn- matches-any? [file patterns base]
  (def cs (candidates file base))
  (some (fn [p]
          (def m (try (glob/compile p :literal-separator true) ([_] nil)))
          (and m (some m cs)))
        patterns))

(defn- matches-exact? [file patterns base]
  (def cs (candidates file base))
  (some (fn [p]
          (def n (if (string/has-prefix? "./" p) (string/slice p 2) p))
          (or (= n (cs 0)) (= n (cs 2)) (and (> (length cs) 3) (or (= n (cs 3)) (= n (cs 5))))))
        patterns))

(defn- split-overrides [patterns]
  (def out @{:include @[] :exclude @[] :force-include @[] :force-exclude @[]})
  (each p patterns
    (cond (string/has-prefix? "+" p) (array/push (out :force-include) (string/slice p 1))
          (string/has-prefix? "-" p) (array/push (out :force-exclude) (string/slice p 1))
          (string/has-prefix? "!" p) (array/push (out :exclude) (string/slice p 1))
          (array/push (out :include) p)))
  out)

(defn apply-patterns
  "The files of `files` that `patterns` (relative to `base`) leave enabled."
  [files patterns base]
  (def o (split-overrides patterns))
  (def result (if (empty? (o :include)) (array/slice files) (filter |(matches-any? $ (o :include) base) files)))
  (def result (filter |(not (and (not (empty? (o :exclude))) (matches-any? $ (o :exclude) base))) result))
  (unless (empty? (o :force-include))
    (each f files
      (when (and (not (index-of f result)) (matches-exact? f (o :force-include) base)) (array/push result f))))
  (filter |(not (and (not (empty? (o :force-exclude))) (matches-exact? $ (o :force-exclude) base))) result))

(defn- enabled-by-overrides? [file patterns base]
  (def o (split-overrides (filter override? patterns)))
  (var enabled true)
  (when (and (not (empty? (o :exclude))) (matches-any? file (o :exclude) base)) (set enabled false))
  (when (and (not (empty? (o :force-include))) (matches-exact? file (o :force-include) base)) (set enabled true))
  (when (and (not (empty? (o :force-exclude))) (matches-exact? file (o :force-exclude) base)) (set enabled false))
  enabled)

# ------------------------------------------------------------------
# npm

(defn- capture
  "A program's trimmed standard output; an error naming it and its stderr when it fails."
  [argv &opt dir]
  (def proc (os/spawn (if dir ["git" "-C" dir ;(slice argv 1)] argv) :p {:out :pipe :err :pipe}))
  (def got (ev/chan 2))
  (each k [:out :err] (ev/go (fn [] (ev/give got [k (string (:read (proc k) :all))]))))
  (def streams (tabseq [_ :range [0 2] :let [[k v] (ev/take got)]] k v))
  (def code (os/proc-wait proc))
  (os/proc-close proc)
  (unless (zero? code)
    (errorf "%s exited with %d: %s" (string/join argv " ") code (string/trim (or (streams :err) ""))))
  (string/trim (or (streams :out) "")))

(defn npm-command
  "The npm command, as argv: the settings' `npmCommand`, else `npm`."
  [m]
  (def configured (get-in m [:global :npmCommand]))
  (if (and (indexed? configured) (not (empty? configured))) (tuple ;configured) ["npm"]))

(def- npm-roots "Each npm command's global module root, asked once per process." @{})

(defn npm-global-root
  "Where `npm install -g` puts packages (`npm root -g`)."
  [m]
  (def command (npm-command m))
  (def key (string/join command "\0"))
  (or (npm-roots key)
      (let [root (capture [;command "root" "-g"])] (put npm-roots key root) root)))

# ------------------------------------------------------------------
# Resolution

(defn- precedence
  "Lower first: project local, project auto, user local, user auto, package, built-in."
  [meta]
  (cond (= (meta :source) :builtin) 5
        (= (meta :origin) :package) 4
        (+ (if (= (meta :scope) :project) 0 2) (if (= (meta :source) :local) 0 1))))

(defn- package-resources
  "Add a package root's resources to `acc` (via `add`)."
  [root filter-spec meta add]
  (def manifest (read-manifest root))
  (each type resource-types
    (def entries (and manifest (manifest type)))
    (def from-manifest
      (when entries
        (let [resolved (mapcat |(if (glob? $)
                                  (let [m (glob/compile (if (string/has-prefix? "./" $) (string/slice $ 2) $) :literal-separator true)]
                                    (seq [f :in (array/concat @[] (collect-files root "md") (collect-files root "json")
                                                              (collect-skill-entries root false))
                                          :let [rel (relative root f) dir (relative root (string/join (slice (string/split "/" f) 0 -2) "/"))]
                                          :when (or (m rel) (m dir))]
                                      (if (m rel) f (string/join (slice (string/split "/" f) 0 -2) "/"))))
                                  [(lexical-resolve root $)])
                               (filter |(not (override? $)) entries))
              files (files-from-paths (distinct resolved) type)
              pats (filter override? entries)]
          (if (empty? pats) files (apply-patterns files pats root)))))
    (def convention (string root "/" type))
    (def all (or from-manifest (if (mode convention) (resource-files convention type) @[])))
    (def user-patterns (and filter-spec (get filter-spec type)))
    (cond
      (nil? user-patterns) (each f all (add type f meta true))
      (empty? user-patterns) (each f all (add type f meta false))
      (let [on (apply-patterns all user-patterns root)]
        (each f all (add type f meta (truthy? (index-of f on))))))))

(defn resolve
  ```The resources a session in `cwd` loads, from the settings manager `m`
  (settings/open): {:skills paths :prompts paths :themes paths :diagnostics
  :scope-of (fn [path] :user|:project|nil) :all {type [{:path :enabled
  :meta}]}}, enabled paths only, in precedence order. Git packages not yet
  installed are skipped with a diagnostic (`install` clones them).
  `bundled` is the built-in skills directory (nil: none), loaded last
  unless `enableBuiltinSkills` is false; its websearch skill is on only
  when `websearch` is true, and the user's skill overrides apply to it.```
  [m &named home bundled websearch]
  (def cwd (m :cwd))
  (def agent-dir (m :dir))
  (default home "")
  (def acc (tabseq [t :in resource-types] t @[]))
  (def seen (tabseq [t :in resource-types] t @{}))
  (def diagnostics @[])
  (defn add [type path meta enabled]
    (unless (or (empty? path) (get-in seen [type path]))
      (put-in seen [type path] true)
      (array/push (acc type) {:path path :meta meta :enabled enabled})))
  # Configured packages: the global file's only (a project file cannot install code).
  (def configured @{})
  (each entry (or (get-in m [:global :packages]) [])
    (def [source filter-spec] (if (dictionary? entry) [(get entry :source) entry] [entry nil]))
    (when (string? source)
      (def parsed (parse-source source))
      (def identity (case (parsed :type)
                      :npm (string "npm:" (parsed :name))
                      :git (string "git:" (parsed :host) "/" (parsed :path))
                      (string "local:" (resolve-from (parsed :path) agent-dir home))))
      (unless (configured identity)
        (put configured identity true)
        (def meta {:source source :scope :user :origin :package})
        (case (parsed :type)
          :local (let [root (resolve-from (parsed :path) agent-dir home)]
                   (when (= :directory (mode root)) (package-resources root filter-spec (merge meta {:base-dir root}) add)))
          :git (let [root (git-install-path parsed :user cwd agent-dir)]
                 (if (mode root)
                   (package-resources root filter-spec (merge meta {:base-dir root}) add)
                   (array/push diagnostics {:type :warning :message (string "package not installed: " source) :path root})))
          :npm (let [[ok root] (protect (npm-global-root m))
                     path (when ok (string root "/" (parsed :name)))]
                 (cond
                   (not ok) (array/push diagnostics {:type :warning :message (string "npm is not available for " source ": " root)})
                   (= :directory (mode path)) (package-resources path filter-spec (merge meta {:base-dir path}) add)
                   (array/push diagnostics {:type :warning :message (string "package not installed: " source) :path path})))))))
  # The settings' own entries, project first.
  (each type resource-types
    (each [scope doc] [[:project (m :project)] [:user (m :global)]]
      (def entries (filter string? (or (get doc type) [])))
      (unless (empty? entries)
        (def base (base-dir scope cwd agent-dir))
        (def plain (filter |(not (pattern? $)) entries))
        (def files (files-from-paths (map |(resolve-from $ base home) plain) type))
        (def on (apply-patterns files (filter pattern? entries) base))
        (each f files (add type f {:source :local :scope scope :origin :top-level} (truthy? (index-of f on)))))))
  # Auto-discovery: the project's directories, then the user's. The project's
  # skills include the `.agents/skills` directories from the cwd up to its
  # git root (else the filesystem root).
  (var git-root nil)
  (var up cwd)
  (while (and (nil? git-root) (not (empty? up)))
    (if (os/stat (string up "/.git")) (set git-root up)
      (set up (string/join (slice (string/split "/" up) 0 -2) "/"))))
  (def ancestor-agents-skills @[])
  (var dir (string/trimr cwd "/"))
  (forever
    (array/push ancestor-agents-skills (string dir "/.agents/skills"))
    (when (or (= dir git-root) (empty? dir)) (break))
    (set dir (string/join (slice (string/split "/" dir) 0 -2) "/")))
  (each [scope base extra-skills]
        [[:project (base-dir :project cwd agent-dir)
          (let [user-agents (string home "/.agents/skills")]
            (mapcat |(collect-skill-entries $ false)
                    (filter |(not= $ user-agents) ancestor-agents-skills)))]
         [:user agent-dir (collect-skill-entries (string home "/.agents/skills") false)]]
    (def doc (if (= scope :project) (m :project) (m :global)))
    (def meta {:source :auto :scope scope :origin :top-level :base-dir base})
    (each [type files] [[:skills [;(collect-skill-entries (string base "/skills") true) ;extra-skills]]
                        [:prompts (top-level-files (string base "/prompts") "md")]
                        [:themes (top-level-files (string base "/themes") "json")]]
      (def overrides (filter string? (or (get doc type) [])))
      (each f files (add type f meta (enabled-by-overrides? f overrides base)))))
  # The built-in skills: shipped with the build, so an empty directory is a
  # packaging fault worth a warning rather than silence.
  (when (and bundled (not= false (get-in m [:global :enableBuiltinSkills])))
    (def files (collect-skill-entries bundled true))
    (when (empty? files)
      (array/push diagnostics
                  {:type :warning :path bundled
                   :message (if (mode bundled)
                              "built-in skills directory contains no skills; this build may be packaged incorrectly"
                              "built-in skills directory not found; this build may be packaged incorrectly")}))
    (def overrides [;(filter string? (or (get-in m [:global :skills]) [])) ;(if websearch [] ["-websearch/SKILL.md"])])
    (each f files
      (add :skills f {:source :builtin :scope :user :origin :top-level :base-dir bundled}
           (enabled-by-overrides? f overrides bundled))))
  (def resolved
    (tabseq [t :in resource-types]
      t (let [seen-real @{}]
          (filter (fn [r]
                    (def real (or (try (os/realpath (r :path)) ([_] nil)) (r :path)))
                    (unless (seen-real real) (put seen-real real true)))
                  # Stable: within a rank, the order they were added.
                  (map last (sort (seq [[i r] :pairs (acc t)] [(precedence (r :meta)) i r])))))))
  (def scopes (tabseq [t :in resource-types r :in (resolved t)] (r :path) (get-in r [:meta :scope])))
  {:skills (map |($ :path) (filter |($ :enabled) (resolved :skills)))
   :prompts (map |($ :path) (filter |($ :enabled) (resolved :prompts)))
   :themes (map |($ :path) (filter |($ :enabled) (resolved :themes)))
   :all resolved
   :diagnostics diagnostics
   :scope-of (fn [path] (scopes path))})

# ------------------------------------------------------------------
# Install and remove

(defn- run [argv &opt dir]
  (def code (os/execute (if dir ["git" "-C" dir ;(slice argv 1)] argv) :p))
  (unless (zero? code) (errorf "%s exited with %d" (string/join argv " ") code)))

(defn- make-dirs [path]
  (var at "")
  (each part (filter |(not (empty? $)) (string/split "/" path))
    (set at (string at "/" part))
    (unless (os/stat at) (os/mkdir at))))

(defn install-git
  "Clone a git source into its install path for `scope` (nothing when it is there); returns the path."
  [source scope cwd agent-dir]
  (def target (git-install-path source scope cwd agent-dir))
  (unless (os/stat target)
    (def root (string (base-dir scope cwd agent-dir) "/git"))
    (make-dirs root)
    (unless (os/stat (string root "/.gitignore")) (spit (string root "/.gitignore") "*\n!.gitignore\n"))
    (make-dirs (string/join (slice (string/split "/" target) 0 -2) "/"))
    (run ["git" "clone" "--quiet" (source :repo) target])
    (when (source :ref) (run ["git" "checkout" "--quiet" (source :ref)] target)))
  target)

(defn- same-source? [a b agent-dir home]
  (def [pa pb] [(parse-source a) (parse-source b)])
  (and (= (pa :type) (pb :type))
       (case (pa :type)
         :git (and (= (pa :host) (pb :host)) (= (pa :path) (pb :path)))
         :npm (= (pa :name) (pb :name))
         (= (resolve-from (pa :path) agent-dir home) (resolve-from (pb :path) agent-dir home)))))

(defn- entry-source [e] (if (dictionary? e) (get e :source) e))

(defn install
  ```Install `source` for the user: clone a git source, `npm install -g` an
  npm one, and add it to the global settings' `packages` (a local path as
  given, resolved from the agent dir). Returns true when it was added, false
  when an equivalent source was configured already.```
  [m source &named home]
  (def parsed (parse-source source))
  (case (parsed :type)
    :npm (run [;(npm-command m) "install" "-g" (parsed :spec)])
    :git (install-git parsed :user (m :cwd) (m :dir))
    :local (unless (mode (resolve-from (parsed :path) (m :dir) (or home "")))
             (errorf "package path does not exist: %s" source)))
  (def current (or (get-in m [:global :packages]) []))
  (if (some |(same-source? (entry-source $) source (m :dir) (or home "")) current)
    false
    (do (settings/persist-field m :global :packages [;current source]) true)))

(defn- npm-project-root
  "Where a project's npm packages install (`npm install --prefix`)."
  [cwd]
  (string cwd "/" settings/config-dir "/npm"))

(defn- scope-packages
  "The `packages` a scope's settings configure (a project's as written)."
  [m scope]
  (or (get-in m (if (= scope :project) [:project-raw :packages] [:global :packages])) []))

(defn- npm-path
  "Where an npm source is installed for `scope` (nil when npm cannot say)."
  [m parsed scope]
  (if (= scope :project)
    (string (npm-project-root (m :cwd)) "/node_modules/" (parsed :name))
    (let [[ok root] (protect (npm-global-root m))] (when ok (string root "/" (parsed :name))))))

(defn remove
  ```Remove `source` from the `scope` settings' `packages` (:user, the
  default, or :project), and its installed files: an npm package uninstalled
  globally (a project's from its `.prime/agent/npm` prefix), a git clone
  deleted. Returns true when the settings named it.```
  [m source &named home scope]
  (default scope :user)
  (def parsed (parse-source source))
  (when (= (parsed :type) :npm)
    (if (= scope :project)
      (let [root (npm-project-root (m :cwd))]
        (when (os/stat root) (run [;(npm-command m) "uninstall" (parsed :name) "--prefix" root])))
      (run [;(npm-command m) "uninstall" "-g" (parsed :name)])))
  (when (= (parsed :type) :git)
    (def target (git-install-path parsed scope (m :cwd) (m :dir)))
    (when (os/stat target)
      (run ["rm" "-rf" "--" target])
      # Prune the parents the clone left empty, up to the install root.
      (def root (string (base-dir scope (m :cwd) (m :dir)) "/git"))
      (var dir (string/join (slice (string/split "/" target) 0 -2) "/"))
      (while (and (string/has-prefix? (string root "/") dir) (empty? (os/dir dir)))
        (os/rmdir dir)
        (set dir (string/join (slice (string/split "/" dir) 0 -2) "/")))))
  (def base (base-dir scope (m :cwd) (m :dir)))
  (def current (scope-packages m scope))
  (def kept (filter |(not (same-source? (entry-source $) source base (or home ""))) current))
  (unless (= (length kept) (length current))
    (def errors-before (length (m :errors)))
    (settings/persist-field m (if (= scope :project) :project :global) :packages kept)
    (when-let [e (get (m :errors) errors-before)] (error (e :message)))
    true))

(defn list-packages
  ```The configured packages, the user's then the project's: [{:source
  :scope :type :filtered :installed path-or-nil}] (`:filtered` when the
  entry names which of its resources load).```
  [m &named home]
  (seq [scope :in [:user :project]
        e :in (scope-packages m scope)
        :let [source (entry-source e)
              parsed (parse-source source)
              path (case (parsed :type)
                     :git (git-install-path parsed scope (m :cwd) (m :dir))
                     :local (resolve-from (parsed :path) (base-dir scope (m :cwd) (m :dir)) (or home ""))
                     :npm (npm-path m parsed scope))]]
    {:source source :scope scope :type (parsed :type) :filtered (dictionary? e)
     :installed (when (and path (mode path)) path)}))

(defn update
  ```Bring the configured packages (the user's and the project's) up to
  date, or only those that are `source` (an unknown one is an error naming a
  configured package it may mean). An unpinned npm package is installed
  again at its latest version when npm reports a newer one than it holds
  (globally, or a project's under its `.prime/agent/npm` prefix); an
  unpinned git package is fetched and reset to its upstream (a missing clone
  is cloned); pinned and local packages stay as they are. Returns the
  sources updated.```
  [m &opt source &named home]
  (def configured (seq [scope :in [:user :project] e :in (scope-packages m scope)] [scope (entry-source e)]))
  (def chosen (if source
                (filter (fn [[scope s]] (same-source? s source (base-dir scope (m :cwd) (m :dir)) (or home ""))) configured)
                configured))
  (when (and source (empty? chosen))
    (def trimmed (string/trim source))
    (def near (find |(let [p (parse-source $)]
                       (case (p :type)
                         :npm (or (= trimmed (p :name)) (= trimmed (p :spec)))
                         :git (or (= trimmed (string (p :host) "/" (p :path)))
                                  (= trimmed (string (p :host) "/" (p :path) "@" (p :ref))))
                         false))
                    (map last configured)))
    (errorf "No matching package found for %s.%s" source (if near (string " Did you mean " near "?") "")))
  (def updated @[])
  (each [scope s] chosen
    (def p (parse-source s))
    (unless (p :pinned)
      (case (p :type)
        :npm (let [installed (string (npm-path m p scope) "/package.json")
                   have (when (os/stat installed) (get (json/decode (slurp installed) :string) "version"))
                   [ok latest] (protect (json/decode (capture [;(npm-command m) "view" (p :name) "version" "--json"])))]
               (unless (and have ok (= have latest))
                 (if (= scope :project)
                   (let [root (npm-project-root (m :cwd))]
                     # The prefix is a private npm project the checkout ignores.
                     (make-dirs root)
                     (unless (os/stat (string root "/.gitignore")) (spit (string root "/.gitignore") "*\n!.gitignore\n"))
                     (unless (os/stat (string root "/package.json"))
                       (spit (string root "/package.json") "{\n  \"name\": \"pi-extensions\",\n  \"private\": true\n}"))
                     (run [;(npm-command m) "install" (string (p :name) "@latest") "--prefix" root]))
                   (run [;(npm-command m) "install" "-g" (string (p :name) "@latest")]))
                 (array/push updated s)))
        :git (let [dir (git-install-path p scope (m :cwd) (m :dir))]
               (if (not (os/stat dir))
                 (do (install-git p scope (m :cwd) (m :dir)) (array/push updated s))
                 (let [upstream (try (capture ["git" "rev-parse" "--abbrev-ref" "@{upstream}"] dir) ([_] ""))
                       target (if (string/has-prefix? "origin/" upstream)
                                "@{upstream}"
                                (do (run ["git" "remote" "set-head" "origin" "-a"] dir) "origin/HEAD"))]
                   (run ["git" "fetch" "--quiet" "--prune" "--no-tags" "origin"] dir)
                   (unless (= (capture ["git" "rev-parse" "HEAD"] dir) (capture ["git" "rev-parse" target] dir))
                     (run ["git" "reset" "--quiet" "--hard" target] dir)
                     # Package checkouts are pristine after an update.
                     (run ["git" "clean" "-fdxq"] dir)
                     (array/push updated s)))))
        nil)))
  updated)
