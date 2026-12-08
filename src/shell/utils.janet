# The built-in shell's utilities, run inside the daemon: cat, head, tail, wc,
# sort, uniq, grep, sed, ls, find, cut, tr, tee, seq, basename, dirname,
# mkdir, rm, touch. Each is (fn [u args] status) over the command's streams
# u = {:in :out :err :cwd}. A utility asked for an option it does not
# implement raises `fallback`, and the command runs the program of the same
# name instead, so a script never gets a wrong answer for an option the
# built-in lacks.

(import ./streams :as io)
(import ./regex :as re)
(import ./expand :as ex)

(def fallback "Raised by a utility that leaves its command to the program." :shell/fallback)

(defn path-in
  "`p` resolved against the working directory `cwd`."
  [cwd p]
  (if (string/has-prefix? "/" p) p (string cwd "/" p)))

(defn- parse-opts
  ```Split `args` by `spec`: a table from option letter to :flag or :arg,
  with :long mapping long names to letters. Returns [opts operands]; a
  numeric -N is put under :num when spec has :num. Unknown options fall
  back to the program.```
  [args spec]
  (def opts @{})
  (def operands @[])
  (var i 0)
  (var only-operands false)
  (while (< i (length args))
    (def a (args i))
    (cond
      (or only-operands (= a "-") (not (string/has-prefix? "-" a))) (array/push operands a)
      (= a "--") (set only-operands true)
      (string/has-prefix? "--" a)
      (let [[name val] (let [eq (string/find "=" a)] (if eq [(string/slice a 2 eq) (string/slice a (inc eq))] [(string/slice a 2) nil]))
            letter (get-in spec [:long name])]
        (unless letter (error fallback))
        (if (= (spec letter) :arg)
          (put opts letter (or val (do (++ i) (or (get args i) (error fallback)))))
          (put opts letter true)))
      (and (spec :num) (peg/match ~(* "-" (some (range "09")) -1) a)) (put opts :num (scan-number (string/slice a 1)))
      (do
        (var j 1)
        (while (< j (length a))
          (def letter (string/from-bytes (a j)))
          (case (spec letter)
            :flag (put opts letter true)
            :arg (do (put opts letter (if (< (inc j) (length a)) (string/slice a (inc j)) (do (++ i) (or (get args i) (error fallback)))))
                   (set j (length a)))
            (error fallback))
          (++ j))))
    (++ i))
  [opts operands])

(defn- read-file
  "The text of `path` (\"-\" is stdin), or nil after reporting it missing."
  [u who path]
  (if (= path "-")
    (io/read-all (u :in))
    (let [p (path-in (u :cwd) path)]
      (case (os/stat p :mode)
        nil (do (io/write (u :err) who ": " path ": No such file or directory\n") nil)
        :directory (do (io/write (u :err) who ": " path ": Is a directory\n") nil)
        (slurp p)))))

(defn- inputs
  "Each operand's text (stdin when none) as [name text], and whether all read."
  [u who files]
  (var ok true)
  (def out @[])
  (each f (if (empty? files) ["-"] files)
    (if-let [t (read-file u who f)] (array/push out [f t]) (set ok false)))
  [out ok])

(defn- split-lines
  "Lines of text; a final newline ends the last line rather than starting one."
  [text]
  (def ls (string/split "\n" text))
  (when (and (not (empty? ls)) (= (last ls) "")) (array/pop ls))
  ls)

(defn- emit-lines [u ls] (each l ls (io/write (u :out) l "\n")))

(defn- cat [u args]
  (def [o files] (parse-opts args {"n" :flag "u" :flag}))
  (def [ins ok] (inputs u "cat" files))
  (var n 0)
  (each [_ t] ins
    (if (o "n")
      (each l (split-lines t) (io/write (u :out) (string/format "%6d\t%s\n" (++ n) l)))
      (io/write (u :out) t)))
  (if ok 0 1))

(defn- count-arg [s who]
  (or (and s (scan-number s)) (error fallback)))

