# POSIX regular expressions for the built-in shell's grep and sed: basic
# (BRE: \( \) \{ \} \| \+ \? are the operators) and extended (ERE) syntax,
# bracket expressions with ranges and [:class:] names, anchors, \< \> \b
# word boundaries, \w \W \s \S \d escapes, back-references and
# case-insensitive matching. `^` and `$` hold at the text's ends only, or
# at every line's with :multiline (sed's M flag). With :perl (jq's
# Oniguruma regexes) an ERE also takes `(?:...)`, named groups
# `(?<name>...)`, look-ahead `(?=...)` `(?!...)`, look-behind `(?<=...)`
# `(?<!...)`, lazy repeats (`*?` `+?` `??` `{n,m}?`) and `\A` `\z` `\Z`,
# and `$` also holds before a final newline, as Perl's does; inline
# options (`(?i)`, `(?-i)`, `(?s)`, `(?m)`, `(?x)` to the end of the group,
# or `(?i:...)` for the group) turn case folding, `.` matching a newline,
# `^` and `$` at every line and blanks and `#` comments being ignored on and
# off, as Oniguruma's Perl syntax does. A backtracking
# matcher; a repeat of one character, class or `.` is matched by counting,
# so a long line does not recurse per character. Alternation is
# leftmost-first, as pa-shell's regex crate is, not POSIX's leftmost-longest.

(def- classes
  {"alpha" |(or (<= 97 $ 122) (<= 65 $ 90)) "digit" |(<= 48 $ 57)
   "alnum" |(or (<= 97 $ 122) (<= 65 $ 90) (<= 48 $ 57)) "upper" |(<= 65 $ 90) "lower" |(<= 97 $ 122)
   "space" |(index-of $ [32 9 10 11 12 13]) "blank" |(index-of $ [32 9]) "punct" |(or (<= 33 $ 47) (<= 58 $ 64) (<= 91 $ 96) (<= 123 $ 126))
   "xdigit" |(or (<= 48 $ 57) (<= 97 $ 102) (<= 65 $ 70)) "cntrl" |(or (< $ 32) (= $ 127))
   "print" |(<= 32 $ 126) "graph" |(<= 33 $ 126)})

(defn- word-char? [c] (and c (or (<= 97 c 122) (<= 65 c 90) (<= 48 c 57) (= c 95))))
(defn- lower [c] (if (<= 65 c 90) (+ c 32) c))

(defn- parse-bracket
  "A bracket expression from `i` (just past `[`): [node next-i]."
  [pat i]
  (var i i)
  (def negated (= (get pat i) 94))
  (when negated (++ i))
  (def tests @[])
  (var first true)
  (while (or first (not= (get pat i) 93))
    (when (nil? (get pat i)) (error "regex: unterminated ["))
    (set first false)
    (def c (pat i))
    (cond
      (and (= c 91) (= (get pat (inc i)) 58))
      (let [end (or (string/find ":]" pat i) (error "regex: unterminated [:class:]"))
            name (string/slice pat (+ i 2) end)]
        (array/push tests (or (classes name) (errorf "regex: unknown class [:%s:]" name)))
        (set i (+ end 2)))
      (and (= (get pat (inc i)) 45) (get pat (+ i 2)) (not= (get pat (+ i 2)) 93))
      (let [lo c hi (pat (+ i 2))]
        (array/push tests |(<= lo $ hi))
        (+= i 3))
      (do (array/push tests (fn [x] (= x c))) (++ i))))
  [[:class negated tests] (inc i)])

