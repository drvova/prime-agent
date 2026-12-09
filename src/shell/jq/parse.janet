# jq's language for the built-in `jq`: the lexer and the parser, which give
# the syntax tree src/shell/jq/eval runs. Precedence, loosest first, is
# jq 1.7's: `|` (and the `as`, `def` and `label` forms, which take the rest
# of the pipe), `,`, `//`, the assignments, `or`, `and`, the comparisons,
# `+ -`, `* / %`, unary `-`, then a term and its suffixes (`.name`, `[...]`,
# `?`).
#
# Nodes are tuples: [:id] [:recurse] [:lit v] [:str parts fmt] [:format name]
# [:index t k] [:slice t from to] [:iter t] [:try body handler] [:pipe a b]
# [:comma a b] [:alt a b] [:and a b] [:or a b] [:neg a] [:op op a b]
# [:assign op lhs rhs] [:array body] [:object entries] [:if branches else]
# [:reduce src pattern init update] [:foreach src pattern init update extract]
# [:as src patterns body] [:var name] [:call name args] [:def def body]
# [:label name body] [:break name]. A def is {:name :params :body}; a
# pattern [:pvar name], [:parr items] or [:pobj [[key-node pattern] ...]].

(import ./value :as v)

(def- keywords
  {"def" true "if" true "then" true "elif" true "else" true "end" true "as" true "reduce" true
   "foreach" true "try" true "catch" true "label" true "import" true "include" true
   "and" true "or" true "__loc__" true})

(defn- syntax [msg] (v/fail (string "syntax error: " msg)))

(defn- ident-start? [c] (and c (or (<= 97 c 122) (<= 65 c 90) (= c 95))))
(defn- ident-char? [c] (and c (or (ident-start? c) (<= 48 c 57))))

(def- operators
  # Longest first.
  ["?//" "//=" "|=" "+=" "-=" "*=" "/=" "%=" "==" "!=" "<=" ">=" "//" ".."
   "." "[" "]" "{" "}" "(" ")" "|" "," ":" ";" "=" "<" ">" "+" "-" "*" "/" "%" "?"])

(var- lex nil)

(defn- lex-string
  ```A string literal at `i` (its opening quote): [[:string parts] next-i],
  parts being strings and token lists of interpolations.```
  [src i]
  (var i (inc i))
  (def parts @[])
  (def buf @"")
  (def n (length src))
  (while (not= (get src i) 34)
    (def c (get src i))
    (cond
      (nil? c) (syntax "unterminated string")
      (= c 92)
      (let [e (get src (inc i))]
        (case e
          40 (do (when (not (empty? buf)) (array/push parts (string buf)) (buffer/clear buf))
               (def [toks next] (lex src (+ i 2) true))
               (array/push parts toks)
               (set i next))
          (do (+= i 2)
            (case e
              34 (buffer/push buf "\"") 92 (buffer/push buf "\\") 47 (buffer/push buf "/")
              98 (buffer/push buf "\b") 102 (buffer/push buf "\f") 110 (buffer/push buf "\n")
              114 (buffer/push buf "\r") 116 (buffer/push buf "\t")
              117 (let [h (scan-number (string/slice src i (min n (+ i 4))) 16)]
                    (unless h (syntax "invalid \\u escape"))
                    (+= i 4)
                    (if (and (<= 0xD800 h 0xDBFF) (= (get src i) 92) (= (get src (inc i)) 117))
                      (let [lo (scan-number (string/slice src (+ i 2) (min n (+ i 6))) 16)]
                        (+= i 6)
                        (buffer/push buf (v/codepoint (+ 0x10000 (blshift (- h 0xD800) 10) (- lo 0xDC00)))))
                      (buffer/push buf (v/codepoint h))))
              (syntax (string "invalid escape \\" (string/from-bytes (or e 32))))))))
      (do (buffer/push-byte buf c) (++ i))))
  (when (not (empty? buf)) (array/push parts (string buf)))
  [[:string parts] (inc i)])

