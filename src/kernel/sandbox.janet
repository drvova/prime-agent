# The cell sandbox: what a cell can name, how its text is read, and how its
# forms are expanded, checked and instrumented before any of them runs.
#
# A cell's environment is a child of a whitelisted base (`make-safe-base`)
# built from an explicit list of core names. Everything else (os/*, file/*,
# ffi/*, net/*, ev/*, module/*, require/import, dyn/setdyn, the compiler's own
# entry points against other environments, marshal/unmarshal, debug/*) is
# unbound, so a cell that names one is refused before it runs. Macros are
# whitelisted too: a core macro may embed any function value in its
# expansion, so only those whose expansions stay inside the base are open.
#
# Every `while` loop and every `fn` body in a cell gets a call to the cell's
# tick inserted (as a function value, which no cell can name or rebind). The
# tick counts steps against the budget and re-raises a stopped cell's
# cancellation, so a `try` cannot swallow a stop, and the call gives Janet's
# VM a point at which the slice shim's interrupt suspends a busy cell.

(import ../std/json :as json)

(def limits
  "Bounds a cell cannot exceed."
  {:source-bytes (* 1024 1024)      # one cell's text
   :source-depth 512                # nesting of its forms
   :alloc-count (blshift 1 24)      # elements/bytes one allocation may ask for
   :format-width 4096               # a format directive's width or precision
   :output-bytes (* 8 1024 1024)    # printed output kept per cell (the host spills past its cap)
   :value-bytes (* 8 1024 1024)     # rendered result kept per cell (likewise)
   :max-stack 16384})               # a cell fiber's stack, in Janet values

(def open-functions
  "Core functions a cell may call. A decision per name: pure computation only."
  '[+ - * / % mod div < > <= >= = not not= truthy? compare compare< compare> compare=
    compare<= compare>= cmp inc dec min max min-of max-of
    band bor bxor bnot blshift brshift brushift
    zero? pos? neg? odd? even? nan? one? number? int? nat? string? buffer?
    symbol? keyword? tuple? array? table? struct? function? cfunction? fiber?
    nil? boolean? true? false? bytes? indexed? dictionary? empty?
    idempotent? abstract? type length get in get-in put put-in update update-in
    keys values pairs kvs next has-key? has-value? merge merge-into table
    table/clone table/to-struct table/getproto table/setproto table/rawget
    struct struct/to-table struct/getproto struct/with-proto struct/proto-flatten
    tuple tuple/slice tuple/brackets tuple/type tuple/setmap tuple/sourcemap
    array array/push array/pop array/peek array/slice array/concat array/insert
    array/remove array/fill array/clear array/trim array/join array/weak
    string string/slice string/split string/join string/find string/find-all
    string/replace string/replace-all string/has-prefix? string/has-suffix?
    string/trim string/triml string/trimr string/ascii-lower string/ascii-upper
    string/reverse string/bytes string/from-bytes string/check-set string/format
    buffer buffer/push buffer/push-string buffer/push-byte buffer/push-word
    buffer/push-uint16 buffer/push-uint32 buffer/push-uint64 buffer/push-float32
    buffer/push-float64 buffer/push-at buffer/slice buffer/clear buffer/popn
    buffer/blit buffer/bit buffer/bit-set buffer/bit-clear buffer/bit-toggle
    buffer/trim buffer/fill buffer/format
    symbol keyword symbol/slice keyword/slice describe scan-number
    map mapcat filter reduce reduce2 accumulate accumulate2 count keep find
    find-index index-of some every? any? all sort sort-by sorted sorted-by
    reverse reverse! distinct frequencies group-by partition partition-by
    interleave interpose flatten flatten-into take take-while take-until drop
    drop-while drop-until last first identity comp juxt* partial complement
    apply zipcoll invert slice sum product freeze thaw deep= deep-not=
    peg/match peg/compile peg/find peg/find-all peg/replace peg/replace-all
    parse parser/new parser/consume parser/produce parser/status parser/error
    parser/has-more parser/eof parser/byte parser/insert parser/flush
    parser/where parser/state parser/clone
    print prin printf pp eprint eprin eprintf error errorf propagate yield
    resume cancel fiber/status fiber/current fiber/last-value fiber/can-resume?
    fiber/maxstack fiber/new hash return keep-syntax keep-syntax!
    math/abs math/acos math/asin math/atan math/atan2 math/cbrt math/ceil
    math/cos math/cosh math/exp math/exp2 math/expm1 math/floor math/gamma
    math/gcd math/hypot math/lcm math/log math/log10 math/log1p math/log2
    math/log-gamma math/next math/pow math/round math/sin math/sinh math/sqrt
    math/tan math/tanh math/trunc math/pi math/e math/inf math/-inf math/nan
    math/int-min math/int-max math/int32-min math/int32-max
    int/s64 int/u64 int/to-number int/to-bytes
    string/repeat buffer/new buffer/new-filled array/new array/new-filled
    range table/new])

