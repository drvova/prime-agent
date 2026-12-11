# `prime-agent package <install|remove|list|update>` (pa-cli
# `package_command.rs`) over src/packages.janet: installs and removals in the
# user's settings, the configured list (user, then project) with each
# install path, and `packages/update` over both scopes. `--local` install is
# refused as the Rust release refuses it; `--local` remove takes the source
# out of the project's settings and its files out of `.prime/agent`.

(import ../settings :as settings)
(import ../packages :as packages)
(import ./registry :as registry)
(import ./report :as report)

(defn- usage [sub] ((registry/command-spec ["package" sub]) :usage))

(defn run
  ```Run `package <args>` for agent dir `dir` in `cwd` (`home` for `~`
  sources). Returns the exit code.```
  [args dir cwd home]
  (def sub (first args))
  (def children (map |(last ($ :path)) (registry/child-specs ["package"])))
  (cond
    (nil? sub) (break (report/fail "Missing package command." "Run \"prime-agent help package\" for usage."))
    (= sub "uninstall") (break (report/fail "Unknown package command: uninstall" "Use \"prime-agent package remove\"."))
    (not (index-of sub children))
    (break (report/fail (string "Unknown package command: " sub)
                        (if-let [s (registry/find-suggestion sub children)]
                          (string "Did you mean \"prime-agent package " s "\"?")
                          "Run \"prime-agent help package\" for usage."))))
  (def rest (slice args 1))
  (def local (truthy? (index-of "--local" rest)))
  (def operands (filter |(not= $ "--local") rest))
  (when-let [bad (find |(string/has-prefix? "-" $) operands)]
    (break (report/fail (if (= bad "-l") "Option -l was removed. Use \"--local\"."
                          (string "Unknown option " bad " for \"" sub "\"."))
                        (unless (= bad "-l") (string "Use \"prime-agent --help\" or \"prime-agent " (usage sub) "\".")))))
  (when (and local (index-of sub ["list" "update"]))
    (break (report/fail (string "Unknown option --local for \"" sub "\".")
                        (string "Use \"prime-agent --help\" or \"prime-agent " (usage sub) "\"."))))
  (when (> (length operands) (if (= sub "list") 0 1))
    (break (report/fail (string "Usage: prime-agent " (usage sub)))))
  (when (and (index-of sub ["install" "remove"]) (empty? operands))
    (break (report/fail (string "Missing " sub " source.") (string "Usage: prime-agent " (usage sub)))))
  (when (and (= sub "install") local)
    (break (report/fail "Project packages are not activated from repository settings. Install without --local to use your user settings.")))
  (when (and (= sub "update") (index-of (first operands) ["self" "pi" "prime-agent"]))
    (break (report/fail "Use \"prime-agent update\" to update Prime Agent.")))
  (def m (settings/open dir :cwd cwd))
  (each e (m :errors)
    (eprint "Warning (package command, " (if (= (e :scope) :global) "global" "project") " settings): " (e :message)))
  (def source (first operands))
  (try
    (case sub
      "install" (do (packages/install m source :home home) (print "Installed " source) 0)
      "remove"
      (if (packages/remove m source :home home :scope (if local :project :user))
        (do (print "Removed " source) 0)
        (do (eprint "No matching package found for " source) 1))
      "list"
      (let [listed (packages/list-packages m :home home)]
        (if (empty? listed)
          (print "No packages installed.")
          (each [scope title] [[:user "User packages:"] [:project "Project packages:"]]
            (def mine (filter |(= ($ :scope) scope) listed))
            (unless (empty? mine)
              (when (and (= scope :project) (some |(= ($ :scope) :user) listed)) (print))
              (print title)
              (each p mine
                (print "  " (p :source) (if (p :filtered) " (filtered)" ""))
                (when (p :installed) (print "    " (p :installed)))))))
        0)
      "update"
      (do
        (packages/update m source :home home)
        (print (if source (string "Updated " source) "Updated packages"))
        0))
    ([err] (report/fail err))))