(set lex
  (fn [src i in-interp]
    (def toks @[])
    (var i i)
    (var depth 0)
    (var done false)
    (def n (length src))
    (while (not done)
      (def c (get src i))
      (cond
        (nil? c) (if in-interp (syntax "unterminated string interpolation") (set done true))
        (index-of c [32 9 10 13]) (++ i)
        (= c 35) (while (and (< i n) (not= (src i) 10)) (++ i))
        (= c 34) (let [[t next] (lex-string src i)] (array/push toks t) (set i next))
        (or (<= 48 c 57) (and (= c 46) (<= 48 (or (get src (inc i)) 0) 57)))
        (let [m (peg/match ~(<- (* (+ (* (some (range "09")) (? (* "." (any (range "09"))))) (* "." (some (range "09"))))
                                   (? (* (set "eE") (? (set "+-")) (some (range "09"))))))
                           src i)
              t (m 0)]
          (array/push toks [:num (v/number-of-text (if (string/has-prefix? "." t) (string "0" t) t))])
          (+= i (length t)))
        (and (= c 46) (ident-start? (get src (inc i))))
        (let [m ((peg/match ~(<- (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__")))) src (inc i)) 0)]
          (array/push toks [:field m])
          (+= i (inc (length m))))
        (and (= c 36) (ident-start? (get src (inc i))))
        (let [m ((peg/match ~(<- (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__")) (any (* "::" (some (range "az" "AZ" "09" "__")))))) src (inc i)) 0)]
          (array/push toks [:var m])
          (+= i (inc (length m))))
        (and (= c 64) (ident-start? (get src (inc i))))
        (let [m ((peg/match ~(<- (some (range "az" "AZ" "09" "__"))) src (inc i)) 0)]
          (array/push toks [:format m])
          (+= i (inc (length m))))
        (ident-start? c)
        (let [m ((peg/match ~(<- (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__")) (any (* "::" (some (range "az" "AZ" "09" "__")))))) src i) 0)]
          (array/push toks (if (keywords m) [:kw m] [:ident m]))
          (+= i (length m)))
        (let [op (find |(= $ (string/slice src i (min n (+ i (length $))))) operators)]
          (unless op (syntax (string "unexpected character '" (string/from-bytes c) "'")))
          (cond
            (and in-interp (= op "(")) (++ depth)
            (and in-interp (= op ")") (= depth 0)) (set done true)
            (and in-interp (= op ")")) (-- depth))
          (unless done (array/push toks [:op op]))
          (+= i (length op)))))
    [toks i]))

(defn- parser [toks]
  (var pos 0)
  (defn peek [&opt k] (get toks (+ pos (or k 0))))
  (defn at-op? [op &opt k] (= (peek k) [:op op]))
  (defn at-kw? [kw] (= (peek) [:kw kw]))
  (defn near [] (if-let [t (peek)] (string "'" (t 1) "'") "the end of the filter"))
  (defn expect-op [op] (unless (at-op? op) (syntax (string "expected '" op "' before " (near)))) (++ pos))
  (defn expect-kw [kw] (unless (at-kw? kw) (syntax (string "expected '" kw "' before " (near)))) (++ pos))
  (var parse-pipe nil)
  (var parse-postfix nil)
  (var parse-alt nil)
  (defn string-node [parts fmt]
    [:str (map |(if (string? $) $ (((parser $) :expr) :tree)) parts) fmt])
  (defn parse-pattern []
    (def t (peek))
    (cond
      (= (t 0) :var) (do (++ pos) [:pvar (t 1)])
      (at-op? "[") (do (++ pos)
                     (def items @[(parse-pattern)])
                     (while (at-op? ",") (++ pos) (array/push items (parse-pattern)))
                     (expect-op "]")
                     [:parr (tuple ;items)])
      (at-op? "{") (do (++ pos)
                     (def entries @[])
                     (var going true)
                     (while going
                       (def k (peek))
                       (++ pos)
                       (def entry
                         (case (k 0)
                           :var (if (at-op? ":")
                                  (do (++ pos) [[:lit (k 1)] (parse-pattern) (k 1)])
                                  [[:lit (k 1)] nil (k 1)])
                           :ident (do (expect-op ":") [[:lit (k 1)] (parse-pattern)])
                           :kw (do (expect-op ":") [[:lit (k 1)] (parse-pattern)])
                           :string (do (expect-op ":") [(string-node (k 1) nil) (parse-pattern)])
                           :op (if (= (k 1) "(")
                                 (let [e (parse-pipe)] (expect-op ")") (expect-op ":") [e (parse-pattern)])
                                 (syntax (string "unexpected '" (k 1) "' in an object pattern")))
                           (syntax "unexpected token in an object pattern")))
                       (array/push entries entry)
                       (if (at-op? ",") (++ pos) (set going false)))
                     (expect-op "}")
                     [:pobj (tuple ;entries)])
      (syntax (string "expected a pattern before " (near)))))
  (defn parse-def []
    (expect-kw "def")
    (def name (let [t (peek)] (unless (index-of (t 0) [:ident :kw]) (syntax "expected a function name")) (++ pos) (t 1)))
    (def params @[])
    (when (at-op? "(")
      (++ pos)
      (var going true)
      (while going
        (def t (peek))
        (++ pos)
        (case (t 0)
          :var (array/push params (string "$" (t 1)))
          :ident (array/push params (t 1))
          :kw (array/push params (t 1))
          (syntax "expected a parameter"))
        (if (at-op? ";") (++ pos) (set going false)))
      (expect-op ")"))
    (expect-op ":")
    (def body (parse-pipe))
    (expect-op ";")
    {:name name :params (tuple ;params) :body body})
  (defn parse-object []
    (def entries @[])
    (while (not (at-op? "}"))
      (def t (peek))
      (++ pos)
      (def entry
        (case (t 0)
          :var (if (= (t 1) "__loc__") (syntax "$__loc__ is not supported")
                 [[:lit (t 1)] [:var (t 1)]])
          :ident (if (at-op? ":") (do (++ pos) [[:lit (t 1)] (parse-alt true)]) [[:lit (t 1)] [:index [:id] [:lit (t 1)]]])
          :kw (if (at-op? ":") (do (++ pos) [[:lit (t 1)] (parse-alt true)]) [[:lit (t 1)] [:index [:id] [:lit (t 1)]]])
          :num (do (expect-op ":") [[:lit (t 1)] (parse-alt true)])
          :string (let [k (string-node (t 1) nil)]
                    (if (at-op? ":") (do (++ pos) [k (parse-alt true)]) [k [:index [:id] k]]))
          :format (let [s (peek)]
                    (unless (= (get s 0) :string) (syntax "expected a string after a format in an object key"))
                    (++ pos)
                    (def k (string-node (s 1) (t 1)))
                    (if (at-op? ":") (do (++ pos) [k (parse-alt true)]) [k [:index [:id] k]]))
          :op (if (= (t 1) "(")
                (let [k (parse-pipe)] (expect-op ")") (expect-op ":") [k (parse-alt true)])
                (syntax (string "unexpected '" (t 1) "' in an object")))
          (syntax "unexpected token in an object")))
      (array/push entries entry)
      (if (at-op? ",") (++ pos) (unless (at-op? "}") (syntax (string "expected ',' or '}' before " (near))))))
    (++ pos)
    [:object (tuple ;entries)])
  (defn parse-primary []
    (def t (peek))
    (when (nil? t) (syntax "unexpected end of the filter"))
    (++ pos)
    (case (t 0)
      :num [:lit (t 1)]
      :string (string-node (t 1) nil)
      :format (if (= (get (peek) 0) :string)
                (let [s (peek)] (++ pos) (string-node (s 1) (t 1)))
                [:format (t 1)])
      :field [:index [:id] [:lit (t 1)]]
      :var (if (= (t 1) "__loc__") [:lit (v/make-obj [["file" "<stdin>"] ["line" 1]])] [:var (t 1)])
      :ident (let [name (t 1) args @[]]
               (when (and (index-of name ["true" "false" "null"]) (not (at-op? "(")))
                 (break [:lit (case name "true" true "false" false :null)]))
               (when (and (= name "break") (= (get (peek) 0) :var))
                 (++ pos)
                 (break [:break ((peek -1) 1)]))
               (when (at-op? "(")
                 (++ pos)
                 (array/push args (parse-pipe))
                 (while (at-op? ";") (++ pos) (array/push args (parse-pipe)))
                 (expect-op ")"))
               [:call name (tuple ;args)])
      :kw (case (t 1)
            "if" (let [branches @[]]
                   (def c (parse-pipe)) (expect-kw "then") (def th (parse-pipe))
                   (array/push branches [c th])
                   (while (at-kw? "elif")
                     (++ pos)
                     (def c (parse-pipe)) (expect-kw "then") (def th (parse-pipe))
                     (array/push branches [c th]))
                   (def otherwise (when (at-kw? "else") (++ pos) (parse-pipe)))
                   (expect-kw "end")
                   [:if (tuple ;branches) otherwise])
            "try" (let [body (parse-postfix false)
                        handler (when (at-kw? "catch") (++ pos) (parse-postfix false))]
                    [:try body handler])
            "reduce" (let [src (parse-postfix false)]
                       (expect-kw "as")
                       (def pat (parse-pattern))
                       (expect-op "(") (def init (parse-pipe)) (expect-op ";") (def upd (parse-pipe)) (expect-op ")")
                       [:reduce src pat init upd])
            "foreach" (let [src (parse-postfix false)]
                        (expect-kw "as")
                        (def pat (parse-pattern))
                        (expect-op "(") (def init (parse-pipe)) (expect-op ";") (def upd (parse-pipe))
                        (def extract (when (at-op? ";") (++ pos) (parse-pipe)))
                        (expect-op ")")
                        [:foreach src pat init upd extract])
            "label" (let [l (peek)]
                      (unless (= (get l 0) :var) (syntax "expected $name after label"))
                      (++ pos)
                      (expect-op "|")
                      [:label (l 1) (parse-pipe)])
            "def" (do (-- pos) (let [d (parse-def)] [:def d (parse-pipe)]))
            (syntax (string "unexpected '" (t 1) "'")))
      :op (case (t 1)
            "." (if (= (get (peek) 0) :string)
                  (let [s (peek)] (++ pos) [:index [:id] (string-node (s 1) nil)])
                  [:id])
            ".." [:recurse]
            "(" (let [e (parse-pipe)] (expect-op ")") e)
            "[" (if (at-op? "]") (do (++ pos) [:array nil])
                  (let [e (parse-pipe)] (expect-op "]") [:array e]))
            "{" (parse-object)
            "-" [:neg (parse-postfix true)]
            (syntax (string "unexpected '" (t 1) "'")))
      (syntax "unexpected token")))
  (defn parse-suffixes [term]
    (var term term)
    (var going true)
    (while going
      (def t (peek))
      (cond
        (= (get t 0) :field) (do (++ pos) (set term [:index term [:lit (t 1)]]))
        (and (at-op? ".") (= (get (peek 1) 0) :string)) (do (+= pos 2) (set term [:index term (string-node ((peek -1) 1) nil)]))
        (and (at-op? ".") (at-op? "[" 1)) (++ pos)
        (at-op? "[")
        (do (++ pos)
          (cond
            (at-op? "]") (do (++ pos) (set term [:iter term]))
            (at-op? ":") (do (++ pos) (def to (parse-pipe)) (expect-op "]") (set term [:slice term nil to]))
            (let [k (parse-pipe)]
              (if (at-op? ":")
                (do (++ pos)
                  (def to (if (at-op? "]") nil (parse-pipe)))
                  (expect-op "]")
                  (set term [:slice term k to]))
                (do (expect-op "]") (set term [:index term k]))))))
        (at-op? "?") (do (++ pos) (set term [:try term nil]))
        (set going false)))
    term)
  (set parse-postfix
       (fn [allow-as]
         (def term (parse-suffixes (parse-primary)))
         (if (and allow-as (at-kw? "as"))
           (do (++ pos)
             # `?//` gives alternative patterns, tried in turn.
             (def pats @[(parse-pattern)])
             (while (at-op? "?//") (++ pos) (array/push pats (parse-pattern)))
             (expect-op "|")
             [:as term (if (= 1 (length pats)) (first pats) [:palt (tuple ;pats)]) (parse-pipe)])
           term)))
  (defn binary [next ops make]
    (fn []
      (var lhs (next))
      (while (some |(at-op? $) ops)
        (def op ((peek) 1))
        (++ pos)
        (set lhs (make op lhs (next))))
      lhs))
  (def parse-mul (binary |(parse-postfix true) ["*" "/" "%"] (fn [op a b] [:op op a b])))
  (def parse-add (binary parse-mul ["+" "-"] (fn [op a b] [:op op a b])))
  (defn parse-cmp []
    (def lhs (parse-add))
    (if-let [op (find |(at-op? $) ["==" "!=" "<=" ">=" "<" ">"])]
      (do (++ pos) [:op op lhs (parse-add)])
      lhs))
  (defn parse-and []
    (var lhs (parse-cmp))
    (while (at-kw? "and") (++ pos) (set lhs [:and lhs (parse-cmp)]))
    lhs)
  (defn parse-or []
    (var lhs (parse-and))
    (while (at-kw? "or") (++ pos) (set lhs [:or lhs (parse-and)]))
    lhs)
  (defn parse-assign []
    (def lhs (parse-or))
    (if-let [op (find |(at-op? $) ["=" "|=" "+=" "-=" "*=" "/=" "%=" "//="])]
      (do (++ pos) [:assign op lhs (parse-alt false)])
      lhs))
  (set parse-alt
       # In an object's value (`in-object`), `|` chains but `,` ends the value.
       (fn [in-object]
         (def lhs (parse-assign))
         (def node (if (at-op? "//") (do (++ pos) [:alt lhs (parse-alt false)]) lhs))
         (if (and in-object (at-op? "|"))
           (do (++ pos) [:pipe node (parse-alt true)])
           node)))
  (defn parse-comma []
    (var lhs (parse-alt false))
    (while (at-op? ",") (++ pos) (set lhs [:comma lhs (parse-alt false)]))
    lhs)
  (set parse-pipe
       (fn []
         (if (at-kw? "def")
           (let [d (parse-def)] [:def d (parse-pipe)])
           (let [lhs (parse-comma)]
             (if (at-op? "|") (do (++ pos) [:pipe lhs (parse-pipe)]) lhs)))))
  (defn module-path []
    (def t (peek))
    (unless (and (= (get t 0) :string) (all string? (t 1))) (syntax "expected a constant string as a module path"))
    (++ pos)
    (string ;(t 1)))
  (var module-meta nil)
  (defn parse-directives []
    # `module META;`, then `import PATH as NAME [META];`, `import PATH as
    # $NAME [META];` and `include PATH [META];`: {:kind :path :name :data :meta}.
    (def out @[])
    (when (= (peek) [:ident "module"])
      (++ pos) (unless (at-op? "{") (syntax "expected an object after module")) (++ pos) (set module-meta (parse-object)) (expect-op ";"))
    (while (or (at-kw? "import") (at-kw? "include"))
      (def kind (if (at-kw? "import") :import :include))
      (++ pos)
      (def d @{:kind kind :path (module-path)})
      (when (= kind :import)
        (expect-kw "as")
        (def t (peek))
        (++ pos)
        (case (get t 0)
          :ident (put d :name (t 1))
          :var (put d :data (t 1))
          (syntax "expected a name after as")))
      (when (at-op? "{") (++ pos) (put d :meta (parse-object)))
      (expect-op ";")
      (array/push out d))
    out)
  (fn [mode]
    (def directives (if (index-of mode [:program :module]) (parse-directives) @[]))
    (if (index-of mode [:module :prelude])
      (let [defs @[]]
        (while (at-kw? "def") (array/push defs (parse-def)))
        (when (peek) (syntax (string "unexpected " (near))))
        {:directives directives :defs defs :meta module-meta})
      (let [e (if (nil? (peek)) [:id] (parse-pipe))]
        (when (peek) (syntax (string "unexpected " (near))))
        {:directives directives :tree e}))))

(defn parse
  "The syntax tree of filter `src`; a syntax error is a jq error."
  [src]
  (((parser ((lex src 0 false) 0)) :program) :tree))

(defn parse-program
  "Filter `src` as {:directives (its imports and includes) :tree}."
  [src]
  ((parser ((lex src 0 false) 0)) :program))

(defn parse-module
  "Module `src` as {:directives :defs :meta}, :meta its `module` object node."
  [src]
  ((parser ((lex src 0 false) 0)) :module))

(defn parse-defs
  "The definitions `src` holds (a library of `def`s)."
  [src]
  (((parser ((lex src 0 false) 0)) :prelude) :defs))
