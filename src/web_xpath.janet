# XPath 1.0 over a page read by ./web_read `parse-html`: what an XPath
# selector of `web-crawl :extract` (and `web-read`'s selectors) finds
# (pa-core's web_crawl/extract.rs over spider_utils' XPath, which reads the
# page made well-formed XML). An expression gives the string value of what
# it selects first (`//a/@href`, `string(//h1)`, `count(//li)`), nil when
# it selects nothing.
#
# Read: location paths (`/`, `//`, `.`, `..`, `@name`, `*`, names,
# `text()`, `node()`, the axes child, descendant, descendant-or-self, self,
# parent, ancestor, ancestor-or-self, attribute, following-sibling and
# preceding-sibling), predicates (a number is a position), `|`, `or`,
# `and`, `=`, `!=`, `<`, `<=`, `>`, `>=`, `+`, `-`, `*`, `div`, `mod`,
# unary minus, string and number literals, and the functions last,
# position, count, string, concat, contains, starts-with,
# substring-before, substring-after, substring, string-length,
# normalize-space, translate, name, local-name, boolean, not, true, false,
# number, sum, floor, ceiling, round. Not read: the following, preceding
# and namespace axes, comment() and processing-instruction() tests, and
# the functions id, lang and namespace-uri. Element names compare in lower
# case, as the HTML parser writes them.

(import ./web_read :as wr)

(def max-chars "The longest expression read." 1000)

# ------------------------------------------------------------------
# Tokens

(def- token-grammar
  (peg/compile
    ~{:ws (any (set " \t\r\n"))
      :name (* (+ (range "az" "AZ") (set "_") (range "\x80\xff"))
               (any (+ (range "az" "AZ" "09") (set "_-.") (range "\x80\xff"))))
      :token (+ (/ (* "\"" (<- (any (if-not "\"" 1))) "\"") ,|[:literal $])
                (/ (* "'" (<- (any (if-not "'" 1))) "'") ,|[:literal $])
                (/ (<- (+ (* (some (range "09")) (? (* "." (any (range "09"))))) (* "." (some (range "09")))))
                   ,|[:number (scan-number $)])
                (/ (<- (+ "//" "::" ".." "!=" "<=" ">=" (set "/[]()@,|=<>.*+-"))) ,|[:op $])
                (/ (<- :name) ,|[:name $]))
      :main (* :ws (any (* :token :ws)) -1)}))

(defn- tokens [expr]
  (or (peg/match token-grammar expr) (errorf "%j is not an XPath expression" expr)))

# ------------------------------------------------------------------
# Parser: an expression as nested tuples.

(def- axes ["child" "descendant" "descendant-or-self" "self" "parent" "ancestor" "ancestor-or-self"
            "attribute" "following-sibling" "preceding-sibling"])
(def- functions
  ["last" "position" "count" "string" "concat" "contains" "starts-with" "substring-before"
   "substring-after" "substring" "string-length" "normalize-space" "translate" "name" "local-name"
   "boolean" "not" "true" "false" "number" "sum" "floor" "ceiling" "round"])

