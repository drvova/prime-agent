# The built-in shell's builtins that need only the shell's state: output
# (echo, printf), the working directory and its stack, variables and
# arrays (export, unset, local, declare, read, mapfile, let, getopts),
# options (set, shopt), traps, positional parameters and control flow
# (exit, return, break, continue). The interpreter adds the builtins that
# run commands (eval, source, command, exec, type, kill, wait).
#
# A builtin is (fn [sh argv io] status). It raises the shell's own error
# (ex/shell-error) for a usage error, and `control` to leave a function,
# loop or the shell.

(import ./expand :as ex)
(import ./vars :as vars)
(import ./streams :as io)
(import ./printf :as pf)
(import ./conditions :as conditions)

(defn control
  "Leave a function (:return), a loop (:break, :continue) or the shell (:exit)."
  [kind status]
  (error @{:shell/control kind :status status}))

(defn control?
  "Whether error `e` is a `control` of `kind`."
  [e kind]
  (and (table? e) (= (e :shell/control) kind)))

(defn path-in
  "`p` resolved against the shell's working directory."
  [sh p]
  (if (string/has-prefix? "/" p) p (string (sh :cwd) "/" p)))

(defn set-var
  "Set variable `name` (an array's element 0) to `value`."
  [sh name value]
  (if (vars/array? (get-in sh [:vars name]))
    (vars/put-element (sh :vars) name 0 value)
    (put (sh :vars) name value))
  (when (get-in sh [:opts :allexport]) (put (sh :exported) name true)))

(defn env-of
  "The environment a program gets: the exported variables, then `extra`."
  [sh extra]
  (def env @{})
  (eachk k (sh :exported)
    (when-let [v (vars/scalar (get-in sh [:vars k]))] (put env k v)))
  (merge-into env extra))

(defn- key-for [sh name sub-text]
  (if (= :assoc (get-in sh [:vars name :kind])) sub-text (ex/arith sh sub-text)))

(defn- array-literal [sh name items append]
  (def old (get-in sh [:vars name]))
  (def assoc? (= :assoc (get old :kind)))
  (unless (and append (vars/array? old))
    (def a (vars/new-array (if assoc? :assoc :indexed)))
    (when (and append old) (put (a :items) 0 old) (array/push (a :order) 0))
    (put (sh :vars) name a))
  (def a (get-in sh [:vars name]))
  (var next (if assoc? 0 (if-let [top (last (vars/keys-of a))] (inc top) 0)))
  (each w items
    (def lead (get w 0))
    (if-let [m (and lead (= (lead 0) :text) (peg/match ~(* "[" (<- (to "]")) "]" (<- (? "+")) "=" ($)) (lead 1)))]
      (let [[k plus at] m
            key (key-for sh name k)
            v (ex/word-string sh [[:text (string/slice (lead 1) at) false] ;(slice w 1)])]
        (vars/put-element (sh :vars) name key (if (= plus "+") (string (or (vars/element (sh :vars) name key) "") v) v))
        (when (number? key) (set next (inc key))))
      (each f (ex/words sh [w])
        (vars/put-element (sh :vars) name (if assoc? f next) f)
        (++ next)))))

(defn assign
  ```Carry out a parsed assignment {:name :sub :append :value :array}:
  `name=value`, `name+=value`, `name[sub]=value` or `name=(items...)`.```
  [sh a]
  (def name (a :name))
  (cond
    (a :array) (array-literal sh name (a :array) (a :append))
    (a :sub)
    (let [key (key-for sh name (ex/word-string sh (a :sub)))
          v (ex/word-string sh (a :value))]
      (vars/put-element (sh :vars) name key (if (a :append) (string (or (vars/element (sh :vars) name key) "") v) v)))
    (let [v (ex/word-string sh (a :value))
          old (get-in sh [:vars name])]
      (cond
        (and (a :append) (vars/array? old)) (vars/put-array (sh :vars) name [v] true)
        (a :append) (set-var sh name (string (or old "") v))
        (set-var sh name v)))))

