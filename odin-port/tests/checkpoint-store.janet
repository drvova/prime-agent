# Checkpoint store: .gitignore semantics (checked against git when present), what
# restore leaves alone, the store quota with pruning and collection, and recovery from
# what an interrupted create leaves behind.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/prime-ckstore-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(def root (string base "/work"))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn put [rel &opt content]
  (def parts (string/split "/" rel))
  (var dir root)
  (each part (slice parts 0 -2)
    (set dir (string dir "/" part))
    (unless (os/stat dir) (os/mkdir dir)))
  (spit (string root "/" rel) (or content rel)))
(defn file [rel] (string (slurp (string root "/" rel))))
(defn session [store &opt limits]
  (open-eval-session :timeout 20 :limits (merge {:root root :access :write :checkpoints store
                                                 :restore-checkpoints true} (or limits {}))))
(defn value [s code]
  (def reply (eval-cell s code))
  (assert (reply :ok) (string code " => " (reply :error)))
  (reply :value))
(defn refusal [s code]
  (def reply (eval-cell s code))
  (assert (not (reply :ok)) (string code " should fail"))
  (reply :error))
(defn tree-paths [store id]
  (sort (map |(get (string/split " " $ 0 3) 2)
             (filter |(> (length $) 0) (string/split "\0" (slurp (string store "/trees/" id)))))))
(defn tree-digests [store id]
  (map |(string/slice $ 0 64) (filter |(> (length $) 0) (string/split "\0" (slurp (string store "/trees/" id))))))
(defn labels [s] (value s `(map |($ :label) (checkpoint :list true))`))
(defn take [s label] (value s (string/format `((checkpoint %j) :id)` label)))

