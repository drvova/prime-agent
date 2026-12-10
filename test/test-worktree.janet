(use ./harness)
(import ../src/session :as session)
(import ../src/log :as log)
(import ../src/std/json :as json)
(import ../src/shell :as shell)
(import ../src/types :as types)
(import ../src/checkpoints :as checkpoints)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-wt-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def env {"PATH" (os/getenv "PATH")})

(defn sh [dir cmd]
  (def r (shell/run (types/make-scope :cwd dir :env env) cmd))
  (unless (zero? (r :exit)) (errorf "%s: %s" cmd (r :stderr)))
  (r :stdout))

(defn repo [name]
  # A throwaway repository; its commits carry a test identity.
  (def d (string tmp "/" name))
  (os/mkdir d)
  (sh d "git init -q && echo base > base.txt && git add -A && git -c user.name=t -c user.email=t@t.invalid commit -qm init")
  d)

(defn open [dir cwd script &opt child]
  (def st (log/open (string dir "/agent.wal")))
  [st (session/open st "w1" {:dir dir :create true :cwd cwd :model "faux" :script script
                             :env (merge env (if child {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string child)} {}))})])

(defn tool-texts [s] (map |($ :text) (filter |(= ($ :role) :tool) (s :messages))))

(deftest a-worktree-worker-changes-are-merged-back
  (def cwd (repo "r1"))
  (def dir (string tmp "/a1")) (os/mkdir dir)
  (def [st s] (open dir cwd
                    @[{:code `(def c (rlm-spawn "write" :reach :worktree :background true))
                              (def row (agent-wait c :timeout 20))
                              [(row :status) (string/find "w.txt" (worktree-diff (row :worktree)))]`}
                      {:code `(worktree-merge ((agent-wait c) :worktree))`}
                      {:text "ok"}]
                    [{:code `(fs-write "w.txt" "from the worker") (fs-edit "base.txt" "base" "changed")`}
                     {:code `(fs-write "../../../../escaped.txt" "x")`}
                     {:code `(bash "echo no")`}
                     {:code `(end-turn :message "wrote")`}]))
  (defer (session/close s)
    (session/turn st s "go")
    (def [t1 t2] (tool-texts s))
    (is (string/has-prefix? "(:done " t1) t1)
    (is (string/find "w.txt" t2) t2)
    (is= "from the worker" (string (slurp (string cwd "/w.txt"))))
    (is= "changed\n" (string (slurp (string cwd "/base.txt"))))
    (is (not (os/stat (string cwd "/escaped.txt"))) "the worktree worker wrote outside its worktree")
    (is= "" (string/trim (sh cwd "git worktree list | grep prime-agent-worktrees || true")))))

(deftest checkpoints-record-each-turn-and-restore
  (def cwd (string tmp "/plain")) (os/mkdir cwd)
  (spit (string cwd "/keep.txt") "v1")
  (def dir (string tmp "/a2")) (os/mkdir dir)
  (def [st s] (open dir cwd
                    @[{:code `(fs-write "keep.txt" "v2") (fs-write "new.txt" "n")`} {:text "one"}
                      {:code `(def cps (checkpoint)) (length cps)`}
                      {:code `(checkpoint :restore ((last cps) :id))`}
                      {:text "two"}]))
  (defer (session/close s)
    (session/turn st s "change things")
    (session/turn st s "undo")
    (def [_ n refused] (tool-texts s))
    # The first turn before and as it settled, then the second before it ran.
    (is= "3" n)
    # The model cannot restore; the user does (the TUI's /restore).
    (is (string/find "only the user does it; ask them to run /restore" refused) refused)
    (is= "v2" (string (slurp (string cwd "/keep.txt"))))
    (def r (checkpoints/restore dir (s :scope) ((last (checkpoints/list-checkpoints dir (s :scope))) :id)))
    (is= ["new.txt"] (tuple/slice (r :removed)))
    (is= "v1" (string (slurp (string cwd "/keep.txt"))))
    (is (not (os/stat (string cwd "/new.txt"))))))

(report)