(defn- head [u args]
  (def [o files] (parse-opts args {"n" :arg "c" :arg :num true :long {"lines" "n" "bytes" "c"}}))
  (def [ins ok] (inputs u "head" files))
  (eachp [i [name t]] ins
    (when (> (length ins) 1) (io/write (u :out) (if (pos? i) "\n" "") "==> " name " <==\n"))
    (cond
      (o "c") (let [c (count-arg (o "c") "head")] (io/write (u :out) (if (neg? c) (string/slice t 0 (max 0 (+ (length t) c))) (string/slice t 0 (min c (length t))))))
      (let [n (or (o :num) (if (o "n") (count-arg (o "n") "head") 10))
            ls (split-lines t)
            keep (if (neg? n) (slice ls 0 (max 0 (+ (length ls) n))) (slice ls 0 (min n (length ls))))]
        (emit-lines u keep))))
  (if ok 0 1))

(defn- tail [u args]
  (def [o files] (parse-opts args {"n" :arg "c" :arg :num true :long {"lines" "n" "bytes" "c"}}))
  (def [ins ok] (inputs u "tail" files))
  (eachp [i [name t]] ins
    (when (> (length ins) 1) (io/write (u :out) (if (pos? i) "\n" "") "==> " name " <==\n"))
    (def spec (or (o "n") (o "c") (when (o :num) (string (o :num))) "10"))
    (def from (string/has-prefix? "+" spec))
    (def n (count-arg (if from (string/slice spec 1) (string/triml spec "-")) "tail"))
    (if (o "c")
      (io/write (u :out) (if from (string/slice t (min (length t) (max 0 (dec n)))) (string/slice t (max 0 (- (length t) n)))))
      (let [ls (split-lines t)]
        (emit-lines u (if from (slice ls (min (length ls) (max 0 (dec n)))) (slice ls (max 0 (- (length ls) n))))))))
  (if ok 0 1))

(defn- wc [u args]
  (def [o files] (parse-opts args {"l" :flag "w" :flag "c" :flag "m" :flag
                                   :long {"lines" "l" "words" "w" "bytes" "c" "chars" "m"}}))
  (def which (if (some o ["l" "w" "c" "m"]) (filter o ["l" "w" "m" "c"]) ["l" "w" "c"]))
  (def [ins ok] (inputs u "wc" files))
  (def rows (seq [[name t] :in ins]
              [(map |(case $
                       "l" (length (string/find-all "\n" t))
                       "w" (length (peg/match ~(any (+ (some (set " \t\n\r\v\f")) (/ (some (if-not (set " \t\n\r\v\f") 1)) 1))) t))
                       "c" (length t)
                       "m" (length (peg/match ~(any (+ (/ (+ (range "\x00\x7f") (* (range "\xc0\xff") (any (range "\x80\xbf")))) 1) 1)) t)))
                    which)
               (if (empty? files) nil name)]))
  (def all-rows (if (> (length rows) 1)
                  [;rows [(map (fn [k] (sum (map |(get-in $ [0 k]) rows))) (range (length which))) "total"]]
                  rows))
  (def width (cond
               (and (empty? files) (= 1 (length which))) 0
               (empty? files) 7
               (length (string (sum (map |(length ($ 1)) ins))))))
  (each [counts name] all-rows
    (io/write (u :out) (string/join (map |(string/format (string "%" width "d") $) counts) " ")
              (if name (string " " name) "") "\n"))
  (if ok 0 1))

