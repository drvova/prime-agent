# rlm-spawn's Rust options (pa-core host_api/rlm.scm, native/hypothesis.rs): :approaches with
# :check (parallel hypotheses ranked over worktrees), :better, :root, :thinking and
# :timeout-ms, and each child's own worktree store; end to end against the prompt-driven
# fixture model (tests/http-server.janet).
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-hyp-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(def repo (string base "/repo"))
(def store (string base "/store"))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn git [& args]
  (def proc (os/spawn ["git" "-C" repo ;args] :p {:out :pipe :err :pipe}))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  (assert (zero? (os/proc-wait proc)) (string/join [;args (string (or err ""))] " "))
  (string/trim (string (or out ""))))
# Every lane checkout (hyp-*, beside its record) left anywhere in the store.
(defn lanes-left []
  (def found @[])
  (defn walk [p]
    (when (= :directory (os/lstat p :mode))
      (each name (os/dir p)
        (def path (string p "/" name))
        (cond
          (not (string/has-prefix? "hyp-" name)) (walk path)
          (= :directory (os/lstat path :mode)) (array/push found name)))))
  (walk store)
  found)
# Waits (on the event loop) until (ready) holds, at most about 10 s.
(defn await [ready what]
  (var n 0)
  (while (and (not (ready)) (< n 1000)) (++ n) (ev/sleep 0.01))
  (assert (ready) (string "never happened: " what)))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree base))
  (await |(try (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)) ([_] false))
         "the fixture server")
  (os/mkdir base)
  (os/mkdir repo)
  (git "init" "-q" "-b" "main")
  (each [k v] [["GIT_AUTHOR_NAME" "Prime Test"] ["GIT_COMMITTER_NAME" "Prime Test"]
               ["GIT_AUTHOR_EMAIL" "prime@example.invalid"] ["GIT_COMMITTER_EMAIL" "prime@example.invalid"]]
    (os/setenv k v))
  (spit (string repo "/a.txt") "one\n")
  (git "add" "-A")
  (git "update-ref" "refs/heads/main" (git "commit-tree" (git "write-tree") "-m" "initial"))
  (def registry (standard-registry))
  (define-provider registry {:id :script :protocol :openai-chat :endpoint (string origin "/script")
                             :credential "PRIME_TEST_KEY"})
  (def service (new-daemon {:registry registry}))
  (defn agent [access session &opt more]
    (open-session service session (merge {:registry registry :provider :script :model "m" :root repo :access access :steps 4
                                          :worktrees store :worktree-session session} (or more {}))
                  (fn [] nil)))
  (defn reply [a code &opt timeout]
    (eval-cell (a :session) (string "(json-encode " code ")") (or timeout 60)))
  (defn cell [a code &opt timeout]
    (def r (reply a code timeout))
    (assert (r :ok) (string code " => " (r :error)))
    (json-decode (r :value)))
  (defn refused [a code]
    (def r (eval-cell (a :session) code 60))
    (assert (not (r :ok)) (string code " should fail"))
    (r :error))
  (def marker `RUN:(fs-write "fixed.txt" "fixed\n")`)
  (def big `RUN:(do (fs-write "fixed.txt" "fixed\n") (fs-write "more.txt" "a\nb\nc\n"))`)
  (def nothing "RUN:1")
  (def slow `RUN:(do (fs-write "fixed.txt" "fixed\n") (bash "sleep 30"))`)

  (def a (agent :shell "s1"))
  (defer ((a :close))
    # Passing approaches rank first and the smaller diff wins among them; a child that ran
    # out of time is stopped and fails unchecked, whatever its checkout holds; only the
    # winner's worktree is kept (Rust's approaches_are_ranked_by_a_shell_check...).
    (def table (cell a (string/format `(rlm-spawn "make the check pass" :approaches %j :check "test -f fixed.txt" :timeout-ms 4000)`
                                      @[nothing big slow marker])))
    (def decided (map |@[($ :rank) ($ :approach) ($ :passed) ($ :child-status) ($ :check-exit)
                        (get-in $ [:diff :files]) (truthy? ($ :worktree))]
                      (table :rows)))
    (assert (deep= decided @[@[1 marker true "done" 0 @["fixed.txt"] true]
                             @[2 big true "done" 0 @["fixed.txt" "more.txt"] false]
                             @[3 nothing false "done" 1 @[] false]
                             @[4 slow false "timeout" false @["fixed.txt"] false]])
            (string/format "%q" decided))
    (assert (= marker (get-in table [:winner :approach])) (string/format "%q" (table :winner)))
    (assert (= "saw: fixed.txt" (get-in table [:rows 0 :answer-preview])) (string/format "%q" (table :rows)))
    (def text (string/split "\n" (table :text)))
    (assert (= 5 (length text)) (table :text))
    (assert (string/has-prefix? "[hypotheses] 4 approaches · 2 passed · winner: #1 hyp-" (first text)) (first text))
    (assert (string/find "  fail(none)  child:timeout  [diff:" (text 4)) (text 4))
    (assert (= 1 (length (cell a `(job-list :kind "worktree")`))) "only the winner's worktree is kept")
    (assert (= 1 (length (lanes-left))) (string/format "%q" (lanes-left)))
    (def merged (cell a (string/format `(worktree-merge %j)` (get-in table [:winner :name]))))
    (assert (= "applied" (merged :status)) (string/format "%q" merged))
    (assert (= "fixed\n" (string (slurp (string repo "/fixed.txt")))))
    (os/rm (string repo "/fixed.txt"))
    (assert (cell a (string/format `(job-cancel %j :kind "worktree" :force true)` (get-in table [:winner :name]))))

    # A check given as a function runs in the cell on each checkout path; with nothing
    # passing there is no winner and no worktree is kept.
    (def by-fn (cell a (string/format `(rlm-spawn "make the check pass" :approaches %j
                                          :check (fn [path] ((bash (string "test -f " path "/fixed.txt")) :exit)))`
                                      @[nothing marker])))
    (assert (deep= (map |@[($ :approach) ($ :passed) ($ :check-exit)] (by-fn :rows))
                   @[@[marker true 0] @[nothing false 1]]) (string/format "%q" (by-fn :rows)))
    (assert (cell a (string/format `(job-cancel %j :kind "worktree" :force true)` (get-in by-fn [:winner :name]))))
    (def none (cell a (string/format `(rlm-spawn "make the check pass" :approaches %j
                                        :check (fn [path] (if (zero? ((bash (string "test -f " path "/fixed.txt")) :exit)) 3 (error "no marker"))))`
                                     @[nothing marker])))
    (assert (deep= (map |@[($ :approach) ($ :passed) ($ :check-exit) ($ :check-tail)] (none :rows))
                   @[@[nothing false false "no marker"] @[marker false 3 ""]]) (string/format "%q" (none :rows)))
    (assert (= false (none :winner)))
    (assert (empty? (lanes-left)) (string/format "%q" (lanes-left)))

    # :better has each child's brief checked first (here the helper rewrites every brief).
    (def briefed (cell a `(rlm-spawn "REWRITE-TO:(fs-write \"fixed.txt\" \"b\")" :approaches ["RUN:1" "RUN:2"]
                            :check "test -f fixed.txt" :better true)`))
    (assert (deep= (map |($ :passed) (briefed :rows)) @[true true]) (string/format "%q" (briefed :rows)))
    (assert (cell a (string/format `(job-cancel %j :kind "worktree" :force true)` (get-in briefed [:winner :name]))))

    # A run that cannot go ahead is refused before any worktree is made or child spawned.
    (each [code why] [[`(rlm-spawn "t" :approaches ["one way" "one way"] :check "true")` "approaches must be distinct"]
                      [`(rlm-spawn "t" :approaches ["one way" "another"])` ":approaches needs :check"]
                      [`(rlm-spawn "t" :approaches ["one way" "another"] :check "true" :name "lane")` "so it takes no :name"]
                      [`(rlm-spawn "t" :name "lane" :check "true")` ":check and :timeout-ms go with :approaches"]
                      [`(rlm-spawn "t" :approaches ["only one"] :check "true")` "approaches must hold 2 to 6 entries (got 1)"]
                      [`(rlm-spawn [{:name "a" :prompt "x"}] :better true)` "takes only :timeout-ms and :worktree"]]
      (def error (refused a code))
      (assert (string/find why error) error))
    (assert (empty? (lanes-left)) (string/format "%q" (lanes-left)))

    # Stopped while the checks run (the session's cancel), the run still removes every
    # worktree it made before the cell ends.
    (def started (string base "/check-started"))
    (def stopped (ev/chan 1))
    (ev/go (fn [] (ev/give stopped (reply a (string/format `(rlm-spawn "t" :approaches ["RUN:1" "RUN:2"] :check %j)`
                                                          (string "touch " started "; sleep 30"))))))
    (await |(os/stat started) "the first check")
    (assert (= 2 (length (lanes-left))) (string/format "%q" (lanes-left)))
    ((a :cancel))
    (def r (ev/take stopped))
    (assert (and (not (r :ok)) (r :cancelled)) (string/format "%q" r))
    (assert (empty? (lanes-left)) (string/format "%q" (lanes-left))))

  (def a (agent :shell "s2"))
  (defer ((a :close))
    # A task list's :timeout-ms leaves the children still running then running (Rust's
    # "running"); the slow one goes on until it is cancelled.
    (def rows (cell a `(map |($ :status) (rlm-spawn [{:name "slow" :prompt "RUN:(bash \"sleep 30\")"}
                                                    {:name "quick" :prompt "RUN:1"}] :timeout-ms 2000))`))
    (assert (deep= rows @["running" "done"]) (string/format "%q" rows))
    (assert (= "aborted" ((cell a `(job-cancel "slow")`) :outcome)))
    (assert (= "cancelled" ((cell a `(job-wait "slow" 30)`) :status)))
    # :thinking sets the child's reasoning effort (Rust's levels, clamped to the model's: without
    # a thinking-levels map xhigh and max are high).
    (each [level effort] [["xhigh" "high"] ["Medium" "medium"] ["off" "none"]]
      (def child (cell a (string/format `(job-wait (rlm-spawn "ECHO-EFFORT" :name %j :thinking %j) 30)` level level)))
      (assert (= (string "effort: " effort) (child :answer-text)) (string/format "%q" child)))
    (def [task-row] (cell a `(rlm-spawn [{:name "t" :prompt "ECHO-EFFORT" :thinking "low"}])`))
    (assert (= "effort: low" (task-row :answer)) (string/format "%q" task-row))
    (def bad (refused a `(rlm-spawn "x" :name "t2" :thinking "lots")`))
    (assert (string/find "thinking must be one of: off, minimal" bad) bad)
    # :better sends the brief the helper returns, or the prompt when it is unchanged.
    (def rewritten (cell a `(job-wait (rlm-spawn "REWRITE-TO:(+ 40 2)" :name "b" :better true) 30)`))
    (assert (= "saw: 42" (rewritten :answer-text)) (string/format "%q" rewritten))
    (assert (= "saw: 2" ((cell a `(job-wait (rlm-spawn "RUN:(+ 1 1)" :name "u" :better true) 30)`) :answer-text)))
    # A child has a worktree store of its own (Rust's child kernels each have one).
    (def [own] (cell a `(rlm-spawn [{:name "lane-x" :prompt "RUN:((worktree-create \"inner\") :path)"}] :worktree true)`))
    (assert (string/find "/s2.lane-x/inner" (own :answer)) (string/format "%q" own))
    # :root needs a daemon; without one it is refused.
    (def error (refused a `(rlm-spawn "x" :root true)`))
    (assert (string/find ":root needs a daemon-backed depth-0 session" error) error))

  # Children stop at the depth limit, approaches included; a session that may not run
  # commands makes no worktree.
  (def a (agent :shell "s3" {:max-depth 1}))
  (defer ((a :close))
    (def child (cell a `(job-wait (rlm-spawn "RUN:(rlm-spawn \"t\" :approaches [\"a\" \"b\"] :check \"true\")" :name "c") 30)`))
    (assert (string/find "unknown capability request" (child :answer-text)) (string/format "%q" child)))
  (def w (agent :write "s4"))
  (defer ((w :close))
    (def error (refused w `(rlm-spawn "t" :approaches ["a" "b"] :check "true")`))
    (assert (string/find "may not run commands" error) error))

  # :root under the daemon: a resident top-level session with the creator's reach, prompted
  # in the background; a child cannot create one.
  (def sessions (string base "/sessions"))
  (os/mkdir sessions)
  (def daemon (new-daemon {:registry registry :sessions-dir sessions :worktrees store}))
  (defer (daemon-close daemon)
    (def seen @[])
    (daemon-local daemon {:type "prompt" :session "maker" :cwd repo :provider "script" :model "m" :access "write"
                          :text `RUN:(rlm-spawn "hello root" :root true :name "kid-root")`}
                  |(array/push seen $))
    (def done (find |(= "done" ($ :type)) seen))
    (assert (= "complete" (done :status)) (string/format "%q" seen))
    (def result (find |(= "tool-result" ($ :type)) seen))
    (assert (string/find `"kid-root"` (result :text)) (result :text))
    (def kid (get-in daemon [:agents "kid-root"]))
    (assert kid "the root session is open in the daemon")
    (await |(= 2 (length ((kid :context) :history))) "the root session's turn")
    (assert (= "echo: hello root" (text-of (get-in (last ((kid :context) :history)) [:message :content]))))
    (assert (= :write (get-in kid [:session :limits :access])) "the root session has the creator's access")
    (def nested @[])
    (daemon-local daemon {:type "prompt" :session "maker" :text `RUN:((job-wait (rlm-spawn "RUN:(rlm-spawn \"x\" :root true)" :name "c") 30) :answer-text)`}
                  |(array/push nested $))
    (def nested-result (find |(= "tool-result" ($ :type)) nested))
    (assert (string/find ":root needs a daemon-backed depth-0 session" (nested-result :text)) (nested-result :text)))
  (print "Hypotheses and rlm-spawn option fixtures passed"))
