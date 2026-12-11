# Packages: source parsing, resolution with manifests, patterns and
# auto-discovery, and install from a path or git, from pa_core::packages's tests.
(use ./harness)
(import ../src/packages :as packages)
(import ../src/settings :as settings)
(import ../src/resources :as resources)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-packages-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn mkdirs [path]
  (var at "")
  (each part (filter |(not (empty? $)) (string/split "/" path))
    (set at (string at "/" part))
    (unless (os/stat at) (os/mkdir at)))
  path)
(defn fresh [] (++ n) (mkdirs (string tmp "/" n)))
(defn write [path text] (mkdirs (string/join (slice (string/split "/" path) 0 -2) "/")) (spit path text) path)
(defn skill [dir name] (write (string dir "/" name "/SKILL.md") (string "---\nname: " name "\ndescription: " name " skill\n---\nbody")))
(defn manager [d &opt global]
  (mkdirs (string d "/agent"))
  (mkdirs (string d "/proj"))
  (when global (write (string d "/agent/settings.json") global))
  (settings/open (string d "/agent") :cwd (string d "/proj")))
(defn rel [d paths] (map |(string/slice $ (inc (length d))) paths))

(deftest documented-source-forms
  (each [source kind] [["npm:@scope/pkg@1.2.3" :npm] ["npm:pkg" :npm] ["git:github.com/user/repo@v1" :git]
                       ["https://github.com/user/repo@v1" :git] ["git:git@github.com:user/repo@v1" :git]
                       ["ssh://git@github.com/user/repo@v1" :git] ["/absolute/path/to/package" :local]
                       ["./relative/path" :local] ["../relative/path" :local] ["github.com/user/repo" :local]]
    (is= [source kind] [source ((packages/parse-source source) :type)]))
  (is= {:type :npm :spec "@scope/pkg@1.2.3" :name "@scope/pkg" :pinned true} (packages/parse-source "npm:@scope/pkg@1.2.3"))
  (is= {:type :local :path "./packages/agent-timers"} (packages/parse-source "./packages/agent-timers"))
  (is= {:type :git :repo "https://github.com/user/repo" :host "github.com" :path "user/repo" :ref nil :pinned false}
       (packages/parse-source "https://github.com/user/repo"))
  (is= {:type :git :repo "https://github.com/user/repo" :host "github.com" :path "user/repo" :ref "v1.2.3" :pinned true}
       (packages/parse-source "https://github.com/user/repo@v1.2.3"))
  (is= "feature/branch" ((packages/parse-source "https://github.com/user/repo@feature/branch") :ref))
  (is= {:type :git :repo "https://github.com/user/repo" :host "github.com" :path "user/repo" :ref nil :pinned false}
       (packages/parse-source "git:github.com/user/repo"))
  (is= "user/repo" ((packages/parse-source "https://github.com/user/repo.git") :path))
  (each url ["https://gitlab.com/user/repo" "https://bitbucket.org/user/repo" "git:gitlab:user/repo"]
    (is= [url "user/repo"] [url ((packages/parse-source url) :path)]))
  (is= {:type :git :repo "git@github.com:user/repo" :host "github.com" :path "user/repo" :ref nil :pinned false}
       (packages/parse-source "git:git@github.com:user/repo"))
  (is= {:type :git :repo "ssh://git@github.com/user/repo" :host "github.com" :path "user/repo" :ref nil :pinned false}
       (packages/parse-source "git:ssh://git@github.com/user/repo"))
  (is= {:type :git :repo "https://git.example.com/team/tools.git" :host "git.example.com" :path "team/tools" :ref "main" :pinned true}
       (packages/parse-source "https://git.example.com/team/tools.git@main")))

(deftest patterns-filter-include-exclude-and-force
  (def base "/p")
  (def files ["/p/skills/a/SKILL.md" "/p/skills/b/SKILL.md" "/p/prompts/x.md"])
  (is= @["/p/skills/a/SKILL.md" "/p/skills/b/SKILL.md"] (packages/apply-patterns files ["skills/**"] base))
  (is= @["/p/skills/b/SKILL.md" "/p/prompts/x.md"] (packages/apply-patterns files ["!a"] base))
  (is= @["/p/prompts/x.md" "/p/skills/a/SKILL.md"] (packages/apply-patterns files ["prompts/*" "+skills/a"] base))
  (is= @["/p/skills/b/SKILL.md"] (packages/apply-patterns files ["skills/**" "-skills/a/SKILL.md"] base)))