(defn- parse
  ```The syntax tree of `pat`; `ere` selects extended syntax, `perl` jq's
  additions to it; `icase` and `multiline` are the options an inline
  option starts from.```
  [pat ere &opt perl icase multiline]
  (var i 0)
  # The inline options in force: nil until one is given, then
  # {:icase :dotall :multiline :x}; each atom parsed under them is wrapped
  # in [:flags options atom].
  (var options nil)
  (var ngroups 0)
  (def names @{})
  (def n (length pat))
  (defn op? [s]
    # Whether an operator is at i: bare in ERE, escaped in BRE.
    (if ere
      (and (= (get pat i) (s 0)) (not= s "\\"))
      (and (= (get pat i) 92) (= (get pat (inc i)) (s 0)))))
  (defn op-len [] (if ere 1 2))
  (var parse-alt nil)
  (defn parse-atom []
    (def c (pat i))
    (cond
      (op? "(") (do (+= i (op-len))
                  # With perl, `(?:...)` groups without capturing,
                  # `(?<name>...)` captures under a name, `(?=` `(?!`
                  # `(?<=` `(?<!` look around (jq's regexes), and `(?i)` or
                  # `(?i-s:...)` give options: [on off close-char end].
                  (def given (when (and perl (= (get pat i) 63))
                               (def m (peg/match ~(* "?" (<- (any (set "imsx"))) (+ (* "-" (<- (any (set "imsx")))) (constant ""))
                                                     (<- (set ":)")) ($))
                                                 pat i))
                               (when (and m (not (and (empty? (m 0)) (empty? (m 1))))) m)))
                  (def ext (when (and perl (= (get pat i) 63))
                             (def two (string/slice pat (inc i) (min n (+ i 3))))
                             (cond
                               given :options
                               (string/has-prefix? ":" two) (do (+= i 2) :plain)
                               (string/has-prefix? "=" two) (do (+= i 2) :ahead)
                               (string/has-prefix? "!" two) (do (+= i 2) :not-ahead)
                               (= "<=" two) (do (+= i 3) :behind)
                               (= "<!" two) (do (+= i 3) :not-behind)
                               (string/has-prefix? "<" two) :named
                               (error "regex: unknown group (?"))))
                  (def named (when (= ext :named)
                               (def close (or (string/find ">" pat i) (error "regex: unterminated group name")))
                               (def name (string/slice pat (+ i 2) close))
                               (set i (inc close))
                               name))
                  # An option group's options: those in force with its own
                  # letters turned on, and after a `-` off.
                  (def outer options)
                  (when given
                    (def [on off _ end] given)
                    (def next @{:icase (if outer (outer :icase) (truthy? icase)) :dotall (if outer (outer :dotall) false)
                                :multiline (if outer (outer :multiline) (truthy? multiline)) :x (if outer (outer :x) false)})
                    (each [letters value] [[on true] [off false]]
                      (each c letters (put next (case c 105 :icase 115 :dotall 109 :multiline 120 :x) value)))
                    (set options (table/to-struct next))
                    (set i end))
                  (if (and given (= (given 2) ")"))
                    # `(?i)`: the options hold to the end of the enclosing group.
                    [:seq @[]]
                    (do
                      (def g (when (index-of ext [nil :named]) (++ ngroups)))
                      (when named (put names g named))
                      (def inner (parse-alt))
                      (unless (op? ")") (error "regex: unmatched ("))
                      (+= i (op-len))
                      (set options outer)
                      (case ext
                        :options inner
                        :plain inner
                        :ahead [:look true false inner]
                        :not-ahead [:look false false inner]
                        :behind [:look true true inner]
                        :not-behind [:look false true inner]
                        [:group g inner]))))
      (= c 46) (do (++ i) [:any])
      (= c 91) (let [[node next] (parse-bracket pat (inc i))] (set i next) node)
      (and (= c 94) (= i 0)) (do (++ i) [:bol])
      (and (= c 94) ere) (do (++ i) [:bol])
      (and (= c 36) (or ere (= i (dec n)) (and (not ere) (= (get pat (inc i)) 92) (index-of (get pat (+ i 2)) [41 124]))))
      (do (++ i) (if perl [:end-or-final-newline] [:eol]))
      (= c 92)
      (let [e (get pat (inc i))]
        (+= i 2)
        (cond
          (nil? e) (error "regex: trailing backslash")
          (<= 49 e 57) [:backref (- e 48)]
          (= e 60) [:wstart] (= e 62) [:wend] (= e 98) [:wbound]
          (= e 119) [:class false [word-char?]] (= e 87) [:class true [word-char?]]
          (= e 115) [:class false [(classes "space")]] (= e 83) [:class true [(classes "space")]]
          (= e 100) [:class false [(classes "digit")]] (= e 68) [:class true [(classes "digit")]]
          (= e 110) [:char 10] (= e 116) [:char 9]
          (and perl (= e 65)) [:start]
          (and perl (= e 122)) [:end]
          (and perl (= e 90)) [:end-or-final-newline]
          # GNU's buffer anchors.
          (and (not perl) (= e 96)) [:start]
          (and (not perl) (= e 39)) [:end]
          [:char e]))
      (do (++ i) [:char c])))
  (defn parse-quant [atom]
    (var node atom)
    (var going true)
    (while (and going (< i n))
      (cond
        (= (get pat i) 42) (do (++ i) (set node [:repeat node 0 nil]))
        (op? "+") (do (+= i (op-len)) (set node [:repeat node 1 nil]))
        (op? "?") (do (+= i (op-len)) (set node [:repeat node 0 1]))
        (op? "{")
        (let [start (+ i (op-len))
              close (if ere "}" "\\}")
              end (or (string/find close pat start) (error "regex: unterminated {"))
              body (string/slice pat start end)
              [lo hi] (let [parts (string/split "," body)]
                        [(scan-number (first parts))
                         (if (= 1 (length parts)) (scan-number (first parts))
                           (if (= (parts 1) "") nil (scan-number (parts 1))))])]
          (unless lo (errorf "regex: bad interval {%s}" body))
          (set i (+ end (length close)))
          (set node [:repeat node lo hi]))
        (set going false))
      # A `?` after a repeat makes it lazy (perl).
      (when (and going perl (= (get node 0) :repeat) (= (get pat i) 63) (not (get node 4)))
        (++ i)
        (set node [:repeat (node 1) (node 2) (node 3) true])))
    node)
  (defn skip-extended []
    # Under (?x), blanks and `#` comments are not part of the pattern.
    (when (and options (options :x))
      (var going true)
      (while going
        (def c (get pat i))
        (cond
          (index-of c [32 9 10 13 12 11]) (++ i)
          (= c 35) (set i (or (string/find "\n" pat i) n))
          (set going false)))))
  (defn parse-seq []
    (def items @[])
    (skip-extended)
    (while (and (< i n) (not (op? "|")) (not (op? ")")))
      (def atom (parse-quant (parse-atom)))
      (array/push items (if options [:flags options atom] atom))
      (skip-extended))
    [:seq items])
  (set parse-alt
       (fn []
         (def alts @[(parse-seq)])
         (while (and (< i n) (op? "|"))
           (+= i (op-len))
           (array/push alts (parse-seq)))
         (if (= 1 (length alts)) (first alts) [:alt alts])))
  (def tree (parse-alt))
  (when (< i n) (error "regex: unmatched )"))
  {:tree tree :groups ngroups :names names})

