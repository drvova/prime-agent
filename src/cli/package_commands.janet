# `prime-agent package <install|remove|list|update>` (pa-cli
# `package_command.rs`) over src/packages.janet: installs and removals in the
# user's settings, the configured list with each install path, and updating
# git packages that are not pinned to a ref (a fast-forward pull of their
# clone). `--local` install is refused as the Rust release refuses it;
# `--local` remove takes the source out of the project's settings.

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
      (if (if local
            (let [current (or (get-in m [:project-raw :packages]) [])
                  kept (filter |(not= (if (dictionary? $) ($ :source) $) source) current)]
              (when (< (length kept) (length current))
                (def errors-before (length (m :errors)))
                (settings/persist-field m :project :packages kept)
                (when-let [e (get (m :errors) errors-before)] (error (e :message)))
                true))
            (packages/remove m source :home home))
        (do (print "Removed " source) 0)
        (do (eprint "No matching package found for " source) 1))
      "list"
      (let [listed (packages/list-packages m :home home)]
        (if (empty? listed)
          (print "No packages installed.")
          (do (print "User packages:")
            (each p listed
              (print "  " (p :source))
              (when (p :installed) (print "    " (p :installed))))))
        0)
      "update"
      (let [listed (packages/list-packages m :home home)
            chosen (if source (filter |(= ($ :source) source) listed) listed)]
        (when (and source (empty? chosen)) (errorf "No matching package found for %s" source))
        (each p chosen
          (def parsed (packages/parse-source (p :source)))
          (when (and (= (parsed :type) :git) (not (parsed :pinned)) (p :installed))
            # An unpinned clone is fast-forwarded to its remote's head.
            (def code (os/execute ["git" "-C" (p :installed) "pull" "--ff-only" "--quiet"] :p))
            (unless (zero? code) (errorf "updating %s: git pull exited with %d" (p :source) code))))
        (print (if source (string "Updated " source) "Updated packages"))
        0))
    ([err] (report/fail err))))
