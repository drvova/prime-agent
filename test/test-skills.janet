# Skills on disk, front matter and prompt templates, from pa_core::skills's tests.
(use ./harness)
(import ../src/skills :as skills)
(import ../src/std/yaml :as yaml)
(import ../src/session :as session)
(import ../src/kernel/worker :as worker)
(import ../src/log :as log)
(import ../src/reuse :as reuse)
(import ../src/resources :as resources)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-skills-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn mkdirs [path]
  (var at "")
  (each part (filter |(not (empty? $)) (string/split "/" path))
    (set at (string at "/" part))
    (unless (os/stat at) (os/mkdir at)))
  path)
(defn fresh [] (++ n) (mkdirs (string tmp "/" n)))
(defn write-skill [root name description &opt extra]
  (mkdirs (string root "/" name))
  (spit (string root "/" name "/SKILL.md")
        (string "---\nname: " name "\ndescription: " description "\n" (or extra "") "---\nUse " name ".")))
(defn names [r] (map |($ :name) (r :skills)))

(deftest yaml-front-matter-subset
  (is= {"name" "x" "list" ["a" "b"] "nested" {"k" 1 "on" true} "text" "a\nb\n" "q" "it's: here"}
       (yaml/decode "name: x\nlist:\n  - a\n  - b\nnested:\n  k: 1\n  on: true  # c\ntext: |\n  a\n  b\nq: 'it''s: here'\n"))
  (is= ["x" {"a" 1 "b" [1 2]}] (yaml/decode "- x\n- a: 1\n  b: [1, 2]\n"))
  (throws (yaml/decode "description: Use when: x\n") "line 1")
  (throws (yaml/decode "a: 1\n  b: 2\n") "line 2"))

(deftest front-matter-parsing
  (is= [{"name" "my-skill" "description" "A skill"} "Use it well."]
       (skills/parse-frontmatter "---\nname: my-skill\ndescription: A skill\n---\nUse it well."))
  (is= [{} "Just text"] (skills/parse-frontmatter "Just text"))
  (is= [{} "---\nname: x\nno end"] (skills/parse-frontmatter "---\nname: x\nno end"))
  (each text ["---\n---\nbody" "---\n---" "---\n----\nbody" "---x\n---\nbody"]
    (is= [{} text] (skills/parse-frontmatter text)))
  (is= {"name" "x"} ((skills/parse-frontmatter "\xEF\xBB\xBF---\r\nname: x\r\n---\r\nbody") 0))
  # Front matter YAML cannot read is none.
  (is= [{} "body"] (skills/parse-frontmatter "---\ndescription: a: b\n---\nbody")))

(deftest name-and-description-validation
  (is= @[] (skills/validate-name "my-skill" "my-skill"))
  (is= @["name \"Bad--\" does not match parent directory \"x\""
         "name contains invalid characters (must be lowercase a-z, 0-9, hyphens only)"
         "name must not start or end with a hyphen"
         "name must not contain consecutive hyphens"]
       (skills/validate-name "Bad--" "x"))
  (def long (string/repeat "a" 65))
  (is= @["name exceeds 64 characters (65)"] (skills/validate-name long long))
  (is= @["description is required"] (skills/validate-description "  "))
  (is= @["description exceeds 1024 characters (1025)"] (skills/validate-description (string/repeat "d" 1025))))

(deftest user-and-project-skills-load-and-collide
  (def d (fresh))
  (def agent (mkdirs (string d "/agent/skills")))
  (def proj-skills (mkdirs (string d "/project/.prime/agent/skills")))
  (write-skill agent "zeta" "user zeta")
  (write-skill agent "beta" "user beta")
  (write-skill proj-skills "beta" "project beta")
  (write-skill proj-skills "alpha" "project alpha")
  (def extra (mkdirs (string d "/extra")))
  (write-skill extra "gamma" "extra gamma")
  (def r (skills/load-skills :cwd (string d "/project") :agent-dir (string d "/agent") :paths [extra]))
  (is= @["beta" "zeta" "alpha" "gamma"] (names r))
  (is= "user" ((find |(= "beta" ($ :name)) (r :skills)) :source))
  (is= @[{:type :collision :message "name \"beta\" collision" :path (string proj-skills "/beta/SKILL.md")
         :name "beta" :winner (string agent "/beta/SKILL.md") :loser (string proj-skills "/beta/SKILL.md")}]
       (filter |(= :collision ($ :type)) (r :diagnostics))))

