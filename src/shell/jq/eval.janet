# Running jq filters for the built-in `jq`: the evaluator, the builtins
# that need it (paths, generators, input, errors, halting), the builtins
# jq 1.7 defines in jq itself, and the check that every name a filter uses
# is defined before it runs.
#
# A filter runs by `run`: (run node env path value emit) calls (emit path
# value) for each output. `path` is nil when values are computed and a tuple
# when paths are (inside `path(f)`, and the left side of an assignment):
# then each output carries where in the input it came from, and an
# expression that makes a new value raises "Invalid path expression".
# Errors are Janet errors: a jq error is @{:jq/error value}, `break` is
# @{:jq/break label}, `halt` is @{:jq/halt code}.

(import ./value :as v)
(import ./parse :as parse)
(import ./builtins :as b)

(def fail v/fail)

(defn- child [env] (table/setproto @{} env))
(defn- ext "A path one key deeper, nil in value mode." [p k] (when p (tuple ;p k)))

(defn- value-only [p x]
  (when p (fail (string "Invalid path expression with result " (v/to-json x)))))

(var run nil)

(defn- through?
  "Whether `e` is an error from downstream of the try that made `tag`."
  [e tag]
  (and (table? e) (= (e :jq/through-tag) tag)))

(defn- guard
  ```The `emit` given, with the jq errors raised downstream of it marked as `tag`'s,
  so the try or `//` that made `tag` lets them through untouched.```
  [emit tag]
  (fn [p x]
    (try (emit p x)
      ([e f] (if (v/jq-error e) (error @{:jq/through-tag tag :jq/through e}) (propagate e f))))))

(defn- attempt
  ```Run `body` (fn [emit]) with `emit` guarded; a jq error from the body
  itself is given to `caught` (fn [error-value]).```
  [body emit caught]
  (def tag @{})
  (def ctx (dyn :jq/ctx))
  (def depth (ctx :depth))
  (try (body (guard emit tag))
    ([e f]
      (put ctx :depth depth)
      (cond
        (through? e tag) (error (e :jq/through))
        (v/jq-error e) (caught (v/jq-error e))
        (propagate e f)))))

(defn- each-output
  "Every value `node` gives on `x` in value mode, to (f value)."
  [node env x f]
  (run node env nil x (fn [_ y] (f y))))

(defn- cartesian
  "Every combination of the values of `nodes` on `x`, to (f values)."
  [nodes env x f]
  (defn go [i acc]
    (if (= i (length nodes)) (f (tuple ;acc))
      (each-output (nodes i) env x (fn [y] (go (inc i) [;acc y])))))
  (go 0 []))

(defn- bind
  ```Bind pattern `pat` to `x` (with `input` for computed keys) in a child
  of `env`; (k env) for each binding.```
  [pat x env input k]
  (case (pat 0)
    :pvar (k (put (child env) (string "$" (pat 1)) x))
    :parr (do
            (unless (or (tuple? x) (= x :null)) (fail (string "Cannot index " (v/jtype x) " with number")))
            (defn go [i env]
              (if (= i (length (pat 1))) (k env)
                (bind ((pat 1) i) (b/index-value x i) env input |(go (inc i) $))))
            (go 0 env))
    :pobj (do
            (defn go [i env]
              (if (= i (length (pat 1))) (k env)
                (let [[key-node sub var-name] ((pat 1) i)]
                  (each-output key-node env input
                               (fn [key]
                                 (unless (string? key) (fail (string "Cannot index " (v/jtype x) " with " (v/jtype key))))
                                 (unless (or (v/obj? x) (= x :null)) (fail (string "Cannot index " (v/jtype x) " with string \"" key "\"")))
                                 (def val (b/index-value x key))
                                 (def env (if var-name (put (child env) (string "$" var-name) val) env))
                                 (if sub (bind sub val env input |(go (inc i) $)) (go (inc i) env)))))))
            (go 0 env))))

(defn- pattern-names
  "The variable names pattern `pat` binds."
  [pat]
  (case (pat 0)
    :pvar [(pat 1)]
    :parr (mapcat pattern-names (pat 1))
    :pobj (mapcat (fn [[_ sub var-name]] [;(if var-name [var-name] []) ;(if sub (pattern-names sub) [])]) (pat 1))
    :palt (mapcat pattern-names (pat 1))))