(defn compile
  ```Compile a POSIX regular expression: :extended for ERE (else BRE), :icase
  to ignore case, :multiline for `^` and `$` at every line (and, POSIX's
  REG_NEWLINE, `.` and `[^...]` never matching a newline), :perl for jq's
  additions to ERE. Raises "regex: ..." for a malformed pattern.```
  [pat &named extended icase multiline perl]
  (merge (parse pat (or extended perl) perl icase multiline) {:icase icase :multiline multiline :perl perl
                                                        :newline-lists (and multiline (not perl))}))

(defn compile-all
  ```One matcher for any of `patterns`: :extended or :fixed syntax (else
  basic), :icase, :word (a match neither preceded nor followed by a word
  character, as grep -w) and :line (the whole line, as grep -x).```
  [patterns &named extended fixed icase word line]
  (var groups 0)
  (def trees
    (seq [p :in patterns]
      (if fixed
        [:seq (map |[:char $] p)]
        (let [c (parse p extended)]
          (set groups (max groups (c :groups)))
          (c :tree)))))
  (def tree (if (= 1 (length trees)) (first trees) [:alt trees]))
  (def tree (cond line [:seq [[:bol] tree [:eol]]]
                  word [:seq [[:not-word-before] tree [:not-word-after]]]
                  tree))
  {:tree tree :groups groups :icase icase})

(defn- single-test
  ```A test for one character when `node` matches exactly one, else nil;
  with `dotall` `.` matches a newline too, with `hat-newline` a `[^...]`
  list never does.```
  [node icase dotall hat-newline]
  (case (node 0)
    :char (let [c (node 1)] (if icase (fn [x] (= (lower x) (lower c))) (fn [x] (= x c))))
    :any (if dotall (fn [x] true) (fn [x] (not= x 10)))
    :class (let [[_ neg tests] node]
             (fn [x] (def hit (or (some |($ x) tests) (and icase (some |($ (lower x)) tests))
                                  (and icase (<= 97 x 122) (some |($ (- x 32)) tests))))
               (if neg (not (or hit (and hat-newline (= x 10)))) (truthy? hit))))
    nil))