(defn parse
  "XPath `expr` as its tree; raises naming it when this reads no such expression."
  [expr]
  (when (> (length expr) max-chars) (errorf "%j is longer than %d characters" expr max-chars))
  (def ts (tokens expr))
  (var i 0)
  (defn peek [&opt k] (get ts (+ i (or k 0))))
  (defn op? [s &opt k] (= (peek k) [:op s]))
  (defn fail [] (errorf "%j is not an XPath expression this reads" expr))
  (defn expect [s] (if (op? s) (++ i) (fail)))
  (var parse-expr nil)
  (defn predicates []
    (def ps @[])
    (while (op? "[")
      (++ i)
      (array/push ps (parse-expr))
      (expect "]"))
    ps)
  (defn step []
    (cond
      (op? ".") (do (++ i) [:step "self" [:node] []])
      (op? "..") (do (++ i) [:step "parent" [:node] []])
      (let [axis (cond (op? "@") (do (++ i) "attribute")
                       (and (= :name (get (peek) 0)) (op? "::" 1))
                       (let [a ((peek) 1)] (unless (index-of a axes) (fail)) (+= i 2) a)
                       "child")
            test (cond
                   (op? "*") (do (++ i) [:any])
                   (and (= :name (get (peek) 0)) (index-of ((peek) 1) ["text" "node"]) (op? "(" 1) (op? ")" 2))
                   (let [t ((peek) 1)] (+= i 3) (if (= t "text") [:text] [:node]))
                   (= :name (get (peek) 0)) (let [n ((peek) 1)] (++ i) [:name (string/ascii-lower n)])
                   (fail))]
        [:step axis test (predicates)])))
  (defn relative [steps]
    (array/push steps (step))
    (while (or (op? "/") (op? "//"))
      (when (op? "//") (array/push steps [:step "descendant-or-self" [:node] []]))
      (++ i)
      (array/push steps (step)))
    steps)
  (defn primary []
    (def t (peek))
    (cond
      (= :literal (get t 0)) (do (++ i) [:literal (t 1)])
      (= :number (get t 0)) (do (++ i) [:number (t 1)])
      (op? "(") (do (++ i) (def e (parse-expr)) (expect ")") e)
      (and (= :name (get t 0)) (op? "(" 1) (not (index-of (t 1) ["text" "node"])))
      (do (unless (index-of (t 1) functions) (fail))
        (+= i 2)
        (def args @[])
        (unless (op? ")")
          (array/push args (parse-expr))
          (while (op? ",") (++ i) (array/push args (parse-expr))))
        (expect ")")
        [:call (t 1) args])))
  (defn path []
    (cond
      (op? "/") (do (++ i)
                  (def t (peek))
                  (if (or (nil? t) (and (= :op (t 0)) (not (index-of (t 1) ["." ".." "@" "*"]))))
                    [:path :root []]
                    [:path :root (relative @[])]))
      (op? "//") (do (++ i) [:path :root (relative @[[:step "descendant-or-self" [:node] []]])])
      (if-let [p (primary)]
        (let [ps (predicates)
              base (if (empty? ps) p [:filter p ps])]
          (cond
            (op? "/") (do (++ i) [:path base (relative @[])])
            (op? "//") (do (++ i) [:path base (relative @[[:step "descendant-or-self" [:node] []]])])
            base))
        [:path :context (relative @[])])))
  (defn union []
    (var e (path))
    (while (op? "|") (++ i) (set e [:union e (path)]))
    e)
  (defn unary []
    (if (op? "-") (do (++ i) [:neg (unary)]) (union)))
  (defn binary [next ops]
    (fn []
      (var e (next))
      (while (some |(if (string/has-suffix? "!" $)
                       (= (peek) [:name (string/slice $ 0 -2)])
                       (op? $)) ops)
        (def o (let [t (peek)] (t 1)))
        (++ i)
        (set e [:binary o e (next)]))
      e))
  (def multiplicative (binary unary ["*" "div!" "mod!"]))
  (def additive (binary multiplicative ["+" "-"]))
  (def relational (binary additive ["<" "<=" ">" ">="]))
  (def equality (binary relational ["=" "!="]))
  (def conjunction (binary equality ["and!"]))
  (set parse-expr (binary conjunction ["or!"]))
  (def tree (parse-expr))
  (unless (= i (length ts)) (fail))
  tree)

# ------------------------------------------------------------------
# Nodes: the parsed page with parents, kinds and document order.

(defn- document
  "The page tree `root` (parse-html's) as XPath nodes; the root node."
  [root]
  (var order 0)
  (defn wrap [n parent]
    (++ order)
    (if (string? n)
      @{:kind :text :value (wr/decode-entities n) :parent parent :order order}
      (let [node @{:kind (if (= (n :tag) "#root") :root :element) :name (n :tag) :parent parent :order order}]
        (put node :attributes (seq [[k v] :pairs (n :attrs)]
                                (++ order)
                                @{:kind :attribute :name k :value v :parent node :order order}))
        (put node :children (seq [c :in (n :children)] (wrap c node)))
        node)))
  (wrap root nil))

(defn- string-value [n]
  (case (n :kind)
    :text (n :value)
    :attribute (n :value)
    (string/join (map string-value (n :children)))))

(defn- descendants [n out]
  (each c (or (n :children) []) (array/push out c) (descendants c out))
  out)

(defn- ancestors [n]
  (def out @[])
  (var p (n :parent))
  (while p (array/push out p) (set p (p :parent)))
  out)

