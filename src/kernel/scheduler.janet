# A session kernel's cells: running, stopping, budgeting, parallel map, and
# background jobs. Everything here runs on the session's own kernel thread.
#
# A cell runs as one event-loop task whose environment (its "dyn table")
# holds its printed output and its state, with the session environment as
# prototype. The tick the sandbox injects into every loop and function body
# reads that state: it counts steps against the budget and, once the cell is
# stopped, raises the stop again on every step, so a cell cannot catch its
# way past a stop. The slice shim interrupts the thread while any cell runs,
# so the loop's timers (deadlines) and messages (cancel requests) always get
# their turn, even against `(while true)`.

(import ./sandbox :as sandbox)
(import ../dsl :as dsl)
(import ../cell_diff :as cell-diff)
(use ../dsl)

(def default-step-budget
  ```Steps (loop iterations and function calls) a cell may take, unless the
  `kernelCellStepBudget` setting or `(session-info "step-budget" n)` says
  otherwise.```
  500000000)

(defn step-limit
  "The limit a step budget setting means: 0 is none."
  [steps]
  (if (zero? steps) math/inf steps))

(defn budget-exhausted
  "The error a cell stopped by its step budget ends with."
  [limit]
  (string "cell stopped: step budget of " limit " steps exhausted (computation; "
          "waiting in kernel functions takes none). What it printed is kept. Raise the "
          "budget with (session-info \"step-budget\" steps), or make the work smaller."))

(def slice-ms "Interval between interrupts of a busy kernel thread." 10)

# ------------------------------------------------------------------
# Ticks

(defn- cell-of-current
  ```The cell whose task is running now: the root of the running fiber chain
  is that cell's task (or one of its par-map children), so a fiber an
  earlier cell made and this one resumes counts against this cell.```
  []
  (def env (fiber/getenv (fiber/root)))
  (when env (get env :pa-cell)))

# ------------------------------------------------------------------
# What a cell's result shows (pa-core `kernel/scheme/cell.rs` records)

(def- command-shown-chars 1000)

(defn record-diff
  ```A file the running cell wrote or edited: `old` became `new`, `old`
  beginning at line `start-line`. Kept as its numbered rows (cell_diff,
  within the cell's budget), the result's `:diffs`.```
  [path old new start-line]
  (when-let [S (cell-of-current)]
    (unless (S :diff-budget) (put S :diff-budget (table ;(kvs cell-diff/cell-budget))))
    (array/push (or (S :diffs) ((put S :diffs @[]) :diffs))
                {:path path :diff (cell-diff/diff-string old new 4 start-line (S :diff-budget))})))

(defn record-bash
  ```A `bash` command the running cell started: the result's
  `:bash-commands` {:first (its first, cut at 1,000 characters) :count
  :lines (their non-blank lines)}.```
  [command]
  (when-let [S (cell-of-current)]
    (def lines (count |(not (empty? (string/trim $))) (string/split "\n" command)))
    (if-let [b (S :bash-commands)]
      (do (update b :count inc) (update b :lines + lines))
      # The byte where the command's 1,001st character starts, if it has one.
      (let [starts (seq [i :range [0 (length command)] :when (not= 0x80 (band (command i) 0xC0))] i)
            end (get starts command-shown-chars)]
        (put S :bash-commands
             @{:first (if end (string (string/slice command 0 end) "\n... [command truncated]") command)
               :count 1 :lines lines})))))

(defn tick
  "Counted at every loop iteration and function entry of cell code."
  []
  (when-let [s (cell-of-current)]
    (when-let [c (s :stopped)] (error c))
    (def n (inc (s :steps)))
    (put s :steps n)
    (when (> n (s :budget))
      (def msg (budget-exhausted (s :budget)))
      (put s :stopped msg)
      (put s :exhausted true)
      (error msg))))

# ------------------------------------------------------------------
# Kernel state

(defn current-trust
  ```The trust the running call is admitted by: its cell's, or the kernel's
  (set per task) outside a cell.```
  [K]
  (if-let [S (cell-of-current)] (S :trust) (K :trust)))

(defn make-kernel
  ```A kernel's state: its session environment, slice handle and jobs.
  `slicer` is {:start (fn []) :stop (fn [])}, turning thread slicing on/off.```
  [env slicer &named step-budget]
  @{:env env :jobs @{} :running 0 :slicer slicer :seq 0
    :step-budget (step-limit (or step-budget default-step-budget))})

