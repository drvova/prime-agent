# The built-in shell's interpreter: runs a parsed script inside the daemon.
#
# A shell is data (`sh`): its working directory, variables and exported
# environment are the script's, seeded from the session scope; nothing here
# reads or changes the process's working directory or environment. Each
# stage of a pipeline runs on its own fiber with its own copy of the shell
# (a subshell, as bash runs them), connected by pipes (./streams). Builtins
# and the utilities (./utils) run in the daemon; any other name a script
# runs is a program, started in its own process group in the script's
# directory with exactly the script's exported environment, journaled while
# it runs and killed when the script ends, times out or is cancelled. A
# background job (`&`) is a fiber; `$$` and `$!` are job numbers, never the
# daemon's pid. Function calls, `eval` and `source` nest at most
# `max-call-depth` deep.

(import ./parse :as parse)
(import ./expand :as ex)
(import ./streams :as io)
(import ./utils :as utils)
(import ./regex :as re)
(import ../kernel/orphan_journal :as orphans)
(import ../kernel/processes :as processes)

(def max-call-depth "Function calls, eval and source nested deeper than this fail." 1000)

(defn- control [kind status] (error @{:shell/control kind :status status}))
(defn- control? [e kind] (and (table? e) (= (e :shell/control) kind)))
(defn- shell-message [e] (when (table? e) (e :shell/error)))

(defn- spawn-fiber
  "Run `f` on a fiber the script tracks, so its end cancels it."
  [sh f]
  (def fibers (get-in sh [:shared :fibers]))
  (var fib nil)
  (set fib (ev/go (fn [] (defer (put fibers fib nil) (f)))))
  (put fibers fib true)
  fib)

(defn subshell
  "A copy of `sh` whose changes do not reach it."
  [sh]
  (merge sh {:vars (table/clone (sh :vars)) :exported (table/clone (sh :exported))
             :funcs (table/clone (sh :funcs)) :args (array/slice (sh :args))
             :opts (table/clone (sh :opts)) :locals @[]}))

(defn- env-of [sh extra]
  (def env @{})
  (eachk k (sh :exported)
    (when-let [v (get-in sh [:vars k])] (put env k (if (indexed? v) (get v 0 "") v))))
  (merge-into env extra))

(defn- set-var [sh name value]
  (put (sh :vars) name value)
  (when (get-in sh [:opts :allexport]) (put (sh :exported) name true)))

# ------------------------------------------------------------------
# Programs

(defn- executable? [p]
  (def st (os/stat p))
  (and st (not= (st :mode) :directory) (truthy? (string/find "x" (st :permissions)))))

(defn find-program
  "The path of program `name` for `sh` (its PATH), or nil."
  [sh name]
  (if (string/find "/" name)
    (let [p (utils/path-in (sh :cwd) name)] (when (os/stat p) p))
    (some |(let [p (string (if (= $ "") (sh :cwd) (utils/path-in (sh :cwd) $)) "/" name)] (when (executable? p) p))
          (string/split ":" (or (get-in sh [:vars "PATH"]) "/usr/local/bin:/usr/bin:/bin")))))

(def- trampoline `cd -- "$1" && shift && exec "$@"`)
(def- setsid (when (os/stat "/usr/bin/setsid") "/usr/bin/setsid"))

(defn- kill-group
  ```Kill the process group a program this shell started leads. Only a pid
  the shell recorded in its children ever reaches here: `$$` and job pids
  are job numbers.```
  [pid]
  (processes/signal-group pid "KILL"))

(defn- run-program [sh path argv io extra-env]
  (def shared (sh :shared))
  (def env (merge (env-of sh extra-env) {:in :pipe :out :pipe :err :pipe}))
  (def proc (os/spawn [;(if setsid [setsid] []) "/bin/sh" "-c" trampoline "sh" (sh :cwd) path ;(slice argv 1)] :e env))
  (def pid (proc :pid))
  (def journal (shared :journal))
  (def log (shared :log))
  (when journal (orphans/record journal pid true log))
  (put (shared :children) pid true)
  (defer (do (put (shared :children) pid nil)
           (when journal (orphans/record journal pid false log)))
    (def done (ev/chan 3))
    (def input (io 0))
    (if (= (input :read) ((io/no-input) :read))
      (ev/close (proc :in))
      (ev/go (fn []
               (try (do (while (def c (io/read-chunk input)) (ev/write (proc :in) c)))
                 ([_] nil))
               (try (ev/close (proc :in)) ([_] nil)))))
    (each [k stream] [[1 (proc :out)] [2 (proc :err)]]
      (ev/go (fn []
               (try (while (def c (ev/read stream 65536)) (((get io k) :write) c))
                 ([e] (try (ev/close stream) ([_] nil))))
               (ev/give done k))))
    (def code (try (os/proc-wait proc)
                ([e] (kill-group pid) (try (os/proc-wait proc) ([_] nil)) (error e))))
    (ev/take done) (ev/take done)
    (os/proc-close proc)
    code))