(defn- siblings [n]
  (if-let [p (n :parent)] (p :children) []))

(defn- along
  "The nodes `axis` reaches from `n`, nearest first."
  [axis n]
  (case axis
    "child" (or (n :children) [])
    "descendant" (descendants n @[])
    "descendant-or-self" (descendants n @[n])
    "self" [n]
    "parent" (if (n :parent) [(n :parent)] [])
    "ancestor" (ancestors n)
    "ancestor-or-self" [n ;(ancestors n)]
    "attribute" (or (n :attributes) [])
    "following-sibling" (if (= (n :kind) :attribute) []
                          (let [s (siblings n)] (slice s (inc (index-of n s)))))
    "preceding-sibling" (if (= (n :kind) :attribute) []
                          (let [s (siblings n)] (reverse (slice s 0 (index-of n s)))))))

(defn- passes? [test axis n]
  (case (test 0)
    :node true
    :text (= (n :kind) :text)
    :any (= (n :kind) (if (= axis "attribute") :attribute :element))
    :name (and (= (n :kind) (if (= axis "attribute") :attribute :element)) (= (n :name) (test 1)))))

(defn- in-order [nodes]
  (def seen @{})
  (sort-by |($ :order) (seq [n :in nodes :unless (seen n)] (put seen n true) n)))

# ------------------------------------------------------------------
# Evaluation

(defn- number-of [v]
  (cond (number? v) v
        (boolean? v) (if v 1 0)
        (array? v) (if (empty? v) math/nan (number-of (string-value (first v))))
        (or (scan-number (string/trim v)) math/nan)))

(defn- round-of
  "XPath's round: the nearest integer, a half toward positive infinity."
  [x]
  (if (or (nan? x) (= x math/inf) (= x math/-inf)) x (math/floor (+ x 0.5))))

(defn- format-number [x]
  (cond (nan? x) "NaN"
        (= x math/inf) "Infinity"
        (= x math/-inf) "-Infinity"
        (= x (math/floor x)) (string/format "%d" x)
        (string x)))

(defn- string-of [v]
  (cond (string? v) v
        (boolean? v) (if v "true" "false")
        (number? v) (format-number v)
        (if (empty? v) "" (string-value (first v)))))

(defn- boolean-of [v]
  (cond (boolean? v) v
        (number? v) (not (or (zero? v) (nan? v)))
        (not (empty? v))))

(defn- compare [o a b]
  (def numeric {"<" < "<=" <= ">" > ">=" >=})
  (cond
    (and (array? a) (array? b))
    (some (fn [x] (some |(compare o (string-value x) (string-value $)) b)) a)
    (array? a) (truthy? (some |(compare o (if (boolean? b) (boolean-of a) (string-value $)) b) a))
    (array? b) (truthy? (some |(compare o a (if (boolean? a) (boolean-of b) (string-value $))) b))
    (numeric o) ((numeric o) (number-of a) (number-of b))
    (let [same (cond (or (boolean? a) (boolean? b)) (= (boolean-of a) (boolean-of b))
                     (or (number? a) (number? b)) (= (number-of a) (number-of b))
                     (= a b))]
      (if (= o "=") same (not same)))))

(var- evaluate nil)

(defn- filtered
  "`nodes` (in the order positions count) kept by each of `preds` in turn."
  [nodes preds]
  (var kept nodes)
  (each p preds
    (def size (length kept))
    (set kept (seq [[k n] :pairs kept
                    :let [v (evaluate p {:node n :position (inc k) :size size})]
                    :when (if (number? v) (= v (inc k)) (boolean-of v))]
                n)))
  kept)

(defn- run-steps [start steps]
  (var nodes start)
  (each [_ axis test preds] steps
    (set nodes (in-order (mapcat |(filtered (filter (fn [n] (passes? test axis n)) (along axis $)) preds) nodes))))
  nodes)

