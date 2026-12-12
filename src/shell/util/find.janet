# `find [PATH...] [EXPRESSION]` (pa-shell util/find.rs).
#
# Tests: -name, -iname, -path, -ipath, -type, -newer, -mtime, -mmin, -size,
# -empty, -true, -false. Actions: -print, -print0, -delete, -prune, and
# -exec, -execdir, -ok and -okdir, which run their command on the shell that
# runs find (`{}` is the path, or `./name` in the entry's directory for the
# -dir forms; `;` runs once per entry, `+` in batches, one per directory for
# -execdir; -ok asks on standard error and reads the answer from standard
# input). Operators: !, -not, -a, -and, -o, -or, parentheses. Options:
# -maxdepth, -mindepth, -depth. Links are not followed, and a directory's
# entries are visited in the directory's order, as find visits them.

(import ../expand :as ex)
(import ./invocation :as inv)
(import ./files :as files)
(import ../streams :as io)

(defn- compare-number
  "A test of n against find's numeric argument: +N more, -N less, N exactly."
  [arg]
  (def m (or (peg/match ~(* (<- (? (set "+-"))) (number (some (range "09"))) -1) arg) (inv/unsupported (string "the number " arg))))
  (def [sign k] m)
  (case sign "+" |(> $ k) "-" |(< $ k) |(= $ k)))

(def- batch-bytes "The most argument bytes one `-exec ... +` command is given." (* 128 1024))