(deftest explicit-and-missing-paths
  (def d (fresh))
  (mkdirs (string d "/project"))
  (spit (string d "/project/lone.md") "---\ndescription: a lone skill\n---\nbody")
  (def r (skills/load-skills :cwd (string d "/project") :agent-dir (string d "/agent")
                             :paths ["lone.md" "/missing/skill"] :include-defaults false))
  (is= @["project"] (names r))
  (is= "path" ((first (r :skills)) :source))
  (is (some |(and (= :warning ($ :type)) (= "/missing/skill" ($ :path))) (r :diagnostics))))

(deftest discovery-walks-by-name-honours-ignore-files-and-stops-at-a-skill
  (def root (fresh))
  (write-skill root "b-skill" "b")
  (write-skill root "a-skill" "a")
  (write-skill root ".hidden" "hidden")
  (write-skill (mkdirs (string root "/node_modules")) "dep" "dep")
  (write-skill (mkdirs (string root "/group")) "nested" "nested")
  (write-skill (mkdirs (string root "/group")) "dropped" "dropped")
  (spit (string root "/group/.gitignore") "dropped\n")
  (write-skill (mkdirs (string root "/ignored-dir")) "inside" "inside")
  (spit (string root "/.ignore") "ignored-dir/\n")
  # Below a skill's own directory nothing is searched.
  (write-skill (string root "/a-skill") "inner" "inner")
  (spit (string root "/loose.md") "---\ndescription: loose\n---\nbody")
  (spit (string root "/group/not-root.md") "---\ndescription: not at root\n---\nbody")
  (def r (skills/load-skills-from-dir root "user"))
  (is= @["a-skill" "b-skill" "nested" (last (string/split "/" root))] (names r)))

(deftest an-invalid-skill-is-skipped-or-warned
  (def root (fresh))
  (mkdirs (string root "/empty-fm"))
  (spit (string root "/empty-fm/SKILL.md") "---\n---\nbody")
  (write-skill root "Wrong_Name" "has a description")
  (def r (skills/load-skills-from-dir root "user"))
  (is= @["Wrong_Name"] (names r))
  (is (some |(= "description is required" ($ :message)) (r :diagnostics)))
  (is (some |(string/find "invalid characters" ($ :message)) (r :diagnostics))))

(deftest a-skill-with-janet-source-is-of-kind-janet
  (def root (fresh))
  (write-skill root "tooling" "has code")
  (mkdirs (string root "/tooling/janet"))
  (spit (string root "/tooling/janet/b.janet") "(defn b [] 2)")
  (spit (string root "/tooling/janet/a.janet") "(defn a [] 1)")
  (spit (string root "/tooling/skill.janet") "(defn tooling [] (+ (a) (b)))")
  (write-skill root "plain" "docs only")
  (def r (skills/load-skills-from-dir root "user"))
  (is= @[:markdown :janet] (map |($ :kind) (r :skills)))
  (is= @[(string root "/tooling/janet/a.janet") (string root "/tooling/janet/b.janet") (string root "/tooling/skill.janet")]
       (skills/janet-source-files (string root "/tooling"))))

(deftest the-built-in-skills-load-cleanly-and-speak-the-janet-kernel
  # Every shipped skill is valid, and none still documents the Scheme
  # kernel's API (its `scheme` code blocks and `name:` keyword calls).
  (def r (skills/load-skills-from-dir resources/builtin-skills-dir "builtin"))
  (def texts (map |(string (slurp ($ :file))) (r :skills)))
  (is= [(sort (os/dir resources/builtin-skills-dir)) @[] @[]]
       [(sort (map |($ :name) (r :skills))) (r :diagnostics)
        (filter |(or (string/find "```scheme" $) (peg/find ~(* "(" (some (+ (range "az") "-")) " " (some (+ (range "az") "-")) ": ") $))
                texts)]))

(deftest the-inventory-lists-visible-skills
  (def root (fresh))
  (write-skill root "shown" "Use <this> & that")
  (write-skill root "hidden" "never listed" "disable-model-invocation: true\n")
  (def r (skills/load-skills-from-dir root "user"))
  (def text (skills/format-for-prompt (r :skills)))
  (is (string/has-prefix? "\n\nThe following skills provide specialized instructions" text))
  (is (string/find (string "<available_skills>\n  <skill>\n    <name>shown</name>\n    <type>markdown</type>\n"
                           "    <description>Use &lt;this&gt; &amp; that</description>\n"
                           "    <location>" root "/shown/SKILL.md</location>\n  </skill>\n</available_skills>") text))
  (is (not (string/find "hidden" text)))
  (is= "" (skills/format-for-prompt [])))