# ------------------------------------------------------------------
# Redirections

(defn- open-output [sh path mode]
  (case path
    "/dev/null" (io/null-output)
    (let [f (file/open (utils/path-in (sh :cwd) path) mode)]
      (unless f (ex/shell-error (string path ": " (if (os/stat (utils/path-in (sh :cwd) path)) "Permission denied" "No such file or directory"))))
      (io/file-output f))))

(defn- apply-redirs
  "The streams `io` with `redirs` applied, and the outputs to close after."
  [sh redirs io]
  (def io (merge @{} io))
  (def opened @[])
  (each r redirs
    (def op (r :op))
    (def target (when (r :target) (ex/word-string sh (r :target))))
    (case op
      "<<" (put io (r :fd) (io/input-of-string (ex/heredoc sh (r :heredoc))))
      "<<<" (put io (or (r :fd) 0) (io/input-of-string (string target "\n")))
      "<" (let [p (utils/path-in (sh :cwd) target)]
            (put io (or (r :fd) 0)
                 (cond (= target "/dev/null") (io/no-input)
                       (= target "/dev/stdin") (io 0)
                       (= :file (os/stat p :mode)) (io/input-of-string (slurp p))
                       (ex/shell-error (string target ": No such file or directory")))))
      "<>" (put io (or (r :fd) 0) (io/input-of-string (or (try (slurp (utils/path-in (sh :cwd) target)) ([_] nil)) "")))
      "<&" (put io (or (r :fd) 0) (if (= target "-") (io/no-input) (or (io (scan-number target)) (ex/shell-error (string target ": Bad file descriptor")))))
      (let [fd (or (r :fd) 1)]
        (cond
          (and (= op ">&") (= target "-")) (put io fd (io/null-output))
          (and (= op ">&") (scan-number target))
          (put io fd (or (io (scan-number target)) (ex/shell-error (string target ": Bad file descriptor"))))
          (index-of target ["/dev/stdout" "/dev/stderr"])
          (do (def o (io (if (= target "/dev/stdout") 1 2)))
            (if (index-of op ["&>" "&>>" ">&"]) (do (put io 1 o) (put io 2 o)) (put io fd o)))
          (let [o (open-output sh target (if (index-of op [">>" "&>>"]) :ab :wb))]
            (array/push opened o)
            (if (index-of op ["&>" "&>>" ">&"]) (do (put io 1 o) (put io 2 o)) (put io fd o)))))))
  [io opened])

# ------------------------------------------------------------------
# Builtins

(var- run-list nil)
(var- run-source nil)

(defn- echo-escapes [s]
  (def out @"")
  (var i 0)
  (var stop false)
  (while (and (not stop) (< i (length s)))
    (def c (s i))
    (if (and (= c 92) (< (inc i) (length s)))
      (let [d (s (inc i))]
        (+= i 2)
        (case d
          110 (buffer/push out "\n") 116 (buffer/push out "\t") 114 (buffer/push out "\r")
          92 (buffer/push out "\\") 97 (buffer/push out "\a") 98 (buffer/push out "\b")
          101 (buffer/push out "\e") 102 (buffer/push out "\f") 118 (buffer/push out "\v")
          99 (set stop true)
          48 (let [m ((peg/match ~(<- (between 0 3 (range "07"))) s i) 0)]
               (+= i (length m)) (buffer/push-byte out (if (empty? m) 0 (scan-number m 8))))
          (buffer/push out "\\" (string/from-bytes d))))
      (do (buffer/push-byte out c) (++ i))))
  [(string out) stop])