(defn find-cmd
  "`find [PATH...] [EXPRESSION]`"
  [u]
  (def args (u :args))
  (var i 0)
  (def roots @[])
  (while (and (< i (length args)) (not (string/has-prefix? "-" (args i))) (not (index-of (args i) ["!" "(" ")"])))
    (array/push roots (args i))
    (++ i))
  (var maxdepth nil) (var mindepth 0) (var depth-first false)
  (var has-action false)
  (def now (os/time))
  (defn value []
    (def v (or (get args i) (inv/unsupported (string (args (dec i)) " without a value"))))
    (++ i)
    v)
  (var batch-failed false)
  # The `+` batches waiting to run: @[argv-before cwd paths bytes].
  (def batches @[])
  (defn run-batch [b]
    (def [before cwd paths] b)
    (unless (empty? paths)
      (unless (= 0 ((u :run) [;before ;paths] {0 (u :in) 1 (u :out) 2 (u :err)} cwd))
        (set batch-failed true))
      (array/clear paths)
      (put b 3 0)))
  (defn command [a]
    # `-exec COMMAND ;` or `-exec COMMAND {} +`: [words batch?].
    (def start i)
    (var end nil) (var batch false)
    (while (and (nil? end) (< i (length args)))
      (def w (args i))
      (cond
        (= w ";") (set end i)
        (and (= w "+") (> (- i start) 1) (not= (args (dec i)) "{}") (string/find "{}" (args (dec i))))
        (error @{:find/usage (string "In '" a " ... {} +' the '{}' must appear by itself, but you specified '"
                                     (args (dec i)) "'")})
        (and (= w "+") (> (- i start) 1) (= (args (dec i)) "{}") (not (string/has-prefix? "-ok" a)))
        (do (set end (dec i)) (set batch true)))
      (++ i))
    (when (or (nil? end) (= end start)) (error @{:find/usage (string "missing argument to `" a "'")}))
    [(slice args start end) batch])
  (defn exec-action [a]
    (set has-action true)
    (def [words batch] (command a))
    (def in-dir (string/has-suffix? "dir" a))
    (def ask (string/has-prefix? "-ok" a))
    (def name (words 0))
    (defn place [e]
      # Where the command runs (nil: the shell's directory) and what `{}` is there.
      (if in-dir
        (let [shown (e :shown) cut (last (string/find-all "/" shown))]
          [(inv/path u (cond (nil? cut) "." (= cut 0) "/" (string/slice shown 0 cut)))
           (string "./" (if cut (string/slice shown (inc cut)) shown))])
        [nil (e :shown)]))
    (if batch
      # This action's batches by directory (:here: the shell's). As GNU
      # find does, -execdir runs a directory's batch once an entry of
      # another directory comes.
      (let [mine @{}]
        (fn [e]
          (def [cwd p] (place e))
          (when in-dir (eachp [_ b] mine (unless (= (b 1) cwd) (run-batch b))))
          (def b (or (get mine (or cwd :here))
                     (let [b @[words cwd @[] 0]] (put mine (or cwd :here) b) (array/push batches b) b)))
          (when (> (+ (b 3) (length p) 1) batch-bytes) (run-batch b))
          (array/push (b 2) p)
          (put b 3 (+ (b 3) (length p) 1))
          true))
      (fn [e]
        (def [cwd p] (place e))
        (cond
          (not ((u :command?) name))
          (do (inv/err u "find: '" name "': No such file or directory\n") false)
          (and ask (do (inv/err u "< " name " ... " (e :shown) " > ? ")
                     (def answer (io/read-line (u :in)))
                     (not (and answer (index-of (get answer 0) [89 121])))))
          false
          (= 0 ((u :run) (map |(string/replace-all "{}" p $) words) {0 (u :in) 1 (u :out) 2 (u :err)} cwd))))))
  (var parse-or nil)
  (defn primary []
    (def a (get args i))
    (++ i)
    (case a
        "!" (let [t (primary)] (fn [e] (not (t e))))
        "-not" (let [t (primary)] (fn [e] (not (t e))))
        "(" (let [t (parse-or)]
              (unless (= (get args i) ")") (inv/unsupported "an unclosed ("))
              (++ i)
              t)
        "-name" (let [t (ex/compile-pattern [[(value) true]])] |(ex/pattern-match? t ($ :name)))
        "-iname" (let [t (ex/compile-pattern [[(string/ascii-lower (value)) true]])] |(ex/pattern-match? t (string/ascii-lower ($ :name))))
        "-path" (let [t (ex/compile-pattern [[(value) true]])] |(ex/pattern-match? t ($ :shown)))
        "-ipath" (let [t (ex/compile-pattern [[(string/ascii-lower (value)) true]])] |(ex/pattern-match? t (string/ascii-lower ($ :shown))))
        "-type" (let [want (case (value) "f" :file "d" :directory "l" :link "p" :fifo "s" :socket
                             (inv/unsupported "the type"))]
                  |(= (($ :st) :mode) want))
        "-newer" (let [f (value) st (os/stat (inv/path u f))]
                   (unless st (inv/unsupported (string "-newer " f)))
                   |(> (($ :st) :modified) (st :modified)))
        "-mtime" (let [t (compare-number (value))] |(t (math/floor (/ (- now (($ :st) :modified)) 86400))))
        "-mmin" (let [t (compare-number (value))] |(t (math/ceil (/ (- now (($ :st) :modified)) 60))))
        "-size" (let [v (value)
                      m (or (peg/match ~(* (<- (* (? (set "+-")) (some (range "09")))) (<- (? (set "bckMG"))) -1) v) (inv/unsupported (string "-size " v)))
                      unit (case (m 1) "c" 1 "k" 1024 "M" 1048576 "G" 1073741824 512)
                      t (compare-number (m 0))]
                  |(t (math/ceil (/ (($ :st) :size) unit))))
        "-empty" |(case (($ :st) :mode)
                    :file (= 0 (($ :st) :size))
                    :directory (empty? (os/dir ($ :path)))
                    false)
        "-true" (fn [_] true)
        "-false" (fn [_] false)
        "-print" (do (set has-action true) (fn [e] (inv/out u (e :shown) "\n") true))
        "-print0" (do (set has-action true) (fn [e] (inv/out u (e :shown) "\0") true))
        "-delete" (do (set has-action true) (set depth-first true)
                    (fn [e] (if (= ((e :st) :mode) :directory) (os/rmdir (e :path)) (os/rm (e :path))) true))
        "-prune" (fn [e] (put e :prune true) true)
        "-exec" (exec-action a)
        "-execdir" (exec-action a)
        "-ok" (exec-action a)
        "-okdir" (exec-action a)
        "-maxdepth" (do (set maxdepth (scan-number (value))) (fn [_] true))
        "-mindepth" (do (set mindepth (scan-number (value))) (fn [_] true))
        "-depth" (do (set depth-first true) (fn [_] true))
        (inv/unsupported (string "the expression " a))))
  (defn parse-and []
    (var t (primary))
    (while (and (< i (length args)) (not (index-of (args i) ["-o" "-or" ")"])))
      (when (index-of (args i) ["-a" "-and"]) (++ i))
      (def l t)
      (def r (primary))
      (set t (fn [e] (and (l e) (r e)))))
    t)
  (set parse-or (fn []
                  (var t (parse-and))
                  (while (and (< i (length args)) (index-of (args i) ["-o" "-or"]))
                    (++ i)
                    (def l t)
                    (def r (parse-and))
                    (set t (fn [e] (or (l e) (r e)))))
                  t))
  (def expr (try (if (< i (length args)) (parse-or) (fn [_] true))
              ([e f] (if (and (table? e) (e :find/usage))
                       (do (inv/err u "find: " (e :find/usage) "\n") (break 1))
                       (propagate e f)))))
  (when (< i (length args)) (inv/unsupported (string "the expression " (args i))))
  (def act (if has-action expr (fn [e] (when (expr e) (inv/out u (e :shown) "\n")))))
  (var status 0)
  (defn visit [p shown depth]
    (def st (os/lstat p))
    (def e @{:path p :shown shown :st st
             :name (if (= depth 0) (let [t (string/trimr shown "/")] (if (= t "") "/" (last (string/split "/" t)))) (last (string/split "/" p)))})
    (def at-depth (>= depth mindepth))
    (unless depth-first (when at-depth (act e)))
    (when (and (= (st :mode) :directory) (not (e :prune)) (or (nil? maxdepth) (< depth maxdepth)))
      (each n (os/dir p)
        (visit (string p "/" n) (string (if (string/has-suffix? "/" shown) shown (string shown "/")) n) (inc depth))))
    (when depth-first (when at-depth (act e))))
  (each root (if (empty? roots) ["."] roots)
    (def p (inv/path u root))
    (if (os/lstat p)
      (visit (if (= root "/") "/" (string/trimr p "/")) root 0)
      (do (inv/err u "find: " (files/quoted root) ": No such file or directory\n") (set status 1))))
  (each b batches (run-batch b))
  (if batch-failed 1 status))
