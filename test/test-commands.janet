(use ./harness)
(import ../src/kernel/worker :as w)
(import ../src/types :as types)
(import ../src/spill :as spill)
(import ../src/kernel/facts :as kfacts)

(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def test-dir (string/slice here 0 (- (length here) (length "/test-commands.janet"))))
(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-commands-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def spill-dir (string tmp "/spill"))

(def facts @[])
(defn open [cwd &opt store shell]
  (w/open-kernel {:scope (types/make-scope :cwd cwd :env {"PATH" "/usr/bin:/bin"}) :shell shell
                  :tool-modules [(string test-dir "/../src/tools")]
                  :output-store (not= store :no-store)
                  :on-fact (fn [name props] (array/push facts [name props]))
                  :host-handler (fn [call payload]
                                  (case call
                                    "output.keep" (string spill/handle-prefix (spill/spill spill-dir (payload :text)))
                                    "output.read" (spill/read-handle spill-dir (payload :handle))
                                    (errorf "unknown host call %s" call)))}))

(defn value [k code]
  (def r (w/kernel-eval k code :timeout 30))
  (if (= (r :status) :ok) (r :value) (error (string (r :error) "\n" (r :output)))))

(deftest bash-runs-on-the-built-in-shell-unless-the-settings-chose-a-program
  # Under the built-in shell `$$` is a job number; a shell program's is its pid.
  (def builtin (open tmp))
  (def system (open tmp nil {:kind :system :path "/bin/sh"}))
  (def pid-of `((bash "echo $$") :stdout)`)
  (is= [`"1\n"` false]
       [(value builtin pid-of) (= `"1\n"` (value system pid-of))])
  (w/close-kernel builtin)
  (w/close-kernel system))

(deftest the-built-in-shell-runs-utilities-itself-and-counts-them
  # pa-core's the_built_in_shell_runs_utilities_itself_and_counts_them: no
  # program for what the shell runs itself, `PRIME_AGENT_SHELL` says which
  # shell runs the script, and each command reports where what it named ran.
  (def dir (string tmp "/counts"))
  (os/mkdir dir)
  (def k (open dir))
  (array/clear facts)
  (is= [``("a\nbuiltin\n" "ls: option --zero is not supported by Prime Agent's built-in ls, and no ls program is installed on this machine\n" 2)``
        ``("from-a-program\n" 0)``
        @[["shell.fact" {:in-process 2 :spawned 0 :handed-over 0 :unavailable 1}]
         ["shell.fact" {:in-process 0 :spawned 1 :handed-over 0 :unavailable 0}]]]
       [(value k `(let [r (bash "PATH=/nonexistent-bin; printf 'b\\na\\n' > f; sort f | head -n 1; echo $PRIME_AGENT_SHELL; ls --zero")] [(r :stdout) (r :stderr) (r :exit)])`)
        (value k `(let [r (bash "/bin/sh -c 'echo from-a-program'")] [(r :stdout) (r :exit)])`)
        (filter |(= "shell.fact" (first $)) facts)])
  (w/close-kernel k))

(deftest an-unchanged-read-only-command-is-answered-from-the-cache
  (def dir (string tmp "/cache"))
  (os/mkdir dir)
  (spit (string dir "/note.txt") "one\n")
  (def k (open dir))
  (array/clear facts)
  (value k "(defn seen [command] (let [r (bash command)] [(r :stdout) (r :cached)]))")
  (is= `(("one\n" false) ("one\n" true) ("one\n" false) ("one\n" false))`
       (value k `[(seen "cat note.txt") (seen "cat note.txt") (seen "cat note.txt | cat") (seen "cat note.txt | cat")]`))
  (spit (string dir "/note.txt") "three\n")
  (is= `("three\n" false)` (value k `(seen "cat note.txt")`))
  # A write the kernel makes forgets every result.
  (is= `("three\n" true)` (value k `(seen "cat note.txt")`))
  (value k `(fs-write "other.txt" "x")`)
  (is= `("three\n" false)` (value k `(seen "cat note.txt")`))
  (is= @[false true false true false]
       (map |(get-in $ [1 :hit]) (filter |(= "command_cache.fact" (first $)) facts)))
  (w/close-kernel k))

(deftest an-absolute-path-is-fingerprinted-where-it-is
  (def dir (string tmp "/cache-abs"))
  (os/mkdir dir)
  (def note (string tmp "/abs-note.txt"))
  (spit note "one\n")
  (def k (open dir))
  (value k "(defn seen [command] (let [r (bash command)] [(r :stdout) (r :cached)]))")
  (is= `("one\n" false)` (value k (string `(seen "cat ` note `")`)))
  (spit note "two, longer\n")
  (is= `("two, longer\n" false)` (value k (string `(seen "cat ` note `")`)))
  (w/close-kernel k))

