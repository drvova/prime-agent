# The built-in shell's conditions: `test` and `[` over their arguments, and
# `[[ ... ]]` over its parsed expression (patterns on the right of == and
# !=, an extended regex on the right of =~ that sets BASH_REMATCH,
# arithmetic comparisons, file tests). Paths resolve against the shell's
# working directory.

(import ./expand :as ex)
(import ./vars :as vars)
(import ./regex :as re)

(defn- path-in [sh p] (if (string/has-prefix? "/" p) p (string (sh :cwd) "/" p)))

(defn- permission? [st letter]
  (and st (truthy? (string/find letter (string/slice (st :permissions) 0 3)))))

(defn- unary-test [sh op v]
  (def st (when (index-of op ["-e" "-a" "-f" "-d" "-s" "-r" "-w" "-x" "-p" "-S" "-b" "-c"]) (os/stat (path-in sh v))))
  (case op
    "-n" (not= v "") "-z" (= v "")
    "-e" (truthy? st) "-a" (truthy? st)
    "-f" (= :file (get st :mode)) "-d" (= :directory (get st :mode))
    "-s" (and st (pos? (st :size)))
    "-r" (permission? st "r") "-w" (permission? st "w") "-x" (permission? st "x")
    "-L" (= :link (os/lstat (path-in sh v) :mode)) "-h" (= :link (os/lstat (path-in sh v) :mode))
    "-p" (= :fifo (get st :mode)) "-S" (= :socket (get st :mode))
    "-b" (= :block (get st :mode)) "-c" (= :character (get st :mode))
    "-t" false
    "-v" (let [m (peg/match ~(* (<- (to (+ "[" -1))) (? (* "[" (<- (to "]")) "]"))) v)]
           (if (get m 1)
             (not (nil? (vars/element (sh :vars) (m 0) (ex/subscript-key sh (m 0) (m 1)))))
             (not (nil? (ex/param-value sh (m 0))))))
    "-o" (truthy? (get-in sh [:opts (keyword v)]))))

(defn- stamp [sh p] (os/stat (path-in sh p) :modified))

(defn- binary-test [sh op l r num]
  (case op
    "=" (= l r) "==" (= l r) "!=" (not= l r) "<" (< l r) ">" (> l r)
    "-eq" (= (num l) (num r)) "-ne" (not= (num l) (num r)) "-lt" (< (num l) (num r))
    "-le" (<= (num l) (num r)) "-gt" (> (num l) (num r)) "-ge" (>= (num l) (num r))
    "-nt" (> (or (stamp sh l) 0) (or (stamp sh r) math/inf))
    "-ot" (< (or (stamp sh l) math/inf) (or (stamp sh r) 0))
    "-ef" (let [a (os/stat (path-in sh l)) b (os/stat (path-in sh r))]
            (and a b (= (a :inode) (b :inode)) (= (a :dev) (b :dev))))))

(def- test-binary ["=" "==" "!=" "<" ">" "-eq" "-ne" "-lt" "-le" "-gt" "-ge" "-nt" "-ot" "-ef"])
(def- test-unary ["-n" "-z" "-e" "-a" "-f" "-d" "-s" "-r" "-w" "-x" "-L" "-h" "-p" "-S" "-b" "-c" "-t" "-v" "-o"])

(defn test-args
  "Evaluate `test`'s arguments: true, false, or raise a usage error."
  [sh args]
  (var pos 0)
  (defn peek [] (get args pos))
  (defn num [s] (or (scan-number (string/trim s)) (ex/shell-error (string "test: " s ": integer expression expected"))))
  (var or-expr nil)
  (defn primary []
    (def a (peek))
    (def n (- (length args) pos))
    (cond
      (nil? a) (ex/shell-error "test: argument expected")
      (and (= a "!") (> n 1)) (do (++ pos) (not (primary)))
      (and (= a "(") (> n 2)) (do (++ pos) (def v (or-expr)) (unless (= (peek) ")") (ex/shell-error "test: `)' expected")) (++ pos) v)
      (and (>= n 3) (index-of (get args (inc pos)) test-binary))
      (let [l a op (args (inc pos)) r (args (+ pos 2))]
        (+= pos 3)
        (binary-test sh op l r num))
      (and (>= n 2) (index-of a test-unary))
      (let [v (args (inc pos))] (+= pos 2) (unary-test sh a v))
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

(def- regex-special (string/bytes "\\.[]()*+?{}|^$"))

(defn- regex-match [sh l word]
  # Quoted parts of the regex match literally.
  (def src (string/join (map (fn [[t k]]
                               (if (= k :q)
                                 (string/join (map |(if (index-of $ regex-special) (string "\\" (string/from-bytes $)) (string/from-bytes $)) t))
                                 t))
                             (ex/segments sh word))))
  (def rx (try (re/compile src :extended true)
            ([_] (error @{:shell/status 2}))))
  (def m (re/find rx l))
  (def matches (vars/new-array :indexed))
  (when m
    (put (matches :items) 0 (string/slice l (m :start) (m :end)))
    (array/push (matches :order) 0)
    (eachp [i g] (m :groups)
      (put (matches :items) (inc i) (if g (string/slice l (g 0) (g 1)) ""))
      (array/push (matches :order) (inc i))))
  (put (sh :vars) "BASH_REMATCH" matches)
  (truthy? m))

(defn cond-eval
  "Whether the `[[ ]]` expression `e` (parse's tree) holds."
  [sh e]
  (case (e 0)
    :and (and (cond-eval sh (e 1)) (cond-eval sh (e 2)))
    :or (or (cond-eval sh (e 1)) (cond-eval sh (e 2)))
    :not (not (cond-eval sh (e 1)))
    :word (not= "" (ex/word-string sh (e 1)))
    :unary (unary-test sh (e 1) (ex/word-string sh (e 2)))
    :binary
    (let [[_ op l r] e
          lv (ex/word-string sh l)]
      (case op
        "==" (ex/pattern-match? (ex/pattern sh r) lv)
        "=" (ex/pattern-match? (ex/pattern sh r) lv)
        "!=" (not (ex/pattern-match? (ex/pattern sh r) lv))
        "=~" (regex-match sh lv r)
        (binary-test sh op lv (ex/word-string sh r) |(ex/arith sh $))))))