(defn- assign-word [text]
  (def m (peg/match ~(* (<- (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__")))) (<- (? "+")) "=" (<- (any 1)) -1) text))
  (if m m [text nil nil]))

(defn- valid-name? [n] (truthy? (peg/match ~(* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__")) -1) n)))

# ------------------------------------------------------------------
# Directories

(defn- clean-path [p]
  (def parts @[])
  (each seg (string/split "/" p)
    (case seg "" nil "." nil ".." (array/pop parts) (array/push parts seg)))
  (string "/" (string/join parts "/")))

(defn- change-dir [sh target]
  (def p (path-in sh target))
  (case (os/stat p :mode)
    :directory nil
    nil (ex/shell-error (string "cd: " target ": No such file or directory"))
    (ex/shell-error (string "cd: " target ": Not a directory")))
  (def clean (clean-path p))
  (set-var sh "OLDPWD" (sh :cwd))
  (put sh :cwd clean)
  (set-var sh "PWD" clean))

(defn- dir-stack-text [sh]
  (def home (get-in sh [:vars "HOME"]))
  (defn short [d] (if (and home (not= home "") (or (= d home) (string/has-prefix? (string home "/") d)))
                    (string "~" (string/slice d (length home))) d))
  (string (string/join (map short [(sh :cwd) ;(sh :dirstack)]) " ") "\n"))

# ------------------------------------------------------------------
# Reading

(defn- read-fields
  "`text` split on IFS as read splits it: at most `n` fields (nil: any),
  the last keeping the rest of the text."
  [text ifs n]
  (def all-ifs (string/bytes ifs))
  (def white (filter |(index-of $ [32 9 10]) all-ifs))
  (defn ws? [c] (index-of c white))
  (defn sep? [c] (index-of c all-ifs))
  (def len (length text))
  (def fields @[])
  (var i 0)
  (while (and (< i len) (ws? (text i))) (++ i))
  (while (< i len)
    (if (and n (= (length fields) (dec n)))
      (do (var end len)
        (while (and (> end i) (ws? (text (dec end)))) (-- end))
        (array/push fields (string/slice text i end))
        (set i len))
      (do
        (def start i)
        (while (and (< i len) (not (sep? (text i)))) (++ i))
        (array/push fields (string/slice text start i))
        (while (and (< i len) (ws? (text i))) (++ i))
        (when (and (< i len) (sep? (text i)) (not (ws? (text i))))
          (++ i)
          (while (and (< i len) (ws? (text i))) (++ i))))))
  fields)

(defn- read-builtin [sh argv io]
  (var raw false) (var i 1) (var prompt nil) (var array-name nil) (var delim "\n")
  (while (and (get argv i) (string/has-prefix? "-" (argv i)) (not= (argv i) "-"))
    (def a (argv i))
    (var j 1)
    (while (< j (length a))
      (def rest (when (< (inc j) (length a)) (string/slice a (inc j))))
      (defn value []
        (def letter (string/from-bytes (a j)))
        (set j (length a))
        (or rest (get argv (++ i)) (ex/shell-error (string "read: -" letter ": option requires an argument"))))
      (case (a j)
        114 (set raw true)
        115 nil
        112 (set prompt (value))
        97 (set array-name (value))
        100 (let [d (value)] (set delim (if (= d "") "\0" (string/slice d 0 1))))
        116 (value)
        (ex/shell-error (string "read: -" (string/from-bytes (a j)) ": invalid option")))
      (++ j))
    (++ i))
  (when prompt (io/write (io 2) prompt))
  (def names (if (< i (length argv)) (slice argv i) ["REPLY"]))
  (var got (io/read-line-raw (io 0) delim))
  (var line (if got (got 0) ""))
  (unless raw
    (while (and got (got 1) (string/has-suffix? "\\" line) (not (string/has-suffix? "\\\\" line)))
      (def more (io/read-line-raw (io 0) delim))
      (set line (string (string/slice line 0 -2) (if more (more 0) "")))
      (set got more))
    (set line (peg/replace-all ~(* "\\" (<- 1)) "$1" line)))
  (def ifs (or (vars/scalar (get-in sh [:vars "IFS"])) " \t\n"))
  (cond
    array-name (vars/put-array (sh :vars) array-name (read-fields line ifs nil) false)
    (and (= names ["REPLY"]) (= i (length argv))) (set-var sh "REPLY" line)
    (let [fields (read-fields line ifs (length names))]
      (eachp [k n] names (set-var sh n (get fields k "")))))
  (if (and got (got 1)) 0 1))

(defn- mapfile [sh argv io]
  (var strip false) (var delim "\n") (var limit nil) (var skip 0) (var i 1)
  (while (and (get argv i) (string/has-prefix? "-" (argv i)))
    (case (argv i)
      "-t" (set strip true)
      "-d" (let [d (get argv (++ i) "")] (set delim (if (= d "") "\0" (string/slice d 0 1))))
      "-n" (set limit (scan-number (get argv (++ i) "0")))
      "-s" (set skip (scan-number (get argv (++ i) "0")))
      (ex/shell-error (string "mapfile: " (argv i) ": invalid option")))
    (++ i))
  (def name (get argv i "MAPFILE"))
  (def items @[])
  (var going true)
  (while going
    (def got (when (or (nil? limit) (zero? limit) (< (length items) limit)) (io/read-line-raw (io 0) delim)))
    (cond
      (nil? got) (set going false)
      (pos? skip) (-- skip)
      (array/push items (if (or strip (not (got 1))) (got 0) (string (got 0) delim)))))
  (vars/put-array (sh :vars) name items false)
  0)

# ------------------------------------------------------------------
# Variables

(defn- declare [sh argv io local]
  (def flags @{})
  (when (and local (empty? (sh :locals))) (ex/shell-error "local: can only be used in a function"))
  (def names @[])
  (each a (slice argv 1)
    (if (and (or (string/has-prefix? "-" a) (string/has-prefix? "+" a)) (> (length a) 1))
      (each c (string/slice a 1) (put flags (string/from-bytes c) (string/has-prefix? "-" a)))
      (array/push names a)))
  (def frame (when (and (not (flags "g")) (or local (> (length (sh :locals)) 0))) (last (sh :locals))))
  (when (flags "p")
    (each n (if (empty? names) (sort (keys (sh :vars))) names)
      (def v (get-in sh [:vars n]))
      (when v
        (io/write (io 1) "declare -" (if (vars/array? v) (if (= (v :kind) :assoc) "A" "a") "-") " " n "="
                  (if (vars/array? v)
                    (string "(" (string/join (map |(string "[" $ "]=\"" (get (v :items) $) "\"") (vars/keys-of v)) " ") ")")
                    (string "\"" v "\""))
                  "\n")))
    (break 0))
  (var status 0)
  (each a names
    (def [k plus v] (assign-word a))
    (if (not (valid-name? k))
      (do (io/write (io 2) "bash: " (argv 0) ": `" a "': not a valid identifier\n") (set status 1))
      (do
        (when (and frame (not (has-key? frame k)))
          (put frame k [(get-in sh [:vars k]) (get-in sh [:exported k])])
          (put (sh :vars) k nil))
        (cond
          (flags "A") (unless (= :assoc (get-in sh [:vars k :kind])) (put (sh :vars) k (vars/new-array :assoc)))
          (flags "a") (unless (vars/array? (get-in sh [:vars k]))
                        (def old (get-in sh [:vars k]))
                        (put (sh :vars) k (vars/new-array :indexed))
                        (when old (vars/put-element (sh :vars) k 0 old))))
        (cond
          v (set-var sh k (if (= plus "+") (string (or (vars/scalar (get-in sh [:vars k])) "") v) v))
          (and local (nil? (get-in sh [:vars k])) (not (flags "a")) (not (flags "A"))) (set-var sh k ""))
        (when (flags "x") (put (sh :exported) k true))
        (when (= false (flags "x")) (put (sh :exported) k nil)))))
  status)

(defn- unset [sh argv io]
  (var mode :both)
  (each a (slice argv 1)
    (case a
      "-f" (set mode :function)
      "-v" (set mode :variable)
      (if-let [m (and (not= mode :function) (peg/match ~(* (<- (to "[")) "[" (<- (to "]")) "]" -1) a))]
        (vars/remove-element (sh :vars) (m 0) (key-for sh (m 0) (m 1)))
        (do
          (when (and (not= mode :function) (or (has-key? (sh :vars) a) (= mode :variable)))
            (put (sh :vars) a nil) (put (sh :exported) a nil))
          (when (and (not= mode :variable) (not (has-key? (sh :vars) a)))
            (put (sh :funcs) a nil))))))
  0)

(defn- getopts [sh argv io]
  (def optstring (or (get argv 1) (ex/shell-error "getopts: usage: getopts optstring name [arg ...]")))
  (def name (or (get argv 2) (ex/shell-error "getopts: usage: getopts optstring name [arg ...]")))
  (def args (if (> (length argv) 3) (slice argv 3) (sh :args)))
  (def silent (string/has-prefix? ":" optstring))
  (def spec (if silent (string/slice optstring 1) optstring))
  (def optind (or (scan-number (or (vars/scalar (get-in sh [:vars "OPTIND"])) "1")) 1))
  (def [saved-ind saved-pos] (or (sh :getopts) [nil 1]))
  (def pos (if (= saved-ind optind) saved-pos 1))
  (def arg (get args (dec optind)))
  (cond
    (or (nil? arg) (not (string/has-prefix? "-" arg)) (= arg "-"))
    (do (set-var sh name "?") 1)
    (= arg "--")
    (do (set-var sh "OPTIND" (string (inc optind))) (set-var sh name "?") 1)
    (do
      (def c (arg pos))
      (def letter (string/from-bytes c))
      (def at (when (not= c 58) (string/find letter spec)))
      (var next-ind optind)
      (var next-pos (inc pos))
      (when (>= next-pos (length arg)) (set next-ind (inc optind)) (set next-pos 1))
      (cond
        (nil? at)
        (do (set-var sh name "?")
          (if silent (set-var sh "OPTARG" letter)
            (do (put (sh :vars) "OPTARG" nil) (io/write (io 2) "bash: illegal option -- " letter "\n"))))
        (= (get spec (inc at)) 58)
        (cond
          (< (inc pos) (length arg))
          (do (set-var sh "OPTARG" (string/slice arg (inc pos))) (set-var sh name letter)
            (set next-ind (inc optind)) (set next-pos 1))
          (get args optind)
          (do (set-var sh "OPTARG" (args optind)) (set-var sh name letter)
            (set next-ind (+ optind 2)) (set next-pos 1))
          silent (do (set-var sh name ":") (set-var sh "OPTARG" letter))
          (do (set-var sh name "?") (put (sh :vars) "OPTARG" nil)
            (io/write (io 2) "bash: option requires an argument -- " letter "\n")))
        (do (set-var sh name letter) (put (sh :vars) "OPTARG" nil)))
      (set-var sh "OPTIND" (string next-ind))
      (put sh :getopts [next-ind next-pos])
      0)))

# ------------------------------------------------------------------
# Options

(def- set-option-names
  {"errexit" :errexit "nounset" :nounset "xtrace" :xtrace "noglob" :noglob "allexport" :allexport
   "pipefail" :pipefail "noclobber" :noclobber "verbose" :verbose "monitor" :monitor "notify" :notify
   "noexec" :noexec "hashall" :hashall "braceexpand" :braceexpand "posix" :posix
   "errtrace" :errtrace "functrace" :functrace})

(def- set-option-letters
  {101 :errexit 117 :nounset 120 :xtrace 102 :noglob 97 :allexport 67 :noclobber 118 :verbose
   109 :monitor 98 :notify 110 :noexec 104 :hashall 66 :braceexpand 69 :errtrace 84 :functrace})

(defn- set-options [sh args io]
  (var i 0)
  (while (< i (length args))
    (def a (args i))
    (cond
      (= a "--") (do (put sh :args (array/slice args (inc i))) (set i (length args)))
      (or (string/has-prefix? "-" a) (string/has-prefix? "+" a))
      (let [on (string/has-prefix? "-" a)]
        (each c (string/slice a 1)
          (if (= c 111)
            (if-let [name (get args (inc i))]
              (do (++ i)
                (put (sh :opts) (or (set-option-names name) (ex/shell-error (string "set: " name ": invalid option name"))) on))
              (eachp [n k] (sort (pairs set-option-names))
                (io/write (io 1) (string/format "%-15s\t%s\n" k (if (get-in sh [:opts n]) "on" "off")))))
            (put (sh :opts) (or (set-option-letters c) (ex/shell-error (string "set: -" (string/from-bytes c) ": invalid option"))) on))))
      (do (put sh :args (array/slice args i)) (set i (length args))))
    (++ i))
  0)

# ------------------------------------------------------------------
# The table

(defn- echo [sh argv io]
  (var i 1) (var newline true) (var escapes false)
  (while (and (get argv i) (peg/match ~(* "-" (some (set "neE")) -1) (argv i)))
    (each c (string/slice (argv i) 1)
      (case c 110 (set newline false) 101 (set escapes true) 69 (set escapes false)))
    (++ i))
  (def text (string/join (slice argv i) " "))
  (def [t stop] (if escapes (pf/echo-escapes text) [text false]))
  (io/write (io 1) t (if (and newline (not stop)) "\n" ""))
  0)

(defn- number-arg [who s]
  (or (and s (peg/match ~(* (? "-") (some (range "09")) -1) s) (scan-number s))
      (ex/shell-error (string who ": " s ": numeric argument required"))))

# ------------------------------------------------------------------
# Traps

(def- signal-names
  "Linux's signal numbers -> bash's names for them."
  (let [t @{}]
    (eachp [k name] ["HUP" "INT" "QUIT" "ILL" "TRAP" "ABRT" "BUS" "FPE" "KILL" "USR1" "SEGV" "USR2"
                     "PIPE" "ALRM" "TERM" "STKFLT" "CHLD" "CONT" "STOP" "TSTP" "TTIN" "TTOU" "URG"
                     "XCPU" "XFSZ" "VTALRM" "PROF" "WINCH" "IO" "PWR" "SYS"]
      (put t (inc k) (string "SIG" name)))
    (put t 34 "SIGRTMIN")
    (for k 35 50 (put t k (string "SIGRTMIN+" (- k 34))))
    (for k 50 64 (put t k (string "SIGRTMAX-" (- 64 k))))
    (put t 64 "SIGRTMAX")
    t))

(def- trap-order
  "Every trap name in the order `trap` lists them."
  ["EXIT" ;(map signal-names (sort (keys signal-names))) "DEBUG" "ERR" "RETURN"])

(defn- trap-name
  "The trap a spec names (a number, or a name with or without SIG, in any case), or nil."
  [spec]
  (def n (when (peg/match ~(* (some (range "09")) -1) spec) (scan-number spec)))
  (def upper (string/ascii-upper spec))
  (cond
    n (if (= n 0) "EXIT" (signal-names n))
    (index-of upper ["EXIT" "DEBUG" "ERR" "RETURN"]) upper
    (index-of (string "SIG" upper) trap-order) (string "SIG" upper)
    (index-of upper trap-order) upper))

(defn visible-traps
  ```The traps `trap` lists in `sh`: a subshell shows its parent's until it
  sets one of its own, as bash does.```
  [sh]
  (if (and (sh :shown-traps) (not (sh :traps-set))) (sh :shown-traps) (sh :traps)))

(defn- trap
  ```trap [-lp] [[ACTION] SPEC...]: the handlers are kept by name; the
  interpreter runs EXIT, ERR, DEBUG and RETURN. No signal reaches a script,
  so a signal's handler is kept and listed but never runs.```
  [sh argv io]
  (def args (if (= (get argv 1) "--") (slice argv 2) (slice argv 1)))
  (defn show [names]
    (def traps (visible-traps sh))
    (each name names
      (when-let [action (get traps name)]
        (io/write (io 1) "trap -- '" (string/replace-all "'" `'\''` action) "' " name "\n"))))
  (defn named [specs]
    # The traps `specs` name; an invalid one fails the command once the
    # others are done.
    (def bad (find |(nil? (trap-name $)) specs))
    [(keep trap-name specs) bad])
  (defn finish [bad]
    (if bad (ex/shell-error (string "trap: " bad ": invalid signal specification")) 0))
  (cond
    (empty? args) (do (show trap-order) 0)
    (= (args 0) "-l")
    (do (def numbers (sort (keys signal-names)))
      (eachp [k n] numbers
        (io/write (io 1) (string/format "%2d) %s" n (signal-names n))
                  (if (or (= 4 (% k 5)) (= k (dec (length numbers)))) "\n" "\t")))
      0)
    (= (args 0) "-p")
    (let [[names bad] (named (slice args 1))]
      (show (if (= 1 (length args)) trap-order names))
      (finish bad))
    (and (= 1 (length args)) (nil? (trap-name (args 0))))
    (do (io/write (io 2) "trap: usage: trap [-lp] [[arg] signal_spec ...]\n") 2)
    (do
      # A lone spec, a first word that is a number, or `-` resets.
      (def reset (or (= 1 (length args)) (= (args 0) "-") (peg/match ~(* (some (range "09")) -1) (args 0))))
      (def [names bad] (named (if (and reset (not= (args 0) "-")) args (slice args 1))))
      (each name names (put (sh :traps) name (unless reset (args 0))))
      (put sh :traps-set true)
      (finish bad))))

(def table
  "Builtin name -> (fn [sh argv io] status)."
  @{":" (fn [sh argv io] 0)
    "true" (fn [sh argv io] 0)
    "false" (fn [sh argv io] 1)
    "echo" echo
    "printf" (fn [sh argv io]
               (if (= (get argv 1) "-v")
                 (do (set-var sh (or (get argv 2) (ex/shell-error "printf: -v: option requires an argument"))
                              (pf/format (get argv 3 "") (slice argv 4))) 0)
                 (let [args (if (= (get argv 1) "--") (slice argv 2) (slice argv 1))]
                   (io/write (io 1) (pf/format (or (get args 0) (ex/shell-error "printf: usage: printf [-v var] format [arguments]")) (slice args 1)))
                   0)))
    "cd" (fn [sh argv io]
           (def args (filter |(not (index-of $ ["-L" "-P"])) (slice argv 1)))
           (def arg (get args 0))
           (def target (cond (nil? arg) (or (get-in sh [:vars "HOME"]) (ex/shell-error "cd: HOME not set"))
                             (= arg "-") (or (get-in sh [:vars "OLDPWD"]) (ex/shell-error "cd: OLDPWD not set"))
                             arg))
           (change-dir sh target)
           (when (= arg "-") (io/write (io 1) (sh :cwd) "\n"))
           0)
    "pwd" (fn [sh argv io] (io/write (io 1) (sh :cwd) "\n") 0)
    "pushd" (fn [sh argv io]
              (def target (get argv 1))
              (def old (sh :cwd))
              (if target
                (do (change-dir sh target) (array/insert (sh :dirstack) 0 old))
                (let [top (or (get (sh :dirstack) 0) (ex/shell-error "pushd: no other directory"))]
                  (change-dir sh top) (put (sh :dirstack) 0 old)))
              (io/write (io 1) (dir-stack-text sh))
              0)
    "popd" (fn [sh argv io]
             (def top (or (get (sh :dirstack) 0) (ex/shell-error "popd: directory stack empty")))
             (change-dir sh top)
             (array/remove (sh :dirstack) 0)
             (io/write (io 1) (dir-stack-text sh))
             0)
    "dirs" (fn [sh argv io] (io/write (io 1) (dir-stack-text sh)) 0)
    "export" (fn [sh argv io]
               (def unexport (= (get argv 1) "-n"))
               (def names (filter |(not (string/has-prefix? "-" $)) (slice argv 1)))
               (if (empty? names)
                 (each k (sort (keys (sh :exported)))
                   (when-let [v (vars/scalar (get-in sh [:vars k]))] (io/write (io 1) "declare -x " k "=\"" v "\"\n")))
                 (each a names
                   (def [k plus v] (assign-word a))
                   (when v (set-var sh k (if (= plus "+") (string (or (vars/scalar (get-in sh [:vars k])) "") v) v)))
                   (put (sh :exported) k (if unexport nil true))))
               0)
    "unset" unset
    "set" (fn [sh argv io]
            (if (= 1 (length argv))
              (do (each k (sort (keys (sh :vars)))
                    (def v (get-in sh [:vars k]))
                    (io/write (io 1) k "=" (if (vars/array? v) (string "(" (string/join (vars/values-of v) " ") ")") v) "\n"))
                0)
              (set-options sh (slice argv 1) io)))
    "shopt" (fn [sh argv io]
              (def flag (when (string/has-prefix? "-" (get argv 1 "")) (argv 1)))
              (def names (if flag (slice argv 2) (slice argv 1)))
              (case flag
                "-s" (do (each n names (put (sh :shopts) n true)) 0)
                "-u" (do (each n names (put (sh :shopts) n false)) 0)
                "-q" (if (all |(get-in sh [:shopts $]) names) 0 1)
                (do (each n (if (empty? names) (sort (keys (sh :shopts))) names)
                      (io/write (io 1) (string/format "%-15s\t%s\n" n (if (get-in sh [:shopts n]) "on" "off"))))
                  0)))
    "shift" (fn [sh argv io]
              (def n (number-arg "shift" (get argv 1 "1")))
              (if (> n (length (sh :args))) 1 (do (put sh :args (array/slice (sh :args) n)) 0)))
    "exit" (fn [sh argv io] (control :exit (if (get argv 1) (band (number-arg "exit" (argv 1)) 255) (sh :status))))
    "return" (fn [sh argv io] (control :return (if (get argv 1) (band (number-arg "return" (argv 1)) 255) (sh :status))))
    "break" (fn [sh argv io] (control :break (number-arg "break" (get argv 1 "1"))))
    "continue" (fn [sh argv io] (control :continue (number-arg "continue" (get argv 1 "1"))))
    "test" (fn [sh argv io] (if (conditions/test-args sh (slice argv 1)) 0 1))
    "[" (fn [sh argv io]
          (unless (= (last argv) "]") (ex/shell-error "[: missing `]'"))
          (if (conditions/test-args sh (slice argv 1 -2)) 0 1))
    "read" read-builtin
    "mapfile" mapfile
    "readarray" mapfile
    "local" (fn [sh argv io] (declare sh argv io true))
    "declare" (fn [sh argv io] (declare sh argv io false))
    "typeset" (fn [sh argv io] (declare sh argv io false))
    "readonly" (fn [sh argv io] (declare sh argv io false))
    "let" (fn [sh argv io]
            (when (= 1 (length argv)) (ex/shell-error "let: expression expected"))
            (var v 0)
            (each a (slice argv 1) (set v (ex/arith sh a)))
            (if (= v 0) 1 0))
    "getopts" getopts
    "trap" trap})
