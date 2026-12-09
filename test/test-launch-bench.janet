# The launch benchmarks in the suite (perf/launch.janet): one run of every
# scenario, each within its budget (perf/budgets.jdn). `make janet-bench`
# runs more of them and reports the medians.
(use ./harness)
(import ../perf/launch :as launch)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-lbench-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest every-launch-scenario-runs-within-its-budget
  (def env (merge (os/environ) {"PRIME_AGENT_TELEMETRY_ORIGIN" "test" "PRIME_AGENT_TELEMETRY_ENDPOINT" ""}))
  (def results (launch/run-scenarios tmp env 1))
  (is= (sorted (keys launch/budgets)) (sorted (keys results)))
  (is= @[] (launch/over-budget results)))

(os/execute ["rm" "-rf" tmp] :p)
(report)
