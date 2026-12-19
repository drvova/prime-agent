# Subagents and model queries from cells, end to end over the native transport with a
# prompt-driven fixture model (see scripted-turn in tests/http-server.janet).
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/prime-sub-" (os/time) "-" (math/floor (* 1e9 (math/random)))))

# The two parts run one after the other (a top-level form that waits lets the next start).
(do
(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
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
                             :credential "PRIME_TEST_KEY"})
  # Every session is one of the session service (agent/daemon.janet open-session): its
  # children are sessions of it too.
  (def service (new-daemon {:registry registry}))
  (var sessions-opened 0)
  (defn agent [&opt config]
    (++ sessions-opened)
    (open-session service (string "s" sessions-opened)
                  (merge {:registry registry :provider :script :model "m" :root root :access :write
                          :steps 4} (or config {}))
                  # Turns here run directly, not under the service's turn token: no wakes.
                  (fn [] nil)))
  (defn answer [config prompt]
    (def a (agent config))
    (defer ((a :close))
      (def result ((a :run) prompt))
      [(result :status) (text-of (get-in result [:message :content]))]))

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
  # Waits (polling, bounded) until ready returns true.
  (defn await [ready what]
    (var done false)
    (for _ 0 1000 (unless done (set done (ready)) (unless done (ev/sleep 0.01))))
    (assert done (string "timed out waiting for " what)))
  # A child prompt whose cell waits for marker under root before it answers "ran".
  (defn gated [marker &opt started]
    (string/format "RUN:((bash %j) :output)"
                   (string (if started (string "touch " started "; ") "")
                           "until [ -e " marker " ]; do sleep 0.01; done; echo ran")))

  # A query goes to the model alone and its answer becomes the cell's value.
  (assert (deep= [:complete "saw: echo: hello"] (answer nil `RUN:(rlm-query "hello")`)))

  # A child runs its own turn (here, its own cell); job-wait returns its row once it
  # settles, and its notice reaches the parent's next step (Rust's no-reply notice).
  (def [status said] (answer nil `RUN:((job-wait (rlm-spawn "RUN:(+ 1 2)" :name "kid") 30) :answer-text)`))
  (assert (= [:complete "echo: [child-exited: no-reply child:kid]\n\nLast assistant text: <untrusted-event source=\"child:kid\">saw: 3</untrusted-event>"] [status said])
          said)
  (def [_ rows] (answer nil `RUN:(map |($ :status) (rlm-spawn [{:name "a" :prompt "x"} {:name "a" :prompt "y"}]))`))
  (assert (= `saw: @["done" "refused"]` rows) rows)
  (def [_ nameless] (answer nil `RUN:(rlm-spawn [{:name "b"}])`))
  (assert (string/find "a task's prompt must be a string" nameless) nameless)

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
  (each f ["ca" "cb"] (os/rm (string root "/" f)))

  # Children have the parent's reach, never more, and stop at the depth limit.
  (def [_ write-child] (answer {:access :read} `RUN:((job-wait (rlm-spawn "RUN:(fs-write \"made\" \"x\")" :name "w") 30) :answer-text)`))
  (assert (string/find "may not write" write-child) write-child)
  (assert (nil? (os/stat (string root "/made"))))
  (def [_ deep] (answer {:max-depth 1} `RUN:((job-wait (rlm-spawn "RUN:(rlm-spawn \"x\" :name \"g\")" :name "c") 30) :answer-text)`))
  (assert (string/find "unknown capability request" deep) deep)

  # A child keeps neither the parent's durable log nor its checkpoint store; the parent's
  # log keeps the child's notice (with its row), so a reopened session still knows it.
  (def log (string root "/parent.jdn"))
  (def [_ own] (answer {:log log :checkpoints (string root "-store")}
                       `RUN:((job-wait (rlm-spawn "RUN:(checkpoint)" :name "c") 30) :answer-text)`))
  (assert (string/find "[child-exited: no-reply child:c]" own) own)
  (def history ((open-context log) :history))
  (assert (= 5 (length history)) "only the parent's turn and the child's notice are in its log")
  (assert (string/find "need a saved session" (get-in history [3 :meta :child :answer-text])) (string/format "%q" (history 3)))
  (def reopened (agent {:log log}))
  (defer ((reopened :close))
    (def row (cell reopened `(job-status "c")`))
    (assert (and (= "done" (row :status)) (row :settled) (string/find "need a saved session" (row :answer-text)))
            (string/format "%q" row))
    (assert (string/find "is unavailable: an agent of that name already exists at depth 1"
                         (refused reopened `(rlm-spawn "x" :name "c")`))))

  # A spawn returns the child's handle at once; the child works on beyond the cell that
  # spawned it, readable with job-status and job-list, until job-wait sees it settle.
  (def a (agent {:access :shell}))
  (defer ((a :close))
    (def handle (cell a (string/format `(rlm-spawn %j :name "w")` (gated "go" "started"))))
    (assert (and (string/has-prefix? "sub-" (handle :rlm-child-id)) (= "w" (handle :name)) (= "m" (handle :model))
                 (nil? (handle :session-dir)))
            (string/format "%q" handle))
    (await |(os/stat (string root "/started")) "the child's cell")
    (def running (cell a `(job-status "w")`))
    (assert (and (= "running" (running :status)) (= false (running :settled))) (string/format "%q" running))
    (assert (deep= @[(handle :rlm-child-id)] (map |($ :rlm-child-id) (cell a `(job-list :kind "child")`))))
    (assert (string/find "is unavailable" (refused a `(rlm-spawn "x" :name "w")`)))
    (spit (string root "/go") "")
    (def row (cell a (string/format `(job-wait %j 30)` handle)))
    (assert (and (= "done" (row :status)) (= "saw: ran\n" (row :answer-text))) (string/format "%q" row))
    # Its notice waits for the session's next turn, ahead of the prompt.
    (def [turn-status said] (let [r ((a :run) "hello")] [(r :status) (text-of (get-in r [:message :content]))]))
    (assert (= [:complete "echo: hello"] [turn-status said]) said)
    (def notice (get-in (a :context) [:history (- (length ((a :context) :history)) 3)]))
    (assert (= "[child-exited: no-reply child:w]\n\nLast assistant text: <untrusted-event source=\"child:w\">saw: ran</untrusted-event>" (text-of (get-in notice [:message :content])))
            (string/format "%q" notice))
    (os/rm (string root "/go")) (os/rm (string root "/started"))
    # job-cancel stops a child (its notice says so); again it is idle; :delete lets it go.
    (def stopped (cell a (string/format `(job-cancel (rlm-spawn %j :name "s"))` (gated "never"))))
    (assert (= "aborted" (stopped :outcome)) (string/format "%q" stopped))
    (def ended (cell a `(job-wait "s" 30)`))
    (assert (and (= "cancelled" (ended :status)) (= "The subagent's task was cancelled" (ended :error))) (string/format "%q" ended))
    (assert (= "idle" ((cell a `(job-cancel "s")`) :outcome)))
    (assert (= "[child-failed child:s]\n\nThe subagent's task was cancelled" ((last (get-in a [:agent :inbox])) :text)))
    (assert (= "cancelled" ((cell a `(job-cancel {:rlm-child-id "s"} :delete true)`) :status)))
    (assert (string/find `No direct RLM child matches "s" in the current parent session` (refused a `(job-status "s")`)))
    # A task list's :timeout-ms leaves a child still running then running; it settles later
    # with no notice (the list's cell collects it).
    (def inbox (length (get-in a [:agent :inbox])))
    (def listed (cell a (string/format `(map |($ :status) (rlm-spawn [{:name "q" :prompt "RUN:1"} {:name "late" :prompt %j}] :timeout-ms 3000))`
                                       (gated "go2"))))
    (assert (deep= @["done" "running"] listed) (string/format "%q" listed))
    (spit (string root "/go2") "")
    (assert (= "done" ((cell a `(job-wait "late" 30)`) :status)))
    (assert (= inbox (length (get-in a [:agent :inbox]))) "a task list's children send no notice")
    (os/rm (string root "/go2"))
    # Handles are this session's: another session's matches nothing there.
    (def b (agent {:access :shell}))
    (defer ((b :close))
      (each code [(string/format `(job-status %j)` handle) (string/format `(job-cancel %j)` (handle :rlm-child-id))
                  `(job-wait "w" 1)`]
        (assert (string/find "No direct RLM child matches" (refused b code)) code))
      (assert (empty? (cell b `(job-list :kind "child")`))))
    # Settling: a child still running when the turn ends is waited for and its notice taken
    # in a turn of its own (Rust's settle; `run` does this).
    (cell a (string/format `(rlm-spawn %j :name "later")` (gated "go3")))
    (spit (string root "/go3") "")
    (def woken ((a :settle)))
    (assert (= "echo: [child-exited: no-reply child:later]\n\nLast assistant text: <untrusted-event source=\"child:later\">saw: ran</untrusted-event>" (text-of (get-in woken [:message :content])))
            (string/format "%q" woken))
    (os/rm (string root "/go3")))

  # The session's cancel reaches its children, also those that outlived their cell; a
  # cancelled session is not woken by them.
  (def a (agent {:access :shell}))
  (defer ((a :close))
    (cell a (string/format `(rlm-spawn %j :name "deep")` (gated "never" "deep-started")))
    (await |(os/stat (string root "/deep-started")) "the child's cell")
    ((a :cancel))
    (await |(not (empty? (get-in a [:agent :inbox]))) "the cancelled child's notice")
    (assert (= "[child-failed child:deep]\n\nThe subagent's task was cancelled" ((first (get-in a [:agent :inbox])) :text)))
    (os/rm (string root "/deep-started")))

  # Closing the session stops its running children (their commands end) and waits for them.
  (def a (agent {:access :shell}))
  (cell a `(rlm-spawn "RUN:(bash \"echo $$ > child.pid; until [ -e never ]; do sleep 0.01; done\")" :name "bg")`)
  (await |(and (os/stat (string root "/child.pid")) (not (empty? (slurp (string root "/child.pid"))))) "the child's command")
  (def pid (string/trim (slurp (string root "/child.pid"))))
  (def closing (os/clock :monotonic))
  ((a :close))
  (assert (< (- (os/clock :monotonic) closing) 10) "the close waits for its children, bounded")
  (await |(not= 0 (os/execute ["kill" "-0" pid] :p {:err (file/open "/dev/null" :w)})) "the child's command to end")
  (os/rm (string root "/child.pid"))

  # Untrusted turns spawn nothing and reach no child; a child keeps the trust it was
  # spawned with (a trusted turn's), whatever turns the parent takes later.
  (def a (agent {:access :shell}))
  (defer ((a :close))
    (cell a (string/format `(rlm-spawn %j :name "t")` (gated "go4")))
    (def spawned ((a :run) `RUN:(rlm-spawn "RUN:(fs-write \"bad\" \"x\")" :name "u")` nil "webhook"))
    (def results (filter |(= :tool-result (get-in $ [:message :role])) ((a :context) :history)))
    (assert (string/find "refused for an untrusted turn: rlm-run" (text-of (get-in (last results) [:message :content]))))
    ((a :run) `RUN:(job-status "t")` nil "webhook")
    (def results (filter |(= :tool-result (get-in $ [:message :role])) ((a :context) :history)))
    (assert (string/find "refused for an untrusted turn: rlm-collect" (text-of (get-in (last results) [:message :content]))))
    (assert (deep= @["t"] (map |($ :session-name) (cell a `(job-list :kind "child")`))))
    (spit (string root "/go4") "")
    (assert (= "done" ((cell a `(job-wait "t" 30)`) :status)))
    (assert (nil? (os/stat (string root "/bad"))))
    (os/rm (string root "/go4")))

  # Under the daemon a child outlives its parent's turn, and when it settles it wakes the
  # idle session: a turn of the session's own takes its notice (Rust's root wake).
  (def sessions (string root "/sessions"))
  (os/mkdir sessions)
  # Four run slots daemon-wide (Rust's subagentMaxConcurrent, default 16), so a fifth child
  # queues below.
  (def daemon (new-daemon {:registry registry :sessions-dir sessions :subagent-max-concurrent 4}))
  (defer (daemon-close daemon)
    (def seen @[])
    (daemon-local daemon {:type "prompt" :session "parent" :cwd root :provider "script" :model "m" :access "shell"
                          :text (string/format "RUN:(rlm-spawn %j :name \"bg\")" (gated "go5"))}
                  |(array/push seen $))
    (assert (= "complete" ((find |(= "done" ($ :type)) seen) :status)) (string/format "%q" seen))
    (defn texts []
      (def got @[])
      (daemon-local daemon {:type "history" :session "parent"} |(array/push got $))
      (map |($ :text) ((first got) :entries)))
    (assert (not (find |(string/find "child-exited" $) (texts))) "the child runs on after the turn")
    (spit (string root "/go5") "")
    (await |(find |(= "echo: [child-exited: no-reply child:bg]\n\nLast assistant text: <untrusted-event source=\"child:bg\">saw: ran</untrusted-event>" $) (texts))
           "the woken turn")
    (os/rm (string root "/go5"))
    # A client's cancel reaches a child running on after its turn; the idle session is not
    # woken by the child it stopped (its notice waits for the next turn).
    (daemon-local daemon {:type "prompt" :session "parent"
                          :text (string/format "RUN:(rlm-spawn %j :name \"bg2\")" (gated "never" "bg2-started"))}
                  (fn [_] nil))
    (await |(os/stat (string root "/bg2-started")) "the child's cell")
    (def cancelled @[])
    (daemon-local daemon {:type "cancel" :session "parent"} |(array/push cancelled $))
    (assert (= true ((first cancelled) :cancelled)) (string/format "%q" cancelled))
    (def parent (get-in daemon [:agents "parent"]))
    (await |(zero? ((parent :children-running))) "the cancelled child")
    (assert (= "[child-failed child:bg2]\n\nThe subagent's task was cancelled"
               ((first (get-in parent [:agent :inbox])) :text)))
    (os/rm (string root "/bg2-started"))

    # Holding a session's turn token: every turn or wake queued for it before has run.
    (defn barrier [name]
      (def turns (get-in daemon [:turns name]))
      (ev/give turns true)
      (ev/take turns))
    (defn session-texts [name]
      (def got @[])
      (daemon-local daemon {:type "history" :session name} |(array/push got $))
      (map |($ :text) ((first got) :entries)))
    # Seventh review: a wake asked for before a cancel (a child settled while the turn
    # ran) does not run after it, and the cancel stops every child, those waiting for a
    # slot too, for good: a prompt right after it lifts the session's cancel but revives
    # none of them.
    (defn blocker [n] (string/format "RUN:((bash %j) :output)" (string "touch " n "-started; until [ -e never ]; do sleep 0.01; done")))
    (def holding
      (string "RUN:(do (job-wait (rlm-spawn \"hi\" :name \"a\") 20) "
              (string/join (map |(string/format "(rlm-spawn %j :name %j) " (blocker $) $) ["b" "c" "d" "f"]))
              `(rlm-spawn "RUN:((bash \"touch e-ran\") :output)" :name "e") `
              `(bash "touch parent-waiting; until [ -e never ]; do sleep 0.01; done"))`))
    (def ended (ev/chan 1))
    (ev/go (fn [] (daemon-local daemon {:type "prompt" :session "p2" :cwd root :provider "script" :model "m"
                                        :access "shell" :text holding}
                                |(when (= "done" ($ :type)) (ev/give ended ($ :status))))))
    (await |(and (os/stat (string root "/parent-waiting")) (all |(os/stat (string root "/" $ "-started")) ["b" "c" "d" "f"]))
           "four children and the parent waiting")
    (def p2 (get-in daemon [:agents "p2"]))
    (assert (not (empty? (get-in p2 [:agent :inbox]))) "a's notice waits, and its wake is queued")
    (daemon-local daemon {:type "cancel" :session "p2"} (fn [_] nil))
    (assert (= "aborted" (ev/take ended)))
    (await |(zero? ((p2 :children-running))) "every child stopped by the cancel")
    (barrier "p2")
    (assert (not (find |(string/has-prefix? "echo: [child" $) (session-texts "p2"))) "no wake ran after the cancel")
    (daemon-local daemon {:type "prompt" :session "p2" :text "after"} (fn [_] nil))
    (def rows (cell p2 `(map |[($ :session-name) ($ :status)] (job-list :kind "child"))`))
    (assert (deep= @[@["a" "done"] @["b" "cancelled"] @["c" "cancelled"] @["d" "cancelled"] @["f" "cancelled"] @["e" "cancelled"]]
                   rows) (string/format "%q" rows))
    (assert (nil? (os/stat (string root "/e-ran"))) "the child waiting for a slot never ran")
    (each f ["parent-waiting" "b-started" "c-started" "d-started" "f-started"] (os/rm (string root "/" f)))

    # Seventh review: a child settling after an untrusted turn does not wake the session
    # (its notice waits for the owner's next turn).
    (daemon-local daemon {:type "prompt" :session "p3" :cwd root :provider "script" :model "m" :access "shell"
                          :text (string/format "RUN:(rlm-spawn %j :name \"late\")" (gated "go6"))}
                  (fn [_] nil))
    (daemon-local daemon {:type "prompt" :session "p3" :text "hello" :untrusted "webhook"} (fn [_] nil))
    (def p3 (get-in daemon [:agents "p3"]))
    (spit (string root "/go6") "")
    (await |(zero? ((p3 :children-running))) "the child after the untrusted turn")
    (barrier "p3")
    (assert (string/has-prefix? "[child-exited: no-reply child:late]" ((first (get-in p3 [:agent :inbox])) :text)))
    (assert (not (find |(string/has-prefix? "echo: [child" $) (session-texts "p3"))) "no wake after an untrusted turn")
    (os/rm (string root "/go6")))

  # :cwd (Rust's rlm-spawn cwd:): a child works in a directory inside the parent's root,
  # never outside it.
  (os/mkdir (string root "/sub"))
  (def [_ placed] (answer nil `RUN:((job-wait (rlm-spawn "RUN:(fs-write \"made\" \"x\")" :name "c" :cwd "sub") 30) :status)`))
  (assert (string/has-prefix? "echo: [child-exited: no-reply child:c]" placed) placed)
  (assert (= "x" (string (slurp (string root "/sub/made")))))
  (os/rm (string root "/sub/made"))
  (os/rmdir (string root "/sub"))
  (each cwd ["/tmp" ".." "/"]
    (def [_ outside] (answer nil (string/format "RUN:(rlm-spawn \"RUN:1\" :name \"c\" :cwd %j)" cwd)))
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
(defn git [& args]
  (def proc (os/spawn ["git" "-C" repo ;args] :p {:out :pipe :err :pipe}))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  (assert (zero? (os/proc-wait proc)) (string/join [;args (string (or err ""))] " "))
  (string/trim (string (or out ""))))
(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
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
                             :credential "PRIME_TEST_KEY"})
  (def service (new-daemon {:registry registry}))
  (defn agent [access session]
    (open-session service session {:registry registry :provider :script :model "m" :root repo :access access :steps 4
                                   :worktrees store :worktree-session session}
                  (fn [] nil)))
  (defn cell [a code]
    (def reply (eval-cell (a :session) (string "(json-encode " code ")") 60))
    (assert (reply :ok) (string code " => " (reply :error)))
    (json-decode (reply :value)))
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
    (def rc (cell a (string/format `(job-wait (rlm-spawn "RUN:(fs-write \"c.txt\" \"c\")" :name "c" :cwd %j) 30)` (wt :path))))
    (assert (= "done" (rc :status)) (string/format "%q" rc))
    (assert (os/stat (string (wt :path) "/c.txt")))
    (def escape (cell a (string/format `(job-wait (rlm-spawn "RUN:(fs-read \"../lane-a.json\")" :name "e" :cwd %j) 30)` (wt :path))))
    (assert (string/find "saw: " (escape :answer-text)) (string/format "%q" escape))
    (assert (not (string/find "baseline" (escape :answer-text))) "the child cannot read beside its worktree")
    # Another session's worktree is not this session's to hand out.
    (def b (agent :shell "s2"))
    (defer ((b :close))
      (def other (cell b `(worktree-create "theirs")`))
      (def refused (eval-cell (a :session) (string/format `(rlm-spawn "RUN:1" :name "x" :cwd %j)` (other :path)) 60))
      (assert (and (not (refused :ok)) (string/find "cwd must be inside" (refused :error))) (string/format "%q" refused))))
  # Worktrees need :shell: a :write parent's task list is refused task by task.
  (def w (agent :write "s3"))
  (defer ((w :close))
    (def [row] (cell w `(rlm-spawn [{:name "x" :prompt "RUN:1"}] :worktree true)`))
    (assert (and (= "refused" (row :status)) (string/find "may not run commands" (row :error))) (string/format "%q" row)))
  (print "Subagent worktree fixtures passed")))