(defn step-budget
  ```Read the step budget of the running cell (or the session's, outside a
  cell) as {:limit n|:none :used n}; with `steps`, set it for the running
  cell and this session's later cells first (0 for none). Raising or removing
  it asks `admit` (fn [] true-or-refusal); lowering it never does.```
  [K &opt steps admit]
  (def S (cell-of-current))
  (when steps
    (unless (and (int? steps) (>= steps 0))
      (error "session-info: a step budget is a whole number of steps, 0 for none"))
    (def limit (step-limit steps))
    (when (> limit (if S (S :budget) (K :step-budget)))
      (def verdict (admit))
      (unless (= verdict true) (error verdict)))
    (put K :step-budget limit)
    (when S (put S :budget limit))
    # Adoption telemetry (a count: never a limit or a count of steps).
    (when-let [f (K :fact)] (f "step_budget.fact" {:kind :changed})))
  (def limit (if S (S :budget) (K :step-budget)))
  {:limit (if (= limit math/inf) :none limit) :used (if S (S :steps) 0)})

(defn- running+ [K]
  (when (zero? (K :running)) ((get-in K [:slicer :start])))
  (update K :running inc))

(defn- running- [K]
  (update K :running dec)
  (when (zero? (K :running)) ((get-in K [:slicer :stop]))))

(defn- truncate [s limit]
  (if (> (length s) limit)
    (string (string/slice s 0 limit) "\n... [" (- (length s) limit) " more bytes]")
    (string s)))

(def- address-peg (peg/compile ~(% (any (+ (/ (* " 0x" (some (range "09" "AF" "af")) ">") ">") (<- 1))))))

(defn- render-value [v]
  # A value prints the same in every run: functions, fibers and other
  # reference values print without their memory address.
  (truncate (first (peg/match address-peg (string/format "%q" v))) (sandbox/limits :value-bytes)))

(defn- render-error [err]
  (if (bytes? err) (string err) (string/format "%q" err)))

# ------------------------------------------------------------------
# Running a cell

(defn- run-forms
  "Read, check, expand, instrument, compile and run a cell's forms in order."
  [K code]
  (def forms (sandbox/read-cell code))
  (sandbox/precheck forms (K :env))
  (var result nil)
  (each form forms
    (def expanded (sandbox/instrument (macex form) tick))
    (def compiled (compile expanded (K :env) "cell"))
    (when (table? compiled)
      (def msg (string (compiled :error)))
      (errorf "compile error: %s" msg))
    (set result (compiled)))
  result)

(defn stop-cell
  "Stop a cell (and its children) with `reason`; idempotent."
  [S reason]
  (unless (or (S :stopped) (S :result))
    (put S :stopped reason)
    (each c (S :children)
      (when (fiber/can-resume? c) (ev/cancel c reason)))
    (when (and (S :task) (fiber/can-resume? (S :task)) (not= (S :task) (fiber/current)))
      (ev/cancel (S :task) reason))))

(defn- finish [K S result]
  (put S :result (merge result {:output (truncate (S :output) (sandbox/limits :output-bytes))
                                :steps (S :steps)
                                :diffs (when-let [xs (S :diffs)] (tuple/slice xs))
                                :bash-commands (when-let [b (S :bash-commands)] (table/to-struct b))}))
  (when-let [t (S :timer)] (when (fiber/can-resume? t) (ev/cancel t "done")))
  (each c (S :children) (when (fiber/can-resume? c) (ev/cancel c "cell finished")))
  (running- K)
  (when (S :exhausted) (when-let [f (K :fact)] (f "step_budget.fact" {:kind :exhausted})))
  (each w (S :waiters) (ev/give w (S :result)))
  (array/clear (S :waiters)))

(defn start-cell
  ```Start a cell as its own task and return its state. Options: :id,
  :timeout (seconds of wall time), :budget (steps). The result appears in
  the state's :result once it ends: {:status :ok|:error|:stopped :value|:error
  :output :steps}.```
  [K code &named id timeout budget]
  (def id (or id (string "cell-" ((update K :seq inc) :seq))))
  # A cell keeps the trust it was started under (the kernel's, or the cell
  # that spawned it), so a job an untrusted turn started stays untrusted
  # after that turn ends.
  (def trust (if-let [P (cell-of-current)] (P :trust) (K :trust)))
  (def S @{:id id :steps 0 :budget (or budget (K :step-budget)) :output @""
           :children @[] :waiters @[] :code code :started (os/clock :monotonic) :trust trust})
  (def dyns (table/setproto @{:out (S :output) :err (S :output) :pa-cell S} (K :env)))
  (put (K :jobs) id S)
  (running+ K)
  (def body
    (fn []
      # The cell runs in a fiber that traps its errors (a stop arrives as
      # one), with the stack bound; interrupts still pass up to the loop.
      (def inner (fiber/new (fn [] (run-forms K code)) :ei))
      (fiber/setmaxstack inner (sandbox/limits :max-stack))
      (def v (resume inner))
      (def r
        (cond
          (S :stopped) {:status :stopped :error (S :stopped)}
          (= (fiber/status inner) :error)
          {:status :error :error (render-error v)
           :trace (let [b @""] (with-dyns [:err b] (debug/stacktrace inner v "")) (string b))}
          {:status :ok :value (render-value v)}))
      (finish K S r)))
  (def task (fiber/new body :t dyns))
  (fiber/setmaxstack task (sandbox/limits :max-stack))
  (put S :task task)
  (ev/go task nil (ev/chan 1))
  (when timeout
    (put S :timer (ev/go (fn []
                           (ev/sleep timeout)
                           (stop-cell S (string/format "deadline of %gs expired" timeout)))
                         nil (ev/chan 1))))
  S)

