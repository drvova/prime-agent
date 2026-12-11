# The in-process kernel benchmarks (`pa-perf` `kernel-bench`, pa-core's
# `kernel::scheme::bench`, for the Janet port): a session's kernel thread,
# timed in this process with no daemon or model.
#
#   kernel-first-eval  a kernel built as a session builds it (every tool
#                      module bound) -> its first cell's result: what a
#                      session waits for without a spare kernel
#   kernel-warm-first-eval  a spare kernel built ahead (untimed) taken by a
#                      session -> its first cell's result: what a session
#                      waits for with one (src/kernel/spares.janet)
#   kernel-eval        a cell on a built kernel: the round trip alone
#   kernel-compute     a numeric loop, and a list and table workload, on a
#                      built kernel
#   kernel-beside-busy a quiet cell's round trip on one kernel while another
#                      kernel allocates without pause (kernels are threads
#                      with heaps of their own: the busy one may not hold it)
#
# `janet perf/kernel.janet [runs]` (`make janet-bench`) prints each
# scenario's median seconds as JSON beside its budget
# (perf/kernel_budgets.jdn) and exits non-zero when one is over. The suite
# runs it once per scenario through test/test-kernel-bench.janet.

(import ../src/std/json :as json)
(import ../src/kernel/worker :as worker)
(import ../src/engine/session :as engine)
(import ../src/types :as types)

(def root (let [f (dyn :current-file)
                abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
            (string/slice abs 0 (- (length abs) (length "/perf/kernel.janet")))))

(def budgets
  "Each scenario's budget: the most its median may take, in seconds."
  (parse (slurp (string root "/perf/kernel_budgets.jdn"))))

(defn- now [] (os/clock :monotonic))

(def compute-cell
  "The compute scenario's cell: a numeric loop, then a list and a table built and read."
  ```(var sum 0)
  (for i 0 100000 (+= sum i))
  (def xs (map |(* 2 $) (range 10000)))
  (def t @{})
  (each x xs (put t x (string x)))
  [sum (length t) (reduce + 0 xs)]```)

(def busy-cell
  "The busy kernel's cell: allocation until it is cancelled."
  "(forever (def xs @[]) (for i 0 10000 (array/push xs @{:i i :s (string i)})))")

(defn- open [cwd]
  (worker/open-kernel {:scope (types/make-scope :cwd cwd) :tool-modules engine/default-tool-modules}))

(defn- eval-ok [k code]
  (def r (worker/kernel-eval k code :timeout 60))
  (unless (= :ok (r :status)) (errorf "the benchmark cell failed: %v" r))
  r)

(defn- timed [f] (def t0 (now)) (f) (- (now) t0))

(defn- median [xs] (def s (sort (array ;xs))) (s (math/floor (/ (length s) 2))))

(defn run-scenarios
  ```Run every scenario `runs` times in directory `cwd`. Returns {scenario
  median-seconds}.```
  [cwd runs]
  (def samples @{})
  (defn sample [k v]
    (unless (samples k) (put samples k @[]))
    (array/push (samples k) v))
  (for _ 0 runs
    (var k nil)
    (sample :kernel-first-eval (timed (fn [] (set k (open cwd)) (eval-ok k "(+ 1 2)"))))
    (def spare (worker/open-spare engine/default-tool-modules))
    (var warm nil)
    (sample :kernel-warm-first-eval
            (timed (fn []
                     (set warm (worker/open-kernel {:scope (types/make-scope :cwd cwd) :spare spare
                                                    :tool-modules engine/default-tool-modules}))
                     (eval-ok warm "(+ 1 2)"))))
    (worker/close-kernel warm)
    (defer (worker/close-kernel k)
      (sample :kernel-eval (timed (fn [] (eval-ok k "(+ 1 2)"))))
      (sample :kernel-compute (timed (fn [] (eval-ok k compute-cell))))
      (def busy (open cwd))
      (defer (worker/close-kernel busy)
        # The busy cell is under way before the quiet one is timed.
        (def parked (worker/kernel-eval busy busy-cell :park-after 0.05))
        (unless (= :parked (parked :status)) (errorf "the busy cell did not keep running: %v" parked))
        (sample :kernel-beside-busy (timed (fn [] (eval-ok k "(+ 1 2)"))))
        (worker/kernel-cancel-all busy))))
  (table/to-struct (tabseq [[k v] :pairs samples] k (median v))))

(defn over-budget
  "The scenarios of `results` over their budget, as [scenario median budget]."
  [results]
  (seq [[k v] :pairs results :when (> v (budgets k))] [k v (budgets k)]))

(defn main [_ &opt runs]
  (def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-kbench-" (os/time) (math/floor (* 1e6 (os/clock)))))
  (os/mkdir tmp)
  (def results (run-scenarios tmp (scan-number (or runs "5"))))
  (os/execute ["rm" "-rf" tmp] :p)
  (print (json/encode (tabseq [[k v] :pairs results] k {:median v :budget (budgets k)})))
  (def over (over-budget results))
  (each [k v b] over (eprintf "%s: median %.3f s is over its budget of %.3f s" k v b))
  (os/exit (if (empty? over) 0 1)))
