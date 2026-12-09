# Files and their contents: cat, head, tail, tac, tee, touch, mkdir, rmdir,
# rm, cp, mv, chmod, basename, dirname, realpath (pa-shell util/files.rs).
# Each implements the options named in its doc and words its output and
# errors as GNU coreutils does; an input is read as it is written, so `cat`
# and `head` work on an endless producer.

(import ../streams :as io)
(import ./invocation :as inv)

(defn quoted
  "A name as coreutils quotes it in a message."
  [name]
  (string "'" (string/replace-all "'" `'\''` name) "'"))

(defn- count-of [v]
  (or (and (peg/match ~(* (some (range "09")) -1) v) (scan-number v))
      (inv/unsupported (string "the count " v))))

(defn- each-line
  "Call (f line terminated?) for each line of `in` until it returns false."
  [in f]
  (var l (io/read-line-raw in))
  (while l
    (set l (when (f ;l) (io/read-line-raw in)))))

(defn- write-line [u line terminated]
  (inv/out u line (if terminated "\n" "")))

(defn cat
  "`cat [-n] [FILE...]`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {"n" :flag :long {"number" "n"}}))
  (var status 0)
  (var n 0)
  (each f (if (empty? files) ["-"] files)
    (when-let [in (inv/open-input u f (fn [why] (inv/err u "cat: " f ": " why "\n") (set status 1)))]
      (if (o "n")
        (each-line in (fn [l t] (inv/out u (string/format "%6d\t" (++ n)) l (if t "\n" "")) true))
        (while (def c (io/read-chunk in)) (inv/out u c)))))
  status)

(defn- head-tail-opts
  "Parse head's or tail's options: [part count headers files]."
  [u tail]
  (def [o files] (inv/parse-opts (u :args) {"n" :arg "c" :arg "q" :flag "v" :flag :num true
                                            :long {"lines" "n" "bytes" "c" "quiet" "q" "silent" "q" "verbose" "v"}}))
  (def spec (or (o "c") (o "n") (when (o :num) (string (o :num))) "10"))
  (def bytes (truthy? (o "c")))
  (def sign (when (index-of (get spec 0) [43 45]) (string/from-bytes (spec 0))))
  (def n (count-of (if sign (string/slice spec 1) spec)))
  (def part
    (if tail
      (case [bytes (= sign "+")] [false true] :lines [false false] :lines-from-end [true true] :bytes [true false] :bytes-from-end)
      (case [bytes (= sign "-")] [false false] :lines [false true] :lines-from-end [true false] :bytes
        [true true] (inv/unsupported "-c with a negative count"))))
  [part n (cond (o "q") false (o "v") true nil) (if (empty? files) ["-"] files)])

(defn- head-or-tail [u tail]
  (def [part n headers files] (head-tail-opts u tail))
  (def name (if tail "tail" "head"))
  (def headers (if (nil? headers) (> (length files) 1) headers))
  (var status 0)
  (var first-file true)
  (each f files
    (when-let [in (inv/open-input u f (fn [why] (inv/err u name ": cannot open " (quoted f) " for reading: " why "\n") (set status 1)))]
      (when headers
        (inv/out u (if first-file "" "\n") "==> " (if (= f "-") "standard input" f) " <==\n"))
      (set first-file false)
      (case part
        :lines (if tail
                 (do (var k 0) (each-line in (fn [l t] (when (>= (++ k) n) (write-line u l t)) true)))
                 (when (pos? n) (var left n) (each-line in (fn [l t] (write-line u l t) (pos? (-- left))))))
        :lines-from-end
        (let [window @[]]
          (each-line in (fn [l t]
                          (array/push window [l t])
                          (when (> (length window) n)
                            (def [ol ot] (first window))
                            (array/remove window 0)
                            (unless tail (write-line u ol ot)))
                          true))
          (when tail (each [l t] window (write-line u l t))))
        :bytes (if tail
                 (let [all (io/read-all in)] (inv/out u (string/slice all (min (length all) (max 0 (dec n))))))
                 (do (var left n)
                   (var c (when (pos? left) (io/read-chunk in)))
                   (while c
                     (inv/out u (string/slice c 0 (min left (length c))))
                     (-= left (length c))
                     (set c (when (pos? left) (io/read-chunk in))))))
        :bytes-from-end
        (let [all (io/read-all in)] (inv/out u (string/slice all (max 0 (- (length all) n))))))))
  status)