(defn- printf-format [fmt args]
  (def out @"")
  (var ai 0)
  (defn next-arg [] (def a (get args ai)) (++ ai) a)
  (var first-pass true)
  (while (or first-pass (< ai (length args)))
    (def start-ai ai)
    (set first-pass false)
    (var i 0)
    (while (< i (length fmt))
      (def c (fmt i))
      (cond
        (= c 92) (let [[t] (echo-escapes (string/slice fmt i (min (length fmt) (+ i 2))))] (buffer/push out t) (+= i 2))
        (and (= c 37) (= (get fmt (inc i)) 37)) (do (buffer/push out "%") (+= i 2))
        (= c 37)
        (let [m (peg/match ~(* "%" (<- (any (set "-+ #0"))) (<- (any (+ (range "09") "*"))) (? (* "." (<- (any (range "09"))))) (<- 1)) fmt i)
              _ (unless m (ex/shell-error "printf: missing format character"))
              [flags width prec conv] (if (= 4 (length m)) m [(m 0) (m 1) nil (m 2)])
              width (if (= width "*") (string (or (next-arg) "0")) width)
              spec (string "%" flags width (if prec (string "." prec) ""))
              raw (next-arg)]
          (buffer/push out
                       (case conv
                         "s" (string/format (string spec "s") (or raw ""))
                         "b" (string/format (string spec "s") ((echo-escapes (or raw "")) 0))
                         "q" (string/format (string spec "s") (if (peg/match ~(* (some (+ (range "az" "AZ" "09") (set "-_./=:,+@%"))) -1) (or raw "")) raw (string "'" (string/replace-all "'" `'\''` (or raw "")) "'")))
                         "c" (string/slice (or raw "") 0 (min 1 (length (or raw ""))))
                         (let [n (cond (nil? raw) 0
                                       (string/has-prefix? "'" raw) (get raw 1 0)
                                       (or (scan-number raw) (ex/shell-error (string "printf: " raw ": invalid number"))))]
                           (case conv
                             "d" (string/format (string spec "d") (math/trunc n)) "i" (string/format (string spec "d") (math/trunc n))
                             "u" (string/format (string spec "d") (math/trunc n))
                             "x" (string/format (string spec "x") (math/trunc n)) "X" (string/format (string spec "X") (math/trunc n))
                             "o" (string/format (string spec "o") (math/trunc n))
                             "f" (string/format (string spec "f") n) "e" (string/format (string spec "e") n)
                             "g" (string/format (string spec "g") n)
                             (ex/shell-error (string "printf: `" conv "': invalid format character"))))))
          (+= i (+ 1 (length flags) (length width) (if prec (inc (length prec)) 0) 1)))
        (do (buffer/push-byte out c) (++ i))))
    (when (= start-ai ai) (break)))
  (string out))

(defn- file-test [sh op path]
  (def p (utils/path-in (sh :cwd) path))
  (def st (os/stat p))
  (case op
    "-e" (truthy? st) "-a" (truthy? st)
    "-f" (= :file (get st :mode)) "-d" (= :directory (get st :mode))
    "-s" (and st (pos? (st :size)))
    "-r" (and st (truthy? (string/find "r" (string/slice (st :permissions) 0 3))))
    "-w" (and st (truthy? (string/find "w" (string/slice (st :permissions) 0 3))))
    "-x" (and st (truthy? (string/find "x" (string/slice (st :permissions) 0 3))))
    "-L" (= :link (os/lstat p :mode)) "-h" (= :link (os/lstat p :mode))
    "-p" (= :fifo (get st :mode)) "-S" (= :socket (get st :mode))))

(defn- test-expr
  "Evaluate test's arguments: true, false, or raise a usage error."
  [sh args]
  (var pos 0)
  (defn peek [] (get args pos))
  (var or-expr nil)
  (defn primary []
    (def a (peek))
    (def n (- (length args) pos))
    (cond
      (nil? a) (ex/shell-error "test: argument expected")
      (and (= a "!") (> n 1)) (do (++ pos) (not (primary)))
      (and (= a "(") (> n 2)) (do (++ pos) (def v (or-expr)) (unless (= (peek) ")") (ex/shell-error "test: `)' expected")) (++ pos) v)
      (and (>= n 3) (index-of (get args (inc pos)) ["=" "==" "!=" "<" ">" "-eq" "-ne" "-lt" "-le" "-gt" "-ge" "-nt" "-ot" "-ef"]))
      (let [l a op (args (inc pos)) r (args (+ pos 2))]
        (+= pos 3)
        (defn num [s] (or (scan-number (string/trim s)) (ex/shell-error (string "test: " s ": integer expression expected"))))
        (case op
          "=" (= l r) "==" (= l r) "!=" (not= l r) "<" (< l r) ">" (> l r)
          "-eq" (= (num l) (num r)) "-ne" (not= (num l) (num r)) "-lt" (< (num l) (num r))
          "-le" (<= (num l) (num r)) "-gt" (> (num l) (num r)) "-ge" (>= (num l) (num r))
          "-nt" (> (or (os/stat (utils/path-in (sh :cwd) l) :modified) 0) (or (os/stat (utils/path-in (sh :cwd) r) :modified) 0))
          "-ot" (< (or (os/stat (utils/path-in (sh :cwd) l) :modified) math/inf) (or (os/stat (utils/path-in (sh :cwd) r) :modified) 0))
          "-ef" (deep= (os/stat (utils/path-in (sh :cwd) l)) (os/stat (utils/path-in (sh :cwd) r)))))
      (and (>= n 2) (index-of a ["-n" "-z" "-e" "-a" "-f" "-d" "-s" "-r" "-w" "-x" "-L" "-h" "-p" "-S" "-t" "-v"]))
      (let [v (args (inc pos))]
        (+= pos 2)
        (case a "-n" (not= v "") "-z" (= v "") "-t" false
          "-v" (not (nil? (ex/param-value sh v)))
          (file-test sh a v)))
      (do (++ pos) (not= a ""))))
  (defn and-expr []
    (var v (primary))
    (while (= (peek) "-a") (++ pos) (def r (primary)) (set v (and v r)))
    v)
  (set or-expr (fn [] (var v (and-expr)) (while (= (peek) "-o") (++ pos) (def r (and-expr)) (set v (or v r))) v))
  (if (empty? args) false
    (let [v (or-expr)]
      (when (< pos (length args)) (ex/shell-error (string "test: " (args pos) ": unexpected operator")))
      v)))