(defn- paths-of
  "The paths `node` gives on `x`."
  [node env x]
  (def out @[])
  (run node env [] x (fn [p _] (array/push out p)))
  out)

(defn- tick
  "Count a step; now and then yield, so a stop reaches a long filter."
  []
  (def ctx (dyn :jq/ctx))
  (def n (inc (ctx :steps)))
  (put ctx :steps n)
  (when (zero? (% n 4096)) (ev/sleep 0)))

(def call-depth
  "How deep calls of functions defined in jq may nest: a recursion over JSON nested 10,000 deep takes a few per level."
  50000)

(defn- call [name args env p x emit]
  (def key (string name "/" (length args)))
  (def f (get env key))
  (unless f (fail (string key " is not defined")))
  (cond
    (f :native) ((f :native) args env p x emit)
    (f :value) (do (value-only p x)
                 (cartesian args env x (fn [vals] (emit nil ((f :value) x ;vals)))))
    # A function defined in jq: its filter parameters close over the
    # caller's environment, and each value parameter is bound in turn.
    (let [fenv (child (f :env)) params (f :params)]
      (defn go [i fenv]
        (if (= i (length params))
          # Calls nest no deeper than `call-depth`: a filter that recurses
          # without end fails rather than taking the process's memory.
          (let [ctx (dyn :jq/ctx) depth (inc (ctx :depth))]
            (when (> depth call-depth) (fail (string "the filter's functions call each other more than " call-depth " deep")))
            (put ctx :depth depth)
            # Not a tail call; a jq error unwinding past here is caught by a
            # try, a `//` or a label, which puts the depth back.
            (def r (run (f :body) fenv p x emit))
            (put ctx :depth (dec depth))
            r)
          (let [param (params i) arg (args i)]
            (if (string/has-prefix? "$" param)
              (each-output arg env x
                           (fn [val] (go (inc i) (put (put (child fenv) param val)
                                                        (string (string/slice param 1) "/0") {:params [] :body [:lit val] :env fenv}))))
              (go (inc i) (put fenv (string param "/0") {:params [] :body arg :env env}))))))
      (go 0 fenv))))

(defn- update-paths
  "`x` with each path `node` gives on it replaced by (f old) → [new] or [] to delete."
  [node env x f]
  (reduce (fn [state p]
            (def got (f (b/getpath state p)))
            (if (empty? got) (b/delpaths state [p]) (b/setpath state p (first got))))
          x (paths-of node env x)))