(defn- call [name args ctx]
  (def a (map |(evaluate $ ctx) args))
  (defn arg-string [] (if (empty? a) (string-value (ctx :node)) (string-of (a 0))))
  (case name
    "last" (ctx :size)
    "position" (ctx :position)
    "count" (length (a 0))
    "string" (arg-string)
    "concat" (string/join (map string-of a))
    "contains" (truthy? (string/find (string-of (a 1)) (string-of (a 0))))
    "starts-with" (string/has-prefix? (string-of (a 1)) (string-of (a 0)))
    "substring-before" (let [s (string-of (a 0)) at (string/find (string-of (a 1)) s)] (if at (string/slice s 0 at) ""))
    "substring-after" (let [s (string-of (a 0)) t (string-of (a 1)) at (string/find t s)]
                        (if at (string/slice s (+ at (length t))) ""))
    "substring" (let [s (string-of (a 0))
                      from (round-of (number-of (a 1)))
                      to (if (> (length a) 2) (+ from (round-of (number-of (a 2)))) math/inf)]
                  (string/join (seq [p :range [1 (inc (length s))] :when (and (>= p from) (< p to))]
                                 (string/from-bytes (s (dec p))))))
    "string-length" (length (arg-string))
    "translate" (let [from (string-of (a 1)) to (string-of (a 2))]
                  (string/join (seq [c :in (string-of (a 0))
                                     :let [at (index-of c from)]
                                     :unless (and at (>= at (length to)))]
                                 (string/from-bytes (if at (to at) c)))))
    "normalize-space" (string/join (filter |(not= $ "") (peg/match '(any (+ (<- (some (if-not (set " \t\r\n") 1))) 1)) (arg-string))) " ")
    "name" (let [ns (if (empty? a) [(ctx :node)] (a 0))] (if (empty? ns) "" (or ((first ns) :name) "")))
    "local-name" (let [ns (if (empty? a) [(ctx :node)] (a 0))] (if (empty? ns) "" (or ((first ns) :name) "")))
    "boolean" (boolean-of (a 0))
    "not" (not (boolean-of (a 0)))
    "true" true
    "false" false
    "number" (if (empty? a) (number-of (string-value (ctx :node))) (number-of (a 0)))
    "sum" (sum (map |(number-of (string-value $)) (a 0)))
    "floor" (math/floor (number-of (a 0)))
    "ceiling" (math/ceil (number-of (a 0)))
    "round" (round-of (number-of (a 0)))))

(set evaluate
  (fn [e ctx]
    (case (e 0)
      :literal (e 1)
      :number (e 1)
      :neg (- (number-of (evaluate (e 1) ctx)))
      :call (call (e 1) (e 2) ctx)
      :union (let [a (evaluate (e 1) ctx) b (evaluate (e 2) ctx)]
               (unless (and (array? a) (array? b)) (error "| joins node-sets only"))
               (in-order [;a ;b]))
      :filter (let [v (evaluate (e 1) ctx)]
                (unless (array? v) (error "a predicate filters a node-set only"))
                (filtered v (e 2)))
      :path (let [base (case (e 1)
                         :root (let [r (last [(ctx :node) ;(ancestors (ctx :node))])] @[r])
                         :context @[(ctx :node)]
                         (evaluate (e 1) ctx))]
              (unless (array? base) (error "a path starts from a node-set only"))
              (run-steps base (e 2)))
      :binary (let [[_ o l r] e]
                (case o
                  "or" (or (boolean-of (evaluate l ctx)) (boolean-of (evaluate r ctx)))
                  "and" (and (boolean-of (evaluate l ctx)) (boolean-of (evaluate r ctx)))
                  "+" (+ (number-of (evaluate l ctx)) (number-of (evaluate r ctx)))
                  "-" (- (number-of (evaluate l ctx)) (number-of (evaluate r ctx)))
                  "*" (* (number-of (evaluate l ctx)) (number-of (evaluate r ctx)))
                  "div" (/ (number-of (evaluate l ctx)) (number-of (evaluate r ctx)))
                  # The remainder keeps the dividend's sign, as XPath's (and C's fmod).
                  "mod" (let [x (number-of (evaluate l ctx)) y (number-of (evaluate r ctx))]
                          (if (zero? y) math/nan (- x (* y (math/trunc (/ x y))))))
                  (compare o (evaluate l ctx) (evaluate r ctx)))))))

(defn select
  ```The value XPath `tree` (parse's) gives on the page tree `root`
  (parse-html's): the string value of the first node it selects, or of a
  string, number or boolean; nil when it selects no node.```
  [tree root]
  (def v (evaluate tree {:node (document root) :position 1 :size 1}))
  (if (and (array? v) (empty? v)) nil (string-of v)))
