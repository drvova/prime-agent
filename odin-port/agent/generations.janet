# Durable, versioned behavioural improvement (RSI) for cells.
#
# A generation is a candidate cell's source plus a manifest (provenance, rationale,
# content hash, validation evidence, approval). It moves staged -> validated|rejected
# -> approved, and only an approved generation whose source still matches its
# approved hash can be activated. Candidate code never runs in the host before
# approval: validation happens in the sandboxed worker, against the candidate's own
# tests plus the store's fixed regression fixtures. A test is {:name :source :expect}:
# the worker only reports what each source evaluated to and the host compares it with
# the expectation, which never enters the worker, so a candidate cannot forge a pass
# by redefining assertions.
#
# Approval is per process: native/confirm asks the human on the terminal and only a "yes"
# approves the content (source hash and capabilities) in this process; native/approved? is
# that, and nothing else can make it true. Every load of a generation's code (activation,
# rollback, the start of every process that runs generations, restore-active) requires it,
# so each process asks before it loads one: the manifest's :status :approved and :approval
# ({:hash :capabilities :by :at}) only record that a human approved it once, since the
# store is files any of the user's commands can rewrite. For the same reason validation is
# run again before each question and the summary shows those results, never the manifest's
# :evidence.
#
# An activated cell runs in the host, so it is compiled against a capability environment
# (native/cell-env, cell_env.odin): a fixed core of data and control functions, no
# prototype, plus only the host functions its declared :capabilities grant. The
# capabilities are shown to the reviewer and approved with the source hash.
# Validation loads the candidate the same way, so what passed is what can be activated.
#
# Layout: <root>/<id>/source.janet, <root>/<id>/manifest.jdn, and <root>/active.jdn
# mapping each cell to its activation history (last is active), the single record
# of what is active. Every file is written atomically by the native store.

(def- name-peg (peg/compile ~(* (range "az") (any (+ (range "az" "09") "-")) -1)))
(defn- cell-name? [x] (and (keyword? x) (truthy? (peg/match name-peg x))))
# Ids and cell names become path segments: lowercase letters, digits and dashes only.
(def- id-peg (peg/compile ~(* (some (+ (range "az" "09") "-")) -1)))

# An activated cell's code runs on the host's thread, so each call into it (loading its
# source, its :start, a contributed tool's :run, a hook, a provider's :shape) runs in a
# fiber of its own that may run for at most cell-cpu-seconds, and allocate at most
# cell-memory-bytes, before the VM interrupts it (native/cell-resume, cell_env.odin); the
# call then fails. Its memory is what the call allocates, as Janet counts it, the
# collector waiting until it returns (what the host does for it, between resumes, is not
# counted).
#
# Host code never runs in that fiber, where an interrupt would leave it half done: the
# host functions a cell can call (its grants; a hook's next and on-event) are given to it
# as host-call stubs, which signal (user6, which no fiber of a cell masks) a request to
# the bounded call, which performs it in its caller's fiber and resumes the cell with the
# result, or with its error raised. A grant's time counts against the call; next and
# on-event wait for the model or a tool, and do not. Only data crosses back: a cell's
# results and the arguments it passes the host hold no function (cell-data), but in the
# slots that carry its code, which are bounded in turn.
#
# What a generation holds between calls is bounded too: after each call, what its code can
# still reach (its compiled forms' constants, the functions and declarations it handed the
# host, what their closures hold; native/cell-retained) may be at most cell-retained-bytes,
# else the generation is stopped (retire) and every later call into it fails.
(var cell-cpu-seconds 5)
(var cell-memory-bytes (* 64 1024 1024))
(var cell-retained-bytes (* 64 1024 1024))

(defn- host-call [f charged] (fn host-call [& args] (signal 6 [f args charged])))

# Why a call was stopped.
(defn- stopped [] (string "an activated cell ran for more than its " cell-cpu-seconds " seconds and was stopped"))
(defn- stopped-memory []
  (string "an activated cell allocated more than its " (/ cell-memory-bytes 1024 1024) " MiB and was stopped"))
(defn- stopped-value []
  (string "an activated cell built a tuple or struct of more than 1000000 values, or a table or struct "
          "whose keys are as many together (shared parts counted each time), and was stopped"))

# A loaded generation: :roots, a weak-keyed table of what the host holds of it (each bounded
# function, which the host holds as long as it may call it, with the cell's function and the
# declaration that carried it as its value; its environment while it loads), :held, the
# declarations it handed over without a function (a provider's without :shape), :thunks,
# its compiled top-level forms (their definitions, nested ones included, are its code),
# :dead, the error every call fails with once it held too much, and :exhausted, the owner's
# (fn [error]) then.
(defn- new-cell [exhausted] @{:roots (table/weak-keys 8) :held @[] :thunks @[] :exhausted exhausted})

(defn- check-retained [cell]
  (when (> (native/cell-retained [(cell :roots) (cell :held)] (cell :thunks) cell-retained-bytes) cell-retained-bytes)
    (def err (string "an activated cell holds more than its " (/ cell-retained-bytes 1024 1024)
                     " MiB between calls and was stopped"))
    (put cell :dead err)
    (table/clear (cell :roots))
    (array/clear (cell :held))
    (array/clear (cell :thunks))
    (when-let [exhausted (cell :exhausted)] (protect (exhausted err)))
    (error err)))