(set run
  (fn [node env p x emit]
    (tick)
    (case (node 0)
      :id (emit p x)
      :recurse (do (defn rec [p x]
                     (emit p x)
                     (cond (tuple? x) (eachp [i y] x (rec (ext p i) y))
                           (v/obj? x) (each k (x :keys) (rec (ext p k) ((x :map) k)))))
                 (rec p x))
      :lit (do (value-only p (node 1)) (emit nil (node 1)))
      :str (let [[_ parts fmt] node]
             (value-only p x)
             (defn go [i acc]
               (if (= i (length parts)) (emit nil acc)
                 (let [part (parts i)]
                   (if (string? part) (go (inc i) (string acc part))
                     (each-output part env x |(go (inc i) (string acc (if fmt (b/apply-format fmt $) (v/to-text $)))))))))
             (go 0 ""))
      :format (do (value-only p x) (emit nil (b/apply-format (node 1) x)))
      :index (let [[_ t k] node]
               (run t env p x (fn [tp tx] (each-output k env x (fn [key] (emit (ext tp key) (b/index-value tx key)))))))
      :slice (let [[_ t from to] node]
               (run t env p x
                    (fn [tp tx]
                      (each-output (or to [:lit :null]) env x
                                   (fn [hi] (each-output (or from [:lit :null]) env x
                                                         (fn [lo]
                                                           (unless (or (= tx :null) (string? tx) (tuple? tx))
                                                             (fail (string "Cannot index " (v/jtype tx) " with object")))
                                                           (unless (and (or (= lo :null) (v/num? lo)) (or (= hi :null) (v/num? hi)))
                                                             (fail "Start and end indices of an array slice must be numbers"))
                                                           (def key (b/slice-key lo hi))
                                                           (emit (ext tp key) (b/index-value tx key)))))))))
      :iter (run (node 1) env p x
                 (fn [tp tx]
                   (cond
                     (tuple? tx) (eachp [i y] tx (emit (ext tp i) y))
                     (v/obj? tx) (each k (tx :keys) (emit (ext tp k) ((tx :map) k)))
                     (fail (string "Cannot iterate over " (v/jtype tx) (if (= tx :null) "" (string " (" (v/to-json tx) ")")))))))
      :pipe (run (node 1) env p x (fn [p2 y] (run (node 2) env p2 y emit)))
      :comma (do (run (node 1) env p x emit) (run (node 2) env p x emit))
      :try (let [[_ body handler] node]
             (attempt |(run body env p x $) emit
                      (fn [err]
                        (when handler
                          # `error(null)` caught is null; a `break` is not an error.
                          (run handler env nil err emit)))))
      :alt (let [[_ a alt] node]
             (var any false)
             (attempt |(run a env p x (fn [p2 y] (when (v/truthy y) (set any true) ($ p2 y)))) emit (fn [_] nil))
             (unless any (run alt env p x emit)))
      :and (do (value-only p x)
             (each-output (node 1) env x
                          (fn [a] (if (v/truthy a)
                                    (each-output (node 2) env x |(emit nil (v/truthy $)))
                                    (emit nil false)))))
      :or (do (value-only p x)
            (each-output (node 1) env x
                         (fn [a] (if (v/truthy a)
                                   (emit nil true)
                                   (each-output (node 2) env x |(emit nil (v/truthy $)))))))
      :neg (do (value-only p x)
             (each-output (node 1) env x
                          (fn [a] (unless (v/num? a) (fail (string (v/jtype a) " (" (v/to-json a) ") cannot be negated")))
                            (emit nil (- (v/num a))))))
      :op (let [[_ op a c] node]
            (value-only p x)
            (def f (if (index-of op ["==" "!=" "<" "<=" ">" ">="]) b/compare-op b/arith))
            (each-output c env x (fn [r] (each-output a env x (fn [l] (emit nil (f op l r)))))))
      :assign (let [[_ op lhs rhs] node]
                (value-only p x)
                (case op
                  "|=" (emit nil (update-paths lhs env x
                                               (fn [old] (var got nil)
                                                 (def l @{})
                                                 (def ctx (dyn :jq/ctx))
                                                 (def depth (ctx :depth))
                                                 (try (each-output rhs env old (fn [y] (set got y) (error @{:jq/break l})))
                                                   ([e f] (put ctx :depth depth) (unless (and (table? e) (= (e :jq/break) l)) (propagate e f))))
                                                 (if (nil? got) [] [got]))))
                  "=" (each-output rhs env x (fn [y] (emit nil (update-paths lhs env x (fn [_] [y])))))
                  "//=" (each-output rhs env x (fn [y] (emit nil (update-paths lhs env x (fn [old] [(if (v/truthy old) old y)])))))
                  (let [arith-op (string/slice op 0 1)]
                    (each-output rhs env x (fn [y] (emit nil (update-paths lhs env x (fn [old] [(b/arith arith-op old y)]))))))))
      :array (do (value-only p x)
               (def items @[])
               (when (node 1) (each-output (node 1) env x |(array/push items $)))
               (emit nil (tuple ;items)))
      :object (let [entries (node 1)]
                (value-only p x)
                (defn go [i pairs]
                  (if (= i (length entries)) (emit nil (v/make-obj pairs))
                    (let [[k val] (entries i)]
                      (each-output k env x
                                   (fn [key]
                                     (unless (string? key)
                                       (fail (string "Object keys must be strings")))
                                     (each-output val env x |(go (inc i) [;pairs [key $]])))))))
                (go 0 []))
      :if (let [[_ branches otherwise] node]
            (defn go [i]
              (if (= i (length branches))
                (if otherwise (run otherwise env p x emit) (emit p x))
                (let [[c then] (branches i)]
                  (each-output c env x (fn [ok] (if (v/truthy ok) (run then env p x emit) (go (inc i))))))))
            (go 0))
      :reduce (let [[_ src pat init upd] node]
                (run init env p x
                     (fn [ip ix]
                       (var state [ip ix])
                       (each-output src env x
                                    (fn [item]
                                      (bind pat item env x
                                            (fn [benv]
                                              (var last-out nil)
                                              (run upd benv (state 0) (state 1) (fn [p2 y] (set last-out [p2 y])))
                                              (set state (or last-out [nil :null]))))))
                       (emit (state 0) (state 1)))))
      :foreach (let [[_ src pat init upd extract] node]
                 (run init env p x
                      (fn [ip ix]
                        (var state [ip ix])
                        (each-output src env x
                                     (fn [item]
                                       (bind pat item env x
                                             (fn [benv]
                                               (run upd benv (state 0) (state 1)
                                                    (fn [p2 y]
                                                      (set state [p2 y])
                                                      (if extract (run extract benv p2 y emit) (emit p2 y)))))))))))
      :as (let [[_ src pat body] node]
            (if (= (pat 0) :palt)
              # `?//`: every alternative's variables start null; an error in
              # binding one, or in the body after it, tries the next, and the
              # last one's error is the expression's.
              (let [pats (pat 1)
                    names (distinct (mapcat pattern-names pats))]
                (each-output src env x
                             (fn [item]
                               (defn try-from [i]
                                 (def nulls (child env))
                                 (each name names (put nulls (string "$" name) :null))
                                 (if (= i (dec (length pats)))
                                   (bind (pats i) item nulls x |(run body $ p x emit))
                                   (attempt (fn [out] (bind (pats i) item nulls x |(run body $ p x out)))
                                            emit (fn [_] (try-from (inc i))))))
                               (try-from 0))))
              (each-output src env x (fn [item] (bind pat item env x |(run body $ p x emit))))))
      :var (let [name (node 1)
                 bound (get env (string "$" name))
                 val (if (nil? bound) (get-in (dyn :jq/ctx) [:vars name]) bound)]
             (when (nil? val) (fail (string "$" name " is not defined")))
             (value-only p val)
             (emit nil val))
      :call (call (node 1) (node 2) env p x emit)
      :def (let [d (node 1) denv (child env)]
             (put denv (string (d :name) "/" (length (d :params))) {:params (d :params) :body (d :body) :env denv})
             (run (node 2) denv p x emit))
      :label (let [l @{} lenv (child env) ctx (dyn :jq/ctx) depth (ctx :depth)]
               (put lenv (string "*label*" (node 1)) l)
               (try (run (node 2) lenv p x emit)
                 ([e f] (put ctx :depth depth) (unless (and (table? e) (= (e :jq/break) l)) (propagate e f)))))
      :break (let [l (get env (string "*label*" (node 1)))]
               (unless l (fail (string "$*label-" (node 1) " is not defined")))
               (error @{:jq/break l}))
      (errorf "jq: unknown node %q" node))))