(defn head "`head [-n [-]N | -N | -c N] [-q] [-v] [FILE...]`" [u] (head-or-tail u false))
(defn tail "`tail [-n [+]N | -N | -c [+]N] [-q] [-v] [FILE...]`" [u] (head-or-tail u true))

(defn tac
  "`tac [FILE...]`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {}))
  (var status 0)
  (each f (if (empty? files) ["-"] files)
    (when-let [text (inv/read-text u f (fn [why] (inv/err u "tac: failed to open " (quoted f) " for reading: " why "\n") (set status 1)))]
      (def ls (string/split "\n" text))
      (def ended (= (last ls) ""))
      (when ended (array/pop ls))
      # A last line without a newline is joined to the line printed after it, as GNU tac does.
      (eachp [k l] (reverse ls)
        (inv/out u l (if (or ended (pos? k)) "\n" "")))))
  status)

(defn wc
  "`wc [-l] [-w] [-c] [-m] [FILE...]`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {"l" :flag "w" :flag "c" :flag "m" :flag
                                            :long {"lines" "l" "words" "w" "bytes" "c" "chars" "m"}}))
  (def which (let [w (filter o ["l" "w" "m" "c"])] (if (empty? w) ["l" "w" "c"] w)))
  (def named (not (empty? files)))
  (def files (if named files ["-"]))
  # GNU's column width: one count of one input bare; otherwise the digits of
  # the files' total size, at least 7 once an input's size is unknown.
  (def width
    (if (and (= 1 (length which)) (= 1 (length files)))
      1
      (do (var total 0) (var least 1)
        (each f files
          (def st (os/stat (inv/path u f)))
          (if (and (not= f "-") st (= (st :mode) :file)) (+= total (st :size)) (set least 7)))
        (max least (length (string total))))))
  (var status 0)
  (def totals @{"l" 0 "w" 0 "m" 0 "c" 0})
  (defn row [counts name]
    (inv/out u (string/join (map |(string/format (string "%" width "d") (counts $)) which) " ")
             (if name (string " " name) "") "\n"))
  (each f files
    (when-let [in (inv/open-input u f (fn [why] (inv/err u "wc: " f ": " why "\n") (set status 1)))]
      (def counts @{"l" 0 "w" 0 "m" 0 "c" 0})
      (var in-word false)
      (while (def c (io/read-chunk in))
        (+= (counts "c") (length c))
        (each b c
          (when (= b 10) (++ (counts "l")))
          (unless (= 2r10000000 (band b 2r11000000)) (++ (counts "m")))
          (def space (index-of b [32 9 10 11 12 13]))
          (when (and (not space) (not in-word)) (++ (counts "w")))
          (set in-word (not space))))
      (eachp [k v] counts (put totals k (+ (totals k) v)))
      (row counts (when named f))))
  (when (> (length files) 1) (row totals "total"))
  status)

(defn tee
  "`tee [-a] [FILE...]`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {"a" :flag :long {"append" "a"}}))
  (var status 0)
  (def outs (keep (fn [f]
                    (or (file/open (inv/path u f) (if (o "a") :ab :wb))
                        (do (inv/err u "tee: " f ": " (if (os/stat (inv/path u f)) "Permission denied" "No such file or directory") "\n")
                          (set status 1) nil)))
                  files))
  (defer (each f outs (file/close f))
    (while (def c (io/read-chunk (u :in)))
      (each f outs (file/write f c))
      (inv/out u c)))
  status)

(defn touch
  "`touch [-c] FILE...`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {"c" :flag :long {"no-create" "c"}}))
  (if (empty? files)
    (inv/usage u "missing file operand")
    (do (var status 0)
      (each f files
        (def p (inv/path u f))
        (cond
          (os/stat p) (os/touch p)
          (o "c") nil
          (try (do (spit p "") true) ([_] false)) nil
          (do (inv/err u "touch: cannot touch " (quoted f) ": No such file or directory\n") (set status 1))))
      status)))

