# Subagents and model queries from cells, end to end over the native transport with a
# prompt-driven fixture model (see scripted-turn in tests/http-server.janet).
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/prime-sub-" (os/time) "-" (math/floor (* 1e9 (math/random)))))

(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode)) (each n (os/dir p) (remove-tree (string p "/" n))) (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree root))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir root)

  (def registry (standard-registry))
  (define-provider registry {:id :script :protocol :openai-chat :endpoint (string origin "/script")
                             :credential "OMP_TEST_KEY"})
  (defn agent [&opt config]
    (open-agent (merge {:registry registry :provider :script :model "m" :root root :access :write
                        :steps 4} (or config {}))))
  (defn answer [config prompt]
    (def a (agent config))
    (defer ((a :close))
      (def result ((a :run) prompt))
      [(result :status) (text-of (get-in result [:message :content]))]))

  # A query goes to the model alone and its answer becomes the cell's value.
  (assert (deep= [:complete "saw: echo: hello"] (answer nil `RUN:(rlm-query "hello")`)))

  # A child runs its own turn (here, its own cell) and reports its answer.
  (assert (deep= [:complete `saw: @{:answer "saw: 3" :name "kid" :status "done"}`]
                 (answer nil `RUN:(rlm-spawn "RUN:(+ 1 2)" :name "kid")`)))
  (def [_ rows] (answer nil `RUN:(map |($ :status) (rlm-spawn [{:name "a" :prompt "x"} {:name "a" :prompt "y"} {:name "b"}]))`))
  (assert (= `saw: @["done" "refused" "refused"]` rows))

  # A list of children runs concurrently: each child's model call is held by the fixture
  # until the other's has arrived.
  (def [_ paired] (answer nil `RUN:(map |($ :answer) (rlm-spawn [{:name "a" :prompt "x" :model "pair"} {:name "b" :prompt "y" :model "pair"}]))`))
  (assert (= `saw: @["together" "together"]` paired) paired)

  # Children's cells overlap as well: each child's cell waits, in a native command, for a
  # file the other's creates.
  (defn waiting-child [mine theirs]
    {:name mine
     :prompt (string/format "RUN:((bash %j) :output)"
                            (string "touch " mine "; i=0; until [ -e " theirs " ]; do i=$((i+1)); "
                                    "[ $i -gt 400 ] && exit 1; sleep 0.01; done; echo met"))})
  (def [_ cells] (answer {:access :shell}
                         (string/format "RUN:(map |($ :answer) (rlm-spawn %j))"
                                        @[(waiting-child "ca" "cb") (waiting-child "cb" "ca")])))
  (assert (= 2 (length (string/find-all "saw: met" cells))) cells)

  # Children have the parent's reach, never more, and stop at the depth limit.
  (def [_ write-child] (answer {:access :read} `RUN:((rlm-spawn "RUN:(fs-write \"made\" \"x\")" :name "w") :answer)`))
  (assert (string/find "may not write" write-child) write-child)
  (assert (nil? (os/stat (string root "/made"))))
  (def [_ deep] (answer {:max-depth 1} `RUN:((rlm-spawn "RUN:(rlm-spawn \"x\" :name \"g\")" :name "c") :answer)`))
  (assert (string/find "unknown capability request" deep) deep)

  # A child keeps neither the parent's durable session nor its checkpoint store.
  (def parent-dirs (merge (data-dirs :env {"HOME" root} :cwd root) {:session-dir-override (string root "/sessions")}))
  (def parent-ctx (open-session-context nil :dirs parent-dirs))
  (def [_ own] (answer {:context parent-ctx :checkpoints (string root "-store")}
                       `RUN:((rlm-spawn "RUN:(checkpoint)" :name "c") :answer)`))
  (assert (string/find "need a saved session" own) own)
  (assert (= 4 (length ((open-session-context (session-path-of parent-ctx) :dirs parent-dirs) :history))) "only the parent's turn is in its session")

  # A child stops at the cell's deadline instead of outliving it.
  (def a (agent))
  (defer ((a :close))
    (def started (os/clock :monotonic))
    (def reply (eval-in-session (a :session) `((rlm-spawn "RUN:(os/sleep 3)" :name "slow") :status)` 2))
    (assert (= "timeout" (reply :value)) (string/format "%q" reply))
    (assert (< (- (os/clock :monotonic) started) 2.5) "the child ends within the parent cell's time"))
  # :cwd (Rust's rlm-spawn cwd:): a child works in a directory inside the parent's root,
  # never outside it.
  (os/mkdir (string root "/sub"))
  (def [_ placed] (answer nil `RUN:((rlm-spawn "RUN:(fs-write \"made\" \"x\")" :name "c" :cwd "sub") :status)`))
  (assert (= "saw: done" placed) placed)
  (assert (= "x" (string (slurp (string root "/sub/made")))))
  (os/rm (string root "/sub/made"))
  (os/rmdir (string root "/sub"))
  (each cwd ["/tmp" ".." "/"]
    (def [_ outside] (answer nil (string/format "RUN:((rlm-spawn \"RUN:1\" :name \"c\" :cwd %j) :error)" cwd)))
    (assert (string/find "cwd must be inside the session's directory or one of its worktrees" outside) outside))
  (def [_ wrong] (answer nil `RUN:(rlm-spawn "x" :name "c" :worktree true)`))
  (assert (string/find ":worktree goes with a task list" wrong) wrong)
  (print "Subagent fixtures passed"))

