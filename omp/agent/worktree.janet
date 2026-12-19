# Git worktrees of the session's repository, as Rust's kernel offers them to cells
# (pa-core kernel/scheme/native/worktree.rs, host_api/worktree.scm, the job verbs in
# jobs/api.scm): a private checkout of the repository at the session root, kept under the
# session's worktree store (<store>/<16 hex of sha256(repo path)>/<session>/<name>) with a
# record beside it (<name>.json: name, path, repo, base, baseline, merged?).
#   git-worktree-create name base carry   a detached checkout of base; carry copies the
#                                         uncommitted changes (staged, unstaged, untracked)
#   git-worktree-list                     this session's worktrees of the repository
#   git-worktree-diff name                its changes since creation (carried ones excluded)
#   git-worktree-merge name strategy dry  "patch": applied to the root checkout once `git
#                                         apply --check` passes, as is or three-way, else the
#                                         conflicts are listed; "branch": committed to
#                                         omp/worktree/<name> (a worktree whose changes
#                                         already went to the Prime-era
#                                         prime-agent/worktree/<name>, and not yet to the new
#                                         name, keeps updating that branch)
#   git-worktree-remove name force        unmerged changes refuse removal unless force
# They run in the session's eval worker (agent/worker-api.janet), call being its request to
# the host: git and the store's files through `run` (capabilities.odin: a program as argv
# with the cell's :shell access, in its own process group, ended with the cell), and where
# the store is through the host's `worktree-dir` (worktree-handlers, granted by the
# assembly). git gets GIT_TERMINAL_PROMPT=0 and no inherited GIT_INDEX_FILE. git runs the
# repository's own hooks and configuration, so every operation needs :shell access; a
# :shell cell could run git itself, so none of this is a native boundary.

(def- branch-prefix "omp/worktree/")
# The Prime-era branch prefix, still honored for branches made before the rename.
(def- legacy-branch-prefix "prime-agent/worktree/")

(defn worktree-handlers
  "The host's side, a hosted operation for open-eval-session: worktree-dir answers the
  resolved repository at top and this session's directory for it in store (session
  default \"no-session\"), on two lines."
  [store session]
  (def session (or session "no-session"))
  {"worktree-dir"
   (fn [[top] _]
     (unless (string/has-prefix? "/" store) (error "the worktree store must be an absolute path"))
     (when (or (has-value? ["" "." ".."] session) (string/find "/" session) (string/find "\0" session))
       (error "the worktree session must be one path component"))
     (def repo (or (try (os/realpath top) ([_] nil)) (error (string "could not resolve " top))))
     (string repo "\n" store "/" (string/slice (native/digest :sha256 repo) 0 16) "/" session))})

(defn- run
  "{:code :out :err} of argv in dir (\"\": the session root), env's changes applied."
  [call dir argv env &opt input]
  (each a argv (when (string/find "\0" a) (error "arguments must not contain NUL bytes")))
  (def reply (call "run" (string/join argv "\0") (string/join env "\0") dir (or input "")))
  (def nl (string/find "\n" reply))
  (def [code size] (map scan-number (string/split " " (string/slice reply 0 nl))))
  {:code code :out (string/slice reply (+ nl 1) (+ nl 1 size)) :err (string/slice reply (+ nl 1 size))})

# A shell script for the store's files, args as $1...
(defn- sh [call script & args] (run call "" ["sh" "-c" script "sh" ;args] ["LC_ALL=C"]))

(defn- git [call dir args &named input index]
  (def r (run call dir ["git" ;args]
              ["GIT_TERMINAL_PROMPT=0" (if index (string "GIT_INDEX_FILE=" index) "GIT_INDEX_FILE")] input))
  (when (and (= 127 (r :code)) (string/find "not found" (r :err))) (error "git is not installed"))
  r)

# The trimmed output of a git command that must succeed.
(defn- git-text [call dir args &named input index]
  (def r (git call dir args :input input :index index))
  (unless (zero? (r :code))
    (error (string "git " (string/join args " ") " failed: " (string/trim (r :err)))))
  (string/trim (r :out)))