# ------------------------------------------------------------------
# Builtins that run filters

(defn- write-err [s] ((get (dyn :jq/ctx) :stderr) s))

(def- natives
  @{"empty/0" (fn [args env p x emit] nil)
    "error/0" (fn [args env p x emit] (fail x))
    "error/1" (fn [args env p x emit] (each-output (args 0) env x fail))
    "path/1" (fn [args env p x emit] (value-only p x) (run (args 0) env [] x (fn [q _] (emit nil q))))
    "getpath/1" (fn [args env p x emit]
                  (each-output (args 0) env x
                               (fn [path] (emit (when p (tuple ;p ;path)) (b/getpath x path)))))
    "range/2" (fn [args env p x emit]
                (value-only p x)
                (cartesian args env x
                           (fn [[from upto]]
                             (unless (and (v/num? from) (v/num? upto)) (fail "Range bounds must be numeric"))
                             (var i (v/num from))
                             (while (< i (v/num upto)) (tick) (emit nil i) (++ i)))))
    "range/3" (fn [args env p x emit]
                (value-only p x)
                (cartesian args env x
                           (fn [[from upto by]]
                             (unless (and (v/num? from) (v/num? upto) (v/num? by)) (fail "Range bounds must be numeric"))
                             (def step (v/num by))
                             (var i (v/num from))
                             (cond
                               (> step 0) (while (< i (v/num upto)) (tick) (emit nil i) (+= i step))
                               (< step 0) (while (> i (v/num upto)) (tick) (emit nil i) (+= i step))))))
    "input/0" (fn [args env p x emit]
                (value-only p x)
                (def got ((get (dyn :jq/ctx) :next-input)))
                (if (nil? got) (fail "No more inputs") (emit nil got)))
    "inputs/0" (fn [args env p x emit]
                 (value-only p x)
                 (while (def got ((get (dyn :jq/ctx) :next-input))) (emit nil got)))
    "debug/0" (fn [args env p x emit]
                (write-err (string "[\"DEBUG:\"," (v/to-json x) "]\n"))
                (emit p x))
    "stderr/0" (fn [args env p x emit]
                 (write-err (if (string? x) x (string (v/to-json x) "\n")))
                 (emit p x))
    "input_filename/0" (fn [args env p x emit] (value-only p x) (emit nil (get (dyn :jq/ctx) :filename)))
    "input_line_number/0" (fn [args env p x emit] (value-only p x) (emit nil ((get (dyn :jq/ctx) :line-number))))
    "modulemeta/0" (fn [args env p x emit]
                     (value-only p x)
                     (unless (string? x) (fail "modulemeta input module name must be a string"))
                     (def locate (get (dyn :jq/ctx) :locate))
                     (def [text] (or (and locate (locate x ".jq" nil nil)) (fail (string "module not found: " x))))
                     (def m (parse/parse-module text))
                     (defn meta-pairs [node]
                       (var meta nil)
                       (when node (each-output node env :null |(set meta $)))
                       (if (v/obj? meta) (v/obj-pairs meta) []))
                     (def deps (map |(v/make-obj [;(meta-pairs ($ :meta))
                                                  ;(if (= ($ :kind) :import) [["as" (or ($ :name) ($ :data))]] [])
                                                  ["is_data" (truthy? ($ :data))] ["relpath" ($ :path)]])
                                    (m :directives)))
                     (emit nil (v/make-obj [;(meta-pairs (m :meta))
                                            ["deps" (tuple ;deps)]
                                            ["defs" (tuple ;(map |(string ($ :name) "/" (length ($ :params))) (m :defs)))]])))
    "now/0" (fn [args env p x emit] (value-only p x) (emit nil (os/clock :realtime)))
    "halt/0" (fn [args env p x emit] (error @{:jq/halt 0}))
    "halt_error/1" (fn [args env p x emit]
                     (each-output (args 0) env x
                                  (fn [code]
                                    (unless (v/num? code) (fail "halt_error/1: number required"))
                                    (write-err (if (string? x) x (string (v/to-json x) "\n")))
                                    (error @{:jq/halt (math/floor (v/num code))}))))
    "sub/3" (fn [args env p x emit]
              (value-only p x)
              (cartesian [(args 0) (args 2)] env x
                         (fn [[re flags]]
                           (def ms ((b/functions "_match_impl/3") x re flags false))
                           (def starts (b/char-starts x))
                           (defn byte-at [m k] (starts (v/num (v/obj-get m k))))
                           # Each match's replacement is `str` run on its named captures.
                           (defn go [i at acc]
                             (if (= i (length ms)) (emit nil (string acc (string/slice x at)))
                               (let [m (ms i)
                                     from (byte-at m "offset")
                                     to (starts (+ (v/num (v/obj-get m "offset")) (v/num (v/obj-get m "length"))))
                                     caps (v/make-obj (seq [c :in (v/obj-get m "captures") :when (string? (v/obj-get c "name"))]
                                                        [(v/obj-get c "name") (v/obj-get c "string")]))]
                                 (each-output (args 1) env caps
                                              (fn [rep]
                                                (unless (string? rep) (fail (string (v/jtype rep) " (" (v/to-json rep) ") cannot be added to a string")))
                                                (go (inc i) to (string acc (string/slice x at from) rep)))))))
                           (go 0 0 ""))))})