(defn- sort-cmd [u args]
  (def [o files] (parse-opts args {"r" :flag "n" :flag "u" :flag "f" :flag "k" :arg "t" :arg "s" :flag "V" :flag "h" :flag
                                   :long {"reverse" "r" "numeric-sort" "n" "unique" "u" "ignore-case" "f"}}))
  (when (or (o "V") (o "h")) (error fallback))
  (def [ins ok] (inputs u "sort" files))
  (def ls (array/concat @[] ;(map |(split-lines ($ 1)) ins)))
  (def key-field
    (when-let [k (o "k")]
      (def m (or (peg/match ~(* (number :d+) (? (* "," (number :d+))) (? (<- (set "nr"))) -1) k) (error fallback)))
      m))
  (def sep (o "t"))
  (defn key-of [l]
    (def k (if key-field
             (let [fields (if sep (string/split sep l) (peg/match ~(any (* (any (set " \t")) (<- (some (if-not (set " \t") 1))))) l))
                   from (dec (key-field 0))
                   to (if (number? (get key-field 1)) (get key-field 1) (if sep (length fields) (length fields)))]
               (string/join (slice fields (min from (length fields)) (min (length fields) (max from to))) (or sep " ")))
             l))
    (if (o "f") (string/ascii-upper k) k))
  (def numeric (or (o "n") (and key-field (index-of "n" key-field))))
  (defn num-of [s] (or (scan-number ((peg/match ~(* (any (set " \t")) (<- (? (* (? "-") (any (range "09")) (? (* "." (any (range "09")))))))) s) 0)) 0))
  (def keyed (map |[(key-of $) $] ls))
  (defn before [[ka la] [kb lb]]
    (def c (if numeric (compare (num-of ka) (num-of kb)) (compare ka kb)))
    (if (= c 0) (if (or (o "s") (o "u")) false (< la lb)) (< c 0)))
  (var sorted (map |($ 1) (sort keyed before)))
  (when (or (o "r") (and key-field (index-of "r" key-field))) (set sorted (reverse sorted)))
  (when (o "u")
    (def seen @{})
    (set sorted (filter |(let [k (key-of $) k (if numeric (num-of k) k)] (unless (seen k) (put seen k true))) sorted)))
  (emit-lines u sorted)
  (if ok 0 2))

(defn- uniq [u args]
  (def [o files] (parse-opts args {"c" :flag "d" :flag "u" :flag "i" :flag :long {"count" "c"}}))
  (def [ins ok] (inputs u "uniq" (slice files 0 (min 1 (length files)))))
  (def ls (split-lines (get-in ins [0 1] "")))
  (def groups @[])
  (each l ls
    (if (and (not (empty? groups))
             (if (o "i") (= (string/ascii-lower (get-in groups [(dec (length groups)) 0])) (string/ascii-lower l)) (= (get-in groups [(dec (length groups)) 0]) l)))
      (update-in groups [(dec (length groups)) 1] inc)
      (array/push groups @[l 1])))
  (each [l n] groups
    (when (and (or (not (o "d")) (> n 1)) (or (not (o "u")) (= n 1)))
      (io/write (u :out) (if (o "c") (string/format "%7d " n) "") l "\n")))
  (if ok 0 1))

(defn- walk-files
  "Every file under `path` (itself when a file), depth first, sorted."
  [path]
  (def out @[])
  (defn walk [p]
    (case (os/stat p :mode)
      :directory (each n (sort (os/dir p)) (walk (string p "/" n)))
      :file (array/push out p)))
  (walk path)
  out)