(defn- parent-of
  "The directory that holds absolute path `p`."
  [p]
  (def p (if (and (> (length p) 1) (string/has-suffix? "/" p)) (string/trimr p "/") p))
  (def k (last (string/find-all "/" p)))
  (if (and k (pos? k)) (string/slice p 0 k) "/"))

(defn mkdir
  "`mkdir [-p] DIRECTORY...`"
  [u]
  (def [o dirs] (inv/parse-opts (u :args) {"p" :flag :long {"parents" "p"}}))
  (if (empty? dirs)
    (inv/usage u "missing operand")
    (do (var status 0)
      (defn fail [d why] (inv/err u "mkdir: cannot create directory " (quoted d) ": " why "\n") (set status 1))
      (each d dirs
        (def p (inv/path u d))
        (if (o "p")
          (do (var acc "")
            (each part (string/split "/" p)
              (unless (= part "")
                (set acc (string acc "/" part))
                (case (os/stat acc :mode)
                  :directory nil
                  nil (os/mkdir acc)
                  (fail d "Not a directory")))))
          (cond
            (os/lstat p) (fail d "File exists")
            (not= :directory (os/stat (parent-of p) :mode)) (fail d "No such file or directory")
            (os/mkdir p))))
      status)))

(defn rmdir
  "`rmdir DIRECTORY...`"
  [u]
  (def [o dirs] (inv/parse-opts (u :args) {}))
  (if (empty? dirs)
    (inv/usage u "missing operand")
    (do (var status 0)
      (each d dirs
        (def p (inv/path u d))
        (def why (case (os/lstat p :mode)
                   nil "No such file or directory"
                   :directory (unless (empty? (os/dir p)) "Directory not empty")
                   "Not a directory"))
        (if why
          (do (inv/err u "rmdir: failed to remove " (quoted d) ": " why "\n") (set status 1))
          (os/rmdir p)))
      status)))

(defn- remove-tree [p]
  (if (= :directory (os/lstat p :mode))
    (do (each n (os/dir p) (remove-tree (string p "/" n))) (os/rmdir p))
    (os/rm p)))

(defn rm
  "`rm [-r] [-R] [-f] FILE...`"
  [u]
  (def [o files] (inv/parse-opts (u :args) {"r" :flag "R" :flag "f" :flag :long {"recursive" "r" "force" "f"}}))
  (def recursive (or (o "r") (o "R")))
  (cond
    (and (empty? files) (o "f")) 0
    (empty? files) (inv/usage u "missing operand")
    (do (var status 0)
      (each f files
        (def p (inv/path u f))
        (def base (last (string/split "/" (string/trimr f "/"))))
        (cond
          (index-of base ["." ".."])
          (do (inv/err u "rm: refusing to remove '.' or '..' directory: skipping " (quoted f) "\n") (set status 1))
          (= (string/trimr f "/") "")
          (do (inv/err u "rm: it is dangerous to operate recursively on " (quoted f) "\n") (set status 1))
          (case (os/lstat p :mode)
            nil (unless (o "f") (inv/err u "rm: cannot remove " (quoted f) ": No such file or directory\n") (set status 1))
            :directory (if recursive (remove-tree p)
                         (do (inv/err u "rm: cannot remove " (quoted f) ": Is a directory\n") (set status 1)))
            (os/rm p))))
      status)))

(defn- copy-tree [from to]
  (case (os/lstat from :mode)
    :directory (do (unless (os/stat to) (os/mkdir to))
                 (os/chmod to (os/stat from :int-permissions))
                 (each n (os/dir from) (copy-tree (string from "/" n) (string to "/" n))))
    :link (do (when (os/lstat to) (os/rm to)) (os/symlink (os/readlink from) to))
    (do (spit to (slurp from)) (os/chmod to (os/stat from :int-permissions)))))