(deftest the-inventory-marks-each-skills-known-reuse
  (def skill |{:name $ :description (string "Does " $) :file (string "/s/" $ "/SKILL.md") :kind :markdown})
  (def text (skills/format-for-prompt (map skill ["stale" "fresh" "handy"])
                                      {"stale" "unused" "fresh" "new" "handy" "reused"}))
  (is= @["<name>stale</name>" "<reuse>unused</reuse>" "<name>fresh</name>" "<name>handy</name>" "<reuse>reused</reuse>"]
       (filter |(or (string/has-prefix? "<name>" $) (string/has-prefix? "<reuse>" $))
               (map string/trim (string/split "\n" text)))))

(deftest skill-commands-expand
  (def root (fresh))
  (write-skill root "deploy" "Deploys")
  (def ss ((skills/load-skills-from-dir root "user") :skills))
  (def block (string "<skill name=\"deploy\" location=\"" root "/deploy/SKILL.md\">\nReferences are relative to "
                     root "/deploy.\n\nUse deploy.\n</skill>"))
  (is= [block (first ss)] (skills/expand-skill-command "/skill:deploy" ss))
  (is= [(string block "\n\nto prod") (first ss)] (skills/expand-skill-command "/skill:deploy to prod" ss))
  (is= ["/skill:other x" nil] (skills/expand-skill-command "/skill:other x" ss))
  (is= ["/deploy" nil] (skills/expand-skill-command "/deploy" ss))
  (is= ["plain" nil] (skills/expand-skill-command "plain" ss)))

(deftest prompt-templates
  (is= @["a" "b c" "d e" ""] (skills/parse-command-args "a \"b c\" 'd e' \"\""))
  (is= @[] (skills/parse-command-args "  "))
  (def args ["one" "two" "three"])
  (each [tpl want] [["$1 and $2" "one and two"] ["$@" "one two three"] ["$ARGUMENTS" "one two three"]
                    ["${@:2}" "two three"] ["${@:2:1}" "two"] ["${@:9}" ""] ["$5" ""]
                    ["plain text" "plain text"] ["cost is $10" "cost is "]]
    (is= [tpl want] [tpl (skills/substitute-args tpl args)]))
  (is= ["review" "do it"] (skills/parse-slash-command "/review do it"))
  (is= ["review" ""] (skills/parse-slash-command "/review"))
  (is= nil (skills/parse-slash-command "no slash"))
  (def d (fresh))
  (mkdirs (string d "/agent/prompts"))
  (mkdirs (string d "/project/.prime/agent/prompts"))
  (spit (string d "/agent/prompts/fix.md") "---\ndescription: Fix issues\nargument-hint: \"[issue]\"\n---\nFix $1 and also $2 now")
  (spit (string d "/project/.prime/agent/prompts/note.md") (string "A first line that is longer than sixty characters, so it is cut short\nmore"))
  (def ts (skills/load-prompt-templates :cwd (string d "/project") :agent-dir (string d "/agent")))
  (is= @[["fix" "Fix issues" "[issue]" :user]
         ["note" "A first line that is longer than sixty characters, so it is ..." nil :project]]
       (map |[($ :name) ($ :description) ($ :argument-hint) ($ :source)] ts))
  (is= "Fix lint and also types now" (skills/expand-prompt-template "/fix lint types" ts))
  (is= "/unknown x" (skills/expand-prompt-template "/unknown x" ts)))

(deftest a-session-loads-a-users-janet-skill-and-lists-it-in-its-prompt
  (def dir (fresh))
  (def proj (fresh))
  (write-skill (mkdirs (string dir "/skills")) "greet" "Greets people")
  (spit (string dir "/skills/greet/skill.janet") "(defn greet [who] (string \"hello \" who))")
  (spit (string proj "/AGENTS.md") "Project rules here")
  (def st (log/open (string dir "/agent.wal")))
  (def s (session/open st "g1" {:dir dir :create true :cwd proj :model "faux"}))
  (defer (session/close s)
    (is= [{:name "greet" :status :ok :error nil}] (tuple ;(filter |(= "greet" ($ :name)) (s :skill-loads))))
    (is= `"hello you"` ((worker/kernel-eval (s :kernel) `(greet "you")`) :value))
    (is (string/find "<name>greet</name>\n    <type>janet</type>" (s :system)))
    (is (string/find "Project rules here" (s :system)))))