(defn- set-options [sh args]
  (var i 0)
  (while (< i (length args))
    (def a (args i))
    (cond
      (= a "--") (do (put sh :args (array/slice args (inc i))) (set i (length args)))
      (or (string/has-prefix? "-" a) (string/has-prefix? "+" a))
      (let [on (string/has-prefix? "-" a)]
        (each c (string/slice a 1)
          (case c
            101 (put (sh :opts) :errexit on) 117 (put (sh :opts) :nounset on) 120 (put (sh :opts) :xtrace on)
            102 (put (sh :opts) :noglob on) 97 (put (sh :opts) :allexport on)
            111 (let [name (get args (++ i))]
                  (case name
                    "pipefail" (put (sh :opts) :pipefail on) "errexit" (put (sh :opts) :errexit on)
                    "nounset" (put (sh :opts) :nounset on) "xtrace" (put (sh :opts) :xtrace on)
                    "noglob" (put (sh :opts) :noglob on) "allexport" (put (sh :opts) :allexport on)
                    (ex/shell-error (string "set: " name ": invalid option name"))))
            (ex/shell-error (string "set: -" (string/from-bytes c) ": invalid option")))))
      (do (put sh :args (array/slice args i)) (set i (length args))))
    (++ i))
  0)

(defn- assign-word [sh text]
  (def eq (string/find "=" text))
  (if eq [(string/slice text 0 eq) (string/slice text (inc eq))] [text nil]))

(defn- read-builtin [sh argv io]
  (var raw false) (var i 1) (var prompt nil)
  (while (and (get argv i) (string/has-prefix? "-" (argv i)))
    (case (argv i)
      "-r" (set raw true)
      "-p" (set prompt (get argv (++ i)))
      (ex/shell-error (string "read: " (argv i) ": not supported by the built-in shell")))
    (++ i))
  (when prompt (io/write (io 2) prompt))
  (def names (if (< i (length argv)) (slice argv i) ["REPLY"]))
  (var line (io/read-line (io 0)))
  (if (nil? line)
    (do (each n names (set-var sh n "")) 1)
    (do
      (unless raw
        (while (and (string/has-suffix? "\\" line) (not (string/has-suffix? "\\\\" line)))
          (set line (string (string/slice line 0 -2) (or (io/read-line (io 0)) ""))))
        (set line (peg/replace-all ~(* "\\" (<- 1)) "$1" line)))
      (def ifs (or (get-in sh [:vars "IFS"]) " \t\n"))
      (def ws (string/bytes ifs))
      (var rest (if (= names ["REPLY"]) line (string/trim line ifs)))
      (eachp [k n] names
        (if (= k (dec (length names)))
          (set-var sh n (if (= n "REPLY") rest (string/trimr rest ifs)))
          (let [cut (or (find-index |(index-of $ ws) rest) (length rest))]
            (set-var sh n (string/slice rest 0 cut))
            (set rest (string/triml (string/slice rest cut) ifs)))))
      0)))

(defn- wait-job [sh n]
  (if-let [job (get-in sh [:shared :jobs n])]
    (do (when (nil? (job :status)) (ev/take (job :done)) (ev/give (job :done) :done))
      (put (get-in sh [:shared :jobs]) n nil)
      (job :status))
    127))

(var- builtins nil)

(defn- type-of [sh name]
  (cond
    (get-in sh [:funcs name]) [:function (string name " is a function")]
    (get builtins name) [:builtin (string name " is a shell builtin")]
    (get utils/table name) [:builtin (string name " is a shell builtin")]
    (find-program sh name) [:file (string name " is " (find-program sh name))]))

(var- run-simple-argv nil)