(defn- grep [u args]
  (def [o files] (parse-opts args {"i" :flag "v" :flag "n" :flag "c" :flag "l" :flag "L" :flag "E" :flag "F" :flag "G" :flag
                                   "w" :flag "x" :flag "o" :flag "q" :flag "r" :flag "R" :flag "h" :flag "H" :flag "s" :flag
                                   "e" :arg "a" :flag "I" :flag
                                   :long {"ignore-case" "i" "invert-match" "v" "line-number" "n" "count" "c"
                                          "files-with-matches" "l" "extended-regexp" "E" "fixed-strings" "F"
                                          "word-regexp" "w" "line-regexp" "x" "only-matching" "o" "quiet" "q"
                                          "recursive" "r" "no-filename" "h" "with-filename" "H" "regexp" "e"}}))
  (def pats (if (o "e") [(o "e")] (if (empty? files) (error fallback) [(first files)])))
  (def files (if (o "e") files (slice files 1)))
  (def recursive (or (o "r") (o "R")))
  (def pat (pats 0))
  (def src (if (o "F")
             (string/join (map |(if (index-of $ (string/bytes "\\^$.[]*+?(){}|/")) (string "\\" (string/from-bytes $)) (string/from-bytes $)) pat))
             pat))
  (def src (cond (o "x") (string (if (o "E") "^(" "^\\(") src (if (o "E") ")$" "\\)$"))
                 (o "w") (string "\\<" (if (o "E") "(" "\\(") src (if (o "E") ")" "\\)") "\\>")
                 src))
  (def rx (try (re/compile src :extended (or (o "E") (o "F")) :icase (o "i"))
            ([e] (io/write (u :err) "grep: " e "\n") (break 2))))
  (def targets (if (and recursive (empty? files)) ["."] files))
  (var ok true)
  (def items @[])
  (each f (if (empty? targets) ["-"] targets)
    (if (and recursive (= :directory (os/stat (path-in (u :cwd) f) :mode)))
      (each p (walk-files (path-in (u :cwd) f))
        (array/push items [(string f (string/slice p (length (path-in (u :cwd) f)))) (slurp p)]))
      (if (and (not recursive) (= :directory (os/stat (path-in (u :cwd) f) :mode)))
        (do (unless (o "s") (io/write (u :err) "grep: " f ": Is a directory\n")))
        (if-let [t (if (o "s") (let [p (path-in (u :cwd) f)] (if (= f "-") (io/read-all (u :in)) (when (os/stat p) (slurp p)))) (read-file u "grep" f))]
          (array/push items [(if (= f "-") "(standard input)" f) t])
          (set ok false)))))
  (def names (and (not (o "h")) (or (o "H") recursive (> (length items) 1))))
  (var any-match false)
  (each [name t] items
    (unless (and recursive (string/find "\0" t))
      (var count 0)
      (eachp [i l] (split-lines t)
        (def m (re/find rx l))
        (when (if (o "v") (not m) m)
          (++ count)
          (set any-match true)
          (unless (or (o "q") (o "l") (o "L") (o "c"))
            (def prefix (string (if names (string name ":") "") (if (o "n") (string (inc i) ":") "")))
            (if (and (o "o") (not (o "v")))
              (do (var at 0)
                (while (def mm (re/find rx l at))
                  (if (= (mm :end) (mm :start))
                    (set at (inc (mm :end)))
                    (do (io/write (u :out) prefix (string/slice l (mm :start) (mm :end)) "\n") (set at (mm :end))))
                  (when (> at (length l)) (break))))
              (io/write (u :out) prefix l "\n")))))
      (cond
        (o "q") nil
        (o "l") (when (pos? count) (io/write (u :out) name "\n"))
        (o "L") (when (zero? count) (io/write (u :out) name "\n"))
        (o "c") (io/write (u :out) (if names (string name ":") "") count "\n"))))
  (cond (and (not ok) (not (o "q"))) 2 any-match 0 1))

(defn- sed-parse
  "A sed script's commands: {:addr1 :addr2 :negate :cmd ...}."
  [script ere icase]
  (def cmds @[])
  (var i 0)
  (def n (length script))
  (defn skip [] (while (and (< i n) (index-of (script i) [32 9 10 59])) (++ i)))
  (defn read-delimited [d]
    (def buf @"")
    (while (and (< i n) (not= (script i) d))
      (if (and (= (script i) 92) (< (inc i) n))
        (do (if (= (script (inc i)) d) (buffer/push-byte buf d)
              (if (and (= (script (inc i)) 110) (not= d 110)) (buffer/push buf "\n") (buffer/push buf (string/slice script i (+ i 2)))))
          (+= i 2))
        (do (buffer/push-byte buf (script i)) (++ i))))
    (when (>= i n) (error fallback))
    (++ i)
    (string buf))
  (defn addr []
    (cond
      (and (< i n) (<= 48 (script i) 57))
      (let [m (peg/match ~(<- (some (range "09"))) script i)] (+= i (length (m 0))) [:line (scan-number (m 0))])
      (and (< i n) (= (script i) 36)) (do (++ i) [:last])
      (and (< i n) (= (script i) 47)) (do (++ i) [:re (re/compile (read-delimited 47) :extended ere :icase icase)])))
  (skip)
  (while (< i n)
    (def c @{})
    (when-let [a (addr)]
      (put c :addr1 a)
      (when (and (< i n) (= (script i) 44)) (++ i) (put c :addr2 (or (addr) (error fallback)))))
    (while (and (< i n) (= (script i) 32)) (++ i))
    (when (and (< i n) (= (script i) 33)) (put c :negate true) (++ i))
    (def k (get script i))
    (++ i)
    (case k
      115 (let [d (script i)]
            (++ i)
            (def pat (read-delimited d))
            (def rep (read-delimited d))
            (def flags ((peg/match ~(<- (any (set "gpiI0123456789"))) script i) 0))
            (+= i (length flags))
            (when (and (< i n) (= (script i) 119)) (error fallback))
            (put c :cmd :s)
            (put c :re (re/compile pat :extended ere :icase (or icase (string/find "i" flags) (string/find "I" flags))))
            (put c :rep rep)
            (put c :global (truthy? (string/find "g" flags)))
            (put c :nth (scan-number (or ((peg/match ~(<- (any (range "09"))) (string/replace-all "g" "" (string/replace-all "p" "" flags))) 0) "")))
            (put c :print (truthy? (string/find "p" flags))))
      112 (put c :cmd :p)
      100 (put c :cmd :d)
      113 (put c :cmd :q)
      61 (put c :cmd :=)
      (error fallback))
    (array/push cmds c)
    (skip))
  cmds)

