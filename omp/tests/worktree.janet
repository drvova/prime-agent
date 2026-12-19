# Git worktrees from cells (agent/worktree.janet, Rust's kernel worktree-create/worktree-merge
# and the job verbs on worktrees): git run through the session's `run` capability.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-worktree-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(def repo (string base "/repo"))
(def store (string base "/store"))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn sh [& args]
  (def proc (os/spawn ["git" "-C" repo ;args] :p {:out :pipe :err :pipe}))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  (def code (os/proc-wait proc))
  (assert (zero? code) (string/join [;args (string code) (string (or err ""))] " "))
  (string/trim (string (or out ""))))

(defn session [access &opt limits]
  (def limits (merge {:root repo :access access :worktree-session "s1"} (or limits {})))
  (open-eval-session :timeout 20 :handlers (worktree-handlers store (limits :worktree-session)) :limits limits))
(defn value [s code]
  (def reply (eval-in-session s code))
  (assert (reply :ok) (string code " => " (reply :error)))
  (reply :value))
# Structured results cross as JSON (a cell's value arrives as text).
(defn data [s code] (json-decode (value s (string "(json-encode " code ")"))))
(defn refusal [s code]
  (def reply (eval-in-session s code))
  (assert (not (reply :ok)) (string code " should fail"))
  (reply :error))