(defn- sources-and-targets
  "cp's and mv's [source full-target shown-target] triples, or a usage message."
  [u name operands]
  (def target (last operands))
  (cond
    (nil? target) [:usage "missing file operand"]
    (= 1 (length operands)) [:usage (string "missing destination file operand after " (quoted target))]
    (let [into (= :directory (os/stat (inv/path u target) :mode))]
      (if (and (> (length operands) 2) (not into))
        [:error (string name ": target " (quoted target)
                        (if (os/stat (inv/path u target)) " is not a directory" ": No such file or directory"))]
        [:ok (seq [s :in (slice operands 0 -2)]
               (def shown (if into (string (string/trimr target "/") "/" (last (string/split "/" (string/trimr s "/")))) target))
               [s (inv/path u shown) shown])]))))

(defn- same-file? [a b]
  (def sa (os/stat a)) (def sb (os/stat b))
  (and sa sb (= (sa :dev) (sb :dev)) (= (sa :inode) (sb :inode))))

(defn- into-itself?
  ```Whether directory `from` would be copied or moved into itself: the
  target `to` is it or lies under it (else the copy would recurse into
  what it just made until the path grew too long).```
  [from to]
  (when (= :directory (os/lstat from :mode))
    (def src (os/realpath from))
    (def dst (if-let [dir (try (os/realpath (parent-of to)) ([_] nil))]
               (string dir "/" (last (string/split "/" (string/trimr to "/"))))
               to))
    (or (= dst src) (string/has-prefix? (string src "/") dst))))

(defn cp
  "`cp [-r] [-R] [-f] SOURCE... DESTINATION`"
  [u]
  (def [o operands] (inv/parse-opts (u :args) {"r" :flag "R" :flag "f" :flag "a" :flag :long {"recursive" "r" "force" "f"}}))
  (def recursive (or (o "r") (o "R") (o "a")))
  (def [kind v] (sources-and-targets u "cp" operands))
  (case kind
    :usage (inv/usage u v)
    :error (do (inv/err u v "\n") 1)
    (do (var status 0)
      (each [s full shown] v
        (def from (inv/path u s))
        (def msg (cond
                   (nil? (os/lstat from)) (string "cp: cannot stat " (quoted s) ": No such file or directory")
                   (and (= :directory (os/stat from :mode)) (not recursive)) (string "cp: -r not specified; omitting directory " (quoted s))
                   (same-file? from full) (string "cp: " (quoted s) " and " (quoted shown) " are the same file")
                   (into-itself? from full) (string "cp: cannot copy a directory, " (quoted s) ", into itself, " (quoted shown))
                   (do (copy-tree from full) nil)))
        (when msg (inv/err u msg "\n") (set status 1)))
      status)))

(defn mv
  "`mv [-f] SOURCE... DESTINATION`"
  [u]
  (def [o operands] (inv/parse-opts (u :args) {"f" :flag :long {"force" "f"}}))
  (def [kind v] (sources-and-targets u "mv" operands))
  (case kind
    :usage (inv/usage u v)
    :error (do (inv/err u v "\n") 1)
    (do (var status 0)
      (each [s full shown] v
        (def from (inv/path u s))
        (def msg (cond
                   (nil? (os/lstat from)) (string "mv: cannot stat " (quoted s) ": No such file or directory")
                   (same-file? from full) (string "mv: " (quoted s) " and " (quoted shown) " are the same file")
                   (into-itself? from full) (string "mv: cannot move " (quoted s) " to a subdirectory of itself, " (quoted shown))
                   (try (do (os/rename from full) nil)
                     ([_] (try (do (copy-tree from full) (remove-tree from) nil)
                            ([e] (string "mv: cannot move " (quoted s) " to " (quoted shown) ": " e)))))))
        (when msg (inv/err u msg "\n") (set status 1)))
      status)))

(defn- split-name
  "A path's [directory last] as dirname and basename cut them."
  [p]
  (def t (string/trimr p "/"))
  (cond
    (= p "") ["." ""]
    (= t "") ["/" "/"]
    (let [cut (last (string/find-all "/" t))]
      (cond
        (nil? cut) ["." t]
        (let [d (string/trimr (string/slice t 0 cut) "/")] [(if (= d "") "/" d) (string/slice t (inc cut))])))))

