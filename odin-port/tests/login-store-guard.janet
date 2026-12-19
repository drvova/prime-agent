# The MCP login store ($PRIME_DATA/mcp-oauth.json, oauth.odin) is protected natively from
# startup: no Janet path reaches it afterwards. Host Janet's file/open, os/open, slurp, spit,
# dofile and module loaders refuse it, and so do cells' file capabilities and checkpoint
# capture, by device and inode (a symlink or hard link is the same file). The checks run in
# a child host whose PRIME_DATA holds a store.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-guard-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn refused? [f]
  (try (do (f) false) ([err] (truthy? (string/find "MCP login store" (string err))))))
(def stored `{"mcp:x":{"type":"oauth","access":"secret-access"}}`)

(defn- child []
(def data (os/getenv "PRIME_DATA"))
(def key (string data "/mcp-oauth.json"))
(def dir (string data "/links"))
(os/mkdir dir)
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
# bundle/*) are guarded too.
(each path [key (string dir "/via-link")]
  (assert (refused? |(dofile path)) path)
  (assert (refused? |((module/loaders :source) path [])) path)
  (assert (refused? |((module/loaders :image) path [])) path))
(assert (fails? |(bundle/add-file @{} key)) "bundle/* is unavailable")
# No table reachable from host Janet still names an unguarded opener: the image
# dictionaries and the root environment held the originals.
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

# Cells: a session whose root holds the store (and links to it) cannot read, search or write it.
(each root [data dir]
  (def session (open-eval-session :timeout 10 :limits {:root root :access :write}))
  (defer (close-eval-session session)
    (each name (if (= root dir) ["via-symlink" "via-link"] ["mcp-oauth.json"])
      (each code [(string/format `(fs-read %j)` name) (string/format `(fs-write %j "forged")` name)
                  (string/format `(fs-edit %j "a" "b")` name)]
        (def reply (eval-cell session code))
        # A symlink out of the root is refused as outside it before the store check.
        (assert (and (not (reply :ok)) (or (string/find "MCP login store" (reply :error))
                                           (and (= name "via-symlink") (string/find "outside" (reply :error)))))
                (string/format "%s: %q" code reply))))
    (def grep (eval-cell session `(fs-grep "secret-access" :glob "*")`))
    (assert (grep :ok))
    (assert (not (string/find "secret-access" (grep :value))) (grep :value))))
# A checkpoint of a root holding a link to the store does not capture it.
(def store (string data "/checkpoints"))
(def session (open-eval-session :timeout 10 :limits {:root dir :access :write :checkpoints store}))
(defer (close-eval-session session)
  (assert ((eval-cell session `(checkpoint "c")`) :ok)))
(def objects (os/dir (string store "/objects")))
(assert (= 1 (length objects)) (string/format "%q" objects))
(assert (= "plain+" (string (slurp (string store "/objects/" (first objects))))))
(print "MCP login store guard checks passed"))

(defn- parent []
  (os/mkdir base)
  (defer (remove-tree base)
    (def data (string base "/data"))
    (os/mkdir data)
    (spit (string data "/mcp-oauth.json") stored)
    (os/chmod (string data "/mcp-oauth.json") 8r600)
    (def out (string base "/child.out"))
    (def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
    (def status (with [f (file/open out :w)]
                  (os/execute [(os/getenv "PRIME_ODIN") ;modules "tests/support.janet" "tests/login-store-guard.janet"] :pe
                              (merge (os/environ) {"LOGIN_STORE_GUARD_CHILD" "1" "PRIME_DATA" data :out f :err f}))))
    (assert (= 0 status) (slurp out))
    (assert (string/find "MCP login store guard checks passed" (slurp out)) (slurp out))
    (assert (= stored (string (slurp (string data "/mcp-oauth.json")))) "the store is unchanged"))
  (print "MCP login store guard fixtures passed"))

(if (os/getenv "LOGIN_STORE_GUARD_CHILD") (child) (parent))