# x when it holds no function or native function (one the host would call when it
# indexes x, unbounded), else an error naming what. Tuples and structs are walked as a tree
# (they are compared by value, so they cannot be marked seen cheaply): the walk stops at
# cell-data-max-nodes values, which bounds it, and bounds as a tree every tuple and struct a
# cell gets from the host (the same bound as on those it builds, CELL_VALUE_NODES in
# cell_env.odin). With tree, tables and arrays are walked at each reference too (a cycle
# included), as a host walk that expands shared parts sees them, and their text counts
# against cell-memory-bytes: json-encode's value is checked so, which bounds what it writes.
(def cell-data-max-nodes 1000000)

(defn- cell-data [x what &opt tree]
  (def seen @{})
  (var nodes 0)
  (var text 0)
  (defn too-large [] (error (string what " is too large (more than " cell-data-max-nodes
                                    " values, or " (/ cell-memory-bytes 1024 1024)
                                    " MiB of text, shared parts counted each time)")))
  (defn walk [x]
    (when (> (++ nodes) cell-data-max-nodes) (too-large))
    (when (and tree (bytes? x) (> (+= text (length x)) cell-memory-bytes)) (too-large))
    (cond
      (or (function? x) (cfunction? x)) (error (string what " may hold no function"))
      (or (table? x) (array? x))
      (unless (seen x) (unless tree (put seen x true)) (each v (if (table? x) (kvs x) x) (walk v)))
      (struct? x) (each v (kvs x) (walk v))
      (tuple? x) (each v x (walk v))))
  (walk x)
  x)

# The fiber of one call into a cell: (f ;args), performing the host calls it signals;
# [:ok value], or [:error err fiber] (fiber: the cell's, to propagate it from).
(defn- run-fiber [f args env]
  (def fiber (if env (fiber/new (fn [] (f ;args)) :e env) (fiber/new (fn [] (f ;args)) :i)))
  (var left cell-cpu-seconds)
  (var left-bytes cell-memory-bytes)
  (var input nil)
  (var raise false)
  (var result nil)
  (var charged-since nil)
  (while (not result)
    (def [sig value spent at allocated] (native/cell-resume fiber input raise left left-bytes charged-since))
    (-= left spent)
    (-= left-bytes allocated)
    (set charged-since nil)
    (case sig
      :ok (set result [:ok value])
      :error (set result [:error value fiber])
      :interrupt (set result [:error (stopped)])
      :memory (set result [:error (stopped-memory)])
      :too-large (set result [:error (stopped-value)])
      # A host call's error (its result's refusal included) is raised in the cell, so its
      # fiber always finishes.
      :user6 (let [[host host-args charged] value
                   [ok out] (protect (cell-data (host ;host-args) "what the host returns a cell"))]
               (when charged (set charged-since at))
               (set input out)
               (set raise (not ok)))
      (set result [:error (string "an activated cell raised " sig)])))
  result)

# Runs (f ;args), a call into cell, in a fiber with environment env (default: the caller's),
# performing the host calls it signals; its value. After it, whether it returned or failed,
# what the cell holds is measured (check-retained).
(defn- run-bounded [cell f args env]
  (when-let [dead (cell :dead)] (error dead))
  (def [how value fiber] (run-fiber f args env))
  (check-retained cell)
  (cond
    (= how :ok) value
    fiber (propagate value fiber)
    (error value)))

# f bounded: each call runs as above, its function arguments (the host's next and on-event)
# given as host calls and its result data. With raw, its arguments are passed as they are.
(defn- bounded [cell f &opt raw]
  (def call
    (fn bounded-call [& args]
      (def passed (if raw args (map |(if (function? $) (host-call $ false) (cell-data $ "an argument to a cell")) args)))
      (cell-data (run-bounded cell f passed nil) "what a cell returns")))
  (put (cell :roots) call f)
  call)

# A declaration the cell hands the host: data, but key, which may hold the cell's function,
# bounded (raw: called with the host's own arguments as they are).
(defn- with-bounded [cell declaration key &opt raw]
  (unless (dictionary? declaration) (error "a declaration must be a table or struct"))
  (eachp [k v] declaration (unless (= k key) (cell-data v (string "a declaration's " k))))
  (def f (get declaration key))
  (if (function? f)
    (let [call (bounded cell f raw)
          handed (merge declaration {key call})]
      (put (cell :roots) call [f handed])
      handed)
    (do (array/push (cell :held) declaration) declaration)))

# What a generation may declare it needs. Every cell has the core and contribute-tool.
# :grants makes a loaded cell's host functions.
(def cell-capabilities
  {:json {:doc "encode and decode JSON (json-encode, json-decode)"
          :grants (fn [cell]
                    {'json-encode (host-call (fn [x & opts] (json-encode (cell-data x "json-encode's value" true) ;(cell-data opts "json-encode's options"))) true)
                     'json-decode (host-call (fn [& args] (json-decode ;(cell-data args "json-decode's arguments"))) true)})}
   :hooks {:doc (string "wrap model requests and tool calls (around): sees every request and result "
                        "and can make tool calls with the session's access")
           :grants (fn [cell]
                     {'around (host-call (fn [scope key wrapper]
                                           (unless (function? wrapper) (error "hook wrapper must be a function"))
                                           (around scope (cell-data key "a hook point") (bounded cell wrapper)))
                                         true)})}
   :providers {:doc "contribute provider endpoints (contribute-provider); credentials still reach only natively bound origins"
               :grants (fn [cell]
                         {'contribute-provider (host-call (fn [scope declaration]
                                                            (contribute-provider scope (with-bounded cell declaration :shape)))
                                                          true)})}})

