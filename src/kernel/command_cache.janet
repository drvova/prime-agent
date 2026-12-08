# The read-only command cache: an idempotent read-only command (`git
# status`/`log`/`diff`, `ls`, `rg`/`grep`, `cat`) whose inputs have not changed
# answers from its last result at once, marked :cached, instead of running
# again.
#
# Ported from pa-core's `bash_cache.rs`. Only a strict allowlist is cached:
# one simple command (no pipe, redirect, chain, substitution, expansion or
# glob) from the programs above, with no option that writes or runs another
# program. A result is kept under the exact command (a session's working
# directory never changes) and is valid while the files it read are
# unchanged: each entry holds a fingerprint (size, modification and change
# times, inode) of what the command depends on (the named files for `cat`;
# the listed directories for `ls`; the searched tree for `rg`/`grep`; the
# work tree with `.git/HEAD`, `index` and `packed-refs` for `git`), taken
# before the command ran and again when it ended. A write the kernel makes
# itself (`fs-write`, `fs-edit`) forgets every entry, and any other write
# misses through the fingerprint. A tree too large to fingerprint cheaply is
# never cached. The times are the file system's seconds: a rewrite to the same
# size within the same second through another program is not seen.

(def git-reads "The `git` subcommands that only read." ["status" "log" "diff"])
(def programs "The programs whose listed uses only read." ["git" "ls" "cat" "rg" "grep"])
(def writing-options "Options that write a file or run another program." ["--output" "--ext-diff" "--pre" "--exec"])
(def shell-syntax "Shell syntax that makes a command more than one read." "|;&<>$`()*?[]{}~\\\n!")
(def max-fingerprint-entries "Files a fingerprint may stat before the command counts as uncacheable." 5000)
(def max-entries "Results kept per session." 64)
(def max-output-bytes "The longest output kept per result." (* 256 1024))
(def skipped-dirs "Directories a tree fingerprint never walks into." [".git" "node_modules" "target" "__pycache__" ".venv"])

(defn- words-of
  "The shell words of `command` (only quotes remain once the syntax above is refused), or nil for an open quote."
  [command]
  (def words @[])
  (var word nil)
  (var quote nil)
  (each c command
    (cond
      (= quote c) (set quote nil)
      (and (nil? quote) (or (= c (chr "'")) (= c (chr `"`)))) (do (set quote c) (unless word (set word @"")))
      (and (nil? quote) (index-of c (string/bytes " \t\r\n\f\v"))) (when word (array/push words (string word)) (set word nil))
      (do (unless word (set word @"")) (buffer/push-byte word c))))
  (unless quote
    (when word (array/push words (string word)))
    words))

(defn plan
  ```The dependencies of an allowlisted read-only `command`:
  {:files [...] :dirs [...] :trees [...] :git bool}, or nil when it is not cacheable.```
  [command]
  (unless (some |(string/find (string/from-bytes $) command) shell-syntax)
    (when-let [words (words-of command)
               program (first words)]
      (def args (slice words 1))
      (when (and (index-of program programs)
                 (not (some (fn [a] (some |(string/has-prefix? $ a) writing-options)) args)))
        (def operands (filter |(not (string/has-prefix? "-" $)) args))
        (def here ["."])
        (case program
          "git" (when (index-of (first args) git-reads) {:files [] :dirs [] :trees here :git true})
          "cat" (unless (empty? operands) {:files operands :dirs [] :trees [] :git false})
          "ls" (let [recursive (some |(and (string/has-prefix? "-" $) (not (string/has-prefix? "--" $)) (string/find "R" $)) args)
                     targets (if (empty? operands) here operands)]
                 (if recursive
                   {:files [] :dirs [] :trees targets :git false}
                   {:files [] :dirs targets :trees [] :git false}))
          # rg/grep: the first operand is the pattern (unless -e/-f gave it); the rest are paths.
          (let [given (some |(or (= $ "-f") (some (fn [o] (string/has-prefix? o $)) ["-e" "--regexp" "--file"])) args)
                paths (if given operands (slice operands (min 1 (length operands))))]
            # grep without a path reads stdin.
            (unless (and (= program "grep") (empty? paths))
              {:files [] :dirs [] :trees (if (empty? paths) here paths) :git false})))))))

(defn- under
  "`path` resolved against `cwd`: an absolute path stays as it is."
  [cwd path]
  (if (string/has-prefix? "/" path) path (string cwd "/" path)))

(defn- stamp [path]
  (def st (os/stat path))
  [path (when st [(st :size) (st :modified) (st :changed) (st :inode)])])

(defn- listing
  "A directory's entries by name, files apart from directories; one that cannot be read has none."
  [dir]
  (def files @[])
  (def subdirs @[])
  (each name (sort (or (try (os/dir dir) ([_] nil)) @[]))
    (def path (string dir "/" name))
    (if (= :directory (get (os/stat path) :mode)) (array/push subdirs path) (array/push files path)))
  [files subdirs])

(defn fingerprint
  "The stamps of everything `plan` reads under `cwd`, or nil when there are too many to take cheaply."
  [cwd plan]
  (def stamps @[])
  (var budget max-fingerprint-entries)
  (each f (plan :files) (array/push stamps (stamp (under cwd f))))
  (each d (plan :dirs)
    (def dir (under cwd d))
    (def [files subdirs] (listing dir))
    (-= budget (+ (length files) (length subdirs)))
    (array/push stamps (stamp dir))
    (each p [;files ;subdirs] (array/push stamps (stamp p))))
  (when (plan :git)
    (each n ["HEAD" "index" "packed-refs"] (array/push stamps (stamp (string cwd "/.git/" n)))))
  (each t (plan :trees)
    (def root (under cwd t))
    (array/push stamps (stamp root))
    (def pending @[root])
    (while (and (not (empty? pending)) (>= budget 0))
      (def dir (array/pop pending))
      (when (= :directory (get (os/stat dir) :mode))
        (def [files subdirs] (listing dir))
        (-= budget (inc (length files)))
        (array/push stamps (stamp dir))
        (each p files (array/push stamps (stamp p)))
        # A linked directory is stamped by its parent's listing, not walked.
        (each sub (reverse subdirs)
          (unless (or (= :link (get (os/lstat sub) :mode))
                      (index-of (last (string/split "/" sub)) skipped-dirs))
            (array/push pending sub))))))
  (when (>= budget 0) stamps))

(defn make-cache
  "A session's cache: its entries (least recently used first) and the epoch every kernel write raises."
  []
  @{:epoch 0 :entries @[]})

(defn invalidate
  "Forget every entry: the kernel wrote a file."
  [cache]
  (update cache :epoch inc)
  (array/clear (cache :entries)))

(defn lookup
  "The result kept for `command` while `stamps` still hold, or nil."
  [cache command stamps]
  (def entries (cache :entries))
  (when-let [at (find-index (fn [[c s]] (and (= c command) (deep= s stamps))) entries)]
    (def entry (entries at))
    (array/remove entries at)
    (array/push entries entry)
    (entry 2)))

(defn remember
  ```Keep `result` for `command` under the stamps taken before it ran. A write
  since then (a newer epoch than `epoch`) or an output too long to keep
  leaves the cache as it was.```
  [cache command stamps epoch result]
  (when (and (= epoch (cache :epoch))
             (<= (+ (length (get result :stdout "")) (length (get result :stderr ""))) max-output-bytes))
    (def entries (cache :entries))
    (def kept (filter (fn [[c]] (not= c command)) entries))
    (array/clear entries)
    (array/concat entries kept)
    (array/push entries [command stamps result])
    (while (> (length entries) max-entries) (array/remove entries 0))))