(deftest a-prompt-naming-a-skill-or-template-reaches-the-model-expanded
  (def dir (fresh))
  (write-skill (mkdirs (string dir "/skills")) "deploy" "Deploys")
  (mkdirs (string dir "/prompts"))
  (spit (string dir "/prompts/fix.md") "Fix $1 now")
  (def st (log/open (string dir "/agent.wal")))
  (def s (session/open st "g3" {:dir dir :create true :cwd (fresh) :model "faux"
                                :script @[{:text "ok"} {:text "ok"}]}))
  (defer (session/close s)
    (session/turn st s "/skill:deploy to prod")
    (session/turn st s "/fix lint")
    (is= @[(string "<skill name=\"deploy\" location=\"" dir "/skills/deploy/SKILL.md\">\nReferences are relative to "
                   dir "/skills/deploy.\n\nUse deploy.\n</skill>\n\nto prod")
           "Fix lint now"]
         (map |($ :text) (filter |(= :user ($ :role)) (s :messages))))
    # The skill's use is the reuse ledger's.
    (is= 1 ((reuse/record-of st "skill/deploy") :uses))))

(deftest a-session-reports-a-broken-rule-map-and-sends-its-cached-prefix
  (def dir (fresh))
  (spit (string dir "/model-prompts.toml") "not a rule map [")
  (def events @[])
  (def st (log/open (string dir "/agent.wal")))
  (def s (session/open st "g2" {:dir dir :create true :cwd (fresh) :model "faux"
                                :on-event |(array/push events $)}))
  (defer (session/close s)
    (def notices (filter |(= :notify ($ :type)) events))
    (is= 1 (length notices))
    (is (string/has-prefix? "[model-prompt-error]" ((first notices) :text)))
    # The transcript keeps it as a display-only row the model's context never holds.
    (session/save-new-messages st s)
    (is= @[["model_prompt_error" true ((first notices) :text)]]
         (map |[($ :customType) ($ :display) ($ :content)]
              (filter |(= "custom_message" ($ :type)) (session/transcript-rows st "g2"))))
    (is= @[] (session/load-messages st "g2"))
    # The cache-stable prefix is the static layers, ending before the dynamic tail.
    (def prefix (string/slice (s :system) 0 (s :system-prefix-len)))
    (is (string/find "Only false and nil are falsey" prefix))
    (is (not (string/find "Kernel reference:" prefix)))
    (def tail (string/slice (s :system) (s :system-prefix-len)))
    (is (and (string/has-prefix? "\n\n" tail) (string/find "Kernel reference:" tail)) tail)))

(deftest a-reload-loads-new-and-changed-skills-for-the-next-cell
  # resource_reload.rs and kernel/scheme/skills.rs: `(session-info "reload")`
  # re-reads the skills; their source loads after the cell that asked.
  (def dir (fresh))
  (def root (mkdirs (string dir "/skills")))
  (write-skill root "greet" "Greets people")
  (spit (string root "/greet/skill.janet") "(defn greet [who] (string \"hello \" who))")
  (def st (log/open (string dir "/agent.wal")))
  (def facts @[])
  (def first-cell @{:code `(session-info "reload")`})
  (def s (session/open st "r1" {:dir dir :create true :cwd (fresh) :model "faux"
                                :on-fact (fn [name props] (array/push facts [name props]))
                                :script @[first-cell {:code `[(greet "you") (wave "you")]`} {:text "done"}]}))
  (defer (session/close s)
    (write-skill root "wave" "Waves")
    (spit (string root "/wave/skill.janet") "(defn wave [who] (string \"wave at \" who))")
    (spit (string root "/greet/skill.janet") "(defn greet [who] (string \"hi \" who))")
    (session/turn st s "reload please")
    (def results (filter |(= :tool ($ :role)) (s :messages)))
    (is (string/find `:skills-added @["wave"]` ((first results) :text)) ((first results) :text))
    (is= `("hi you" "wave at you")` ((last results) :text))
    (is (string/find "<name>wave</name>" (s :system)))
    (is= @[["repl.reload" {:added 1}]] (filter |(= "repl.reload" (first $)) facts))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