(def open-macros
  "Core macros a cell may use; each expands only to open names and special forms."
  '[defn defn- defmacro defmacro- let when unless if-let when-let if-not
    cond case match loop seq catseq tabseq generate each eachp eachk
    for forv repeat forever -> ->> -?> -?>> as-> as?-> and or try protect
    with-syms default ++ -- += -= *= /= %= comment assert label prompt
    when-with if-with with varfn var- def- defer edefer chr short-fn juxt
    toggle tracev])

(def closed-reasons
  "Why notable names are left out (the rest of core is out by default)."
  {'os/* "processes, files, the clock and the environment" 'file/* "files"
   'ffi/* "native code" 'net/* "sockets" 'ev/* "the event loop and threads"
   'require "loading code from disk" 'import "loading code from disk"
   'dyn "the fiber's dynamic bindings" 'setdyn "the fiber's dynamic bindings"
   'eval "an environment of the caller's choice (a session-bound eval is open)"
   'compile "an environment of the caller's choice" 'marshal "arbitrary images"
   'unmarshal "arbitrary bytecode" 'asm "arbitrary bytecode" 'debug/* "the VM"
   'fiber/setenv "another fiber's environment" 'fiber/getenv "the session environment"
   'fiber/setmaxstack "the cell's stack bound" 'math/random "unseeded state"
   'gccollect "the collector" 'with-dyns "dynamic bindings" 'curenv "the environment"})

# ------------------------------------------------------------------
# Allocation guards

(defn- check-count [who n]
  (when (and (number? n) (> n (limits :alloc-count)))
    (errorf "%s: %d exceeds the allocation limit of %d" who n (limits :alloc-count)))
  (when (and (number? n) (neg? n)) (errorf "%s: negative count %d" who n)))

(def- format-directive
  (peg/compile ~(any (+ (* "%" (? (some (set "-+ #0"))) (? (capture (some (range "09"))))
                           (? (* "." (capture (some (range "09"))))) (range "az" "AZ"))
                        1))))

(defn- check-format [who fmt]
  (when (bytes? fmt)
    (each w (or (peg/match format-directive fmt) [])
      (when (> (scan-number w) (limits :format-width))
        (errorf "%s: field width %s exceeds %d" who w (limits :format-width))))))

(def guards
  "Replacements for the open functions that allocate by a count."
  {'string/repeat (fn guarded-string/repeat [s n] (check-count "string/repeat" (* (length s) n)) (string/repeat s n))
   'buffer/new (fn guarded-buffer/new [n] (check-count "buffer/new" n) (buffer/new n))
   'buffer/new-filled (fn guarded-buffer/new-filled [n &opt b] (check-count "buffer/new-filled" n) (buffer/new-filled n b))
   'array/new (fn guarded-array/new [n] (check-count "array/new" n) (array/new n))
   'array/new-filled (fn guarded-array/new-filled [n &opt v] (check-count "array/new-filled" n) (array/new-filled n v))
   'table/new (fn guarded-table/new [n] (check-count "table/new" n) (table/new n))
   'range (fn guarded-range [& args]
            (def [a b s] (case (length args) 1 [0 (args 0) 1] 2 [(args 0) (args 1) 1] args))
            (when (and (number? s) (not (zero? s)))
              (check-count "range" (math/ceil (/ (- b a) s))))
            (range ;args))
   'string/format (fn guarded-string/format [fmt & xs] (check-format "string/format" fmt) (string/format fmt ;xs))
   'buffer/format (fn guarded-buffer/format [buf fmt & xs] (check-format "buffer/format" fmt) (buffer/format buf fmt ;xs))
   'printf (fn guarded-printf [fmt & xs] (check-format "printf" fmt) (printf fmt ;xs))
   'eprintf (fn guarded-eprintf [fmt & xs] (check-format "eprintf" fmt) (eprintf fmt ;xs))
   'errorf (fn guarded-errorf [fmt & xs] (check-format "errorf" fmt) (errorf fmt ;xs))
   'fiber/new (fn guarded-fiber/new [f &opt mask env]
                # A fiber that blocks interrupts (:r, or :a) would keep a busy
                # cell from ever yielding to its thread's event loop.
                (when (and mask (or (string/find "r" mask) (string/find "a" mask)))
                  (error "fiber/new: a cell's fiber may not block interrupt signals (:r or :a)"))
                (when (and env (not (table? env))) (error "fiber/new: env must be a table"))
                # A cell's fibers keep its environment, where its stop is recorded.
                (def mask (string (or mask "y")
                                  (if (or env (string/find "i" (or mask "")) (string/find "p" (or mask "")))
                                    "" "i")))
                (def fib (fiber/new f mask env))
                (fiber/setmaxstack fib (limits :max-stack))
                fib)})

# ------------------------------------------------------------------
# The base environment

(defn make-safe-base
  ```Build the whitelisted base environment: a table with no prototype holding
  copies of the open bindings (guarded where they allocate), json/decode and
  json/encode, and `extra` bindings (symbol -> value).```
  [&opt extra]
  (def base @{})
  (each name (array/concat @[] open-functions open-macros)
    (def b (get root-env name))
    (unless b (errorf "sandbox: %s is not a core binding" name))
    (put base name (merge-into @{} b {:value (get guards name (b :value))})))
  (put base 'json/decode @{:value json/decode :doc "(json/decode text &opt keys)"})
  (put base 'json/encode @{:value json/encode-string :doc "(json/encode value)"})
  (eachp [k v] (or extra {}) (put base k @{:value v}))
  base)

(defn make-session-env
  "A session's own mutable environment: a child of the base."
  [base]
  (table/setproto @{} base))

# ------------------------------------------------------------------
# Reading a cell

(defn- depth-of [x d]
  (when (> d (limits :source-depth))
    (errorf "cell: source nested deeper than %d" (limits :source-depth)))
  (cond
    (or (tuple? x) (array? x)) (each y x (depth-of y (inc d)))
    (dictionary? x) (eachp [k v] x (depth-of k (inc d)) (depth-of v (inc d))))
  nil)

(defn read-cell
  "Parse a cell's text into its forms, raising a parse error with line and column."
  [text]
  (when (> (length text) (limits :source-bytes))
    (errorf "cell: source of %d bytes exceeds %d" (length text) (limits :source-bytes)))
  (def p (parser/new))
  (def forms @[])
  (parser/consume p text)
  # A stray closing delimiter leaves the parser in error: report that error.
  (unless (= (parser/status p) :error) (parser/eof p))
  (while (parser/has-more p) (array/push forms (parser/produce p)))
  (when-let [err (parser/error p)]
    (def [line col] (parser/where p))
    (errorf "parse error: %s at line %d, column %d" err line col))
  (each f forms (depth-of f 0))
  forms)

# ------------------------------------------------------------------
# Instrumenting expanded forms

(defn- fn-body-start [form]
  # (fn name? [params] body...) -> index of the first body form
  (var i 1)
  (while (and (< i (length form)) (not (and (indexed? (form i)) (not (tuple? (form i)))))
              (not (and (tuple? (form i)) (= :brackets (tuple/type (form i))))))
    (++ i))
  (inc i))

(defn instrument
  ```Insert a call of `tick` (the function value itself) at the top of every
  `while` body and every `fn` body in a fully expanded form. Quoted data is
  left alone; in a quasiquote only the unquoted parts are code.```
  [form tick]
  (def call (tuple tick))
  # Core macros (try, generate, label, defer...) embed core's own fiber/new;
  # every fiber cell code makes goes through the guarded one instead.
  (def raw-fiber-new (get-in root-env ['fiber/new :value]))
  (def guarded-fiber-new (guards 'fiber/new))
  (var walk-quasi nil)
  (defn walk [x]
    (cond
      (and (tuple? x) (= (tuple/type x) :parens) (not (empty? x)))
      (let [head (first x)
            out (case head
                  'quote x
                  'quasiquote (tuple 'quasiquote (walk-quasi (x 1)))
                  'while (tuple 'while (walk (get x 1)) call ;(map walk (slice x 2)))
                  'fn (let [i (fn-body-start x)]
                        (tuple ;(slice x 0 i) call ;(map walk (slice x i))))
                  (tuple ;(map walk x)))]
        (if (= out x) x (tuple/setmap out ;(tuple/sourcemap x))))
      (tuple? x) (tuple/brackets ;(map walk x))
      (array? x) (array ;(map walk x))
      (struct? x) (struct ;(mapcat (fn [[k v]] [(walk k) (walk v)]) (pairs x)))
      (table? x) (table ;(mapcat (fn [[k v]] [(walk k) (walk v)]) (pairs x)))
      (= x raw-fiber-new) guarded-fiber-new
      x))
  (set walk-quasi
       (fn [x]
         (cond
           (and (tuple? x) (or (= (first x) 'unquote) (= (first x) 'splice)))
           (tuple (first x) (walk (x 1)))
           (tuple? x) (let [t (map walk-quasi x)]
                        (if (= (tuple/type x) :brackets) (tuple/brackets ;t) (tuple ;t)))
           (array? x) (array ;(map walk-quasi x))
           x)))
  (walk form))

# ------------------------------------------------------------------
# Checking a cell before it runs

(defn- defined-name [expanded]
  # (def name ...) or (var name ...) -> name (destructuring forms: their symbols)
  (when (and (tuple? expanded) (or (= (first expanded) 'def) (= (first expanded) 'var)))
    (def target (get expanded 1))
    (def out @[])
    (defn collect [t]
      (cond (symbol? t) (array/push out t)
            (indexed? t) (each y t (collect y))
            (dictionary? t) (each y (values t) (collect y))))
    (collect target)
    out))

(defn- macro-def? [expanded]
  (and (tuple? expanded) (= (first expanded) 'def) (index-of :macro expanded)))

(defn- unknown-symbol [msg]
  (when-let [m (peg/match ~(* "unknown symbol " (capture (some 1))) msg)] (first m)))

(defn precheck
  ```Expand and compile every form of a cell in a scratch child of `env`, with
  stubs for names the cell's earlier forms define, and refuse the cell if any
  form references a name nothing binds. Runs no form. A form following a macro
  the same cell defines is checked when it runs instead.```
  [forms env]
  (def scratch (table/setproto @{} env))
  (var after-macro false)
  (each form forms
    (unless after-macro
      (def expanded (macex form))
      (if (macro-def? expanded)
        (set after-macro true)
        (do
          (def compiled (compile expanded scratch "cell"))
          (when (table? compiled)
            (def msg (string (compiled :error)))
            (if-let [sym (unknown-symbol msg)]
              (errorf "compile error: unknown symbol %s" sym)
              (errorf "compile error: %s" msg)))
          (each n (or (defined-name expanded) [])
            (put scratch n (if (= (first expanded) 'var) @{:ref @[nil]} @{:value nil}))))))))