(defn wait-cell
  "Wait for a cell's result, or until `timeout` seconds pass (then nil)."
  [S &opt timeout]
  (if-let [r (S :result)]
    r
    (let [ch (ev/chan 1)]
      (array/push (S :waiters) ch)
      (if timeout
        (try (ev/with-deadline timeout (ev/take ch))
          ([_] (put S :waiters (filter |(not= $ ch) (S :waiters))) nil))
        (ev/take ch)))))

(defn job-summary
  "What a job looks like from outside: id, status and, once ended, its result."
  [S]
  (merge {:id (S :id) :steps (S :steps)
          :status (if-let [r (S :result)] (r :status) :running)}
         (or (S :result) {})))

# ------------------------------------------------------------------
# Parallel map inside a cell

(defn par-map-impl
  ```Apply `f` to each item on its own fiber within the calling cell; results
  come back in order. The first error stops the rest and is raised.```
  [f xs]
  (def S (cell-of-current))
  (unless S (error "par-map: only a cell can run par-map"))
  (def env (fiber/getenv (fiber/current)))
  (def n (length xs))
  (def results (array/new-filled n nil))
  (def sup (ev/chan n))
  (def kids @[])
  (eachp [i x] xs
    (def kid (fiber/new (fn [] (put results i (f x)) i) :t env))
    (fiber/setmaxstack kid (sandbox/limits :max-stack))
    (array/push kids kid)
    (array/push (S :children) kid)
    (ev/go kid nil sup))
  (var failure nil)
  (var left n)
  (while (and (pos? left) (not failure))
    (def [sig fib] (ev/take sup))
    (-- left)
    (unless (= sig :ok) (set failure (fiber/last-value fib))))
  (put S :children (filter |(not (index-of $ kids)) (S :children)))
  (when failure
    (each k kids (when (fiber/can-resume? k) (ev/cancel k "par-map: a sibling failed")))
    (error failure))
  results)

# ------------------------------------------------------------------
# The kernel API a cell sees (bound with the kernel in ctx)

(def-tool par-map
  "Apply f to each item concurrently within this cell; results in order."
  [f :function xs [:array :any]]
  (par-map-impl f xs))

(def-tool par
  "Run thunks concurrently within this cell; returns their results in order."
  [& thunks]
  (par-map-impl |($) thunks))

(def-tool job-spawn
  "Run `code` (a string) as a background cell; returns its job id."
  {:effect :state}
  [code :string &named timeout [:maybe :number]]
  ((start-cell (ctx :kernel) code :timeout timeout) :id))

(def-tool job-status
  "A job's status (and its result once it ended)."
  {:effect :read}
  [id :string]
  (if-let [S (get-in ctx [:kernel :jobs id])] (job-summary S) (errorf "job-status: no job %s" id)))

(def-tool job-wait
  "Wait for a job to end (at most :timeout seconds); returns its status."
  {:effect :read}
  [id :string &named timeout [:maybe :number]]
  (def S (or (get-in ctx [:kernel :jobs id]) (errorf "job-wait: no job %s" id)))
  (wait-cell S timeout)
  (job-summary S))

(def-tool job-cancel
  "Stop a running job."
  {:effect :state}
  [id :string]
  (def S (or (get-in ctx [:kernel :jobs id]) (errorf "job-cancel: no job %s" id)))
  (stop-cell S "cancelled")
  true)

(def-tool job-list
  "Every job this session's kernel has run, newest last."
  {:effect :read}
  []
  (map job-summary (sort-by |($ :started) (values (get-in ctx [:kernel :jobs])))))