(defer (remove-tree base)
  (os/mkdir base)
  (os/mkdir root)

  # Ignore semantics: negation, directory-only, anchoring, **, classes, escapes, nested
  # files overriding outer ones, .git/info/exclude below every .gitignore, CRLF lines.
  (put ".gitignore" (string "# comment\n*.log\n!keep.log\nbuild/\n!build/x\n/top.txt\n"
                            "docs/**/*.tmp\n**/cache\n[abc].dat\n[!x]y.bin\nfile\\#hash\n"
                            "trailing   \n\\!bang\nsub/anchored.txt\n*.o\ndata/*\n!data/keep/\n"
                            "a/**/z\n[[:digit:]]*.num\nspaced\\ \n!keep.ex\n[a-c]?.range\n"
                            "q/*/r\ndironly/\n"))
  (put ".git/info/exclude" "*.ex\n!override.log\n")
  (put "nested/.gitignore" "!*.log\nlocal/\n/anchored-here\n*.c\n")
  (put "nested/deep/.gitignore" "!special.c\r\nwin.txt\r\n")
  (put "w/.gitignore" "lit\\*star\nx**y\ntail/**\n[]]br\n[a-]dash\n*/one\nmid/**/end\n")
  (each rel ["keep.log" "app.log" "override.log" "keep.ex" "other.ex" "build/out.o" "build/x"
             "top.txt" "sub/top.txt" "docs/a.tmp" "docs/x/y/b.tmp" "docs/c.md" "cache/f"
             "src/cache/f" "src/cache.txt" "a.dat" "b.dat" "d.dat" "ay.bin" "xy.bin" "file#hash"
             "trailing" "!bang" "sub/anchored.txt" "other/sub/anchored.txt" "x.o" "nested/y.o"
             "data/a" "data/keep/b" "a/z" "a/b/c/z" "a/zz" "1x.num" "x1.num" "spaced " "spaced"
             "nested/n.log" "nested/local/f" "nested/anchored-here" "nested/deep/anchored-here"
             "nested/m.c" "nested/deep/special.c" "nested/deep/other.c" "nested/deep/win.txt"
             "b1.range" "d1.range" "q/x/r" "q/x/y/r" "f/dironly" "g/dironly/h" "w/lit*star"
             "w/litXstar" "w/x-any-y" "w/tail/a/b" "w/]br" "w/-dash" "w/bdash" "w/s/one"
             "w/s/t/one" "w/mid/end" "w/mid/a/b/end" "w/mid/x"]
    (put rel))
  (def store (string base "/store"))
  (def s (session store))
  (def first-id (take s "ignores"))
  (def captured (tree-paths store first-id))
  (def expected
    (sort @[".gitignore" "nested/.gitignore" "nested/deep/.gitignore" "keep.log" "keep.ex"
            "sub/top.txt" "docs/c.md" "src/cache.txt" "d.dat" "xy.bin"
            "other/sub/anchored.txt" "data/keep/b" "a/zz" "x1.num" "spaced" "nested/n.log"
            "nested/deep/anchored-here" "nested/deep/special.c" "d1.range" "q/x/y/r" "f/dironly"
            "w/.gitignore" "w/litXstar" "w/bdash" "w/s/t/one" "w/mid/x"]))
  (assert (deep= expected captured) (string/format "captured %j" captured))
  (if (= 0 (os/execute ["sh" "-c" "command -v git >/dev/null"] :p))
    (do
      (def empty (string base "/home"))
      (os/mkdir empty)
      (def out (string base "/git-files"))
      (os/execute ["git" "init" "-q" (string base "/probe")] :px)
      # git's own view of the same tree, with no user or system configuration.
      (os/execute ["sh" "-c" `cp -R "$1/." "$2" && mkdir -p "$2/.git/info" && cp "$1/.git/info/exclude" "$2/.git/info/exclude" && cd "$2" && git ls-files -z --others --exclude-standard > "$3"`
                   "sh" root (string base "/probe") out]
                  :pex {"PATH" (os/getenv "PATH") "HOME" empty "XDG_CONFIG_HOME" empty
                        "GIT_CONFIG_NOSYSTEM" "1" "GIT_CONFIG_GLOBAL" "/dev/null"})
      (def from-git (sort (filter |(> (length $) 0) (string/split "\0" (slurp out)))))
      (assert (deep= from-git captured) (string/format "git %j\nours %j" from-git captured)))
    (print "git not found: ignore semantics checked against the fixture only"))

  # Restore neither rewrites nor removes ignored files, even ones the snapshot held
  # before a rule ignored them.
  (put "later.txt" "old")
  (def before (take s "before"))
  (put "build/out.o" "changed")
  (put "new.log" "made after")
  (put "later.txt" "new")
  (put ".gitignore" (string (file ".gitignore") "later.txt\n"))
  (put "docs/c.md" "edited")
  (assert (= "@{:restored 2 :status \"restored\"}" (value s (string/format `(checkpoint :restore %j)` before))))
  (assert (= "changed" (file "build/out.o")))
  (assert (= "made after" (file "new.log")))
  (assert (= "new" (file "later.txt")) "a path ignored now is left alone")
  (assert (= "docs/c.md" (file "docs/c.md")))
  (assert (nil? (string/find "later.txt" (file ".gitignore"))))
  (close-eval-session s)

  # Count quota: the oldest go, and with them every tree and object no one names.
  (def counted (string base "/counted"))
  (def c (session counted {:checkpoint-count 3}))
  (def ids (seq [i :range [0 5]]
             (put "big.txt" (string/repeat (string i) 1000))
             (take c (string "n" i))))
  (assert (= `@["n2" "n3" "n4"]` (labels c)))
  (assert (deep= (sort (array ;(slice ids 2))) (sort (os/dir (string counted "/trees")))))
  (def named (distinct (mapcat |(tree-digests counted $) (slice ids 2))))
  (assert (deep= (sort named) (sort (os/dir (string counted "/objects")))) "only named objects remain")
  (assert (string/find "has no checkpoint" (refusal c (string/format `(checkpoint :restore %j)` (ids 0)))))
  (value c (string/format `(checkpoint :restore %j)` (ids 2)))
  (assert (= (string/repeat "2" 1000) (file "big.txt")))
  (close-eval-session c)

  # Byte quota: objects plus trees; the newest is kept even when it alone is over.
  (def sized (string base "/sized"))
  (def b (session sized {:checkpoint-bytes 2000000}))
  (each i (range 3)
    (put "big.txt" (string/repeat (string i) 900000))
    (take b (string "b" i)))
  (assert (= `@["b1" "b2"]` (labels b)))
  (close-eval-session b)
  (def tiny (session sized {:checkpoint-bytes 10}))
  (take tiny "alone")
  (assert (= `@["alone"]` (labels tiny)))
  (close-eval-session tiny)

  # An interrupted create leaves only unreferenced files and perhaps a torn log line,
  # or a short object; the next create collects them and stores the object again.
  (def crashed (string base "/crashed"))
  (def k (session crashed))
  (put "big.txt" "kept content")
  (def kept (take k "kept"))
  (def stray (string/repeat "a" 64))
  (spit (string crashed "/objects/" stray) "orphan")
  (spit (string crashed "/objects/" stray ".tmp") "half")
  (spit (string crashed "/trees/aaaaaaaaaaaa") (string stray " 644 x\0"))
  (spit (string crashed "/.prime-write-123") "half a log")
  (spit (string crashed "/checkpoints.jsonl") "{\"id\":\"bbbbbb" :a)
  (each name (os/dir (string crashed "/objects"))
    (def path (string crashed "/objects/" name))
    (when (= "kept content" (slurp path)) (spit path "kept")))
  (take k "after")
  (assert (= `@["kept" "after"]` (labels k)))
  (assert (nil? (os/stat (string crashed "/objects/" stray))))
  (assert (nil? (os/stat (string crashed "/objects/" stray ".tmp"))))
  (assert (nil? (os/stat (string crashed "/trees/aaaaaaaaaaaa"))))
  (assert (nil? (os/stat (string crashed "/.prime-write-123"))))
  (assert (not (string/find "bbbbbb" (slurp (string crashed "/checkpoints.jsonl")))))
  (put "big.txt" "other")
  (value k (string/format `(checkpoint :restore %j)` kept))
  (assert (= "kept content" (file "big.txt")) "a short object is stored again")
  (close-eval-session k)
  (print "Checkpoint store fixtures passed"))
