# The launch benchmarks in the suite (perf/launch.janet): one run of every
# scenario, each within its budget (perf/budgets.jdn). `make janet-bench`
# runs more of them and reports the medians.
(use ./harness)
(import ../perf/launch :as launch)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-lbench-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest every-launch-scenario-runs-within-its-budget
  (def env (merge (os/environ) {"PRIME_AGENT_TELEMETRY_ORIGIN" "test" "PRIME_AGENT_TELEMETRY_ENDPOINT" ""}))
  (var attempt 0)
  (def {:results results :retried retried}
    (launch/checked (fn []
                      (def dir (string tmp "/" (++ attempt)))
                      (os/mkdir dir)
                      (launch/run-scenarios dir env 1))))
  # A reading a loaded machine slowed was taken again; it says so.
  (eachp [k r] retried
    (eprintf "%s: %.3f s over its budget at load %s; measured again: %.3f s" k (r :first) (r :load) (r :second)))
  (is= (sorted (keys launch/budgets)) (sorted (keys results)))
  (is= @[] (launch/over-budget results)))

(deftest a-reading-over-budget-is-taken-again-and-a-regression-stays-over
  # The cold-ready budget once failed while other suites loaded the machine:
  # an over-budget scenario is measured once more and keeps its faster
  # reading, with the load as the reason; one over both times stays over.
  (def budget (launch/budgets :cold-ready))
  (def fine (tabseq [k :keys launch/budgets] k 0.01))
  (defn measure [& rs] (def q @[;rs]) (fn [] (def r (q 0)) (array/remove q 0) (merge fine r)))
  (def slowed (launch/checked (measure {:cold-ready (* 2 budget)} {:cold-ready 0.5})))
  (def load (get-in slowed [:retried :cold-ready :load]))
  (is (string? load))
  (is= {:results (table/to-struct (merge fine {:cold-ready 0.5}))
        :retried {:cold-ready {:first (* 2 budget) :second 0.5 :load load}}}
       {:results (table/to-struct (slowed :results))
        :retried (table/to-struct (tabseq [[k r] :pairs (slowed :retried)] k r))})
  (def regressed (launch/checked (measure {:cold-ready (* 2 budget)} {:cold-ready (* 3 budget)})))
  (is= @[[:cold-ready (* 2 budget) budget]] (launch/over-budget (regressed :results))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