(def- prelude-source
  ```
  def not: if . then false else true end;
  def select(f): if f then . else empty end;
  def recurse(f): def r: ., (f | r); r;
  def recurse(f; cond): def r: ., (f | select(cond) | r); r;
  def recurse: recurse(.[]?);
  def map(f): [.[] | f];
  def map_values(f): .[] |= f;
  def to_entries: [keys_unsorted[] as $k | {key: $k, value: .[$k]}];
  def from_entries: reduce .[] as $x ({};
      . + { ($x | if .key == null then .k // .name // .Name // .K // .Key else .key end
               | if type == "string" then . else tojson end):
            ($x | if has("value") then .value else .v end) });
  def with_entries(f): to_entries | map(f) | from_entries;
  def values: select(. != null);
  def nulls: select(. == null);
  def booleans: select(type == "boolean");
  def numbers: select(type == "number");
  def strings: select(type == "string");
  def arrays: select(type == "array");
  def objects: select(type == "object");
  def iterables: select(type|. == "array" or . == "object");
  def scalars: select(type|. != "array" and . != "object");
  def finites: select(isinfinite or isnan | not);
  def normals: select(isnormal);
  def add(f): reduce f as $x (null; . + $x);
  def any: reduce .[] as $x (false; . or $x);
  def all: reduce .[] as $x (true; . and $x);
  def any(f): reduce (.[] | f) as $x (false; . or $x);
  def all(f): reduce (.[] | f) as $x (true; . and $x);
  def isempty(g): label $go | (g | false, break $go), true;
  def any(g; cond): isempty(first(g | cond | select(.))) | not;
  def all(g; cond): isempty(first(g | cond | select(. | not)));
  def range($x): range(0; $x);
  def in(xs): . as $x | xs | has($x);
  def inside(xs): . as $x | xs | contains($x);
  def first(f): label $__first | (f | ., break $__first);
  def first: .[0];
  def last: .[-1];
  def nth($n): .[$n];
  def last(f): reduce f as $x (null; $x);
  def limit($n; f): if $n > 0 then label $out | foreach f as $item (0; . + 1; $item, if . >= $n then break $out else empty end)
                    elif $n == 0 then empty else f end;
  def nth($n; f): if $n < 0 then error("Out of bounds negative array index") else last(limit($n + 1; f)) end;
  def until(cond; update): def _until: if cond then . else (update | _until) end; _until;
  def while(cond; update): def _while: if cond then ., (update | _while) else empty end; _while;
  def repeat(f): def _repeat: f | (., _repeat); _repeat;
  def paths: path(..) | select(length > 0);
  def paths(node_filter): . as $dot | paths | select(. as $p | $dot | getpath($p) | node_filter);
  def leaf_paths: paths(scalars);
  def del(f): delpaths([path(f)]);
  def pick(pathexps): . as $top | reduce path(pathexps) as $p (null; setpath($p; $top | getpath($p)));
  def walk(f): def w: if type == "object" then map_values(w) elif type == "array" then map(w) else . end | f; w;
  def env: $ENV;
  def todate: strftime("%Y-%m-%dT%H:%M:%SZ");
  def todateiso8601: todate;
  def fromdateiso8601: strptime("%Y-%m-%dT%H:%M:%SZ") | mktime;
  def fromdate: fromdateiso8601;
  def date: todate;
  def combinations: if length == 0 then [] else .[0][] as $x | (.[1:] | combinations) as $w | [$x] + $w end;
  def combinations(n): . as $dot | [range(n)] | map($dot) | combinations;
  def sort_by(f): _sort_by(map([f]));
  def group_by(f): _group_by(map([f]));
  def unique_by(f): [group_by(f)[] | .[0]];
  def min_by(f): _min_by(map([f]));
  def max_by(f): _max_by(map([f]));
  def indices($i): _indices($i);
  def index($i): indices($i) | .[0];
  def rindex($i): indices($i) | .[-1:][0];
  def transpose: if . == [] then [] else . as $in | (map(length) | max) as $max
                 | [range(0; $max) as $j | [range(0; $in | length) as $i | $in[$i][$j]]] end;
  def fromstream(f): { x: null, e: false } as $init
      | foreach f as $i ($init;
          if .e then $init else . end
          | if $i | length == 2
            then setpath(["e"]; $i[0] | length == 0) | setpath(["x"] + $i[0]; $i[1])
            else setpath(["e"]; $i[0] | length == 1) end;
          if .e then .x else empty end);
  def truncate_stream(stream): . as $n | null | stream | . as $input
      | if (.[0] | length) > $n then setpath([0]; .[0][$n:]) else empty end;
  def tostream: path(def r: (.[]? | r), .; r) as $p | getpath($p) | reduce path(.[]?) as $q ([$p, .]; [$p + $q]);
  def IN(s): any(s == .; .);
  def IN(src; s): any(src == s; .);
  def INDEX(stream; idx_expr): reduce stream as $row ({}; .[$row | idx_expr | tostring] |= $row);
  def INDEX(idx_expr): INDEX(.[]; idx_expr);
  def abs: if type == "number" and . < 0 then - . else . end;
  def toarray: if type == "array" then . else [.] end;
  def have_literal_numbers: true;
  def have_decnum: false;
  def debug(msg): (msg | debug | empty), .;
  def halt_error: halt_error(5);
  def test($re): test($re; null);
  def test($re; $flags): _match_impl($re; $flags; true);
  def match($re): match($re; null);
  def match($re; $flags): _match_impl($re; $flags; false) | .[];
  def capture($re): capture($re; null);
  def capture($re; $flags): match($re; $flags) | [.captures | .[] | select(.name != null) | {key: .name, value: .string}] | from_entries;
  def scan($re): scan($re; null);
  def scan($re; $flags): match($re; "g" + ($flags // "")) | if (.captures | length) > 0 then [.captures | .[] | .string] else .string end;
  def split($re; $flags): _split_re($re; $flags);
  def splits($re): splits($re; null);
  def splits($re; $flags): split($re; $flags) | .[];
  def sub($re; str): sub($re; str; "");
  def gsub($re; str): sub($re; str; "g");
  def gsub($re; str; $flags): sub($re; str; $flags + "g");
  ```)