(defn basename
  "`basename NAME [SUFFIX]`"
  [u]
  (def [o args] (inv/parse-opts (u :args) {}))
  (case (length args)
    0 (inv/usage u "missing operand")
    1 (do (inv/out u ((split-name (args 0)) 1) "\n") 0)
    2 (let [b ((split-name (args 0)) 1) suffix (args 1)]
        (inv/out u (if (and (string/has-suffix? suffix b) (not= b suffix)) (string/slice b 0 (- (length b) (length suffix))) b) "\n")
        0)
    (inv/usage u (string "extra operand " (quoted (args 2))))))

(defn dirname
  "`dirname NAME...`"
  [u]
  (def [o args] (inv/parse-opts (u :args) {}))
  (if (empty? args)
    (inv/usage u "missing operand")
    (do (each a args (inv/out u ((split-name a) 0) "\n")) 0)))

(defn- normalize [p]
  (def parts @[])
  (each seg (string/split "/" p)
    (case seg "" nil "." nil ".." (array/pop parts) (array/push parts seg)))
  (string "/" (string/join parts "/")))

(defn realpath
  "`realpath FILE...`: every component but the last must exist."
  [u]
  (def [o args] (inv/parse-opts (u :args) {}))
  (if (empty? args)
    (inv/usage u "missing operand")
    (do (var status 0)
      (each a args
        (def p (normalize (inv/path u a)))
        (def [dir base] (split-name p))
        (if-let [real-dir (try (os/realpath dir) ([_] nil))]
          (inv/out u (or (try (os/realpath p) ([_] nil)) (normalize (string real-dir "/" base))) "\n")
          (do (inv/err u "realpath: " a ": No such file or directory\n") (set status 1))))
      status)))

(defn- mode-of
  "The new permission bits for `mode` (octal, or [ugoa]*[+-=][rwxX]* clauses
  joined by commas) on a file whose bits are `old`."
  [mode old directory]
  (if (peg/match ~(* (some (range "07")) -1) mode)
    (scan-number mode 8)
    (do
      (var bits old)
      (each clause (string/split "," mode)
        (def m (or (peg/match ~(* (<- (any (set "ugoa"))) (<- (set "+-=")) (<- (any (set "rwxX"))) -1) clause)
                   (inv/unsupported (string "the mode " mode))))
        (def [who op perms] m)
        (def who (if (or (= who "") (string/find "a" who)) "ugo" who))
        (var mask 0)
        (each w who
          (def shift (case w 117 6 103 3 111 0))
          (each p perms
            (def bit (case p 114 4 119 2 120 1
                       88 (if (or directory (not= 0 (band old 8r111))) 1 0)))
            (set mask (bor mask (blshift bit shift)))))
        (def whole (reduce (fn [acc w] (bor acc (blshift 7 (case w 117 6 103 3 111 0)))) 0 who))
        (set bits (case op
                    "+" (bor bits mask)
                    "-" (band bits (bnot mask))
                    "=" (bor (band bits (bnot whole)) mask))))
      bits)))

(defn chmod
  "`chmod [-R] MODE FILE...`"
  [u]
  (def [o args] (inv/parse-opts (u :args) {"R" :flag :long {"recursive" "R"}}))
  (cond
    (empty? args) (inv/usage u "missing operand")
    (= 1 (length args)) (inv/usage u (string "missing operand after " (quoted (args 0))))
    (do
      (def mode (args 0))
      # Every mode is read before a file changes, so an unsupported one hands over cleanly.
      (mode-of mode 0 false)
      (var status 0)
      (defn apply-to [p]
        (def st (os/stat p))
        (os/chmod p (mode-of mode (band (st :int-permissions) 8r777) (= (st :mode) :directory)))
        (when (and (o "R") (= (st :mode) :directory))
          (each n (os/dir p) (apply-to (string p "/" n)))))
      (each f (slice args 1)
        (def p (inv/path u f))
        (if (os/stat p)
          (apply-to p)
          (do (inv/err u "chmod: cannot access " (quoted f) ": No such file or directory\n") (set status 1))))
      status)))