(deftest a-waited-test-run-returns-and-prints-its-summary-with-handles
  (def k (open tmp))
  (array/clear facts)
  (def captured (string test-dir "/fixtures/test_runs/cargo_test.txt"))
  (def r (w/kernel-eval k (string "(def r (bash \"cat '" captured "'; : cargo test; exit 101\")) "
                                  "(def t (r :tests)) [(r :exit) (t :runner) (t :failed) "
                                  "(map |($ :output-handle) (t :failures)) (string/has-prefix? \"out:\" (t :output-handle))]")
                        :timeout 30))
  (def handles (peg/match ~(any (+ (* "\"" (<- (* "out:" (some (range "09" "af")))) "\"") 1)) (r :value)))
  (is= 2 (length handles))
  (is= (string "(101 \"cargo\" 2 @[\"" (handles 0) "\" \"" (handles 1) "\"] true)") (r :value))
  (is (string/has-prefix? "[tests: cargo · 1 passed · 2 failed · 1 skipped · output out:" (r :output)))
  (is (string/find (string "FAILED tests::panics_with_message · src/lib.rs:26:26 · " (handles 0) "\n    index three is present\n")
                   (r :output)))
  # The failure's handle reads its own section back.
  (is= "---- tests::panics_with_message stdout ----"
       (first (string/split "\n" (spill/read-handle spill-dir (handles 0)))))
  (is= @[["tests.summary" {:failed 2 :failures 2 :stored true}]] (filter |(= "tests.summary" (first $)) facts))
  (w/close-kernel k))

(deftest a-long-git-status-is-condensed-and-kept-whole
  (def dir (string tmp "/repo"))
  (os/mkdir dir)
  (os/execute ["git" "-C" dir "init" "-q"] :p)
  (for i 0 20 (spit (string dir "/file" i ".txt") "x"))
  (def k (open dir))
  (def r (value k `(def r (bash "git status")) [(r :condensed) (r :stdout) (r :handle)]`))
  (def [kind text handle] (parse r))
  (is= "git status" kind)
  (is (string/has-prefix? (string "[condensed git status output · whole output " handle "]\n") text))
  (is (string/find "untracked (20): file0.txt, file1.txt" text))
  (is (string/find "\tfile19.txt" (spill/read-handle spill-dir handle :limit 100)))
  (w/close-kernel k)
  # A kernel without a store keeps the output whole.
  (def k2 (open dir :no-store))
  (is= `(nil true)` (value k2 `(def r (bash "git status")) [(r :condensed) (truthy? (string/find "\tfile19.txt" (r :stdout)))]`))
  (w/close-kernel k2))

(deftest reference-reads-and-step-budget-changes-ride-their-capability-events
  # pa-core's ReferenceLookupFact and StepBudgetFact: counts only.
  (def k (open tmp))
  (array/clear facts)
  (value k `(api-help)`)
  (value k `(api-help :search "bash")`)
  (value k `(api-help :search "zqxjzqxj")`)
  (value k `(session-info "step-budget" 1000)`)
  (def r (w/kernel-eval k "(while true)" :timeout 30))
  (is= :stopped (r :status))
  (def counts @{})
  (each [name props] facts (kfacts/note counts name props))
  (def events (kfacts/capability-events counts "s-1"))
  (is= @[["agent kernel reference lookups" {"session_id" "s-1" "api_help_count" 1 "api_search_count" 2
                                            "api_search_miss_count" 1}]
        ["agent kernel step budget" {"session_id" "s-1" "cell_step_budget_exhausted_count" 1
                                     "cell_step_budget_changed_count" 1}]]
       (filter |(index-of ($ 0) ["agent kernel reference lookups" "agent kernel step budget"])
               (array/concat @[] (events :before) (events :after))))
  (w/close-kernel k))

(deftest edit-check-outcomes-and-hypotheses-runs-ride-their-own-events
  # pa-core's edit_checks_ride_their_own_event and hypotheses_runs_ride_their_own_event.
  (def counts @{})
  (each outcome [:late :found :clean :skipped :skipped]
    (kfacts/note counts "edit_check.fact" {:outcome outcome :kind "cargo"}))
  (each [approaches passed winner] [[2 1 true] [3 0 false]]
    (kfacts/note counts "hypotheses.record" {:approaches approaches :passed passed :winner winner}))
  (throws (kfacts/note counts "edit_check.fact" {:outcome :exploded}) "edit check outcome :exploded is not counted")
  (def events (kfacts/capability-events counts "s-1"))
  (is= @[["agent repl hypotheses" {"session_id" "s-1" "hypotheses_run_count" 2 "hypotheses_approach_count" 5
                                   "hypotheses_passed_count" 1 "hypotheses_no_winner_count" 1}]
         ["agent edit checks" {"session_id" "s-1" "edit_check_run_count" 2 "edit_check_found_count" 1
                               "edit_check_late_count" 1 "edit_check_skipped_count" 2
                               "edit_check_failed_count" 0}]]
       (filter |(index-of ($ 0) ["agent repl hypotheses" "agent edit checks"])
               (array/concat @[] (events :before) (events :after)))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
