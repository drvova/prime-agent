# The native shims (csrc/) and how src/std/natives.janet finds them.
(use ./harness)
(import ../src/std/natives :as natives)

(deftest a-shim-is-loaded-once-per-thread
  # Loading a shim again would build a new environment for it.
  (def env (natives/module "fs"))
  (is (= env (natives/module "fs")))
  (is= (get-in env ['modified :value]) (natives/function "fs" "modified")))

(report)