(set builtins
  @{":" (fn [sh argv io] 0)
    "true" (fn [sh argv io] 0)
    "false" (fn [sh argv io] 1)
    "echo" (fn [sh argv io]
             (var i 1) (var newline true) (var escapes false)
             (while (and (get argv i) (peg/match ~(* "-" (some (set "neE")) -1) (argv i)))
               (each c (string/slice (argv i) 1)
                 (case c 110 (set newline false) 101 (set escapes true) 69 (set escapes false)))
               (++ i))
             (def text (string/join (slice argv i) " "))
             (def [t stop] (if escapes (echo-escapes text) [text false]))
             (io/write (io 1) t (if (and newline (not stop)) "\n" ""))
             0)
    "printf" (fn [sh argv io]
               (if (= (get argv 1) "-v")
                 (do (set-var sh (argv 2) (printf-format (get argv 3 "") (slice argv 4))) 0)
                 (do (io/write (io 1) (printf-format (or (get argv 1) (ex/shell-error "printf: usage: printf [-v var] format [arguments]")) (slice argv 2))) 0)))
    "cd" (fn [sh argv io]
           (def arg (get argv 1))
           (def target (cond (nil? arg) (or (get-in sh [:vars "HOME"]) (ex/shell-error "cd: HOME not set"))
                             (= arg "-") (or (get-in sh [:vars "OLDPWD"]) (ex/shell-error "cd: OLDPWD not set"))
                             arg))
           (def p (utils/path-in (sh :cwd) target))
           (unless (= :directory (os/stat p :mode)) (ex/shell-error (string "cd: " target ": No such file or directory")))
           (def clean (let [parts @[]]
                        (each seg (string/split "/" p)
                          (case seg "" nil "." nil ".." (array/pop parts) (array/push parts seg)))
                        (string "/" (string/join parts "/"))))
           (set-var sh "OLDPWD" (sh :cwd))
           (put sh :cwd clean)
           (set-var sh "PWD" clean)
           (when (= arg "-") (io/write (io 1) clean "\n"))
           0)
    "pwd" (fn [sh argv io] (io/write (io 1) (sh :cwd) "\n") 0)
    "export" (fn [sh argv io]
               (def names (filter |(not (string/has-prefix? "-" $)) (slice argv 1)))
               (if (empty? names)
                 (each k (sort (keys (sh :exported)))
                   (when-let [v (get-in sh [:vars k])] (io/write (io 1) "declare -x " k "=\"" v "\"\n")))
                 (each a names
                   (def [k v] (assign-word sh a))
                   (when v (set-var sh k v))
                   (if (= (get argv 1) "-n") (put (sh :exported) k nil) (put (sh :exported) k true))))
               0)
    "unset" (fn [sh argv io]
              (def funcs (= (get argv 1) "-f"))
              (each n (filter |(not (string/has-prefix? "-" $)) (slice argv 1))
                (if funcs (put (sh :funcs) n nil)
                  (do (put (sh :vars) n nil) (put (sh :exported) n nil))))
              0)
    "set" (fn [sh argv io]
            (if (= 1 (length argv))
              (do (each k (sort (keys (sh :vars))) (io/write (io 1) k "=" (string (get-in sh [:vars k])) "\n")) 0)
              (set-options sh (slice argv 1))))
    "shift" (fn [sh argv io]
              (def n (scan-number (get argv 1 "1")))
              (if (> n (length (sh :args))) 1 (do (put sh :args (array/slice (sh :args) n)) 0)))
    "exit" (fn [sh argv io] (control :exit (if (get argv 1) (band (scan-number (argv 1)) 255) (sh :status))))
    "return" (fn [sh argv io] (control :return (if (get argv 1) (band (scan-number (argv 1)) 255) (sh :status))))
    "break" (fn [sh argv io] (control :break (scan-number (get argv 1 "1"))))
    "continue" (fn [sh argv io] (control :continue (scan-number (get argv 1 "1"))))
    "test" (fn [sh argv io] (if (test-expr sh (slice argv 1)) 0 1))
    "[" (fn [sh argv io]
          (unless (= (last argv) "]") (ex/shell-error "[: missing `]'"))
          (if (test-expr sh (slice argv 1 -2)) 0 1))
    "read" read-builtin
    "local" (fn [sh argv io]
              (def frame (or (last (sh :locals)) (ex/shell-error "local: can only be used in a function")))
              (each a (slice argv 1)
                (def [k v] (assign-word sh a))
                (unless (has-key? frame k) (put frame k [(get-in sh [:vars k]) (get-in sh [:exported k])]))
                (set-var sh k (or v "")))
              0)
    "source" (fn [sh argv io]
               (def path (or (get argv 1) (ex/shell-error "source: filename argument required")))
               (def p (utils/path-in (sh :cwd) path))
               (unless (os/stat p) (ex/shell-error (string path ": No such file or directory")))
               (run-source sh (slurp p) io (when (> (length argv) 2) (slice argv 2))))
    "eval" (fn [sh argv io] (run-source sh (string/join (slice argv 1) " ") io nil))
    "type" (fn [sh argv io]
             (var status 0)
             (each n (slice argv 1)
               (if-let [[_ text] (type-of sh n)] (io/write (io 1) text "\n")
                 (do (io/write (io 2) "bash: type: " n ": not found\n") (set status 1))))
             status)
    "command" (fn [sh argv io]
                (if (index-of (get argv 1) ["-v" "-V"])
                  (do (var status 0)
                    (each n (slice argv 2)
                      (if-let [[kind text] (type-of sh n)]
                        (io/write (io 1) (if (= (argv 1) "-V") text (if (= kind :file) (find-program sh n) n)) "\n")
                        (set status 1)))
                    status)
                  (run-simple-argv sh (slice argv 1) io {} true)))
    # `$$`, `$!` and a job's pid are job numbers, so `kill` never hands one to
    # the system: `kill $$` and `kill 0` end the script, a job number (or
    # `%n`) cancels that job, and only a program this script started is
    # signalled. Anything else is refused.
    "kill" (fn [sh argv io]
             (def targets (filter |(not (string/has-prefix? "-" $)) (slice argv 1)))
             (when (and (> (length argv) 2) (= (argv 1) "-s")) (array/remove targets 0))
             (when (empty? targets) (ex/shell-error "kill: usage: kill [-s sigspec | -signum] pid | jobspec ..."))
             (var status 0)
             (each t targets
               (def n (scan-number (string/triml t "%")))
               (def job (when n (get-in sh [:shared :jobs n])))
               (cond
                 (nil? n) (do (io/write (io 2) "bash: kill: " t ": arguments must be process or job IDs\n") (set status 1))
                 (or (= n 0) (= n (sh :pid))) (control :exit 143)
                 job (do (when-let [f (job :fiber)] (ev/cancel f "killed"))
                       (put job :status 143))
                 (get-in sh [:shared :children n]) (kill-group n)
                 (do (io/write (io 2) "bash: kill: (" t ") - No such process\n") (set status 1))))
             status)
    "wait" (fn [sh argv io]
             (if (> (length argv) 1)
               (last (map |(wait-job sh (scan-number (string/triml $ "%"))) (slice argv 1)))
               (do (each n (sort (keys (get-in sh [:shared :jobs]))) (wait-job sh n)) 0)))
    "sleep" (fn [sh argv io]
              (def secs (sum (map |(let [m (peg/match ~(* (number (some (+ (range "09") "."))) (<- (any (set "smhd"))) -1) $)]
                                     (unless m (ex/shell-error (string "sleep: invalid time interval '" $ "'")))
                                     (* (m 0) (case (m 1) "m" 60 "h" 3600 "d" 86400 1)))
                                  (slice argv 1))))
              (ev/sleep secs)
              0)
    "declare" (fn [sh argv io]
                (var export false)
                (each a (slice argv 1)
                  (if (string/has-prefix? "-" a)
                    (each c (string/slice a 1)
                      (case c 120 (set export true) 114 nil 105 nil
                        (ex/shell-error (string "declare: -" (string/from-bytes c) ": not supported by the built-in shell"))))
                    (let [[k v] (assign-word sh a)]
                      (when v (set-var sh k v))
                      (when (and (nil? v) (nil? (get-in sh [:vars k]))) (set-var sh k ""))
                      (when export (put (sh :exported) k true)))))
                0)})
