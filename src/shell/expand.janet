# The built-in shell's expansions, in bash's order: braces, then tilde,
# parameters, command substitution and arithmetic, then field splitting on
# IFS and pathname expansion (globs). Shell patterns (globs, `case`,
# ${x#pattern}) are matched here too.
#
# pa-shell's bounds (engine::LIMITS) hold: a word's brace expansions make at
# most `max-brace-words` words, one expanded word or assignment is at most
# `max-word-bytes`, and a command substitution's output at most
# `max-cmdsub-bytes`; each is its command's failure, raised before the text
# is built.
#
# The interpreter's state `sh` gives what expansion reads: :vars (name ->
# string, or an array for an indexed array), :args (the positional
# parameters), :status, :opts, :cwd, and :cmdsub (fn [sh source] output),
# which runs a command substitution.

(import ./parse :as parse)

(def max-brace-words "Words one word's brace expansions may make." 1000000)
(def max-word-bytes "Bytes of one expanded word or assignment." (* 32 1024 1024))
(def max-cmdsub-bytes "Bytes of one command substitution's output." (* 32 1024 1024))

(defn shell-error
  "Raise the shell's own error: a command fails with `msg` on stderr."
  [msg]
  (error @{:shell/error (string "bash: " msg)}))

(defn- check-size [n what]
  (when (> n max-word-bytes)
    (shell-error (string what " would be " n " bytes, over the " max-word-bytes " a word may hold"))))

# ------------------------------------------------------------------
# Patterns

(defn- bracket-tests
  "A shell bracket expression from `i` (just past `[`) in `s`: [negated
  tests next-i], or nil when it does not close."
  [s i]
  (var i i)
  (def negated (index-of (get s i) [33 94]))
  (when negated (++ i))
  (def tests @[])
  (var first true)
  (var ok true)
  (while (and ok (or first (not= (get s i) 93)))
    (set first false)
    (def c (get s i))
    (cond
      (nil? c) (set ok false)
      (and (= c 91) (= (get s (inc i)) 58) (string/find ":]" s i))
      (let [end (string/find ":]" s i) name (string/slice s (+ i 2) end)]
        (array/push tests (case name
                            "alpha" |(or (<= 97 $ 122) (<= 65 $ 90)) "digit" |(<= 48 $ 57)
                            "alnum" |(or (<= 97 $ 122) (<= 65 $ 90) (<= 48 $ 57))
                            "upper" |(<= 65 $ 90) "lower" |(<= 97 $ 122)
                            "space" |(index-of $ [32 9 10 11 12 13]) "blank" |(index-of $ [32 9])
                            "xdigit" |(or (<= 48 $ 57) (<= 97 $ 102) (<= 65 $ 70))
                            "punct" |(or (<= 33 $ 47) (<= 58 $ 64) (<= 91 $ 96) (<= 123 $ 126))
                            (fn [_] false)))
        (set i (+ end 2)))
      (and (= (get s (inc i)) 45) (get s (+ i 2)) (not= (get s (+ i 2)) 93))
      (let [lo c hi (s (+ i 2))] (array/push tests |(<= lo $ hi)) (+= i 3))
      (do (array/push tests (fn [x] (= x c))) (++ i))))
  (when ok [negated tests (inc i)]))

(defn compile-pattern
  ```A pattern from segments [text globbing?]: text whose globbing? is false
  is literal. Returns an array of tokens: a byte, :any, :star or [:class
  negated tests].```
  [segs]
  (def toks @[])
  (each [text glob] segs
    (var i 0)
    (while (< i (length text))
      (def c (text i))
      (cond
        (not glob) (do (array/push toks c) (++ i))
        (= c 42) (do (unless (= (last toks) :star) (array/push toks :star)) (++ i))
        (= c 63) (do (array/push toks :any) (++ i))
        (= c 92) (do (array/push toks (get text (inc i) 92)) (+= i 2))
        (= c 91) (if-let [[neg tests next] (bracket-tests text (inc i))]
                   (do (array/push toks [:class neg tests]) (set i next))
                   (do (array/push toks c) (++ i)))
        (do (array/push toks c) (++ i)))))
  toks)

(defn- tok-match? [tok c]
  (cond
    (= tok :any) true
    (number? tok) (= tok c)
    (let [[_ neg tests] tok hit (some |($ c) tests)] (if neg (not hit) (truthy? hit)))))