(defn- match-at
  "Whether the tree matches `s` at `i`; `k` continues with the end position."
  [re s i caps]
  (var icase (re :icase))
  (var multiline (re :multiline))
  # POSIX's `.` matches a newline (sed's pattern space holds them) unless
  # sed's M flag says otherwise, which also keeps `[^...]` off newlines;
  # jq's `.` matches one only under (?s).
  (def newline-lists (re :newline-lists))
  (var dotall (and (not (re :perl)) (not newline-lists)))
  (defn set-options [[c l d]] (set icase c) (set multiline l) (set dotall d))
  (var m nil)
  (set m
       (fn [node i k]
         (case (node 0)
           :seq (let [items (node 1)]
                  (defn step [j at] (if (= j (length items)) (k at) (m (items j) at |(step (inc j) $))))
                  (step 0 i))
           :alt (some |(m $ i k) (node 1))
           :group (let [g (node 1) old (caps g)]
                    (or (m (node 2) i (fn [e] (def prev (caps g)) (put caps g [i e]) (or (k e) (do (put caps g prev) false))))
                        (do (put caps g old) false)))
           :bol (and (or (= i 0) (and multiline (= (get s (dec i)) 10))) (k i))
           :eol (and (or (= i (length s)) (and multiline (= (get s i) 10))) (k i))
           # Inline options hold for the atom; what follows it runs under
           # the options around it.
           :flags (let [[_ o inner] node
                        mine [(o :icase) (o :multiline) (o :dotall)]
                        outer [icase multiline dotall]]
                    (set-options mine)
                    (def hit (m inner i (fn [e] (set-options outer) (def r (k e)) (set-options mine) r)))
                    (set-options outer)
                    hit)
           :start (and (= i 0) (k i))
           :end (and (= i (length s)) (k i))
           :end-or-final-newline (and (or (= i (length s)) (and (or multiline (= i (dec (length s)))) (= (get s i) 10)))
                                      (k i))
           # Look-ahead matches from here; look-behind from any earlier
           # start that ends here.
           :look (let [[_ want behind inner] node
                       hit (if behind
                             (do (var j i) (var found false)
                               (while (and (not found) (>= j 0))
                                 (set found (m inner j |(= $ i)))
                                 (-- j))
                               found)
                             (m inner i (fn [_] true)))]
                   (and (= want (truthy? hit)) (k i)))
           :wstart (and (word-char? (get s i)) (not (word-char? (get s (dec i)))) (k i))
           :wend (and (not (word-char? (get s i))) (word-char? (get s (dec i))) (k i))
           :not-word-before (and (not (word-char? (get s (dec i)))) (k i))
           :not-word-after (and (not (word-char? (get s i))) (k i))
           :wbound (and (not= (word-char? (get s i)) (word-char? (get s (dec i)))) (k i))
           :backref (let [c (caps (node 1))]
                      (if (nil? c) false
                        (let [sub (string/slice s (c 0) (c 1)) e (+ i (length sub))]
                          (and (<= e (length s))
                               (if icase (= (string/ascii-lower sub) (string/ascii-lower (string/slice s i e)))
                                 (= sub (string/slice s i e)))
                               (k e)))))
           :repeat (let [[_ inner lo hi lazy] node]
                     (if-let [t (single-test inner icase dotall newline-lists)]
                       # Count how far one character repeats, then back off
                       # (or, lazy, go forward from the fewest).
                       (do (var n 0)
                         (while (and (or (nil? hi) (< n hi)) (< (+ i n) (length s)) (t (s (+ i n)))) (++ n))
                         (var ok false)
                         (if lazy
                           (do (var j lo) (while (and (not ok) (<= j n)) (set ok (k (+ i j))) (++ j)))
                           (do (var j n) (while (and (not ok) (>= j lo)) (set ok (k (+ i j))) (-- j))))
                         ok)
                       (do
                         (defn rep [count at]
                           (defn more [] (and (or (nil? hi) (< count hi))
                                              (m inner at (fn [e] (and (> e at) (rep (inc count) e))))))
                           (defn enough [] (and (>= count lo) (k at)))
                           (if lazy (or (enough) (more)) (or (more) (enough))))
                         (rep 0 i))))
           (let [t (single-test node icase dotall newline-lists)]
             (and (< i (length s)) (t (s i)) (k (inc i)))))))
  (var end nil)
  (when (m (re :tree) i (fn [e] (set end e) true)) end))

(defn find
  ```The first match of `re` in `s` at or after `start`: {:start :end
  :groups [[start end] or nil ...]}, or nil.```
  [re s &opt start]
  (var at (or start 0))
  (var found nil)
  (while (and (not found) (<= at (length s)))
    (def caps @{})
    (when-let [e (match-at re s at caps)]
      (set found {:start at :end e :groups (map |(caps $) (range 1 (inc (re :groups))))}))
    (++ at))
  found)
