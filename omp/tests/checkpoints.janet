# Workspace checkpoints: snapshots of the session root kept natively outside it,
# listed per root, restored only when allowed and after the human's yes.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-ckpt-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(def root (string base "/work"))
(def store (string base "/store"))
(def outside (string base "/outside"))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))

(defn session [access &opt limits]
  (open-eval-session :timeout 10 :limits (merge {:root root :access access :checkpoints store} (or limits {}))))
(defn value [s code]
  (def reply (eval-in-session s code))
  (assert (reply :ok) (string code " => " (reply :error)))
  (reply :value))
(defn refusal [s code]
  (def reply (eval-in-session s code))
  (assert (not (reply :ok)) (string code " should fail"))
  (assert (not (reply :reset)) (string code " should not reset the session: " (reply :error)))
  (reply :error))

(defer (remove-tree base)
  (each dir [base root outside (string root "/src")] (os/mkdir dir))
  (spit (string root "/src/a.txt") "one\n")
  (spit (string root "/run.sh") "#!/bin/sh\n")
  (os/chmod (string root "/run.sh") 8r755)
  (os/mkdir (string root "/.git"))
  (spit (string root "/.git/HEAD") "ref")
  (os/symlink outside (string root "/escape"))
  (spit (string outside "/secret.txt") "secret")

  # Create, list, and restore after the (test-only, unattended) yes.
  (def writer (session :write {:restore-checkpoints true}))
  (value writer `(def c (checkpoint "before edits"))`)
  (assert (= "before edits" (value writer `(c :label)`)))
  (assert (peg/match ~(* (12 :h) -1) (value writer `(c :id)`)))
  (assert (peg/match ~(* :d+ "-" :d :d "-" :d :d "T" :d :d ":" :d :d ":" :d :d "." :d :d :d "Z" -1)
                     (value writer `(c :created_at)`)))
  (assert (= "checkpoint 2" (value writer `((checkpoint) :label)`)) "an empty label is numbered")
  (assert (= "@[\"before edits\" \"checkpoint 2\"]" (value writer `(map |($ :label) (checkpoint :list true))`)))
  (value writer `(fs-write "src/a.txt" "changed\n") (fs-write "new/deep/b.txt" "new")`)
  (os/rm (string root "/run.sh"))
  (def restored (value writer `(checkpoint :restore (c :id))`))
  (assert (= "@{:restored 3 :status \"restored\"}" restored) restored)
  (assert (= "one\n" (string (slurp (string root "/src/a.txt")))))
  (assert (= 8r755 (os/stat (string root "/run.sh") :int-permissions)) "modes are restored")
  (assert (nil? (os/stat (string root "/new"))) "added files and the directories they emptied are removed")
  (assert (= "ref" (string (slurp (string root "/.git/HEAD")))) ".git is left alone")
  (assert (= "@{:restored 0 :status \"restored\"}" (value writer `(checkpoint :restore (c :id))`)))
  (assert (= "secret" (string (slurp (string outside "/secret.txt")))))
  (assert (deep= @["secret.txt"] (os/dir outside)) "a symlink out of the root is not followed")

  # Both file/directory transitions must remove obsolete files before writes.
  (os/rm (string root "/run.sh"))
  (os/mkdir (string root "/run.sh"))
  (spit (string root "/run.sh/child") "obsolete")
  (os/rm (string root "/src/a.txt"))
  (os/rmdir (string root "/src"))
  (spit (string root "/src") "obsolete")
  (value writer `(checkpoint :restore (c :id))`)
  (assert (= "one\n" (string (slurp (string root "/src/a.txt")))))
  (assert (= "#!/bin/sh\n" (string (slurp (string root "/run.sh")))))

  # Missing or corrupt objects must fail before removing any added files.
  (def tree (slurp (string store "/trees/" (value writer `(c :id)`))))
  (def digest (string/slice tree 0 64))
  (def object (string store "/objects/" digest))
  (def original (slurp object))
  (os/rm (string root "/run.sh"))
  (os/rm (string root "/src/a.txt"))
  (spit (string root "/added.txt") "keep")
  (os/rm object)
  (assert (string/find "object is missing" (refusal writer `(checkpoint :restore (c :id))`)))
  (assert (= "keep" (string (slurp (string root "/added.txt")))))
  (assert (nil? (os/stat (string root "/run.sh"))))
  (spit object "corrupt")
  (assert (string/find "object is corrupted" (refusal writer `(checkpoint :restore (c :id))`)))
  (assert (= "keep" (string (slurp (string root "/added.txt")))))
  (assert (nil? (os/stat (string root "/run.sh"))))
  (spit object original)
  (value writer `(checkpoint :restore (c :id))`)

  # Restore never writes through a symlink that now leads out of the root.
  (value writer `(fs-write "sub/f.txt" "inside")`)
  (value writer `(def d (checkpoint "with sub"))`)
  (os/rm (string root "/sub/f.txt"))
  (os/rmdir (string root "/sub"))
  (os/symlink outside (string root "/sub"))
  (assert (string/find "outside the session root" (refusal writer `(checkpoint :restore (d :id))`)))
  (assert (nil? (os/stat (string outside "/f.txt"))))
  (os/rm (string root "/sub"))

  # Refusals: argument shapes, unknown ids, long labels.
  (assert (string/find "has no checkpoint" (refusal writer `(checkpoint :restore "0123456789ab")`)))
  (assert (string/find "has no checkpoint" (refusal writer `(checkpoint :restore "../../x")`)))
  (assert (string/find "takes no label" (refusal writer `(checkpoint "x" :restore "y")`)))
  (assert (string/find "too long" (refusal writer `(checkpoint (string/repeat "x" 600))`)))
  (close-eval-session writer)

  # Restoring is off unless the session allows it; read access lists but cannot take one.
  (def plain (session :write))
  (assert (string/find "restore is off" (refusal plain `(checkpoint :restore ((first (checkpoint :list true)) :id))`)))
  (close-eval-session plain)
  (def reader (session :read))
  (assert (= "3" (value reader `(length (checkpoint :list true))`)))
  (assert (string/find "may not write" (refusal reader `(checkpoint "x")`)))
  (close-eval-session reader)

  # Another root sees none of these; a root holding its store, or no store, is refused.
  (def other (open-eval-session :timeout 5 :limits {:root outside :access :write :checkpoints store}))
  (assert (= "0" (value other `(length (checkpoint :list true))`)))
  (close-eval-session other)
  (def holder (open-eval-session :timeout 5 :limits {:root base :access :write :checkpoints store}))
  (assert (string/find "holds the checkpoint store" (refusal holder `(checkpoint)`)))
  (close-eval-session holder)
  (def unsaved (open-eval-session :timeout 5 :limits {:root root :access :write}))
  (assert (string/find "need a saved session" (refusal unsaved `(checkpoint)`)))
  (close-eval-session unsaved)

  # Declined and nobody to ask: a host whose (startup-only) answer is "no", or none.
  (def script (string base "/restore.janet"))
  # One top-level form: eval-in-session suspends its fiber while the cell runs.
  (spit script (string/format `(do (def s (open-eval-session :timeout 10 :limits {:root %j :access :write :checkpoints %j :restore-checkpoints true}))
(def r (eval-in-session s "(fs-write \"src/a.txt\" \"again\") ((checkpoint :restore ((first (checkpoint :list true)) :id)) :status)"))
(unless (= (r :value) (os/getenv "EXPECT")) (eprint (r :value) (r :error)) (os/exit 1)))` root store))
  (def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
  (each [answer expected] [["no" "declined"] [nil "no_user"]]
    (def env @{"PATH" (os/getenv "PATH") "EXPECT" expected})
    (when answer (put env "OMP_APPROVE_WITHOUT_TTY" answer))
    (assert (= 0 (os/execute [(os/getenv "OMP_BIN") ;modules script] :e env)) expected)

    (assert (= "again" (string (slurp (string root "/src/a.txt")))) (string expected " leaves the files")))

  # A capture has the checkpoint's own limits only (files, bytes, its deadline), not the
  # listing walks' entry cap: 200,001 ignored files (build outputs) are named, not counted.
  (def many (string base "/many"))
  (os/mkdir many)
  (spit (string many "/.gitignore") "*.o\n")
  (spit (string many "/kept.txt") "kept")
  (assert (= 0 (os/execute ["/bin/sh" "-c" `cd "$0" && mkdir out && cd out && seq 1 200001 | sed 's/$/.o/' | xargs touch` many] :p)))
  (def big (open-eval-session :timeout 60 :limits {:root many :access :write :checkpoints store :restore-checkpoints true}))
  (def many-id (value big `((checkpoint "many ignored") :id)`))
  (assert (= "@{:restored 0 :status \"restored\"}" (value big (string/format `(checkpoint :restore %j)` many-id))))
  (close-eval-session big)
  (assert (= 0 (os/execute ["rm" "-rf" many] :p)))

  # The deadline is checked at every entry: a capture stops at it instead of hashing on
  # (here 200 MB) and storing a checkpoint after the cell's time is up.
  (def slow (string base "/slow"))
  (os/mkdir slow)
  (def mb (buffer/new-filled (* 1024 1024) (chr "x")))
  (for i 0 200 (spit (string slow "/f" i) mb))
  (def trees-before (length (os/dir (string store "/trees"))))
  (def hurried (open-eval-session :timeout 0.1 :limits {:root slow :access :write :checkpoints store}))
  (def late (eval-in-session hurried `(checkpoint "late")`))
  (close-eval-session hurried)
  (assert (not (late :ok)) (string/format "%q" late))
  (assert (= trees-before (length (os/dir (string store "/trees")))) "no checkpoint is stored after the deadline")
  (assert (= 0 (os/execute ["rm" "-rf" slow] :p)))
  (print "Checkpoint fixtures passed"))