# Subagents in worktrees (Rust's rlm-spawn worktree: with a task list, and cwd: naming a
# worktree): each child works in its own checkout with the parent's access, its row
# carries the worktree and its diff, and worktree-merge brings the change home.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-subwt-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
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
(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree base))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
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
                             :credential "OMP_TEST_KEY"})
  (defn agent [access session]
    (open-agent {:registry registry :provider :script :model "m" :root repo :access access :steps 4
                 :worktrees store :worktree-session session}))
  (defn cell [a code]
    (def reply (eval-in-session (a :session) (string "(json-encode " code ")") 60))
    (assert (reply :ok) (string code " => " (reply :error)))
    (json-decode (reply :value)))
  # Only a session that may run commands resolves the worktree store: a :read session's
  # worktree-dir would otherwise resolve any host path (realpath outside its root).
  (def reader (agent :read "s0"))
  (defer ((reader :close))
    (def probe (eval-in-session (reader :session) `(cap/call "worktree-dir" "/etc/passwd")` 30))
    (assert (not (probe :ok)) (string/format "%q" probe)))
  (def a (agent :shell "s1"))
  (defer ((a :close))
    (def rows (cell a `(rlm-spawn [{:name "lane-a" :prompt "RUN:(fs-write \"a.txt\" \"one\\nfrom a\\n\")"}
                                   {:name "lane-b" :prompt "RUN:(fs-read \"a.txt\")"}
                                   {:name "lane-a" :prompt "x"}
                                   {:name "bad name" :prompt "x"}]
                                  :worktree true)`))
    (def [ra rb dup bad] rows)
    (assert (= "done" (ra :status)) (string/format "%q" ra))
    (assert (string/has-prefix? store (get-in ra [:worktree :path])) (string/format "%q" ra))
    (assert (string/find "+from a" (ra :diff)) (ra :diff))
    (assert (= "one\n" (string (slurp (string repo "/a.txt")))) "the parent's checkout is untouched")
    (assert (and (= "done" (rb :status)) (= "saw: one\n" (rb :answer)) (= "" (rb :diff))) (string/format "%q" rb))
    (assert (and (= "refused" (dup :status)) (nil? (dup :worktree))) (string/format "%q" dup))
    (assert (and (= "refused" (bad :status)) (string/find "worktree:" (bad :error))) (string/format "%q" bad))
    (def merged (cell a `(worktree-merge "lane-a")`))
    (assert (= "applied" (merged :status)) (string/format "%q" merged))
    (assert (= "one\nfrom a\n" (string (slurp (string repo "/a.txt")))))
    # :cwd naming one of this session's worktrees; a child there stays inside it.
    (def wt (cell a `(worktree-create "lane-c")`))
    (def rc (cell a (string/format `(rlm-spawn "RUN:(fs-write \"c.txt\" \"c\")" :name "c" :cwd %j)` (wt :path))))
    (assert (= "done" (rc :status)) (string/format "%q" rc))
    (assert (os/stat (string (wt :path) "/c.txt")))
    (def escape (cell a (string/format `(rlm-spawn "RUN:(fs-read \"../lane-a.json\")" :name "e" :cwd %j)` (wt :path))))
    (assert (string/find "saw: " (escape :answer)) (string/format "%q" escape))
    (assert (not (string/find "baseline" (escape :answer))) "the child cannot read beside its worktree")
    # Another session's worktree is not this session's to hand out.
    (def b (agent :shell "s2"))
    (defer ((b :close))
      (def other (cell b `(worktree-create "theirs")`))
      (def refused (cell a (string/format `(rlm-spawn "RUN:1" :name "x" :cwd %j)` (other :path))))
      (assert (and (= "refused" (refused :status)) (string/find "cwd must be inside" (refused :error))) (string/format "%q" refused))))
  # Worktrees need :shell: a :write parent's task list is refused task by task.
  (def w (agent :write "s3"))
  (defer ((w :close))
    (def [row] (cell w `(rlm-spawn [{:name "x" :prompt "RUN:1"}] :worktree true)`))
    (assert (and (= "refused" (row :status)) (string/find "may not run commands" (row :error))) (string/format "%q" row)))
  (print "Subagent worktree fixtures passed"))
