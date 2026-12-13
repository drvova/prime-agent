(use ./harness)
(import ../src/session :as session)
(import ../src/log :as log)
(import ../src/std/json :as json)
(import ../src/shell :as shell)
(import ../src/types :as types)
(import ../src/checkpoints :as checkpoints)
(import ../src/agent_state :as agent-state)

(def tmp (temp-dir "wt"))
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

(deftest a-top-level-temp-or-home-directory-is-never-a-checkpoint-workspace
  # pa-core CheckpointStore::open: recording such a workspace would copy all
  # of it (a session in /tmp copied every other test's files).
  (def dir (string tmp "/a3")) (os/mkdir dir)
  (def home (string tmp "/home")) (os/mkdir home)
  (is= ["checkpoint: /tmp is not a project workspace"
        (string "checkpoint: " (os/realpath home) " is not a project workspace")
        (string "checkpoint: " (os/realpath tmp) " is not a project workspace")
        false]
       [(try (checkpoints/record dir (types/make-scope :cwd "/tmp" :env env) "t") ([e] e))
        (try (checkpoints/record dir (types/make-scope :cwd home :env (merge env {"HOME" home})) "t") ([e] e))
        (try (checkpoints/record dir (types/make-scope :cwd tmp :env (merge env {"HOME" home})) "t") ([e] e))
        (truthy? (os/stat (string dir "/checkpoints")))]))

(deftest a-git-past-its-time-says-the-workspace-is-too-large
  # pa-core kills a checkpoint's git after GIT_TIMEOUT (20 s); here a git
  # that never finishes, under a one-second limit.
  (def dir (string tmp "/slow-git")) (os/mkdir dir)
  (def work (string tmp "/slow-git-work")) (os/mkdir work)
  (def bin (string tmp "/slow-git-bin")) (os/mkdir bin)
  (spit (string bin "/git") "#!/bin/sh\nexec sleep 30\n")
  (os/chmod (string bin "/git") 8r755)
  (def before checkpoints/git-timeout)
  (set checkpoints/git-timeout 1)
  (defer (set checkpoints/git-timeout before)
    (is= "workspace is too large to checkpoint"
         (try (checkpoints/record dir (types/make-scope :cwd work :env {"PATH" (string bin ":" (env "PATH"))}) "t")
           ([e] e)))))

(deftest a-rust-builds-checkpoints-carry-over-and-rewind-its-turns
  (def dir (string tmp "/rust-checkpoints"))
  (def work (string tmp "/rust-checkpoints-work"))
  (each d [dir work] (os/mkdir d))
  (defer (os/execute ["rm" "-rf" dir work] :p)
    (spit (string work "/a.txt") "before the turn\n")
    # The workspace's Rust shadow store as checkpoints.rs makes it: its own
    # git dir and session index, the trees unreferenced, and the session's
    # record log of `before:`/`at:` keys.
    (def rust (checkpoints/rust-store-dir dir work))
    (os/execute ["mkdir" "-p" (string rust "/sessions")] :px)
    (defn rust-git [& args]
      (def p (os/spawn ["git" ;args] :pe
                       (merge env {"GIT_DIR" (string rust "/git") "GIT_WORK_TREE" work
                                   "GIT_INDEX_FILE" (string rust "/sessions/s1.index") "GIT_CONFIG_NOSYSTEM" "1"
                                   "GIT_CONFIG_GLOBAL" "/dev/null" :out :pipe})))
      (def out (string/trim (string (ev/read (p :out) :all))))
      (assert (zero? (os/proc-wait p)) (string "git " (first args)))
      out)
    (rust-git "init" "--quiet")
    (rust-git "add" "--all" "--" ".")
    (def before (rust-git "write-tree"))
    (spit (string work "/a.txt") "after the turn\n")
    (spit (string work "/b.txt") "made by the turn\n")
    (rust-git "add" "--all" "--" ".")
    (def after (rust-git "write-tree"))
    (spit (string rust "/sessions/s1.jsonl") (string (json/encode ["before:e1" before]) "\n" (json/encode ["at:e2" after]) "\n"))
    # The session, as the transcript import keeps it.
    (def st (log/open (string dir "/agent.wal")))
    (defer (log/close st)
      (log/put-key st "session/s1" {:id "s1" :cwd work :model "faux" :locator (string dir "/sessions/s1.jsonl")})
      (is= @[(string rust "/sessions/s1.jsonl")] ((agent-state/import-all st dir :env env) :imported))
      # A rewind onto the Rust turn's opening puts its files back.
      (def r (checkpoints/rewind dir (types/make-scope :cwd work :env env) "s1" ["e1"]))
      (is= {:checkpoint before :restored 1 :removed ["b.txt"] :kept []} (table/to-struct (put (merge r) :undo nil)))
      (is= "before the turn\n" (string (slurp (string work "/a.txt"))))
      (is (not (os/stat (string work "/b.txt"))))
      # Carried once; the Rust store is only read.
      (is= @[] ((agent-state/import-all st dir :env env) :imported))
      (is= before (rust-git "rev-parse" (string before "^{tree}"))))))

(report)