# 1 to 64 letters, digits, ".", "_" or "-", starting with a letter or digit.
(def- name-peg (peg/compile '(* (range "az" "AZ" "09") (between 0 63 (+ (range "az" "AZ" "09") (set "._-"))) -1)))
(defn- valid-name? [name] (truthy? (peg/match name-peg name)))

# [repo dir]: the session root's repository, resolved, and this session's directory for it.
(defn- repository [call]
  (def top (try (git-text call "" ["rev-parse" "--show-toplevel"])
             ([err] (error (if (string/has-prefix? "refused" err) err
                             (string "worktree needs a git repository at the session root: " err))))))
  (def reply (try (call "worktree-dir" top)
               ([err] (error (if (= err "unknown capability request") "refused: this session has no worktree store" err)))))
  (string/split "\n" reply 0 2))

(defn- dirs?
  "Whether each of paths is a directory."
  [call paths]
  (if (empty? paths)
    @[]
    (map |(= $ (chr "1")) (string/bytes ((sh call `for p; do if [ -d "$p" ]; then printf 1; else printf 0; fi; done` ;paths) :out)))))

(defn- record-of [record-path text]
  (def record (try (json-decode text) ([_] nil)))
  (unless (and (dictionary? record) (all |(or (nil? $) (string? $)) (values record))
               (not (empty? (or (record :path) ""))))
    (error (string record-path " is not a worktree record")))
  (each key [:name :repo :base :baseline] (unless (record key) (put record key "")))
  record)

(defn- tree-of [record exists]
  @{:name (record :name) :path (record :path) :repo (record :repo) :base (record :base) :exists exists})

(defn- save [call record-path record]
  (def r (run call "" ["sh" "-c" `cat > "$1.tmp" && mv -f -- "$1.tmp" "$1"` "sh" record-path] ["LC_ALL=C"]
              (json-encode record)))
  (unless (zero? (r :code)) (error (string "could not write " record-path))))

# [tree record record-path] of this session's worktree name.
(defn- resolve [call name]
  (unless (valid-name? name) (error (string "unknown worktree: " name)))
  (def [repo dir] (repository call))
  (def record-path (string dir "/" name ".json"))
  (def r (sh call `[ -f "$1" ] || exit 3; cat -- "$1"` record-path))
  (case (r :code)
    0 nil
    3 (error (string "no worktree named '" name "' in this session"))
    (error (string "could not read " record-path)))
  (def record (record-of record-path (r :out)))
  [(tree-of record (first (dirs? call [(record :path)]))) record record-path])

# The checkout's whole content (tracked and untracked, ignores honored) as a tree object,
# written through a throwaway index so the checkout's own index never changes.
(defn- snapshot [call path]
  (def made (sh call `mktemp -d "${TMPDIR:-/tmp}/omp-worktree-index-XXXXXX"`))
  (unless (zero? (made :code)) (error "could not make a scratch index"))
  (def scratch (string/trim (made :out)))
  (def index (string scratch "/index"))
  (defer (sh call `rm -rf -- "$1"` scratch)
    (git-text call path ["read-tree" "HEAD"] :index index)
    (git-text call path ["add" "-A" "."] :index index)
    (git-text call path ["write-tree"] :index index)))

# Copies untracked files (and symlinks) of the repository into the new checkout.
(defn- carry-files [call repo path rels]
  (each rel rels
    (when (some |(has-value? [".." ""] $) (string/split "/" rel)) (error (string "refusing to carry " rel))))
  (each batch (partition 256 rels)
    (def r (sh call ``from=$1 to=$2; shift 2
for rel; do
  { mkdir -p -- "$to/$(dirname -- "$rel")" &&
    if [ -L "$from/$rel" ] || [ -f "$from/$rel" ]; then cp -P -- "$from/$rel" "$to/$rel"; fi; } ||
    { printf '%s' "$rel"; exit 1; }
done`` repo path ;batch))
    (unless (zero? (r :code)) (error (string "could not carry " (r :out))))))

# The new checkout's baseline, after carrying the repository's uncommitted changes.
(defn- fill [call repo path carry]
  (when carry
    (def changes (git call repo ["diff" "--binary" "HEAD"]))
    (unless (zero? (changes :code))
      (error (string "git diff --binary HEAD failed: " (string/trim (changes :err)))))
    (unless (empty? (changes :out)) (git-text call path ["apply" "--binary"] :input (changes :out)))
    (def untracked (git call repo ["ls-files" "--others" "--exclude-standard" "-z"]))
    (carry-files call repo path (filter |(not (empty? $)) (string/split "\0" (untracked :out)))))
  (snapshot call path))

(defn git-worktree-create [call name base carry]
  (def [name base] [(string (or name "")) (string (or base ""))])
  (unless (valid-name? name) (error "name must be 1-64 letters, digits, '.', '_' or '-', starting alphanumeric"))
  (when (or (empty? base) (string/has-prefix? "-" base)) (error "base must name a commit"))
  (def [repo dir] (repository call))
  (def path (string dir "/" name))
  (def record-path (string path ".json"))
  (def present ((sh call `if [ -e "$2" ]; then echo record; elif [ -e "$1" ]; then echo checkout; fi` path record-path) :out))
  (when (string/has-prefix? "record" present)
    (errorf "a worktree named '%s' already exists in this session" name))
  # A checkout without its record is what a create stopped with its cell left: it goes.
  (when (string/has-prefix? "checkout" present)
    (try (git call repo ["worktree" "remove" "--force" path]) ([_] nil))
    (sh call `rm -rf -- "$1"` path)
    (try (git call repo ["worktree" "prune"]) ([_] nil)))
  (def commit (git-text call repo ["rev-parse" "--verify" (string base "^{commit}")]))
  (unless (zero? ((sh call `mkdir -p -- "$1"` dir) :code)) (error (string "could not create " dir)))
  (git-text call repo ["worktree" "add" "--detach" path commit])
  (def baseline (try (fill call repo path carry)
                  ([err] (try (git call repo ["worktree" "remove" "--force" path]) ([_] nil))
                         (error err))))
  (save call record-path @{:name name :path path :repo repo :base commit :baseline baseline})
  (tree-of {:name name :path path :repo repo :base commit} true))

(defn git-worktree-list [call]
  (def [repo dir] (repository call))
  (def r (sh call ``cd -- "$1" 2>/dev/null || exit 0
for f in *.json; do
  [ -f "$f" ] || continue
  printf '%s\0' "$1/$f"; cat -- "$f" || { printf '%s' "$1/$f" >&2; exit 1; }; printf '\0'
done`` dir))
  (unless (zero? (r :code)) (error (string "could not read " (r :err))))
  (def parts (string/split "\0" (r :out)))
  (def records (seq [i :range [0 (- (length parts) 1) 2]] (record-of (parts i) (parts (+ i 1)))))
  (map tree-of records (dirs? call (map |($ :path) records))))

# [patch current]: the worktree's changes since it was made (the carried ones excluded)
# and the tree they end at.
(defn- delta [call tree baseline]
  (unless (tree :exists) (error (string "worktree '" (tree :name) "' no longer exists at " (tree :path))))
  (def current (snapshot call (tree :path)))
  (def r (git call (tree :path) ["diff" "--binary" baseline current]))
  (unless (zero? (r :code)) (error (string "git diff failed: " (string/trim (r :err)))))
  [(r :out) current])

(defn git-worktree-diff [call name]
  (def [tree record] (resolve call (string name)))
  (first (delta call tree (record :baseline))))

# The paths a patch touches, in its order.
(defn- patch-files [patch]
  (seq [line :in (string/split "\n" patch) :when (string/has-prefix? "diff --git a/" line)
        :let [rest (string/slice line 13) end (string/find " b/" rest)] :when end]
    (string/slice rest 0 end)))

# The paths `git apply --check` refused, read from its messages as Rust reads them:
# [before after line-number?] (a colon and a line number follow the path).
(def- refusal-shapes
  [["error: patch failed: " "" true] ["Applied patch to '" "' with conflicts" false]
   ["error: " ": does not match index" false] ["error: " ": does not exist in index" false]
   ["error: " ": already exists in working directory" false] ["error: " ": patch does not apply" false]
   ["conflict in " "" false] ["conflicts in " "" false]])

(defn- refused-paths [said]
  (def refused @[])
  (each [before after line-number] refusal-shapes
    (each line (string/split "\n" said)
      (when-let [at (string/find before line)]
        (def rest (string/slice line (+ at (length before))))
        (def named
          (string/trim
            (cond
              line-number (if-let [i (peg/find '(* ":" (range "09")) rest)] (string/slice rest 0 i) "")
              (= after "") rest
              (if-let [end (string/find after rest)] (string/slice rest 0 end) ""))))
        (unless (or (empty? named) (has-value? refused named)) (array/push refused named)))))
  (if (empty? refused) @["(git apply refused the patch)"] refused))

(defn- merge-result [status files conflicts &opt branch]
  @{:status status :files files :conflicts conflicts :branch (or branch false) :ok (not= status "conflicts")})

# The branch a "branch" merge commits to: omp/worktree/<name>, unless only the legacy
# prime-agent/worktree/<name> exists (a worktree merged before the rename), which is kept
# so its earlier merges and anything built on them stay on one branch.
(defn- merge-branch [call tree]
  (defn exists? [branch]
    (try (zero? ((git call (tree :repo) ["rev-parse" "--verify" "--quiet" (string "refs/heads/" branch)]) :code))
      ([_] false)))
  (def branch (string branch-prefix (tree :name)))
  (def legacy (string legacy-branch-prefix (tree :name)))
  (if (and (not (exists? branch)) (exists? legacy)) legacy branch))

(defn git-worktree-merge [call name strategy dry]
  (def strategy (string strategy))
  (unless (has-value? ["patch" "branch"] strategy) (error `strategy must be "patch" or "branch"`))
  (def [tree record record-path] (resolve call (string name)))
  (def [patch current] (delta call tree (record :baseline)))
  (def files (patch-files patch))
  (defn merged [result]
    (put record :merged current)
    (save call record-path record)
    result)
  (cond
    (empty? patch) (merge-result "empty" @[] @[])
    (= strategy "branch")
    (let [branch (merge-branch call tree)]
      (if dry
        (merge-result "clean" files @[] branch)
        # The commits carry the repository's own configured identity.
        (let [start (git-text call (tree :path) ["commit-tree" (record :baseline) "-p" (tree :base)
                                                 "-m" (string "worktree " (tree :name) ": baseline")])
              commit (git-text call (tree :path) ["commit-tree" current "-p" start
                                                  "-m" (string "worktree " (tree :name) ": changes")])]
          (git-text call (tree :repo) ["branch" "--force" branch commit])
          (merged (merge-result "branch" files @[] branch)))))
    # A patch that applies as is lands in the working tree only; one that does not is
    # tried three-way, which git stages. Some git versions exit 0 from that check while
    # saying the patch would apply "with conflicts", so both are read.
    (let [three-way (not (zero? ((git call (tree :repo) ["apply" "--check"] :input patch) :code)))
          check (when three-way (git call (tree :repo) ["apply" "--3way" "--check"] :input patch))]
      (cond
        (and check (or (not (zero? (check :code))) (string/find "with conflicts" (check :err))))
        (merge-result "conflicts" files (refused-paths (check :err)))
        dry (merge-result "clean" files @[])
        (do (git-text call (tree :repo) (if three-way ["apply" "--3way"] ["apply"]) :input patch)
          (merged (merge-result "applied" files @[])))))))

(defn git-worktree-remove [call name force]
  (def [tree record record-path] (resolve call (string name)))
  (when (and (tree :exists) (not force))
    (def [patch current] (delta call tree (record :baseline)))
    (when (and (not (empty? patch)) (not= (record :merged) current))
      (error (string "worktree '" (tree :name) "' has changes that were not merged; merge it first or pass :force true"))))
  (when (tree :exists) (git-text call (tree :repo) ["worktree" "remove" "--force" (tree :path)]))
  (try (git call (tree :repo) ["worktree" "prune"]) ([_] nil))
  (unless (zero? ((sh call `[ ! -e "$1" ] || rm -f -- "$1"` record-path) :code))
    (error (string "could not remove " record-path)))
  true)