(put builtins "." (builtins "source"))
(put builtins "typeset" (builtins "declare"))
(put builtins "readonly" (builtins "declare"))

# ------------------------------------------------------------------
# Commands

(defn- call-function [sh body argv io]
  (when (> (sh :depth) max-call-depth)
    (ex/shell-error (string (argv 0) ": maximum function nesting level exceeded (" max-call-depth ")")))
  (def saved-args (sh :args))
  (def frame @{})
  (put sh :args (array/slice argv 1))
  (array/push (sh :locals) frame)
  (put sh :depth (inc (sh :depth)))
  (defer (do (put sh :args saved-args)
           (array/pop (sh :locals))
           (put sh :depth (dec (sh :depth)))
           (eachp [k [v e]] frame (put (sh :vars) k v) (put (sh :exported) k e)))
    (try (run-list sh [{:type :and-or :first {:type :pipeline :cmds [body]} :rest []}] io)
      ([e fib] (if (control? e :return) (e :status) (propagate e fib))))))

(set run-simple-argv
  (fn [sh argv io env no-functions]
    (def name (argv 0))
    (cond
      (and (not no-functions) (get-in sh [:funcs name])) (call-function sh (get-in sh [:funcs name]) argv io)
      (get builtins name) ((builtins name) sh argv io)
      (and (get utils/table name)
           (try (do (def u {:in (io 0) :out (io 1) :err (io 2) :cwd (sh :cwd)})
                  (put sh :util-status ((utils/table name) u (slice argv 1)))
                  true)
             ([e fib] (if (= e utils/fallback) false (propagate e fib)))))
      (sh :util-status)
      (= name "[[") (ex/shell-error "[[: not supported by the built-in shell; use [ or test")
      (if-let [path (find-program sh name)]
        (if (= :directory (os/stat path :mode))
          (do (io/write (io 2) "bash: " name ": Is a directory\n") 126)
          (run-program sh path argv io env))
        (do (io/write (io 2) "bash: " name ": command not found\n") 127)))))

(defn- fatal? [msg]
  (some |(string/find $ msg) ["unbound variable" "parameter null or not set" "parameter not set" ": syntax error" "bad substitution"]))