(deftest a-local-package-resolves-by-manifest-or-convention
  (def d (fresh))
  (def by-convention (mkdirs (string d "/conv")))
  (skill (string by-convention "/skills") "conv-skill")
  (write (string by-convention "/prompts/review.md") "Review $1")
  (write (string by-convention "/prompts/nested/deep.md") "Deep")
  (def by-manifest (mkdirs (string d "/man")))
  (skill (string by-manifest "/lib") "kept")
  (skill (string by-manifest "/lib") "dropped")
  (skill (string by-manifest "/skills") "ignored-convention")
  (write (string by-manifest "/package.json") `{"pi": {"skills": ["./lib", "!dropped"]}}`)
  (def m (manager d (string `{"packages": ["` by-convention `", {"source": "` by-manifest `"}]}`)))
  (def r (packages/resolve m))
  (is= @["conv/skills/conv-skill/SKILL.md" "man/lib/kept/SKILL.md"] (rel d (r :skills)))
  (is= @["conv/prompts/nested/deep.md" "conv/prompts/review.md"] (rel d (r :prompts)))
  (is= @[] (r :diagnostics))
  # An object entry's own patterns filter the package's files.
  (def m2 (manager (fresh) (string `{"packages": [{"source": "` by-convention `", "skills": [], "prompts": ["review.md"]}]}`)))
  (def r2 (packages/resolve m2))
  (is= @[] (r2 :skills))
  (is= @["conv/prompts/review.md"] (rel d (r2 :prompts))))

(deftest settings-entries-and-auto-discovery-in-precedence-order
  (def d (fresh))
  (def m0 (manager d))
  (skill (string d "/agent/skills") "user-auto")
  (skill (string d "/agent/skills") "user-off")
  (skill (string d "/proj/.prime/agent/skills") "project-auto")
  (skill (string d "/proj/.agents/skills") "agents-dir")
  (write (string d "/proj/.prime/agent/prompts/p.md") "P")
  (skill (string d "/extra") "listed")
  (write (string d "/agent/settings.json") (string `{"skills": ["` d `/extra", "!user-off"]}`))
  (def m (settings/open (string d "/agent") :cwd (string d "/proj")))
  (def r (packages/resolve m :home (string d "/home")))
  (is= @["proj/.prime/agent/skills/project-auto/SKILL.md" "proj/.agents/skills/agents-dir/SKILL.md"
         "extra/listed/SKILL.md" "agent/skills/user-auto/SKILL.md"]
       (rel d (r :skills)))
  (is= @["proj/.prime/agent/prompts/p.md"] (rel d (r :prompts)))
  (is= :project ((r :scope-of) (string d "/proj/.agents/skills/agents-dir/SKILL.md"))))

(deftest a-project-file-cannot-configure-packages
  (def d (fresh))
  (def pkg (mkdirs (string d "/pkg")))
  (skill (string pkg "/skills") "from-project")
  (def m (manager d))
  (write (string d "/proj/.prime/agent/settings.json") (string `{"packages": ["` pkg `"]}`))
  (is= @[] ((packages/resolve (settings/open (string d "/agent") :cwd (string d "/proj"))) :skills)))

(deftest install-from-a-path-and-from-git
  (def d (fresh))
  (def m (manager d))
  (def pkg (mkdirs (string d "/pkg")))
  (skill (string pkg "/skills") "local-one")
  (is (packages/install m pkg))
  (is (not (packages/install m pkg)))
  (throws (packages/install m (string d "/missing")) "does not exist")
  (is= [pkg] (get-in (settings/open (string d "/agent")) [:global :packages]))
  # A git source clones into <agent dir>/git/<host>/<path>, at its ref.
  (def repo (mkdirs (string d "/repo")))
  (skill (string repo "/skills") "from-git")
  (os/execute ["git" "-C" repo "init" "--quiet"] :p)
  (os/execute ["git" "-C" repo "add" "."] :p)
  (os/execute ["git" "-C" repo "-c" "user.name=t" "-c" "user.email=t@t" "commit" "--quiet" "-m" "x"] :p)
  (def source {:type :git :repo repo :host "example.com" :path "team/tools" :ref nil :pinned false})
  (def target (packages/install-git source :user (m :cwd) (m :dir)))
  (is= (string d "/agent/git/example.com/team/tools") target)
  (is (os/stat (string target "/skills/from-git/SKILL.md")))
  (is= "*\n!.gitignore\n" (string (slurp (string d "/agent/git/.gitignore"))))
  (settings/persist-field m :global :packages [pkg "git:example.com/team/tools"])
  (def r (packages/resolve m))
  (is= @["pkg/skills/local-one/SKILL.md" "agent/git/example.com/team/tools/skills/from-git/SKILL.md"] (rel d (r :skills)))
  (is= @[{:source pkg :scope :user :type :local :filtered false :installed pkg}
         {:source "git:example.com/team/tools" :scope :user :type :git :filtered false :installed target}]
       (packages/list-packages m))
  (is (packages/remove m "git:example.com/team/tools"))
  (is (nil? (os/stat target)))
  # The parents the clone left empty go; the install root and its .gitignore stay.
  (is= @[".gitignore"] (os/dir (string d "/agent/git")))
  (is= [pkg] (tuple ;(get-in m [:global :packages]))))

