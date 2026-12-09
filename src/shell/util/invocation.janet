# What a built-in utility is given, and how one that cannot do what it was
# asked hands its command over (pa-shell util/mod.rs).
#
# A utility is (fn [u] status) of an invocation `u`: {:name :args :in :out
# :err :cwd :env (fn [name] value) :environment (fn [] {name value}) :run
# (fn [argv io] status), which runs a command on the shell, :find-program
# (fn [name] path)}. It resolves every path against :cwd and reads and writes
# only its streams. It parses all of its arguments before it writes
# anything, so an option it does not implement is answered with
# `unsupported` while handing over is still possible: the command then goes
# to the program of the same name, and without one it fails and says so.

(import ../streams :as io)

(defn unsupported
  "Hand the command to the program of its name: `what` is not implemented here."
  [what]
  (error @{:shell/unsupported what}))

(defn unsupported?
  "The `what` of an `unsupported` error, else nil."
  [e]
  (when (table? e) (e :shell/unsupported)))

(defn path
  "`p` resolved against the invocation's working directory."
  [u p]
  (if (string/has-prefix? "/" p) p (string (u :cwd) "/" p)))

(defn out [u & xs] (io/write (u :out) ;xs))
(defn err [u & xs] (io/write (u :err) ;xs))

(defn usage
  "Report a usage error as coreutils does; returns `code` (1 by default)."
  [u msg &opt code]
  (err u (u :name) ": " msg "\nTry '" (u :name) " --help' for more information.\n")
  (or code 1))

(defn parse-opts
  ```Split the invocation's arguments by `spec`: option letter -> :flag or
  :arg (an :arg's value is kept, repeated ones in an array under
  [:all letter]), :long maps long names to letters (a long name not mapped
  is unsupported), :num true takes `-N` as :num. Returns [opts operands].
  `--` ends options; with :stop-at-operand, so does the first operand.```
  [args spec]
  (def opts @{})
  (def operands @[])
  (var i 0)
  (var only-operands false)
  (defn put-arg [letter v]
    (put opts letter v)
    (put opts [:all letter] [;(get opts [:all letter] []) v]))
  (while (< i (length args))
    (def a (args i))
    (cond
      (or only-operands (= a "-") (not (string/has-prefix? "-" a)))
      (do (array/push operands a) (when (spec :stop-at-operand) (set only-operands true)))
      (= a "--") (set only-operands true)
      (string/has-prefix? "--" a)
      (let [eq (string/find "=" a)
            name (if eq (string/slice a 2 eq) (string/slice a 2))
            val (when eq (string/slice a (inc eq)))
            letter (get-in spec [:long name])]
        (unless letter (unsupported (string "option --" name)))
        (if (= (spec letter) :arg)
          (put-arg letter (or val (do (++ i) (or (get args i) (unsupported (string "--" name " without a value"))))))
          (put opts letter (or val true))))
      (and (spec :num) (peg/match ~(* "-" (some (range "09")) -1) a))
      (put opts :num (scan-number (string/slice a 1)))
      (do
        (var j 1)
        (while (< j (length a))
          (def letter (string/from-bytes (a j)))
          (case (spec letter)
            :flag (put opts letter true)
            :arg (do (put-arg letter (if (< (inc j) (length a)) (string/slice a (inc j))
                                       (do (++ i) (or (get args i) (unsupported (string "-" letter " without a value"))))))
                   (set j (length a)))
            (if (and (spec :num) (<= 48 (a j) 57))
              (let [m ((peg/match ~(<- (some (range "09"))) a j) 0)]
                (put opts :num (scan-number m)) (+= j (dec (length m))))
              (unsupported (string "option -" letter))))
          (++ j))))
    (++ i))
  [opts operands])

(defn descriptor
  ```The command's own stream a device path names (/dev/stdin, /dev/stdout,
  /dev/stderr, /dev/fd/0..2), or nil.```
  [u p]
  (case p
    "/dev/stdin" (u :in) "/dev/fd/0" (u :in)
    "/dev/stdout" (u :out) "/dev/fd/1" (u :out)
    "/dev/stderr" (u :err) "/dev/fd/2" (u :err)
    nil))

(defn process-path?
  ```Whether `p` names something of the process that opens it (a device but
  /dev/null and the command's own streams, or /proc): such a command is the
  program's, where the path means the script's own child.```
  [p]
  (or (and (string/has-prefix? "/dev/" p) (not= p "/dev/null")
           (not (index-of p ["/dev/stdin" "/dev/stdout" "/dev/stderr" "/dev/fd/0" "/dev/fd/1" "/dev/fd/2"])))
      (string/has-prefix? "/proc/" p)))

(defn open-input
  ```An input for operand `p` ("-" and /dev/stdin are the command's input),
  or nil after `report` (fn [reason]) was told why it cannot be read:
  "No such file or directory", "Is a directory" or "Permission denied".```
  [u p report]
  (cond
    (or (= p "-") (= p "/dev/stdin") (= p "/dev/fd/0")) (u :in)
    (= p "/dev/null") (io/no-input)
    (let [full (path u p)]
      (case (os/stat full :mode)
        nil (do (report "No such file or directory") nil)
        :directory (do (report "Is a directory") nil)
        (if-let [text (try (slurp full) ([_] nil))]
          (io/input-of-string text)
          (do (report "Permission denied") nil))))))

(defn read-text
  "The whole text of operand `p`, or nil after `report`, as `open-input`."
  [u p report]
  (when-let [in (open-input u p report)] (io/read-all in)))

(defn lines-of
  "The lines of `text`; a final newline ends the last line rather than starting one."
  [text]
  (def ls (string/split "\n" text))
  (when (and (not (empty? ls)) (= (last ls) "")) (array/pop ls))
  ls)