(defn- sed-replace [c line]
  (def out @"")
  (var at 0)
  (var count 0)
  (var changed false)
  (var going true)
  (while (and going (<= at (length line)))
    (def m (re/find (c :re) line at))
    (if (nil? m)
      (set going false)
      (do
        (++ count)
        (def take? (if (c :nth) (= count (c :nth)) true))
        (buffer/push out (string/slice line at (m :start)))
        (if take?
          (do
            (set changed true)
            (def rep (c :rep))
            (var j 0)
            (while (< j (length rep))
              (def r (rep j))
              (cond
                (= r 38) (buffer/push out (string/slice line (m :start) (m :end)))
                (and (= r 92) (< (inc j) (length rep)))
                (let [d (rep (inc j))]
                  (++ j)
                  (cond
                    (<= 49 d 57) (when-let [g (get (m :groups) (- d 49))] (buffer/push out (string/slice line (g 0) (g 1))))
                    (= d 110) (buffer/push out "\n")
                    (= d 116) (buffer/push out "\t")
                    (buffer/push-byte out d)))
                (buffer/push-byte out r))
              (++ j)))
          (buffer/push out (string/slice line (m :start) (m :end))))
        (if (= (m :end) (m :start))
          (do (when (< (m :end) (length line)) (buffer/push-byte out (line (m :end)))) (set at (inc (m :end))))
          (set at (m :end)))
        (when (and take? (not (c :global))) (set going false)))))
  (when (< at (length line)) (buffer/push out (string/slice line at)))
  [(string out) changed])

(defn- sed [u args]
  (def [o files] (parse-opts args {"n" :flag "e" :arg "E" :flag "r" :flag "i" :flag "s" :flag
                                   :long {"quiet" "n" "silent" "n" "expression" "e" "regexp-extended" "E" "in-place" "i"}}))
  (def script (or (o "e") (if (empty? files) (error fallback) (first files))))
  (def files (if (o "e") files (slice files 1)))
  (def cmds (try (sed-parse script (or (o "E") (o "r")) false)
              ([e] (if (= e fallback) (error fallback) (do (io/write (u :err) "sed: " e "\n") (break 1))))))
  (defn run-on [text out]
    (def ls (split-lines text))
    (def active @{})
    (var quit false)
    (eachp [idx line] ls
      (unless quit
        (var l line)
        (var deleted false)
        (def ln (inc idx))
        (each c cmds
          (unless (or deleted quit)
            (defn hit [a] (case (a 0) :line (= ln (a 1)) :last (= idx (dec (length ls))) :re (truthy? (re/find (a 1) l))))
            (def sel
              (cond
                (nil? (c :addr1)) true
                (nil? (c :addr2)) (hit (c :addr1))
                (active c) (do (when (if (= ((c :addr2) 0) :line) (>= ln ((c :addr2) 1)) (hit (c :addr2))) (put active c nil)) true)
                (hit (c :addr1)) (do (unless (and (= ((c :addr2) 0) :line) (<= ((c :addr2) 1) ln)) (put active c true)) true)
                false))
            (when (if (c :negate) (not sel) sel)
              (case (c :cmd)
                :s (let [[nl changed] (sed-replace c l)] (set l nl) (when (and changed (c :print)) (buffer/push out l "\n")))
                :p (buffer/push out l "\n")
                :d (set deleted true)
                := (buffer/push out ln "\n")
                :q (set quit true)))))
        (unless (or deleted (o "n")) (buffer/push out l "\n")))))
  (if (o "i")
    (do (var ok true)
      (each f files
        (def p (path-in (u :cwd) f))
        (if (os/stat p)
          (let [out @""] (run-on (slurp p) out) (spit p out))
          (do (io/write (u :err) "sed: can't read " f ": No such file or directory\n") (set ok false))))
      (if ok 0 2))
    (let [[ins ok] (inputs u "sed" files) out @""]
      (run-on (string/join (map |($ 1) ins)) out)
      (io/write (u :out) out)
      (if ok 0 2))))

