# The approval key is read natively at startup and kept in memory; no Janet path reaches
# the file afterwards: host Janet's file/open, os/open, slurp and spit refuse it, and so do
# cells' file capabilities, by device and inode (a symlink or hard link is the same file).
(def key (os/getenv "OMP_APPROVAL_KEY_FILE"))
(assert (= 32 (os/stat key :size)) "the key exists from startup")
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/prime-key-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn refused? [f]
  (try (do (f) false) ([err] (truthy? (string/find "approval key" (string err))))))

# One top-level form: eval-in-session suspends its fiber.
(do
(def token (native/confirm "test approval" "h"))
(assert (and token (native/approved? "h" token)))
(os/mkdir dir)
(defer (remove-tree dir)
  (os/symlink key (string dir "/via-symlink"))
  (os/link key (string dir "/via-link"))
  (each path [key (string dir "/via-symlink") (string dir "/via-link")]
    (assert (refused? |(slurp path)) path)
    (assert (refused? |(file/open path)) path)
    (assert (refused? |(file/open path :rb)) path)
    (assert (refused? |(file/open path :ab)) path)
    (assert (refused? |(spit path "forged")) path)
    (assert (refused? |(os/open path :r)) path)
    (assert (refused? |(os/open path :rw)) path))
  # Everything else is untouched.
  (spit (string dir "/plain") "plain")
  (assert (= "plain" (string (slurp (string dir "/plain")))))
  (spit (string dir "/plain") "+" :ab)
  (with [f (file/open (string dir "/plain"))] (assert (= "plain+" (string (file/read f :all)))))
  (with [s (os/open (string dir "/plain") :r)] (assert (= "plain+" (string (:read s :all)))))

  # Cells: a session whose root holds the key (and links to it) cannot read, search or write it.
  (def key-dir (string/slice key 0 (last (string/find-all "/" key))))
  (def key-name (string/slice key (+ 1 (last (string/find-all "/" key)))))
  (each root [key-dir dir]
    (def session (open-eval-session :timeout 10 :limits {:root root :access :write}))
    (defer (close-eval-session session)
      (each name (if (= root dir) ["via-symlink" "via-link"] [key-name])
        (each code [(string/format `(fs-read %j)` name) (string/format `(fs-write %j "forged")` name)
                    (string/format `(fs-edit %j "a" "b")` name)]
          (def reply (eval-in-session session code))
          # A symlink out of the root is refused as outside it before the key check.
          (assert (and (not (reply :ok)) (or (string/find "approval key" (reply :error))
                                             (and (= name "via-symlink") (string/find "outside" (reply :error)))))
                  (string/format "%s: %q" code reply))))
      (def grep (eval-in-session session `(fs-grep "." :glob "*")`))
      (assert (grep :ok))
      (assert (not (string/find key-name (grep :value))) (grep :value))))
  # Checkpoints: a capture passes over the key (any link to it, even one named .gitignore)
  # as over an unreadable file, so no copy of it lands in the store, where nothing guards it.
  (def store (string dir "-ck"))
  (os/mkdir (string dir "/sub"))
  (os/link key (string dir "/sub/.gitignore"))
  (def session (open-eval-session :timeout 10 :limits {:root dir :access :write :checkpoints store}))
  (defer (do (close-eval-session session) (remove-tree store))
    (def reply (eval-in-session session `((checkpoint "k") :id)`))
    (assert (reply :ok) (string/format "%q" reply))
    (def tree (string (slurp (string store "/trees/" (reply :value)))))
    (assert (string/find "plain" tree) tree)
    (assert (not (or (string/find "via-link" tree) (string/find ".gitignore" tree))) tree)
    (each name (os/dir (string store "/objects"))
      (assert (not= 32 (os/stat (string store "/objects/" name) :size)) "no copy of the key")))
  # A store an older build wrote may hold a copy of the key (captures then copied a link
  # to it). Here a plain copy, which a capture takes like any file, stands for one: once
  # the file is gone, restoring refuses to write the key's content back, before asking.
  (def old-root (string dir "-old"))
  (os/mkdir old-root)
  (spit (string old-root "/plain") "p")
  (assert (= 0 (os/execute ["cp" key (string old-root "/copied")] :p)))
  (def restorer (open-eval-session :timeout 10 :limits {:root old-root :access :write :checkpoints store
                                                        :restore-checkpoints true}))
  (defer (do (close-eval-session restorer) (remove-tree old-root) (remove-tree store))
    (def taken (eval-in-session restorer `((checkpoint "old") :id)`))
    (assert (taken :ok) (string/format "%q" taken))
    (os/rm (string old-root "/copied"))
    (spit (string old-root "/plain") "changed")
    (def refused (eval-in-session restorer (string/format `(checkpoint :restore %j)` (taken :value))))
    (assert (not (refused :ok)) (string/format "%q" refused))
    (assert (string/find "copied" (refused :error)) (refused :error))
    (assert (string/find "guarded" (refused :error)) (refused :error))
    (assert (nil? (os/stat (string old-root "/copied"))) "the key is not written back")
    (assert (= "changed" (string (slurp (string old-root "/plain")))) "nothing is restored"))
  (assert (= "plain+" (string (slurp (string dir "/plain")))))
  (assert (= 32 (os/stat key :size)))
  (assert (native/approved? "h" token) "the key in memory and on disk is unchanged"))
(print "Approval key fixtures passed"))