(def- root
  # The builtins every filter starts from: Janet's, then jq's own, whose
  # definitions see each other wherever they are defined.
  (let [env @{}]
    (eachp [k f] b/functions (put env k {:value f}))
    (eachp [k f] natives (put env k {:native f}))
    (each d (parse/parse-defs prelude-source)
      (put env (string (d :name) "/" (length (d :params))) {:params (d :params) :body (d :body) :env env}))
    env))

# ------------------------------------------------------------------
# Modules

(def module-depth "How deep modules may import each other." 32)

(var- run-filter-in nil)

(defn link
  ```The environment a program runs in: the builtins, then what its
  `directives` (from parse/parse-program) import and include. `locate` (fn
  [path ext search from] -> [text dir file] or nil) finds a module's source
  (ext ".jq") or data (".json"): in the directories a directive's metadata
  names when it has `search` (relative to `from`, the importing module's
  directory; nil `search` means the library path). `implicit` is [text dir] of a module every program
  includes first (jq's ~/.jq), or nil. A module that is not found, or that
  imports itself, is a jq error.```
  [directives locate from &opt implicit]
  (defn search-of [d]
    (def meta (when (d :meta)
                (var found nil)
                (run-filter-in (d :meta) :null @{} @{} |(set found $))
                found))
    (def s (when (v/obj? meta) (v/obj-get meta "search")))
    (cond (string? s) [s] (tuple? s) (filter string? s) (and (v/obj? meta) (v/obj-has? meta "search")) [] nil))
  (var load nil)
  (defn module-env
    "The environment a module's own definitions see, and those definitions."
    [text dir file loading depth]
    (when (> depth module-depth) (fail (string "modules import each other more than " module-depth " deep")))
    (when (loading file) (fail (string "module imports itself: " file)))
    (def m (parse/parse-module text))
    (def menv (child root))
    (load (m :directives) dir menv (merge loading {file true}) (inc depth))
    (each d (m :defs)
      (put menv (string (d :name) "/" (length (d :params))) {:params (d :params) :body (d :body) :env menv}))
    [menv (map |(string ($ :name) "/" (length ($ :params))) (m :defs))])
  (set load
       (fn [directives from env loading depth]
         (each d directives
           (def path (d :path))
           (defn missing [] (fail (string "module not found: " path "\n")))
           (if (d :data)
             (let [[text] (or (locate path ".json" (search-of d) from) (missing))
                   next-value (v/reader (let [left @[text]] |(array/pop left)))
                   values @[]]
               (while (def x (next-value)) (array/push values x))
               (put env (string "$" (d :data)) (tuple ;values))
               (put env (string "$" (d :data) "::" (d :data)) (tuple ;values)))
             (let [[text dir file] (or (locate path ".jq" (search-of d) from) (missing))
                   [menv names] (module-env text dir file loading depth)]
               (each k names
                 (put env (if (= (d :kind) :include) k (string (d :name) "::" k)) (menv k))))))
         env))
  (def env (child root))
  (when implicit
    (def [menv names] (module-env (implicit 0) (implicit 1) "~/.jq" @{} 0))
    (each k names (put env k (menv k))))
  (load directives from env @{} 0))