(defn- ls [u args]
  (def [o files] (parse-opts args {"a" :flag "A" :flag "1" :flag "d" :flag "F" :flag "r" :flag :long {"all" "a"}}))
  (var ok true)
  (def targets (if (empty? files) ["."] files))
  (def file-ops @[])
  (def dir-ops @[])
  (each f targets
    (case (os/stat (path-in (u :cwd) f) :mode)
      nil (do (io/write (u :err) "ls: cannot access '" f "': No such file or directory\n") (set ok false))
      :directory (if (o "d") (array/push file-ops f) (array/push dir-ops f))
      (array/push file-ops f)))
  (defn decorate [dir name]
    (if (o "F") (string name (case (os/stat (path-in (u :cwd) (string dir name)) :mode) :directory "/" "")) name))
  (defn order [xs] (if (o "r") (reverse (sort xs)) (sort xs)))
  (each f (order file-ops) (io/write (u :out) (decorate "" f) "\n"))
  (eachp [i d] (order dir-ops)
    (when (or (> (length dir-ops) 1) (not (empty? file-ops)))
      (io/write (u :out) (if (or (pos? i) (not (empty? file-ops))) "\n" "") d ":\n"))
    (def names (os/dir (path-in (u :cwd) d)))
    (def shown (filter |(or (o "a") (o "A") (not= 46 ($ 0))) names))
    (def shown (if (o "a") [".." "." ;shown] shown))
    (each n (order shown) (io/write (u :out) (decorate (string d "/") n) "\n")))
  (if ok 0 2))

(defn- find-cmd [u args]
  (def roots @[])
  (var i 0)
  (while (and (< i (length args)) (not (string/has-prefix? "-" (args i))) (not (index-of (args i) ["!" "("])))
    (array/push roots (args i)) (++ i))
  (def tests @[])
  (var maxdepth nil) (var mindepth 0) (var negate false)
  (while (< i (length args))
    (def a (args i))
    (def v (get args (inc i)))
    (def test
      (case a
        "-name" (let [t (ex/compile-pattern [[v true]])] |(ex/pattern-match? t ($ :name)))
        "-iname" (let [t (ex/compile-pattern [[(string/ascii-lower v) true]])] |(ex/pattern-match? t (string/ascii-lower ($ :name))))
        "-path" (let [t (ex/compile-pattern [[v true]])] |(ex/pattern-match? t ($ :shown)))
        "-type" (case v "f" |(= ($ :mode) :file) "d" |(= ($ :mode) :directory) "l" |(= ($ :mode) :link) (error fallback))
        "-maxdepth" (do (set maxdepth (scan-number v)) :none)
        "-mindepth" (do (set mindepth (scan-number v)) :none)
        "-print" (do (-- i) :none)
        "-not" (do (set negate true) (-- i) :none)
        "!" (do (set negate true) (-- i) :none)
        (error fallback)))
    (when (nil? v) (unless (= test :none) (error fallback)))
    (unless (= test :none)
      (array/push tests (if negate (fn [e] (not (test e))) test))
      (set negate false))
    (+= i 2))
  (var ok true)
  (each root (if (empty? roots) ["."] roots)
    (def base (path-in (u :cwd) root))
    (if (nil? (os/lstat base))
      (do (io/write (u :err) "find: '" root "': No such file or directory\n") (set ok false))
      (do
        (defn visit [p shown depth]
          (def mode (os/lstat p :mode))
          (def e {:name (if (= depth 0) (last (string/split "/" (string/trimr shown "/"))) (last (string/split "/" p))) :mode mode :shown shown})
          (when (and (>= depth mindepth) (all |($ e) tests)) (io/write (u :out) shown "\n"))
          (when (and (= mode :directory) (or (nil? maxdepth) (< depth maxdepth)))
            (each n (sort (os/dir p))
              (visit (string p "/" n) (string (if (string/has-suffix? "/" shown) shown (string shown "/")) n) (inc depth)))))
        (visit base root 0))))
  (if ok 0 1))

