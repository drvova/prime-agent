# The kernel benchmarks in the suite (perf/kernel.janet): one run of every
# scenario, each within its budget (perf/kernel_budgets.jdn). `make
# janet-bench` runs more of them and reports the medians.
(use ./harness)
(import ../perf/kernel :as kernel)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-kbench-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest every-kernel-scenario-runs-within-its-budget
  (def results (kernel/run-scenarios tmp 1))
  (is= (sorted (keys kernel/budgets)) (sorted (keys results)))
  (is= @[] (kernel/over-budget results)))

(os/execute ["rm" "-rf" tmp] :p)
(report)