(deftest an-npm-package-installs-resolves-updates-and-goes-through-the-npm-command
  (def d (fresh))
  # A stand-in npm: a global root under the test dir, a registry whose latest
  # version is in a file, and a log of what it was asked.
  (def npm-root (mkdirs (string d "/npm/lib/node_modules")))
  (write (string d "/latest") "1.0.0")
  (def npm (write (string d "/npm.sh") (string `#!/bin/sh
echo "$*" >> ` d `/npm.log
# -g NAME is the global root; NAME --prefix DIR is DIR/node_modules.
if [ "$2" = "-g" ]; then name="$3"; dest="` npm-root `"; else name="$2"; dest="$4/node_modules"; fi
name="${name%@*}"
case "$1" in
  root) echo ` npm-root ` ;;
  view) printf '"%s"
' "$(cat ` d `/latest)" ;;
  install) mkdir -p "$dest/$name/skills/$name"
           printf -- '---
name: %s
description: d
---
x' "$name" > "$dest/$name/skills/$name/SKILL.md"
           printf '{"name": "%s", "version": "%s"}' "$name" "$(cat ` d `/latest)" > "$dest/$name/package.json" ;;
  uninstall) rm -rf "$dest/$name" ;;
esac
`)))
  (os/chmod npm 8r755)
  (def m (manager d (string `{"npmCommand": ["` npm `"]}`)))
  (is (packages/install m "npm:tool"))
  (is= @[(string npm-root "/tool/skills/tool/SKILL.md")] ((packages/resolve m) :skills))
  (is= @[{:source "npm:tool" :scope :user :type :npm :filtered false :installed (string npm-root "/tool")}] (packages/list-packages m))
  # Up to date: npm is asked, nothing is installed again.
  (is= @[] (packages/update m))
  (write (string d "/latest") "2.0.0")
  (is= @["npm:tool"] (packages/update m "npm:tool"))
  (throws (packages/update m "tool") "No matching package found for tool. Did you mean npm:tool?")
  (is (packages/remove m "npm:tool"))
  (is= @["install -g tool" "root -g" "view tool version --json" "view tool version --json" "install -g tool@latest" "uninstall -g tool"]
       (string/split "\n" (string/trim (slurp (string d "/npm.log")))))
  # A project's npm package lives under its `.prime/agent/npm` prefix: an
  # update installs it there, the list finds it there, a project removal
  # uninstalls it from there.
  (os/rm (string d "/npm.log"))
  (def project-root (string d "/proj/.prime/agent/npm"))
  (write (string d "/proj/.prime/agent/settings.json") `{"packages": ["npm:tool"]}`)
  (def mp (settings/open (string d "/agent") :cwd (string d "/proj")))
  (is= @["npm:tool"] (packages/update mp "npm:tool"))
  (is= @[{:source "npm:tool" :scope :project :type :npm :filtered false :installed (string project-root "/node_modules/tool")}]
       (packages/list-packages mp))
  (is (packages/remove mp "npm:tool" :scope :project))
  (is= @[] (packages/list-packages (settings/open (string d "/agent") :cwd (string d "/proj"))))
  (is= @["view tool version --json" (string "install tool@latest --prefix " project-root)
         (string "uninstall tool --prefix " project-root)]
       (string/split "\n" (string/trim (slurp (string d "/npm.log")))))
  (is= "*\n!.gitignore\n" (string (slurp (string project-root "/.gitignore")))))