(defn pattern-match?
  "Whether the tokens match all of `s`."
  [toks s]
  (var ti 0) (var si 0) (var star-ti nil) (var star-si 0)
  (var result nil)
  (while (nil? result)
    (cond
      (and (< ti (length toks)) (= (toks ti) :star))
      (do (set star-ti ti) (set star-si si) (++ ti))
      (and (< si (length s)) (< ti (length toks)) (tok-match? (toks ti) (s si)))
      (do (++ ti) (++ si))
      (and (= si (length s)) (= ti (length toks))) (set result true)
      star-ti (if (< star-si (length s))
                (do (++ star-si) (set si star-si) (set ti (inc star-ti)))
                (set result false))
      (set result false)))
  result)

(defn glob-chars?
  "Whether text has a character that makes it a pattern."
  [s]
  (truthy? (some |(index-of $ [42 63 91]) s)))

# ------------------------------------------------------------------
# Arithmetic

(defn- arith-tokens [src]
  (def toks @[])
  (var i 0)
  (def ops ["**=" "<<=" ">>=" "**" "<<" ">>" "<=" ">=" "==" "!=" "&&" "||" "++" "--" "+=" "-=" "*=" "/=" "%=" "&=" "|=" "^="
            "+" "-" "*" "/" "%" "<" ">" "&" "|" "^" "!" "~" "?" ":" "=" "(" ")" ","])
  (while (< i (length src))
    (def c (src i))
    (cond
      (index-of c [32 9 10]) (++ i)
      (<= 48 c 57)
      (let [m (peg/match ~(<- (+ (* "0" (set "xX") (some (range "09" "af" "AF"))) (some (range "09" "az" "AZ" "__" "##")))) src i)
            text (m 0)]
        (array/push toks [:num (cond
                                 (string/has-prefix? "0x" (string/ascii-lower text)) (scan-number (string/slice text 2) 16)
                                 (string/find "#" text) (let [[b d] (string/split "#" text)] (scan-number d (scan-number b)))
                                 (and (> (length text) 1) (= (text 0) 48)) (scan-number (string/slice text 1) 8)
                                 (scan-number text))])
        (unless (last (last toks)) (shell-error (string text ": value too great for base")))
        (+= i (length text)))
      (or (<= 97 c 122) (<= 65 c 90) (= c 95))
      (let [text ((peg/match ~(<- (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__")))) src i) 0)]
        (array/push toks [:var text]) (+= i (length text)))
      (= c 36) (++ i)
      (if-let [op (find |(= $ (string/slice src i (min (length src) (+ i (length $))))) ops)]
        (do (array/push toks [:op op]) (+= i (length op)))
        (shell-error (string src ": syntax error: invalid arithmetic operator (error token is \"" (string/slice src i) "\")")))))
  toks)

(defn- int [x] (if (and (number? x) (not= x x)) 0 (math/trunc x)))

(defn arith
  "The value of the arithmetic expression `src` (integers, C operators,
  assignments to variables)."
  [sh src]
  (def toks (arith-tokens src))
  (var pos 0)
  (defn peek [] (get toks pos))
  (defn op? [o] (and (peek) (= ((peek) 0) :op) (= ((peek) 1) o)))
  (defn var-value [name]
    (def v (get-in sh [:vars name]))
    (def s (if (indexed? v) (get v 0 "") (or v "")))
    (cond
      (= s "") 0
      (scan-number s) (int (scan-number s))
      (arith sh s)))
  (defn assign [name v] (put (sh :vars) name (string v)) v)
  (var expr nil)
  (def binary
    [["||"] ["&&"] ["|"] ["^"] ["&"] ["==" "!="] ["<" ">" "<=" ">="] ["<<" ">>"] ["+" "-"] ["*" "/" "%"]])
  (defn apply-op [o a b]
    (case o
      "||" (if (or (not= a 0) (not= b 0)) 1 0) "&&" (if (and (not= a 0) (not= b 0)) 1 0)
      "|" (bor a b) "^" (bxor a b) "&" (band a b)
      "==" (if (= a b) 1 0) "!=" (if (not= a b) 1 0)
      "<" (if (< a b) 1 0) ">" (if (> a b) 1 0) "<=" (if (<= a b) 1 0) ">=" (if (>= a b) 1 0)
      "<<" (blshift a b) ">>" (brshift a b)
      "+" (+ a b) "-" (- a b) "*" (* a b)
      "/" (if (= b 0) (shell-error (string src ": division by 0")) (int (/ a b)))
      "%" (if (= b 0) (shell-error (string src ": division by 0")) (int (% a b)))
      "**" (int (math/pow a b))))
  (var unary nil)
  (defn primary []
    (def t (peek))
    (cond
      (nil? t) (shell-error (string src ": syntax error: operand expected"))
      (op? "(") (do (++ pos) (def v (expr)) (unless (op? ")") (shell-error (string src ": missing `)'"))) (++ pos) v)
      (= (t 0) :num) (do (++ pos) (t 1))
      (= (t 0) :var)
      (let [name (t 1)]
        (++ pos)
        (cond
          (op? "++") (do (++ pos) (def v (var-value name)) (assign name (inc v)) v)
          (op? "--") (do (++ pos) (def v (var-value name)) (assign name (dec v)) v)
          (and (peek) (= ((peek) 0) :op) (index-of ((peek) 1) ["=" "+=" "-=" "*=" "/=" "%=" "<<=" ">>=" "&=" "|=" "^=" "**="]))
          (let [o ((peek) 1)]
            (++ pos)
            (def rhs (expr))
            (assign name (if (= o "=") rhs (apply-op (string/slice o 0 -2) (var-value name) rhs))))
          (var-value name)))
      (shell-error (string src ": syntax error: operand expected (error token is \"" (t 1) "\")"))))
  (set unary
       (fn []
         (cond
           (op? "-") (do (++ pos) (- (unary)))
           (op? "+") (do (++ pos) (unary))
           (op? "!") (do (++ pos) (if (= 0 (unary)) 1 0))
           (op? "~") (do (++ pos) (bnot (unary)))
           (op? "++") (do (++ pos) (def name ((peek) 1)) (++ pos) (assign name (inc (var-value name))))
           (op? "--") (do (++ pos) (def name ((peek) 1)) (++ pos) (assign name (dec (var-value name))))
           (let [b (primary)]
             (if (op? "**") (do (++ pos) (apply-op "**" b (unary))) b)))))
  (defn level [n]
    (if (= n (length binary))
      (unary)
      (do
        (var a (level (inc n)))
        (while (and (peek) (= ((peek) 0) :op) (index-of ((peek) 1) (binary n)))
          (def o ((peek) 1))
          (++ pos)
          (set a (apply-op o a (level (inc n)))))
        a)))
  (set expr
       (fn []
         (def c (level 0))
         (if (op? "?")
           (do (++ pos)
             (def a (expr))
             (unless (op? ":") (shell-error (string src ": expected `:'")))
             (++ pos)
             (def b (expr))
             (if (not= c 0) a b))
           c)))
  (if (empty? toks)
    0
    (do
      (var v (expr))
      (while (op? ",") (++ pos) (set v (expr)))
      (when (peek) (shell-error (string src ": syntax error in expression (error token is \"" (string/join (map |(string ($ 1)) (slice toks pos)) " ") "\")")))
      v)))

# ------------------------------------------------------------------
# Braces

(defn- brace-alternatives
  "The alternatives of the brace group at `open` in `s`: [alts close] or nil."
  [s open]
  (var depth 0) (var i open) (var close nil)
  (def commas @[])
  (while (and (nil? close) (< i (length s)))
    (def c (s i))
    (cond
      (= c 92) (++ i)
      (= c 123) (++ depth)
      (= c 125) (do (-- depth) (when (= depth 0) (set close i)))
      (and (= c 44) (= depth 1)) (array/push commas i))
    (++ i))
  (when close
    (def inner (string/slice s (inc open) close))
    (if (empty? commas)
      (when-let [[a b step] (peg/match ~(* (<- (+ (* (? "-") (some (range "09"))) (range "az" "AZ"))) ".."
                                           (<- (+ (* (? "-") (some (range "09"))) (range "az" "AZ")))
                                           (? (* ".." (<- (* (? "-") (some (range "09")))))) -1) inner)]
        (def num (scan-number a))
        (def from (if num num (a 0)))
        (def to (if num (scan-number b) (b 0)))
        (when (and to (= (nil? num) (nil? (scan-number b))))
          (def step (math/abs (or (and step (scan-number step)) 1)))
          (def step (if (= step 0) 1 step))
          (def count (inc (math/floor (/ (math/abs (- to from)) step))))
          (when (> count max-brace-words)
            (shell-error (string "brace expansion {" inner "} would make " count " words, over the " max-brace-words)))
          (def width (if (and num (or (string/has-prefix? "0" a) (string/has-prefix? "-0" a)) (> (length a) 1)) (max (length a) (length b)) 0))
          (def out @[])
          (var x from)
          (while (if (<= from to) (<= x to) (>= x to))
            (array/push out (if num
                              (let [s (string (math/abs x)) pad (string/repeat "0" (max 0 (- width (length s)) (if (neg? x) 1 0)))]
                                (string (if (neg? x) "-" "") (if (neg? x) (string/slice pad 1) pad) s))
                              (string/from-bytes x)))
            (set x (if (<= from to) (+ x step) (- x step))))
          [out close]))
      [(let [cuts [open ;commas close]]
         (seq [k :range [0 (dec (length cuts))]] (string/slice s (inc (cuts k)) (cuts (inc k)))))
       close])))

(defn braces
  "A word's brace expansions: an array of words."
  [word]
  (var result nil)
  (eachp [pi part] word
    (when (and (nil? result) (= (part 0) :text))
      (def s (part 1))
      (var i 0)
      (while (and (nil? result) (< i (length s)))
        (when (= (s i) 92) (++ i))
        (when (= (get s i) 123)
          (when-let [[alts close] (brace-alternatives s i)]
            (def pre (string/slice s 0 i))
            (def post (string/slice s (inc close)))
            (set result
                 (seq [alt :in alts]
                   [;(slice word 0 pi) [:text (string pre alt post) false] ;(slice word (inc pi))]))))
        (++ i))))
  (if result
    (do
      (def out @[])
      (each w result
        (array/concat out (braces w))
        (when (> (length out) max-brace-words)
          (shell-error (string "brace expansion would make over " max-brace-words " words"))))
      out)
    @[word]))

# ------------------------------------------------------------------
# Parameters

(defn positional [sh] (sh :args))

(defn- special [sh name]
  (case name
    "?" (string (sh :status))
    "#" (string (length (sh :args)))
    "$" (string (sh :pid))
    "!" (if-let [j (sh :last-job)] (string j) "")
    "0" (or (sh :name) "bash")
    "-" (string (if (get-in sh [:opts :errexit]) "e" "") (if (get-in sh [:opts :nounset]) "u" "") "h")
    "@" (string/join (sh :args) " ")
    "*" (string/join (sh :args) (let [ifs (get-in sh [:vars "IFS"])] (if ifs (string/slice ifs 0 (min 1 (length ifs))) " ")))
    (if (peg/match ~(* (some (range "09")) -1) name)
      (get (sh :args) (dec (scan-number name)))
      (let [v (get-in sh [:vars name])] (if (indexed? v) (get v 0) v)))))

(defn param-value
  "The value of parameter `name`, nil when unset."
  [sh name]
  (special sh name))

(var- expand-segments nil)

(defn- pattern-of [sh word-src]
  (compile-pattern (map (fn [[text kind]] [text (not= kind :q)]) (expand-segments sh (parse/word-of-text word-src)))))

(defn- string-of [sh word-src]
  (string/join (map |($ 0) (expand-segments sh (parse/word-of-text word-src)))))

(defn- remove-affix [v toks op]
  (def n (length v))
  (case op
    "#" (or (some |(when (pattern-match? toks (string/slice v 0 $)) (string/slice v $)) (range 0 (inc n))) v)
    "##" (or (some |(when (pattern-match? toks (string/slice v 0 $)) (string/slice v $)) (range n -1 -1)) v)
    "%" (or (some |(when (pattern-match? toks (string/slice v $)) (string/slice v 0 $)) (range n -1 -1)) v)
    "%%" (or (some |(when (pattern-match? toks (string/slice v $)) (string/slice v 0 $)) (range 0 (inc n))) v)))

(defn- replace-pattern [sh v op arg]
  (def anchor (cond (string/has-prefix? "#" arg) :start (string/has-prefix? "%" arg) :end))
  (def arg (if anchor (string/slice arg 1) arg))
  (var slash nil)
  (var i 0)
  (while (and (nil? slash) (< i (length arg)))
    (case (arg i) 92 (++ i) 47 (set slash i))
    (++ i))
  (def toks (pattern-of sh (if slash (string/slice arg 0 slash) arg)))
  (def rep (if slash (string-of sh (string/slice arg (inc slash))) ""))
  (def out @"")
  (var at 0)
  (var done false)
  (def n (length v))
  (while (and (not done) (<= at n))
    (def ends (if (= anchor :end) [n] (range n (dec at) -1)))
    (def end (when (or (not= anchor :start) (= at 0))
               (find |(and (pattern-match? toks (string/slice v at $)) (or (> $ at) (not (empty? toks)))) ends)))
    (cond
      (and end (or (> end at) (= anchor :end) (= anchor :start)))
      (do (buffer/push out rep) (set at end)
        (when (or (not= op "//") anchor) (set done true))
        (when (and (= end at) (not done)) (when (< at n) (buffer/push out (v at))) (++ at)))
      (= anchor :start) (set done true)
      (do (when (< at n) (buffer/push out (v at))) (++ at))))
  (when (< at n) (buffer/push out (string/slice v at)))
  (string out))

(defn param
  "The expansion of a [:param name op arg quoted] part as a string."
  [sh part]
  (def [_ name op arg] part)
  (def v (special sh name))
  (def set? (not (nil? v)))
  (def null? (or (nil? v) (= v "")))
  (defn unbound []
    (when (and (get-in sh [:opts :nounset]) (not (index-of name ["@" "*"])))
      (shell-error (string name ": unbound variable"))))
  (case op
    nil (do (unless set? (unbound)) (or v ""))
    :length (if (index-of name ["@" "*"]) (string (length (sh :args)))
              (do (unless set? (unbound)) (string (length (or v "")))))
    ":-" (if null? (string-of sh arg) v)
    "-" (if set? v (string-of sh arg))
    ":=" (if null? (let [x (string-of sh arg)] (put (sh :vars) name x) x) v)
    "=" (if set? v (let [x (string-of sh arg)] (put (sh :vars) name x) x))
    ":+" (if null? "" (string-of sh arg))
    "+" (if set? (string-of sh arg) "")
    ":?" (if null? (shell-error (string name ": " (if (= arg "") "parameter null or not set" (string-of sh arg)))) v)
    "?" (if set? v (shell-error (string name ": " (if (= arg "") "parameter not set" (string-of sh arg)))))
    ":" (do (unless set? (unbound))
          (def v (or v ""))
          (def [o l] (let [parts (string/split ":" arg 0 2)] [(first parts) (get parts 1)]))
          (var off (arith sh o))
          (when (neg? off) (set off (max 0 (+ (length v) off))))
          (set off (min off (length v)))
          (def len (if l (arith sh l) (- (length v) off)))
          (def end (if (neg? len) (+ (length v) len) (min (length v) (+ off len))))
          (if (< end off) (shell-error (string l ": substring expression < 0")) (string/slice v off end)))
    (do (unless set? (unbound))
      (def v (or v ""))
      (if (index-of op ["/" "//"])
        (replace-pattern sh v op arg)
        (remove-affix v (pattern-of sh arg) op)))))

# ------------------------------------------------------------------
# Words

(defn- cmdsub [sh src]
  (def out ((sh :cmdsub) sh src))
  (when (> (length out) max-cmdsub-bytes)
    (shell-error (string "command substitution output is over the " max-cmdsub-bytes " bytes it may hold")))
  (string/trimr out "\n"))

(set expand-segments
     (fn [sh word &opt split-at]
       ```The segments [text kind] of a word: kind :q (quoted), :r (unquoted
       literal text) or :e (an unquoted expansion's text). With `split-at`, a
       quoted "$@" breaks the word between parameters (a [nil :break]).```
       (def segs @[])
       (var total 0)
       (each part word
         (def [kind val _ _ quoted] part)
         (def q (if (index-of kind [:param]) quoted (part 2)))
         (def [text k]
           (case kind
             :text [val :r]
             :lit [val :q]
             :tilde [(or (get-in sh [:vars "HOME"]) "~") :q]
             :param (if (and split-at q (= val "@") (nil? (part 2)))
                      (do (eachp [i a] (sh :args)
                            (when (pos? i) (array/push segs [nil :break]))
                            (array/push segs [a :q]))
                        (when (empty? (sh :args)) (array/push segs [nil :empty-at]))
                        [nil nil])
                      [(param sh part) (if q :q :e)])
             :cmdsub [(cmdsub sh val) (if (part 2) :q :e)]
             :arith [(string (arith sh (string-of sh val))) (if (part 2) :q :e)]))
         (when text
           (+= total (length text))
           (check-size total "an expanded word")
           (array/push segs [text k])))
       segs))

(defn word-string
  "A word expanded without splitting or globbing (an assignment's value,
  a redirection's target, a case subject); \"$@\" joins with spaces."
  [sh word]
  (string/join (keep |($ 0) (expand-segments sh word))))

(defn- split-fields
  "Fields from segments: each field an array of [text kind]."
  [sh segs]
  (def ifs (or (get-in sh [:vars "IFS"]) " \t\n"))
  (def fields @[])
  (var cur @[])
  (var has false)
  (defn end-field [] (when has (array/push fields cur)) (set cur @[]) (set has false))
  (each [text kind] segs
    (cond
      (= kind :break) (do (set has true) (end-field) (set has true))
      (= kind :empty-at) nil
      (= kind :e)
      (do (var start 0)
        (for i 0 (length text)
          (when (index-of (text i) (string/bytes ifs))
            (when (> i start) (array/push cur [(string/slice text start i) :e]) (set has true))
            (end-field)
            (set start (inc i))))
        (when (< start (length text)) (array/push cur [(string/slice text start) :e]) (set has true)))
      (do (array/push cur [text kind]) (set has true))))
  (end-field)
  fields)

(defn- glob-dir [dir]
  (try (sort (os/dir dir)) ([_] @[])))

(defn glob
  "The paths under `cwd` that the field's pattern matches, sorted; nil when
  none does."
  [cwd field]
  # Split the field into path components, keeping each segment's kind.
  (def comps @[@[]])
  (each [text kind] field
    (def pieces (string/split "/" text))
    (eachp [i p] pieces
      (when (pos? i) (array/push comps @[]))
      (unless (empty? p) (array/push (last comps) [p (not= kind :q)]))))
  (def absolute (= 47 (get-in field [0 0 0])))
  (var paths @[(if absolute "/" "")])
  (eachp [ci comp] comps
    (def last? (= ci (dec (length comps))))
    (def is-glob (some (fn [[t g]] (and g (glob-chars? t))) comp))
    (def next @[])
    (each base paths
      (def joiner (if (or (= base "") (string/has-suffix? "/" base)) "" "/"))
      (cond
        (empty? comp) (array/push next (if last? (string base "/") base))
        (not is-glob)
        (let [p (string base joiner (string/join (map |($ 0) comp)))]
          (when (or last? (os/stat (if (string/has-prefix? "/" p) p (string cwd "/" p)))) (array/push next p)))
        (let [toks (compile-pattern comp)
              dot (= 46 (get-in comp [0 0 0]))
              dir (if (= base "") cwd (if (string/has-prefix? "/" base) base (string cwd "/" base)))]
          (each name (glob-dir dir)
            (when (and (or dot (not= 46 (name 0))) (pattern-match? toks name))
              (def p (string base joiner name))
              (when (or last? (= :directory (os/stat (string dir "/" name) :mode)))
                (array/push next p)))))))
    (set paths next))
  (def found (if (some (fn [c] (some (fn [[t g]] (and g (glob-chars? t))) c)) comps)
               (filter |(os/stat (if (string/has-prefix? "/" $) $ (string cwd "/" $))) paths)
               @[]))
  (unless (empty? found) (sort found)))

(defn words
  "Expand command words to their fields (strings)."
  [sh ws]
  (def out @[])
  (each w ws
    (each bw (braces w)
      (each field (split-fields sh (expand-segments sh bw true))
        (def text (string/join (map |($ 0) field)))
        (if-let [g (and (not (get-in sh [:opts :noglob]))
                        (some (fn [[t k]] (and (not= k :q) (glob-chars? t))) field)
                        (glob (sh :cwd) field))]
          (array/concat out g)
          (array/push out text)))))
  out)

(defn pattern
  "A word as a shell pattern (case items, [[ == ]]): its quoted parts literal."
  [sh word]
  (compile-pattern (map (fn [[t k]] [t (not= k :q)]) (keep |(when ($ 0) $) (expand-segments sh word)))))

(defn heredoc
  "A here-document's body expanded (unless its delimiter was quoted)."
  [sh hd]
  (def body (hd :body))
  (if (hd :quoted) (string/join (map |($ 1) body)) (word-string sh body)))
