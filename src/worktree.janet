# Git worktrees: a separate checkout of the session's repository where a
# worker (or a cell) can change files without touching the session's own
# tree. A worktree lives in the repository's git directory
# (`<git dir>/prime-agent-worktrees/<id>`) on branch `prime-agent/<id>`;
# its patch is everything it changed against the commit it started from,
# committed or not, and merging applies that patch to the session's tree.

(use ./dsl)
(import ./types :as types)
(import ./shell :as shell)

(defn- git-in [scope dir & args]
  (def r (shell/run scope (string "cd -- " (shell/sh-quote dir) " && "
                                  (string/join (map shell/sh-quote ["git" ;args]) " "))
                    :env {"GIT_TERMINAL_PROMPT" "0"
                          "PATH" (types/scope-getenv scope "PATH" "/usr/local/bin:/usr/bin:/bin")}
                    :timeout 120))
  (unless (zero? (r :exit)) (errorf "worktree: git %s: %s" (first args) (string/trim (r :stderr))))
  (r :stdout))

(defn- git-dir [scope]
  (string/trim (git-in scope (scope :cwd) "rev-parse" "--absolute-git-dir")))

(defn- path-of [scope id] (string (git-dir scope) "/prime-agent-worktrees/" id))

(defn create
  "Create a worktree at the session's HEAD; returns {:id :path :base}."
  [scope &opt id]
  (def id (or id (types/new-id "wt")))
  (def base (string/trim (git-in scope (scope :cwd) "rev-parse" "HEAD")))
  (def path (path-of scope id))
  (git-in scope (scope :cwd) "worktree" "add" "-q" "-b" (string "prime-agent/" id) path base)
  (git-in scope (scope :cwd) "config" (string "branch.prime-agent/" id ".pa-base") base)
  {:id id :path path :base base})

(defn diff
  "The worktree's patch against the commit it started from (untracked files included)."
  [scope id]
  (def path (path-of scope id))
  (unless (os/stat path) (errorf "worktree: no worktree %s" id))
  (def base (string/trim (git-in scope path "config" "--get" (string "branch.prime-agent/" id ".pa-base"))))
  (git-in scope path "add" "-A" "--intent-to-add")
  (git-in scope path "diff" "--binary" base))

(defn remove
  "Remove a worktree and its branch."
  [scope id]
  (def path (path-of scope id))
  (git-in scope (scope :cwd) "worktree" "remove" "--force" path)
  (git-in scope (scope :cwd) "branch" "-D" (string "prime-agent/" id))
  true)

(defn merge-into
  ```Apply the worktree's patch to the session's tree (a 3-way apply) and
  remove the worktree. Returns {:files [...]}; a patch that does not apply
  raises and leaves both trees as they were.```
  [scope id]
  (def patch (diff scope id))
  (def files (seq [line :in (string/split "\n" patch) :when (string/has-prefix? "+++ b/" line)]
               (string/slice line 6)))
  (unless (empty? patch)
    (def r (shell/run scope "git apply --3way --whitespace=nowarn -" :stdin patch
                      :env {"PATH" (types/scope-getenv scope "PATH" "/usr/local/bin:/usr/bin:/bin")}))
    (unless (zero? (r :exit)) (errorf "worktree: the patch of %s does not apply: %s" id (string/trim (r :stderr)))))
  (remove scope id)
  {:files (tuple/slice files)})

(def-tool worktree-create
  "Create a git worktree at HEAD for separate work; returns {:id :path :base}."
  {:effect :write}
  []
  (create (ctx :scope)))

(def-tool worktree-diff
  "A worktree's patch (everything it changed since it was created)."
  {:effect :read}
  [id :string]
  (diff (ctx :scope) id))

(def-tool worktree-merge
  "Apply a worktree's patch to this session's tree and remove the worktree."
  {:effect :write}
  [id :string]
  (merge-into (ctx :scope) id))

(def-tool worktree-remove
  "Discard a worktree and its branch."
  {:effect :write}
  [id :string]
  (remove (ctx :scope) id))