(deftest a-git-package-updates-to-its-upstream
  (def d (fresh))
  (def m (manager d))
  (def repo (mkdirs (string d "/repo")))
  (defn commit [name]
    (skill (string repo "/skills") name)
    (os/execute ["git" "-C" repo "add" "."] :p)
    (os/execute ["git" "-C" repo "-c" "user.name=t" "-c" "user.email=t@t" "commit" "--quiet" "-m" name] :p))
  (os/execute ["git" "-C" repo "init" "--quiet"] :p)
  (commit "first")
  (def source {:type :git :repo repo :host "example.com" :path "team/tools" :ref nil :pinned false})
  (def target (packages/install-git source :user (m :cwd) (m :dir)))
  (settings/persist-field m :global :packages ["git:example.com/team/tools" "git:example.com/team/pinned@v1"])
  (is= @[] (packages/update m "git:example.com/team/tools"))
  (commit "second")
  (spit (string target "/stray") "left behind")
  (is= @["git:example.com/team/tools"] (packages/update m "git:example.com/team/tools"))
  (is (os/stat (string target "/skills/second/SKILL.md")))
  (is (nil? (os/stat (string target "/stray")))))

(deftest resources-load-context-files-system-prompts-and-skills
  (def d (fresh))
  (def m0 (manager d))
  (write (string d "/agent/AGENTS.md") "global")
  (write (string d "/AGENTS.md") "outer")
  (write (string d "/proj/CLAUDE.md") "project")
  (write (string d "/proj/.prime/agent/SYSTEM.md") "Custom system")
  (write (string d "/agent/SYSTEM.md") "Global system")
  (write (string d "/agent/APPEND_SYSTEM.md") "Appended")
  (def code-skill (string d "/proj/.prime/agent/skills/code"))
  (skill (string d "/proj/.prime/agent/skills") "code")
  (write (string code-skill "/skill.janet") "(defn would-run [] 1)")
  (def user-skill (string d "/agent/skills/user-code"))
  (skill (string d "/agent/skills") "user-code")
  (write (string user-skill "/skill.janet") "(defn user-code [] 1)")
  (def r (resources/load (settings/open (string d "/agent") :cwd (string d "/proj"))))
  (is= [(string d "/agent/AGENTS.md") "global"] (first (r :context-files)))
  (is= @["outer" "project"] (map last (slice (r :context-files) -3)))
  (is= "Custom system" (r :system-prompt))
  (is= "Appended" (r :append-prompt))
  # A repository's skill code is never offered; the user's is. The built-in
  # skills (src/builtin-skills) load last; websearch only with a search key.
  (is= @[["code" :markdown] ["user-code" :janet]]
       (map |[($ :name) ($ :kind)] (filter |(not= "builtin" (string ($ :source))) (r :skills))))
  (is= (filter |(not= $ "websearch") (sort (os/dir resources/builtin-skills-dir)))
       (map |($ :name) (filter |(= "builtin" (string ($ :source))) (r :skills)))))

(deftest bundled-skills-load-last-with-websearch-riding-its-credential
  (def d (fresh))
  (def bundled (string d "/bundled"))
  (skill bundled "websearch")
  (skill bundled "other-skill")
  (skill (string d "/agent/skills") "mine")
  (defn loaded [global &opt env]
    (rel d (map |($ :file) ((resources/load (manager d global) :bundled bundled :env (or env {}) :home (string d "/home")) :skills))))
  (def overriding `{"skills": ["-other-skill/SKILL.md"]}`)
  # A keyless machine leaves websearch off; the user's overrides apply to the built-ins.
  (is= @["agent/skills/mine/SKILL.md"] (loaded overriding))
  (is= @["agent/skills/mine/SKILL.md" "bundled/websearch/SKILL.md"] (loaded overriding {"SERPER_API_KEY" "k"}))
  # A stored key enables it too; an explicit false wins over it.
  (write (string d "/agent/auth.json") `{"serper": {"type": "api_key", "key": "stored"}}`)
  (is= @["agent/skills/mine/SKILL.md" "bundled/websearch/SKILL.md"] (loaded overriding))
  (is= @["agent/skills/mine/SKILL.md" "bundled/other-skill/SKILL.md"] (loaded `{"bundledSkills": {"websearch": false}}`))
  (is= @["agent/skills/mine/SKILL.md"] (loaded `{"enableBuiltinSkills": false}`))
  (is= @[{:type :warning :path (string d "/none")
          :message "built-in skills directory not found; this build may be packaged incorrectly"}]
       ((packages/resolve (manager d "{}") :bundled (string d "/none")) :diagnostics)))

(os/execute ["rm" "-rf" tmp] :p)
(report)