# ------------------------------------------------------------------
# Checking names before a filter runs

(defn undefined
  ```The names `node` uses that nothing defines, given the variables `vars`
  the command binds and the environment `env` it runs in (the builtins by
  default): messages as jq words them ("f/1 is not defined", "$x is not
  defined").```
  [node vars &opt env]
  (def env (or env root))
  (def faults @[])
  (defn known [scope k] (or (get scope k) (get env k)))
  (defn walk [n scope]
    (when (tuple? n)
      (case (n 0)
        :var (unless (known scope (string "$" (n 1))) (array/push faults (string "$" (n 1) " is not defined")))
        :break (unless (known scope (string "*label*" (n 1))) (array/push faults (string "$*label-" (n 1) " is not defined")))
        :call (do (def k (string (n 1) "/" (length (n 2))))
                (unless (known scope k) (array/push faults (string k " is not defined")))
                (each a (n 2) (walk a scope)))
        :str (each part (n 1) (unless (string? part) (walk part scope)))
        :object (each [k val] (n 1) (walk k scope) (walk val scope))
        :if (do (each [c th] (n 1) (walk c scope) (walk th scope)) (walk (n 2) scope))
        :def (let [d (n 1) inner (table/setproto @{} scope)]
               (put inner (string (d :name) "/" (length (d :params))) true)
               (def body-scope (table/setproto @{} inner))
               (each param (d :params)
                 (if (string/has-prefix? "$" param)
                   (do (put body-scope param true) (put body-scope (string (string/slice param 1) "/0") true))
                   (put body-scope (string param "/0") true)))
               (walk (d :body) body-scope)
               (walk (n 2) inner))
        :label (walk (n 2) (put (table/setproto @{} scope) (string "*label*" (n 1)) true))
        (let [pattern-node (case (n 0) :as 2 :reduce 2 :foreach 2)]
          (if pattern-node
            (let [inner (table/setproto @{} scope)]
              (defn bind-names [pat]
                (case (pat 0)
                  :pvar (put inner (string "$" (pat 1)) true)
                  :parr (each q (pat 1) (bind-names q))
                  :pobj (each [k sub var-name] (pat 1)
                          (walk k scope)
                          (when var-name (put inner (string "$" var-name) true))
                          (when sub (bind-names sub)))
                  :palt (each q (pat 1) (bind-names q))))
              (bind-names (n pattern-node))
              (walk (n 1) scope)
              (case (n 0)
                :as (walk (n 3) inner)
                :reduce (do (walk (n 3) scope) (walk (n 4) inner))
                :foreach (do (walk (n 3) scope) (walk (n 4) inner) (walk (n 5) inner))))
            (each part (slice n 1) (walk part scope)))))))
  (def top @{})
  (each name vars (put top (string "$" name) true))
  (walk node top)
  faults)

(defn run-filter
  ```Run the filter `node` on `x`: (emit value) for each output. `vars`
  binds the command's variables by name (seen by the builtins too, as
  `env` sees $ENV); `ctx` holds :next-input (fn [] value or nil),
  :stderr (fn [text]), :filename and :line-number (fn [] count), which the
  caller keeps current, :tz, the command's TZ, and :locate, the module
  finder `link` took (for `modulemeta`). `env` is what `link`
  gave, the builtins by default.```
  [node x vars ctx emit &opt env]
  (put ctx :steps 0)
  (put ctx :depth 0)
  (put ctx :vars vars)
  (with-dyns [:jq/ctx ctx]
    (run node (or env root) nil x (fn [_ y] (emit y)))))

(set run-filter-in run-filter)
