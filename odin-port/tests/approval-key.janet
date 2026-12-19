# The approval key is read natively at startup and kept in memory; no Janet path reaches
# the file afterwards: host Janet's file/open, os/open, slurp and spit refuse it, and so do
# cells' file capabilities, by device and inode (a symlink or hard link is the same file).
(def key (os/getenv "PRIME_APPROVAL_KEY_FILE"))
(assert (= 32 (os/stat key :size)) "the key exists from startup")
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/prime-key-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn refused? [f]
  (try (do (f) false) ([err] (truthy? (string/find "approval key" (string err))))))

# One top-level form: eval-cell suspends its fiber.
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
  # The boot image's own readers (dofile, the module loaders require and import use,
  # bundle/*) are guarded too: before, (dofile key) opened it with the original file/open.
  (each path [key (string dir "/via-link")]
    (assert (refused? |(dofile path)) path)
    (assert (refused? |((module/loaders :source) path [])) path)
    (assert (refused? |((module/loaders :image) path [])) path))
  (assert (fails? |(bundle/add-file @{} key)) "bundle/* is unavailable")
  # No table reachable from host Janet still names an unguarded opener: the image
  # dictionaries and the root environment held the originals, and dofile's original
  # was bound as dofile-unguarded.
  (each name ['file/open 'os/open 'slurp 'spit 'dofile]
    (def guarded (eval name))
    (assert (= guarded (get load-image-dict name)) (string name " in load-image-dict"))
    (assert (= name (get make-image-dict guarded)) (string name " in make-image-dict"))
    (assert (= guarded (get-in root-env [name :value])) (string name " in root-env")))
  (assert (refused? |((get load-image-dict 'file/open) key :rb)) "load-image-dict file/open")
  (assert (refused? |((get-in root-env ['slurp :value]) key)) "root-env slurp")
  (assert (nil? (get (curenv) 'dofile-unguarded)) "no dofile-unguarded binding")
  (spit (string dir "/mod.janet") "(def answer 42)")
  (assert (= 42 (get-in (dofile (string dir "/mod.janet")) ['answer :value])) "dofile still loads files")
  (assert (= 42 (get-in ((module/loaders :source) (string dir "/mod.janet") []) ['answer :value]))
          "require/import's loader still loads modules")
  (os/rm (string dir "/mod.janet"))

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
          (def reply (eval-cell session code))
          # A symlink out of the root is refused as outside it before the key check.
          (assert (and (not (reply :ok)) (or (string/find "approval key" (reply :error))
                                             (and (= name "via-symlink") (string/find "outside" (reply :error)))))
                  (string/format "%s: %q" code reply))))
      (def grep (eval-cell session `(fs-grep "." :glob "*")`))
      (assert (grep :ok))
      (assert (not (string/find key-name (grep :value))) (grep :value))))
  # A checkpoint of a root holding a link to the key does not capture it.
  (def store (string dir "-ck"))
  (defer (remove-tree store)
    (def session (open-eval-session :timeout 10 :limits {:root dir :access :write :checkpoints store}))
    (defer (close-eval-session session)
      (assert ((eval-cell session `(checkpoint "c")`) :ok)))
    (def objects (os/dir (string store "/objects")))
    (assert (= 1 (length objects)) (string/format "%q" objects))
    (assert (= "plain+" (string (slurp (string store "/objects/" (first objects)))))))
  (assert (= "plain+" (string (slurp (string dir "/plain")))))
  (assert (= 32 (os/stat key :size)))
  (assert (native/approved? "h" token) "the key in memory and on disk is unchanged"))
(print "Approval key fixtures passed"))