(defn- capabilities? [x]
  (and (indexed? x) (<= (length x) (length cell-capabilities))
       (all |(and (bytes? $) (get cell-capabilities (keyword $))) x)))
(defn- capability-list [x] (sorted (distinct (map keyword (or x [])))))

(defn- in-env [cell env f] (run-bounded cell f [] env))

(defn- capability-env [cell capabilities macros]
  (native/cell-env macros (merge {'contribute-tool (host-call (fn [scope declaration]
                                                                (contribute-tool scope (with-bounded cell declaration :run)))
                                                              true)}
                                 ;(map |((get-in cell-capabilities [$ :grants]) cell) capabilities))))


# A macro's expansion may insert core values the cell must not hold (try inserts fiber/new,
# resume and fiber/status; match's [a & rest] slice; seq put): such a value may only be
# called where the expansion put it, at the head of a call outside any quote, and only if
# native/cell-inserted (cell_env.odin) names what the cell calls instead (the cell core's
# guarded or checked binding of the same name, put in its place by construct-checked, or try's
# fiber control as it is); any other is refused. Anywhere else (an argument, a bracket tuple,
# a literal, anything quoted) only the environment's own values may appear.
# Two forms the compiler turns into instructions that allocate without the checks a cell's
# memory has (cell_env.odin) are refused, quoted or not: (set (ds key) v), which grows an
# array or buffer to any index (a cell calls put, which is guarded), and a splice, which
# copies a value once per ; with no check between (a cell calls apply, array/concat or
# tuple/join).
(defn- check-values [form allowed]
  (def inserted (native/cell-inserted))
  (defn foreign? [v] (and (or (function? v) (cfunction? v)) (not (get allowed v))))
  (defn walk [x quoted]
    (when (tuple? x)
      (when (= 'splice (first x))
        (error "generation: a cell cannot splice (;); apply, array/concat or tuple/join do it"))
      (when (and (= 'set (first x)) (tuple? (get x 1)))
        (error "generation: a cell cannot (set (ds key) value); put does it")))
    (cond
      (tuple? x)
      (let [quoted (or quoted (index-of (first x) ['quote 'quasiquote]))
            call (and (not quoted) (= :parens (tuple/type x)))]
        (eachp [i v] x
          (if (and call (= i 0) (or (function? v) (cfunction? v)))
            (unless (or (get allowed v) (get inserted v))
              (error (string "generation: a macro inserted a core value a cell cannot call (" (describe v) ")")))
            (walk v quoted))))
      (or (array? x) (table? x) (struct? x))
      (each v (if (dictionary? x) (kvs x) x) (walk v quoted))
      (foreign? x)
      (error (string "generation: a core value outside the capability environment (" (describe x)
                     ") cannot be held by a cell"))))
  (walk form false))

# A tuple or struct a cell builds is checked (native/cell-value, cell_env.odin), so none it
# holds is larger as a tree than one native comparison may walk. In checked code (after
# check-values), a bracket tuple or struct that is not all literal data, and every table
# (the instruction that makes one inserts all its keys at once), becomes a call of the
# checked constructor (checked :tuple, :struct, :table), a function's rest parameter (& xs,
# &keys k) is checked first (checked :value), and a core value a macro inserted at a call's
# head becomes what the cell calls instead (native/cell-inserted); fn parameters, def and
# var patterns and quoted forms are left as they are.
(defn- construct-checked [form checked]
  (def inserted (native/cell-inserted))
  (defn literal? [x]
    (cond
      (or (number? x) (string? x) (keyword? x) (boolean? x) (nil? x)) true
      (tuple? x) (and (= :brackets (tuple/type x)) (all literal? x))
      (struct? x) (all literal? (kvs x))
      false))
  (defn call [at & items] (if (tuple? at) (tuple/setmap (tuple ;items) ;(tuple/sourcemap at)) (tuple ;items)))
  (var code nil)
  (defn code-fn [x]
    (def at (if (or (symbol? (get x 1)) (keyword? (get x 1))) 2 1))
    (def params (get x at))
    (def body (map code (tuple/slice x (+ at 1))))
    (def rest (when (indexed? params)
                (when-let [i (or (index-of '& params) (index-of '&keys params))] (get params (+ i 1)))))
    (when (and rest (not (symbol? rest))) (error "generation: a cell's rest parameter must be a symbol"))
    (keep-syntax x [;(tuple/slice x 0 (+ at 1))
                    ;(if rest [(call x (checked :value) rest)] [])
                    ;(if (and rest (empty? body)) [nil] body)]))
  (set code
    (fn [x]
      (cond
        (and (tuple? x) (= :brackets (tuple/type x)))
        (if (literal? x) x (call x (checked :tuple) ;(map code x)))
        (tuple? x)
        (case (first x)
          'quote x
          'quasiquote x
          'fn (code-fn x)
          'def (keep-syntax x [;(tuple/slice x 0 2) ;(map code (tuple/slice x 2))])
          'var (keep-syntax x [;(tuple/slice x 0 2) ;(map code (tuple/slice x 2))])
          (if (empty? x) x
            (let [head (first x)]
              (keep-syntax x [(if (or (function? head) (cfunction? head)) (get inserted head head) (code head))
                              ;(map code (tuple/slice x 1))]))))
        (struct? x) (if (literal? x) x (call nil (checked :struct) ;(map code (kvs x))))
        (array? x) (map code x)
        (table? x) (call nil (checked :table) ;(map code (kvs x)))
        x)))
  (code form))

# Evaluates cell source in its capability environment: each form is expanded with the
# allowed macros, then compiled against an environment without them (check-values above),
# its tuples and structs built checked (construct-checked, native/cell-code). Expanding and
# evaluating each form, and the cell's :start, are bounded calls (above). A cell cannot
# define macros: a binding marked :macro would make the compiler hand it the expanded forms,
# core values included. exhausted, when given, is called with the error once the generation
# held more than cell-retained-bytes after a call (check-retained).
(defn load-cell-source [source capabilities &opt exhausted]
  (assert (capabilities? capabilities) "unknown capability")
  (def capabilities (capability-list capabilities))
  (def cell (new-cell exhausted))
  (def expand-env (capability-env cell capabilities true))
  (def env (capability-env cell capabilities false))
  (def allowed (tabseq [[_ binding] :pairs env] (binding :value) true))
  (def checked {:tuple (get-in env ['tuple :value]) :struct (get-in env ['struct :value])
                :table (get-in env ['table :value]) :value native/cell-value})
  # While it loads, its top-level bindings are what it holds.
  (put (cell :roots) env true)
  (var value nil)
  (each form (parse-all source)
    (def expanded (in-env cell expand-env |(macex form)))
    (check-values expanded allowed)
    (def thunk (compile (construct-checked expanded checked) env "generation"))
    (unless (function? thunk) (error (string "compile error: " (get thunk :error))))
    (native/cell-code thunk)
    (array/push (cell :thunks) thunk)
    (set value (in-env cell env thunk))
    (eachp [name binding] env
      (when (and (table? binding) (binding :macro))
        (error (string "generation: cells cannot define macros (" name ")")))))
  (put (cell :roots) env nil)
  # A cell's settings are declared with JSON types (keywords), as a tool's parameters are,
  # so no check of the cell's own runs, unbounded, when it starts.
  (when (and (dictionary? value) (get value :settings)) (contract-schema (cell-data (value :settings) "a cell's settings")))
  (if (dictionary? value) (with-bounded cell value :start true) value))

# Bounds on what proposals may put in the store; open-generations :quota overrides them.
#   :pending  generations awaiting validation or review (staged or validated)
#   :per-hour generations staged in the last hour, all sessions together
#   :total    generations kept;  :bytes  bytes of sources and manifests kept
#   :source   bytes of one candidate's source;  :tests  tests of one candidate
(def default-quota {:pending 20 :per-hour 30 :total 500 :bytes (* 32 1024 1024)
                    :source (* 256 1024) :tests 32})

(def proposal-fields
  [[:cell cell-name? true] [:source string? true] [:rationale string? true]
   [:proposed-by string? true] [:tests indexed? false] [:capabilities capabilities? false]])

(def test-fields [[:name string? true] [:source string? true] [:expect (fn [_] true) true]])

# providers: the extra provider declarations of the live runtime (providers.jdn and models.json, see
# standard-runtime), so validation starts a candidate over the same base cells and the
# reviewer is told which provider cell it replaces.
(defn open-generations [root &named regressions quota providers]
  (os/mkdir root)
  (each test (or regressions []) (contract-decode test-fields test))
  @{:root root :regressions (or regressions []) :quota (merge default-quota (or quota {}))
    :providers (tuple ;(or providers []))})

(defn- path [store & parts] (string/join [(store :root) ;parts] "/"))
(defn- read-jdn [file] (when (os/stat file) (parse (slurp file))))
(defn- write-jdn [file value] (native/write-atomic file (string/format "%j" value)))

(defn read-generation [store id]
  (assert (and (string? id) (peg/match id-peg id)) (string "invalid generation id " id))
  (def manifest (read-jdn (path store id "manifest.jdn")))
  (assert manifest (string "unknown generation " id))
  manifest)

(defn- update-manifest [store id changes]
  (def manifest (merge (read-generation store id) changes))
  (write-jdn (path store id "manifest.jdn") manifest)
  manifest)

(defn- verified-source [store manifest]
  (def source (slurp (path store (manifest :id) "source.janet")))
  (assert (= (manifest :hash) (native/sha256 source))
          (string "generation " (manifest :id) " source does not match its hash"))
  (string source))

(defn active-history [store] (or (read-jdn (path store "active.jdn")) {}))

(defn active-generation [store cell] (last (get (active-history store) cell [])))

# The ids of the store's generations (directories named as ids, holding a manifest).
(defn generation-ids [store]
  (filter |(and (peg/match id-peg $) (os/stat (path store $ "manifest.jdn")))
          (or (os/dir (store :root)) [])))

# Refuses a proposal that would exceed the store's quota, with the reason.
(defn- check-quota [store p]
  (def quota (store :quota))
  (def tests (or (p :tests) []))
  (when (> (length (p :source)) (quota :source))
    (errorf "proposal refused: the source is %d bytes, at most %d" (length (p :source)) (quota :source)))
  (when (> (length tests) (quota :tests))
    (errorf "proposal refused: %d tests, at most %d" (length tests) (quota :tests)))
  (var pending 0) (var recent 0) (var bytes 0)
  (def ids (generation-ids store))
  (def hour-ago (- (os/time) 3600))
  (each id ids
    (def m (try (read-generation store id) ([_] {})))
    (when (index-of (m :status) [:staged :validated]) (++ pending))
    (when (>= (or (m :staged-at) 0) hour-ago) (++ recent))
    (each file ["source.janet" "manifest.jdn"]
      (+= bytes (or (os/stat (path store id file) :size) 0))))
  (when (>= pending (quota :pending))
    (errorf "proposal refused: %d generations already await validation or review (at most %d); approve or decline them, or `prime-odin generations prune`" pending (quota :pending)))
  (when (>= recent (quota :per-hour))
    (errorf "proposal refused: %d generations were staged in the last hour (at most %d); try again later" recent (quota :per-hour)))
  (when (>= (length ids) (quota :total))
    (errorf "proposal refused: the store keeps %d generations (at most %d); `prime-odin generations prune` removes rejected and declined ones" (length ids) (quota :total)))
  (when (> (+ bytes (length (p :source)) (length (string/format "%j" tests))) (quota :bytes))
    (errorf "proposal refused: the store would exceed %d bytes" (quota :bytes))))

# The base provider cell (built-in, providers.jdn or models.json) a generation of cell would replace, as
# the store knows the base: a description, or nil.
(defn- store-base-cell [store cell]
  (def extra (find |(= cell (get $ :id)) (or (store :providers) [])))
  (cond
    (= :models.json (get extra :origin)) (string "the models.json provider cell " cell)
    (get builtin-cells cell) (string "the built-in provider cell " cell)
    extra (string "the providers.jdn provider cell " cell)))

# A generation that replaces a provider cell is that provider: it must say so. Checked at
# staging against the store's base, and against the live runtime when loaded (activation,
# boot, rollback); activation also refuses to replace, without it, a running cell that
# contributes a provider.
(defn- check-provider-cell [replaced capabilities]
  (when replaced
    (assert (has-value? (capability-list capabilities) :providers)
            (string "a generation of " replaced " needs the providers capability"))))

(defn stage-generation [store proposal]
  (def p (contract-decode proposal-fields proposal))
  (each test (or (p :tests) []) (contract-decode test-fields test))
  (check-provider-cell (store-base-cell store (p :cell)) (p :capabilities))
  (check-quota store p)
  (def hash (native/sha256 (p :source)))
  # Unique even for the same source staged twice in one second.
  (def id (string (p :cell) "-" (os/time) "-" (string/slice hash 0 12) "-"
                  (string/join (map |(string/format "%02x" $) (os/cryptorand 3)))))
  (assert (not (os/stat (path store id))) "generation id collision")
  (os/mkdir (path store id))
  (native/write-atomic (path store id "source.janet") (p :source))
  (write-jdn (path store id "manifest.jdn")
             {:id id :cell (p :cell) :hash hash :rationale (p :rationale)
              :proposed-by (p :proposed-by) :tests (or (p :tests) []) :status :staged
              :capabilities (capability-list (p :capabilities))
              :parent (active-generation store (p :cell)) :staged-at (os/time)})
  id)

# Runs in a sandboxed session worker, one per test: the candidate must evaluate to a cell
# declaration that starts in a fresh runtime; the test source then runs with `cell` and
# `runtime` bound and its value is reported. Judging happens in the host. A test runs
# alone in its worker, so it cannot change what another test (a regression) observes.
(defn observe-candidate [source capabilities test &opt providers]
  (try
    (do
      (def cell (load-cell-source source capabilities))
      (def runtime (standard-runtime providers))
      (def started (replace-cell runtime cell))
      (assert (nil? (started :error)) (started :error))
      (def env (table/setproto @{'cell @{:value cell} 'runtime @{:value runtime}} (curenv)))
      (json-encode
        (try {:name (test :name) :value (json-encode (eval-string (test :source) env))}
          ([err] {:name (test :name) :error (string err)}))))
    ([err] (json-encode {:name "load" :error (string err)}))))

# Pairs each test with its own observation (by position: names may repeat).
(defn- judge [tests observations]
  (seq [[test observed] :in (map tuple tests observations)]
    (def expected (json-encode (test :expect)))
    (cond
      (observed :error) {:name (test :name) :ok false :error (observed :error)}
      (= expected (observed :value)) {:name (test :name) :ok true}
      {:name (test :name) :ok false :error (string "expected " expected ", observed " (observed :value))})))

# One test in its own worker: {:name :value} or {:name :error}; a load failure is
# reported under the test's name. The worker is a session without a root (no capability)
# whose cell runs as an untrusted turn (the native trust gate refuses all but reads, which
# need a root, so it cannot ask the user either), bounded by limits {:cpu s :memory-mb n
# :wall s}: by default 5 s of CPU, 512 MiB and 10 s.
(defn- observe [source capabilities test limits providers]
  (def probe {:name (test :name) :source (test :source)})
  (def program (string/format "(observe-candidate %j %j %j '%j)" source capabilities probe providers))
  (def limits (or limits {}))
  (def session (open-eval-session :timeout (get limits :wall 10)
                                  :limits {:cpu (get limits :cpu 5) :memory-mb (get limits :memory-mb 512)}))
  (put session :untrusted true)
  (def run (defer (close-eval-session session) (eval-cell session program)))
  (def o (and (run :ok) (try (json-decode (run :value)) ([_] nil))))
  (cond
    (not (dictionary? o)) {:name (test :name) :error (or (run :error) "malformed observation")}
    (= "load" (o :name)) {:name (test :name) :error (o :error)}
    (= (test :name) (o :name)) o
    {:name (test :name) :error "malformed observation"}))

# The generations of manifest's cell on the active stack now (active.jdn), but manifest's
# own: the last is the one it replaces when it starts or is activated (nil: the base cell).
(defn- live-generations [store manifest]
  (filter |(and $ (not= $ (manifest :id))) (get (active-history store) (manifest :cell) [])))

# The tests of the generations a candidate replaces: every generation on its cell's active
# stack now and the :parent recorded at staging, each with its :parent chain. A new
# generation passes every test its predecessors passed, so the model can add tests but never
# drop one, also when it was staged before the generation it now replaces.
(defn- inherited-tests [store manifest]
  (def tests @[])
  (def seen @{(manifest :id) true})
  (def queue @[;(live-generations store manifest) ;(if (manifest :parent) [(manifest :parent)] [])])
  (while (not (empty? queue))
    (def id (array/pop queue))
    (unless (seen id)
      (put seen id true)
      (def ancestor (read-generation store id))
      (array/concat tests (or (ancestor :tests) []))
      (when (ancestor :parent) (array/push queue (ancestor :parent)))))
  tests)

# The results of validating manifest's generation now, the manifest unchanged. The
# regressions run first (the store's, then those inherited from the generations it
# replaces), then the candidate's own tests, each in a fresh worker.
(defn- validation-results [store manifest limits]
  (def tests @[;(store :regressions) ;(inherited-tests store manifest) ;(manifest :tests)])
  (def source (verified-source store manifest))
  (def capabilities (or (manifest :capabilities) []))
  (def observations (map |(observe source capabilities $ limits (store :providers)) tests))
  (judge tests observations))

# Validation needs at least one test; with none the candidate is rejected.
(defn- passed? [results] (and (not (empty? results)) (all |($ :ok) results)))

(defn validate-generation [store id &named limits]
  (def manifest (read-generation store id))
  (assert (= :staged (manifest :status)) "only staged generations are validated")
  (def results (validation-results store manifest limits))
  (update-manifest store id {:status (if (passed? results) :validated :rejected)
                             :evidence {:results results :validated-at (os/time)}}))

# What a human approves: the source hash and the declared capabilities.
(defn- approved-content [manifest]
  (def capabilities (capability-list (manifest :capabilities)))
  (assert (capabilities? capabilities) "unknown capability")
  (native/sha256 (string "prime generation\nsource " (manifest :hash)
                         "\ncapabilities " (string/join (map string capabilities) " "))))

# Model-written text in the summary cannot pass for the summary's own lines: a field shows
# its newlines escaped, and code is shown with every line prefixed "| ".
(defn one-line [text] (string/replace-all "\n" "\\n" (string text)))
(defn- quoted [text]
  (string/join (map |(string "| " $) (string/split "\n" (string/trimr (string text) "\n"))) "\n"))

# The summary of manifest (default: read now) headed by verb (when asking; default
# "Activate"). results are validation's, run in this process (confirm-generation); without
# them the summary shows the evidence the manifest records, and says so.
(defn approval-summary [store id &named manifest results verb]
  (default manifest (read-generation store id))
  (def shown (or results (get-in manifest [:evidence :results] [])))
  (def capabilities (capability-list (manifest :capabilities)))
  (string (or verb "Activate") " generation " id " of cell " (manifest :cell) "?\n"
          (if (and verb (= :approved (manifest :status)))
            "It is recorded as approved before; it runs in this process only if you approve it now.\n"
            "")
          "Proposed by: " (one-line (manifest :proposed-by)) "\nRationale: " (one-line (manifest :rationale)) "\n"
          "Replaces: " (let [base (store-base-cell store (manifest :cell))
                             replaced (last (live-generations store manifest))]
                         (cond
                           (and replaced base) (string "generation " replaced " (over " base ")")
                           replaced (string "generation " replaced)
                           base base
                           "nothing"))
          "\nSHA-256: " (manifest :hash) "\n"
          "Capabilities: the cell core and contribute-tool"
          (if (empty? capabilities) " only" "")
          (string/join (map |(string "\n  " $ ": " (get-in cell-capabilities [$ :doc])) capabilities)) "\n"
          "Validation: " (length (filter |($ :ok) shown)) "/" (length shown) " passed"
          (if results " (run now)" " (as its manifest records)") "\n"
          (string/join (map |(string "--- test " (string/format "%j" ($ :name)) ", expects "
                                     (string/format "%j" ($ :expect)) " ---\n" (quoted ($ :source)) "\n")
                            (manifest :tests)))
          "--- source ---\n" (quoted (verified-source store manifest)) "\n--- end source ---"))

# Whether manifest's content is approved in this process. When it is not and verb is given,
# validation runs again here and, if it passes, the human is asked on the terminal with the
# summary headed by verb (once per content and process: a "yes" is remembered natively);
# a generation that fails validation now is refused without asking.
(defn- confirm-generation [store manifest verb]
  (def content (approved-content manifest))
  (cond
    (native/approved? content) true
    (nil? verb) false
    (let [results (validation-results store manifest nil)]
      (unless (passed? results)
        (error (string "generation " (manifest :id) " fails validation now ("
                       (length (filter |($ :ok) results)) "/" (length results)
                       " passed); it was not offered for approval")))
      (native/confirm (approval-summary store (manifest :id) :manifest manifest :results results :verb verb)
                      content))))

# A human reviews the summary on the terminal; a "yes" approves the hash and capabilities in
# this process, and the manifest records who approved it and when.
(defn approve-generation [store id &named by]
  (def manifest (read-generation store id))
  (assert (= :validated (manifest :status)) "only validated generations can be approved")
  (if (confirm-generation store manifest "Activate")
    (update-manifest store id {:status :approved
                               :approval {:hash (manifest :hash)
                                          :capabilities (capability-list (manifest :capabilities))
                                          :by (or by "terminal") :at (os/time)}})
    (update-manifest store id {:status :declined})))

# A generation that held more than cell-retained-bytes after a call is stopped as one that
# cannot be restored at boot (restore-active): recorded in (runtime :failed), the cell it
# replaced (the base cell, if any) running instead, still active in active.jdn so
# `generations rollback` works. Its own :start is not yet active: that start fails instead.
(defn- retire [runtime cell-id id start err]
  (when (and start (get-in runtime [:active cell-id]) (= start (get-in runtime [:cells cell-id :start])))
    (put runtime :failed (or (runtime :failed) @{}))
    (put (runtime :failed) cell-id {:id id :error err})
    (if-let [base (get-in runtime [:base cell-id :cell])]
      (replace-cell runtime base)
      (stop-cell runtime cell-id))))

# The cell of generation id, loaded only when a human approved its content in this process;
# with verb the human is asked if not yet (confirm-generation).
(defn- load-cell [store id runtime &opt verb]
  (def manifest (read-generation store id))
  (assert (= :approved (manifest :status)) (string "generation " id " is not approved"))
  (assert (confirm-generation store manifest verb)
          (string "generation " id " was not approved by a human in this process"))
  (var cell nil)
  (set cell (load-cell-source (verified-source store manifest) (manifest :capabilities)
                              |(retire runtime (manifest :cell) id (get cell :start) $)))
  (assert (= (manifest :cell) (get cell :id)) "generation declares a different cell")
  (check-provider-cell (or (base-cell-description runtime (manifest :cell))
                           (store-base-cell store (manifest :cell)))
                       (manifest :capabilities))
  cell)

# Replaces the running cell (a base cell or an earlier generation) with generation id, or
# with the base cell (built-in, providers.jdn or models.json, agent/cells/providers.janet) when id is nil;
# on failure the replaced cell is restarted. verb: as load-cell's.
(defn- switch-to [store runtime cell-id id verb]
  (def cell (if id (load-cell store id runtime verb) (get-in runtime [:base cell-id :cell])))
  (def replaced (replace-cell runtime cell))
  (when (replaced :error) (error (replaced :error))))

# What activating a generation of cell-id replaces in runtime, for the operator: the active
# generation (running, or only not yet approved in this process), else the base cell, else
# nil.
(defn replaced-description [store runtime cell-id]
  (def base (base-cell-description runtime cell-id))
  (def active (active-generation store cell-id))
  (def failed (get-in runtime [:failed cell-id]))
  (cond
    (and active (if failed (failed :unapproved) (get-in runtime [:active cell-id])))
    (string "generation " active (if base (string " (over " base ")") ""))
    base base))

# With ask, a generation not yet approved in this process is offered to the human first
# (confirm-generation); without it, it is refused.
(defn activate-generation [store runtime id &named ask]
  (def cell-id ((read-generation store id) :cell))
  # A running cell that contributes a provider (a generation with the providers capability)
  # is replaced only by one that declares it too.
  (unless (empty? (cell-providers runtime cell-id))
    (check-provider-cell (string "the provider cell " cell-id) ((read-generation store id) :capabilities)))
  (def history (active-history store))
  (switch-to store runtime cell-id id (when ask "Activate"))
  (when-let [failed (runtime :failed)] (put failed cell-id nil))
  (write-jdn (path store "active.jdn")
             (merge history {cell-id [;(get history cell-id []) id]}))
  id)

# Returns the generation now active, or :base when the first generation of a base provider
# cell (built-in, providers.jdn or models.json) rolls back to that cell. ask: as
# activate-generation's, for the generation rolled back to.
(defn rollback-generation [store runtime cell-id &named ask]
  (def history (active-history store))
  (def stack (get history cell-id []))
  (def base (and (= 1 (length stack)) (get-in runtime [:base cell-id])))
  (assert (or base (>= (length stack) 2)) (string "no earlier generation of " cell-id))
  (def previous (if base nil (stack (- (length stack) 2))))
  (switch-to store runtime cell-id previous (when ask "Roll back to"))
  (when-let [failed (runtime :failed)] (put failed cell-id nil))
  (write-jdn (path store "active.jdn") (merge history {cell-id (tuple/slice stack 0 -2)}))
  (or previous :base))

# At boot: start the active generation of every cell, verifying its hash, once a human
# approves it in this process: each one not yet approved here is offered on the terminal
# (confirm-generation, headed "Start"; without a terminal nobody approves it). A generation
# that is not approved, or cannot be loaded or started, leaves the cell it would replace
# running (the base cell, if any) and is recorded in (runtime :failed) as
# {cell-id {:id :error}}, with a warning; it stays active in active.jdn, so `generations
# rollback` still works. quiet asks nobody and warns of nothing: a generation not yet
# approved here is not loaded, and is recorded with :unapproved true.
(defn restore-active [store runtime &named quiet]
  (def failed (or (runtime :failed) @{}))
  (put runtime :failed failed)
  (eachp [cell-id stack] (active-history store)
    (unless (empty? stack)
      (def id (last stack))
      (var unapproved false)
      (def err (try
                 (let [manifest (read-generation store id)]
                   (if (and quiet (not (confirm-generation store manifest nil)))
                     (do
                       (assert (= :approved (manifest :status)) (string "generation " id " is not approved"))
                       (verified-source store manifest)
                       (set unapproved true)
                       "a human approves it when prime starts")
                     ((replace-cell runtime (load-cell store id runtime (unless quiet "Start"))) :error)))
                 ([e] (string e))))
      (when err
        (put failed cell-id (if unapproved {:id id :error err :unapproved true} {:id id :error err}))
        (unless quiet
          (eprint "warning: generation " id " of cell " cell-id " was not started (" err "); "
                  (if-let [base (base-cell-description runtime cell-id)]
                    (string base " runs instead") "the cell is not running")
                  ". `prime-odin generations rollback " cell-id "` returns to the one before it.")))))
  failed)

# Removes rejected and declined generations that no activation history names.
(defn prune-generations [store]
  (def kept (tabseq [[_ stack] :pairs (active-history store) id :in stack] id true))
  (seq [id :in (generation-ids store)
        :when (and (not (kept id)) (index-of ((read-generation store id) :status) [:rejected :declined]))]
    (each file ["source.janet" "manifest.jdn"] (os/rm (path store id file)))
    (os/rmdir (path store id))
    id))

# The model-facing side of RSI: stage a candidate and validate it in isolation.
# It never approves or activates; that needs the operator (`prime generations`).
# One tool (one session) stages at most :count proposals per :window seconds (rate);
# the store's quota bounds all sessions together. turn, when given, is the agent's
# turn state: an untrusted turn (agent/assembly.janet) may not propose.
(def default-proposal-rate {:count 5 :window 3600})
(defn proposal-tool [store &named proposed-by limits rate turn]
  (def rate (merge default-proposal-rate (or rate {})))
  (def staged @[])
  {:name "propose-improvement"
   :description (string "Propose a new version of a behaviour cell. It is staged and validated "
                        "in isolation against its tests and the regression suite; a human "
                        "must approve it before it can be activated.")
   :params [[:cell :string true "cell id, lowercase letters, digits and dashes"]
            [:source :string true "Janet source evaluating to the cell declaration"]
            [:rationale :string true "why this change is an improvement"]
            [:tests :array true "[{name, source, expect}]: source is evaluated with `cell` and `runtime` bound; its JSON value must equal expect"]
            [:capabilities :array false (string "what the cell needs beyond the core and contribute-tool, from: "
                                                (string/join (map string (sort (keys cell-capabilities))) ", "))]]
   :run (fn [args]
          (when (and turn (turn :untrusted)) (error "refused for an untrusted turn: propose-improvement"))
          (def now (os/clock :monotonic))
          (while (and (not (empty? staged)) (<= (first staged) (- now (rate :window)))) (array/remove staged 0))
          (when (>= (length staged) (rate :count))
            (errorf "proposal refused: this session proposed %d improvements in the last %d seconds (at most %d)"
                    (length staged) (rate :window) (rate :count)))
          (array/push staged now)
          (def id (stage-generation store {:cell (keyword (args :cell)) :source (args :source)
                                           :rationale (args :rationale)
                                           :proposed-by (or proposed-by "model")
                                           :tests (args :tests) :capabilities (args :capabilities)}))
          (def manifest (validate-generation store id :limits limits))
          (json-encode {:id id :status (manifest :status)
                        :results (get-in manifest [:evidence :results])
                        :next (if (= :validated (manifest :status))
                                "awaiting human approval"
                                "rejected; revise and propose again")}))})