(defn- run-simple [sh cmd io]
  (put sh :sub-status nil)
  (def argv (ex/words sh (cmd :words)))
  (def assigns (map (fn [[k w]] [k (ex/word-string sh w)]) (cmd :assigns)))
  (def [io opened] (apply-redirs sh (cmd :redirs) io))
  (defer (each o opened ((o :close)))
    (if (empty? argv)
      (do (each [k v] assigns (set-var sh k v))
        (or (sh :sub-status) 0))
      (do
        (when (get-in sh [:opts :xtrace])
          (io/write (io 2) "+ " (string/join argv " ") "\n"))
        (if (or (get-in sh [:funcs (argv 0)]) (get builtins (argv 0)))
          # A function or builtin sees the assignments for its run.
          (let [saved (map (fn [[k _]] [k (get-in sh [:vars k])]) assigns)]
            (each [k v] assigns (put (sh :vars) k v))
            (defer (each [k v] saved (put (sh :vars) k v))
              (run-simple-argv sh argv io {} false)))
          (run-simple-argv sh argv io (from-pairs assigns) false))))))

(var- run-command nil)

(defn- in-cond [sh f]
  (put sh :in-cond (inc (sh :in-cond)))
  (defer (put sh :in-cond (dec (sh :in-cond))) (f)))

(defn- loop-body
  "Run a loop body; returns :break, :continue or nil, decrementing levels."
  [sh body io]
  (try (do (run-list sh body io) nil)
    ([e fib] (cond
           (control? e :break) (if (> (e :status) 1) (control :break (dec (e :status))) :break)
           (control? e :continue) (if (> (e :status) 1) (control :continue (dec (e :status))) :continue)
           (propagate e fib)))))

(defn- run-compound [sh cmd io]
  (case (cmd :type)
    :group (run-list sh (cmd :body) io)
    :subshell (let [sub (subshell sh)]
                (try (run-list sub (cmd :body) io)
                  ([e fib] (if (control? e :exit) (e :status) (propagate e fib)))))
    :if (do (var result nil)
          (each [c body] (cmd :clauses)
            (when (and (nil? result) (= 0 (in-cond sh |(run-list sh c io))))
              (set result (run-list sh body io))))
          (or result (if (cmd :else) (run-list sh (cmd :else) io) 0)))
    :while (do (var status 0) (var going true)
             (while (and going (= (not (cmd :negate)) (= 0 (in-cond sh |(run-list sh (cmd :cond) io)))))
               (when (= :break (loop-body sh (cmd :body) io)) (set going false))
               (set status (sh :status)))
             status)
    :until (run-compound sh (merge cmd {:type :while :negate true}) io)
    :for (do (def items (if (cmd :words) (ex/words sh (cmd :words)) (sh :args)))
           (var going true)
           (each v items
             (when going
               (set-var sh (cmd :name) v)
               (when (= :break (loop-body sh (cmd :body) io)) (set going false))))
           (sh :status))
    :case (do (def subject (ex/word-string sh (cmd :word)))
            (var result nil)
            (each [pats body] (cmd :items)
              (when (and (nil? result) (some |(ex/pattern-match? (ex/pattern sh $) subject) pats))
                (set result (run-list sh body io))))
            (or result 0))))

(def- yield-every "Commands a script runs between yields to the event loop." 128)

(set run-command
  (fn [sh cmd io]
    # A script that never waits still yields now and then, so a deadline or
    # a stop reaches it and other sessions' fibers run.
    (def shared (sh :shared))
    (def steps (inc (or (shared :steps) 0)))
    (put shared :steps steps)
    (when (zero? (% steps yield-every)) (ev/sleep 0))
    (try
      (case (cmd :type)
        :simple (run-simple sh cmd io)
        :function (do (put (sh :funcs) (cmd :name) (cmd :body)) 0)
        (let [[io opened] (apply-redirs sh (or (cmd :redirs) []) io)]
          (defer (each o opened ((o :close)))
            (run-compound sh cmd io))))
      ([e f]
        (cond
          (= e io/epipe) 141
          (shell-message e)
          (do (try (io/write (io 2) (shell-message e) "\n") ([_] nil))
            (if (fatal? (shell-message e)) (control :exit (if (string/find "syntax error" (shell-message e)) 2 1)) 1))
          (propagate e f))))))

(defn- run-pipeline [sh pl io]
  (def cmds (pl :cmds))
  (def status
    (if (= 1 (length cmds))
      (run-command sh (cmds 0) io)
      (do
        (def n (length cmds))
        (def pipes (seq [_ :range [1 n]] (io/pipe)))
        (def done (ev/chan n))
        (each i (range n)
          (def stage-io (merge io {0 (if (= i 0) (io 0) ((pipes (dec i)) 0))
                                   1 (if (= i (dec n)) (io 1) ((pipes i) 1))}))
          (def sub (subshell sh))
          (spawn-fiber sh
                       (fn []
                         (def s (try (run-command sub (cmds i) stage-io)
                                  ([e f] (cond (control? e :exit) (e :status)
                                               (control? e :return) (e :status)
                                               (= e io/epipe) 141
                                               (do (ev/give done [i e f]) nil)))))
                         (when (< i (dec n)) ((((pipes i) 1) :close)))
                         (when (> i 0) ((((pipes (dec i)) 0) :close)))
                         (when s (ev/give done [i s])))))
        (def statuses (array/new-filled n 0))
        (for _ 0 n
          (def [i s f] (ev/take done))
          (if f (propagate s f) (put statuses i s)))
        (if (get-in sh [:opts :pipefail])
          (or (find |(not= $ 0) (reverse statuses)) 0)
          (last statuses)))))
  (if (pl :bang) (if (= status 0) 1 0) status))