(defn- cut [u args]
  (def [o files] (parse-opts args {"d" :arg "f" :arg "c" :arg "s" :flag :long {"delimiter" "d" "fields" "f"}}))
  (def spec (or (o "f") (o "c") (error fallback)))
  (def ranges (map |(let [[a b] (string/split "-" $)]
                      (if (nil? b) [(scan-number a) (scan-number a)]
                        [(if (= a "") 1 (scan-number a)) (if (= b "") math/inf (scan-number b))]))
                   (string/split "," spec)))
  (defn picked? [k] (some (fn [[a b]] (<= a k b)) ranges))
  (def d (or (o "d") "\t"))
  (def [ins ok] (inputs u "cut" files))
  (each [_ t] ins
    (each l (split-lines t)
      (if (o "f")
        (if (string/find d l)
          (let [fs (string/split d l)]
            (io/write (u :out) (string/join (keep |(when (picked? (inc $)) (fs $)) (range (length fs))) d) "\n"))
          (unless (o "s") (io/write (u :out) l "\n")))
        (io/write (u :out) (string/from-bytes ;(keep |(when (picked? (inc $)) (l $)) (range (length l)))) "\n"))))
  (if ok 0 1))

(defn- tr-set [s]
  (def out @[])
  (var i 0)
  (while (< i (length s))
    (def c (s i))
    (cond
      (and (= c 91) (= (get s (inc i)) 58) (string/find ":]" s i))
      (let [end (string/find ":]" s i)
            pred (case (string/slice s (+ i 2) end)
                   "lower" |(<= 97 $ 122) "upper" |(<= 65 $ 90) "digit" |(<= 48 $ 57)
                   "alpha" |(or (<= 97 $ 122) (<= 65 $ 90)) "alnum" |(or (<= 97 $ 122) (<= 65 $ 90) (<= 48 $ 57))
                   "space" |(index-of $ [32 9 10 11 12 13]) "blank" |(index-of $ [32 9])
                   "punct" |(or (<= 33 $ 47) (<= 58 $ 64) (<= 91 $ 96) (<= 123 $ 126))
                   (error fallback))]
        (for x 0 256 (when (pred x) (array/push out x)))
        (set i (+ end 2)))
      (= c 92) (do (array/push out (case (get s (inc i)) 110 10 116 9 92 92 (get s (inc i)))) (+= i 2))
      (and (= (get s (inc i)) 45) (get s (+ i 2)))
      (do (for x c (inc (s (+ i 2))) (array/push out x)) (+= i 3))
      (do (array/push out c) (++ i))))
  out)

(defn- tr [u args]
  (def [o sets] (parse-opts args {"d" :flag "s" :flag "c" :flag}))
  (when (or (o "c") (empty? sets)) (error fallback))
  (def a (tr-set (sets 0)))
  (def b (when (get sets 1) (tr-set (sets 1))))
  (def text (io/read-all (u :in)))
  (def out @"")
  (def squeeze (if (o "d") b (or b a)))
  (each c text
    (def k (index-of c a))
    (def x (cond
             (and (o "d") k) nil
             (and k b (not (o "d"))) (get b k (last b))
             c))
    (when x
      (unless (and (o "s") (index-of x squeeze) (= x (last out)))
        (buffer/push-byte out x))))
  (io/write (u :out) out)
  0)