(defer (remove-tree base)
  (os/mkdir base)
  (os/mkdir repo)
  (sh "init" "-q" "-b" "main")
  # Commits (the test's and the branch strategy's) need an identity; git reads it here.
  (each [k v] [["GIT_AUTHOR_NAME" "Prime Test"] ["GIT_COMMITTER_NAME" "Prime Test"]
               ["GIT_AUTHOR_EMAIL" "prime@example.invalid"] ["GIT_COMMITTER_EMAIL" "prime@example.invalid"]]
    (os/setenv k v))
  (spit (string repo "/a.txt") "one\ntwo\nthree\n")
  (spit (string repo "/.gitignore") "ignored.txt\n")
  (sh "add" "-A")
  # The initial commit through plumbing (the porcelain may be wrapped in this sandbox).
  (sh "update-ref" "refs/heads/main" (sh "commit-tree" (sh "write-tree") "-m" "initial"))
  # Uncommitted work to carry: a tracked change, an untracked file, an ignored one.
  (spit (string repo "/a.txt") "one\ntwo\nthree\nfour\n")
  (spit (string repo "/new.txt") "untracked\n")
  (spit (string repo "/ignored.txt") "ignored\n")

  # Every operation needs :shell; a session without a store has none.
  (def writer (session :write))
  (assert (string/find "may not run commands" (refusal writer `(worktree-create "x")`)))
  (assert (string/find "may not run commands" (refusal writer `(job-list :kind "worktree")`)))
  (close-eval-session writer)
  (def bare (open-eval-session :timeout 10 :limits {:root repo :access :shell}))
  (assert (string/find "no worktree store" (refusal bare `(worktree-create "x")`)))
  (close-eval-session bare)

  (def s (session :shell))
  (defer (close-eval-session s)
    (value s `(def wt (worktree-create "lane-a"))`)
    (def row (data s `wt`))
    (assert (= "lane-a" (row :name)))
    (assert (row :exists))
    (assert (= (os/realpath repo) (row :repo)))
    (assert (= (sh "rev-parse" "HEAD") (row :base)))
    (def path (row :path))
    # Kept outside the project: <store>/<16 hex of sha256(repo)>/<session>/<name>.
    (assert (= (string store "/" (string/slice (native/digest :sha256 (os/realpath repo)) 0 16) "/s1/lane-a") path))
    (def record (json-decode (slurp (string path ".json"))))
    (assert (deep= @[:base :baseline :name :path :repo] (sort (keys record))))
    # The uncommitted changes came along; ignored files did not.
    (assert (= "one\ntwo\nthree\nfour\n" (string (slurp (string path "/a.txt")))))
    (assert (= "untracked\n" (string (slurp (string path "/new.txt")))))
    (assert (not (os/stat (string path "/ignored.txt"))))
    (assert (= 1 (length (data s `(job-list :kind "worktree")`))))
    (assert (= "lane-a" ((data s `(job-status "lane-a" :kind "worktree")`) :name)))
    # Carried changes are not the worktree's own.
    (assert (= "" (value s `(job-status wt :diff true)`)))
    (assert (string/find "already exists" (refusal s `(worktree-create "lane-a")`)))
    (assert (string/find "1-64 letters" (refusal s `(worktree-create "../up")`)))
    (assert (string/find "must name a commit" (refusal s `(worktree-create "x" :base "--output=/tmp/x")`)))
    (assert (string/find "no worktree named 'nope'" (refusal s `(job-status "nope" :kind "worktree" :diff true)`)))

    # Work in the worktree, then bring it home.
    (spit (string path "/b.txt") "from the lane\n")
    (spit (string path "/a.txt") "one\ntwo\nthree\nfour\nfive\n")
    (def patch (value s `(job-status wt :diff true)`))
    (assert (string/find "diff --git a/a.txt b/a.txt" patch))
    (assert (string/find "diff --git a/b.txt b/b.txt" patch))
    (assert (string/find "not merged" (refusal s `(job-cancel wt)`)))
    (def dry (data s `(worktree-merge wt :dry-run true)`))
    (assert (= "clean" (dry :status)))
    (assert (deep= @["a.txt" "b.txt"] (dry :files)))
    (assert (= false (dry :branch)))
    (assert (not (os/stat (string repo "/b.txt"))) "a dry run changes nothing")
    (def merged (data s `(worktree-merge wt)`))
    (assert (and (= "applied" (merged :status)) (merged :ok)))
    (assert (= "from the lane\n" (string (slurp (string repo "/b.txt")))))
    (assert (= "one\ntwo\nthree\nfour\nfive\n" (string (slurp (string repo "/a.txt")))))
    # Merged changes let it go without force.
    (assert (= true (data s `(job-cancel wt)`)))
    (assert (not (os/stat path)))
    (assert (empty? (data s `(job-list :kind "worktree")`)))

    # A conflicting change is listed and nothing is applied.
    (value s `(def wb (worktree-create "lane-b" :carry-changes false))`)
    (def path-b ((data s `wb`) :path))
    (assert (= "one\ntwo\nthree\n" (string (slurp (string path-b "/a.txt")))) "no carried changes")
    (spit (string path-b "/a.txt") "uno\ntwo\nthree\n")
    (spit (string repo "/a.txt") "eins\ntwo\nthree\nfour\nfive\n")
    (def conflict (data s `(worktree-merge wb)`))
    (assert (= "conflicts" (conflict :status)) (string/format "%j" conflict))
    (assert (= false (conflict :ok)))
    (assert (deep= @["a.txt"] (conflict :conflicts)) (string/format "%j" conflict))
    (assert (= "eins\ntwo\nthree\nfour\nfive\n" (string (slurp (string repo "/a.txt")))))
    # The branch strategy commits the changes instead of touching the checkout.
    (def branched (data s `(worktree-merge wb :strategy "branch")`))
    (assert (= "branch" (branched :status)))
    (assert (= "omp/worktree/lane-b" (branched :branch)))
    (assert (= "uno\ntwo\nthree" (sh "show" "omp/worktree/lane-b:a.txt")))
    (assert (= "eins\ntwo\nthree\nfour\nfive\n" (string (slurp (string repo "/a.txt")))))
    (assert (= true (data s `(job-cancel "lane-b" :kind "worktree")`)) "merged to a branch, so removable")
    # A worktree already merged to its Prime-era branch keeps that branch.
    (value s `(def wd (worktree-create "lane-d" :carry-changes false))`)
    (sh "branch" "prime-agent/worktree/lane-d" "HEAD")
    (spit (string ((data s `wd`) :path) "/d.txt") "legacy\n")
    (def legacy (data s `(worktree-merge wd :strategy "branch")`))
    (assert (= "prime-agent/worktree/lane-d" (legacy :branch)) (string/format "%j" legacy))
    (assert (= "legacy" (sh "show" "prime-agent/worktree/lane-d:d.txt")))
    (assert (= true (data s `(job-cancel wd :force true)`)))
    (value s `(def wc (worktree-create "lane-c"))`)
    (spit (string ((data s `wc`) :path) "/c.txt") "unmerged\n")
    (assert (= true (data s `(job-cancel wc :force true)`)))
    (assert (empty? (data s `(job-list :kind "worktree")`)))
    (assert (not (string/find "lane-c" (sh "worktree" "list"))) "git forgets removed worktrees")
    (assert (string/find "strategy must be" (refusal s `(worktree-merge "lane-c" :strategy "rebase")`))))

  # Another session's worktrees are its own.
  (def other (session :shell {:worktree-session "s2"}))
  (assert (empty? (data other `(job-list :kind "worktree")`)))
  (close-eval-session other)
  (def bad (session :shell {:worktree-session "../x"}))
  (assert (string/find "one path component" (refusal bad `(worktree-create "x")`)))
  (close-eval-session bad))

(print "Worktree fixtures passed")