(defn- run-and-or [sh item io]
  (def chain [[nil (item :first)] ;(item :rest)])
  (var status 0)
  (var ran-last false)
  (eachp [k [op pl]] chain
    (def final (= k (dec (length chain))))
    (when (or (nil? op) (and (= op "&&") (= status 0)) (and (= op "||") (not= status 0)))
      (set status (if (or final) (run-pipeline sh pl io) (in-cond sh |(run-pipeline sh pl io))))
      (put sh :status status)
      (set ran-last (and final (not (pl :bang))))))
  (when (and ran-last (not= status 0) (get-in sh [:opts :errexit]) (= 0 (sh :in-cond)))
    (control :exit status))
  status)

(defn- start-job [sh item io]
  (def shared (sh :shared))
  (def n (shared :next-job))
  (put shared :next-job (inc n))
  (def job @{:done (ev/chan 1)})
  (put (shared :jobs) n job)
  (def sub (subshell sh))
  (put sub :pid n)
  (put job :fiber (spawn-fiber sh (fn []
                    (put job :status (try (run-and-or sub (merge item {:background false}) (merge io {0 (io/no-input)}))
                                       ([e] (if (control? e :exit) (e :status) 1))))
                    (ev/give (job :done) :done))))
  (put sh :last-job n)
  0)

(set run-list
  (fn [sh items io]
    (each item items
      (put sh :status (if (item :background) (start-job sh item io) (run-and-or sh item io))))
    (sh :status)))

(set run-source
  (fn [sh src io args]
    (when (> (sh :depth) max-call-depth) (ex/shell-error (string "maximum eval/source nesting level exceeded (" max-call-depth ")")))
    (def items (try (parse/parse src) ([e] (ex/shell-error (string/replace "bash: " "" e)))))
    (def saved (sh :args))
    (when args (put sh :args (array/slice args)))
    (put sh :depth (inc (sh :depth)))
    (defer (do (put sh :depth (dec (sh :depth))) (when args (put sh :args saved)))
      (try (run-list sh items io)
        ([e fib] (if (control? e :return) (e :status) (propagate e fib)))))))

(defn- cmdsub-run [sh src]
  (def out (io/buffer-output (inc ex/max-cmdsub-bytes)))
  (def sub (subshell sh))
  (def items (try (parse/parse src) ([e] (ex/shell-error (string/replace "bash: " "" e)))))
  (def status (try (run-list sub items {0 (io/no-input) 1 out 2 (get-in sh [:shared :err])})
                ([e fib] (if (control? e :exit) (e :status) (propagate e fib)))))
  (put sh :sub-status status)
  (put sh :status status)
  (string (out :buf)))

(defn new-shell
  ```A shell for a script: working directory `cwd`, environment `env` (all
  exported), its programs journaled in `journal` with `log`.```
  [cwd env &named journal log err]
  (def vars @{})
  (eachp [k v] env (put vars k v))
  (unless (vars "IFS") (put vars "IFS" " \t\n"))
  (put vars "PWD" cwd)
  @{:vars vars :exported (tabseq [k :keys env] k true) :funcs @{} :args @[] :status 0
    :opts @{} :cwd cwd :pid 1 :depth 0 :in-cond 0 :locals @[] :cmdsub cmdsub-run
    :shared @{:children @{} :fibers @{} :jobs @{} :next-job 2 :journal journal :log log :err err}})

(defn stop
  "Stop everything a shell started: its fibers and its programs' process groups."
  [sh]
  (def shared (sh :shared))
  (eachk f (table/clone (shared :fibers)) (ev/cancel f "shell stopped"))
  (eachk pid (table/clone (shared :children)) (kill-group pid)))

(defn wait-all
  "Wait until every background job the shell started has ended."
  [sh]
  (each n (sort (keys (get-in sh [:shared :jobs]))) (wait-job sh n)))

(defn run-script
  ```Run `src` on shell `sh` with streams `io` ({0 input 1 output 2 output});
  returns its exit status. A syntax error is status 2, reported on io 2.```
  [sh src io]
  (put (sh :shared) :err (io 2))
  (def items (try (parse/parse src)
               ([e] (io/write (io 2) e "\n") nil)))
  (if (nil? items)
    2
    (try (run-list sh items io)
      ([e f] (cond
               (control? e :exit) (e :status)
               (control? e :return) (e :status)
               (or (control? e :break) (control? e :continue)) (sh :status)
               (propagate e f))))))