(defn- tee [u args]
  (def [o files] (parse-opts args {"a" :flag :long {"append" "a"}}))
  (def fs (map |(file/open (path-in (u :cwd) $) (if (o "a") :ab :wb)) files))
  (while (def c (io/read-chunk (u :in)))
    (each f fs (when f (file/write f c)))
    (io/write (u :out) c))
  (each f fs (when f (file/close f)))
  0)

(defn- seq-cmd [u args]
  (def [o nums] (parse-opts args {"s" :arg "w" :flag}))
  (when (or (o "w") (empty? nums) (some |(nil? (scan-number $)) nums)) (error fallback))
  (def ns (map scan-number nums))
  (def [first step last] (case (length ns) 1 [1 1 (ns 0)] 2 [(ns 0) 1 (ns 1)] [(ns 0) (ns 1) (ns 2)]))
  (when (= step 0) (error fallback))
  (def out @[])
  (var x first)
  (while (if (pos? step) (<= x last) (>= x last))
    (array/push out (string x))
    (when (> (length out) 10000000) (error fallback))
    (+= x step))
  (unless (empty? out) (io/write (u :out) (string/join out (or (o "s") "\n")) "\n"))
  0)

(defn- basename [u args]
  (when (or (empty? args) (string/has-prefix? "-" (args 0))) (error fallback))
  (def p (string/trimr (args 0) "/"))
  (def b (if (= p "") "/" (last (string/split "/" p))))
  (io/write (u :out) (if (and (get args 1) (string/has-suffix? (args 1) b) (not= b (args 1))) (string/slice b 0 (- (length b) (length (args 1)))) b) "\n")
  0)

(defn- dirname [u args]
  (when (or (empty? args) (string/has-prefix? "-" (args 0))) (error fallback))
  (each a args
    (def p (string/trimr a "/"))
    (def cut (last (string/find-all "/" p)))
    (io/write (u :out) (cond (= p "") "/" (nil? cut) "." (= cut 0) "/" (string/trimr (string/slice p 0 cut) "/")) "\n"))
  0)

(defn- mkdir [u args]
  (def [o dirs] (parse-opts args {"p" :flag :long {"parents" "p"}}))
  (var ok true)
  (each d dirs
    (def p (path-in (u :cwd) d))
    (if (o "p")
      (do (var acc (if (string/has-prefix? "/" p) "" nil))
        (each part (string/split "/" p)
          (unless (= part "")
            (set acc (if acc (string acc "/" part) part))
            (unless (os/stat acc) (os/mkdir acc)))))
      (cond
        (os/stat p) (do (io/write (u :err) "mkdir: cannot create directory '" d "': File exists\n") (set ok false))
        (not (try (os/mkdir p) ([_] false)))
        (do (io/write (u :err) "mkdir: cannot create directory '" d "': No such file or directory\n") (set ok false)))))
  (if ok 0 1))

(defn- rm [u args]
  (def [o paths] (parse-opts args {"r" :flag "R" :flag "f" :flag :long {"recursive" "r" "force" "f"}}))
  (var ok true)
  (defn remove [p]
    (when (= :directory (os/lstat p :mode))
      (each n (os/dir p) (remove (string p "/" n))))
    (os/rm p))
  (each a paths
    (def p (path-in (u :cwd) a))
    (case (os/lstat p :mode)
      nil (unless (o "f") (io/write (u :err) "rm: cannot remove '" a "': No such file or directory\n") (set ok false))
      :directory (if (or (o "r") (o "R")) (remove p) (do (io/write (u :err) "rm: cannot remove '" a "': Is a directory\n") (set ok false)))
      (os/rm p)))
  (if ok 0 1))

(defn- touch [u args]
  (def [o paths] (parse-opts args {}))
  (each a paths
    (def p (path-in (u :cwd) a))
    (if (os/stat p) (os/touch p) (spit p "")))
  0)

(def table
  "The built-in utilities by name."
  {"cat" cat "head" head "tail" tail "wc" wc "sort" sort-cmd "uniq" uniq "grep" grep "sed" sed
   "ls" ls "find" find-cmd "cut" cut "tr" tr "tee" tee "seq" seq-cmd "basename" basename
   "dirname" dirname "mkdir" mkdir "rm" rm "touch" touch})
