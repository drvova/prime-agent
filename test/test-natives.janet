# The native shims (csrc/) and how src/std/natives.janet finds them.
(use ./harness)
(import ../src/std/natives :as natives)
(import ../src/kernel/worker :as worker)

(deftest a-shim-is-loaded-once-per-thread
  # Loading a shim again would build a new environment for it.
  (def env (natives/module "fs"))
  (is (= env (natives/module "fs")))
  (is= (get-in env ['modified :value]) (natives/function "fs" "modified")))

(deftest a-collection-during-a-refused-connect-keeps-its-error
  # Janet 1.37's net/connect finishes a pending connect inside the
  # collector's mark phase: the refusal's error string, allocated there, is
  # swept while the fiber still holds it, and what is allocated next takes
  # its memory (in the daemon, heap corruption). Each connect here is
  # pending while another fiber collects and then allocates strings of the
  # error's size.
  (def listener (net/listen "127.0.0.1" "0"))
  (def port (in (net/localname listener) 1))
  (:close listener)
  (def errors @{})
  (for _ 0 50
    (ev/go (fn [] (try (natives/connect "127.0.0.1" port) ([e] (put errors (string e) true)))))
    (ev/go (fn [] (gccollect) (seq [_ :range [0 64]] (string/repeat "z" 18))))
    (ev/sleep 0.001))
  (is= @["Connection refused"] (keys errors)))

(deftest an-immediate-connect-failure-names-the-connect
  # A unix socket's missing path fails at connect itself, before any wait;
  # its error carries net/connect's prefix.
  (is= "could not connect socket: No such file or directory"
       (try (natives/connect :unix (string (temp-dir "connect") "/absent.sock")) ([e] e))))

(deftest a-kernel-thread-that-dies-unregisters-its-slice
  # The ticker interrupts every registered VM; a dead thread's VM is gone.
  (def ticks (natives/function "slice" "ticks"))
  (defn registered [] (count |(try (do (ticks $) true) ([_] false)) (range 64)))
  (def before (registered))
  (def k (worker/open-kernel {:extra {:test-seams true}}))
  (is= (+ before 1) (registered))
  (try (worker/kernel-test-crash k) ([_] nil))
  (ev/with-deadline 10 (while (k :open) (ev/sleep 0.01)))
  (is= before (registered)))

(report)
