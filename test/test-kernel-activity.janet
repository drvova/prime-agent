(use ./harness)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/kernel/worker :as worker)
(import ../src/kernel/persistent_shells :as shells)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-activity-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn call [rt method params]
  (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
  (if (r :error) (error (r :error)) (r :result)))

(defn wait-until [pred]
  (ev/with-deadline 10 (while (not (pred)) (ev/sleep 0.02))))

(deftest the-agents-view-reads-and-stops-the-kernels-work
  (def dir (string tmp "/a")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux"})
  (throws (call rt "session.kernel_bash" {:id "nope"}) "Kernel is not running")
  (def k (get-in rt [:sessions "s1" :session :kernel]))
  (def r (worker/kernel-eval k `(print "one") (print "two") (print "three") (var n 0) (while true (++ n))` :park-after 0.05))
  (is= :parked (r :status))
  (def [job] (filter |(= ($ :id) (r :job)) ((call rt "session.kernel_bash" {:id "s1"}) :activities)))
  (is= ["running" true] [(string (job :status)) (string/has-prefix? `(print "one")` (job :code))])
  (is= {:id (r :job) :tail "two\nthree"} (call rt "session.kernel_bash_tail" {:id "s1" :activityId (r :job) :lines 2}))
  (throws (call rt "session.kernel_bash_tail" {:id "s1" :activityId (r :job) :lines 0}) "lines must be between 1 and 200")
  (throws (call rt "session.kill_kernel_bash" {:id "s1"}) "activityId is required")
  (is= {:id (r :job) :killed true} (call rt "session.kill_kernel_bash" {:id "s1" :activityId (r :job)}))
  (is= :stopped ((worker/kernel-wait k (r :job) 5) :status))
  (runtime/shutdown rt))

(deftest the-daemon-lists-tails-and-ends-persistent-shells
  (def dir (string tmp "/b")) (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (def home (string dir "/persistent-shells"))
  (def row (shells/start home "s9" tmp {"PATH" "/usr/bin:/bin"} "echo ready; exec /bin/sleep 600"))
  (wait-until |(= "ready" ((call rt "persistent_shells.tail" {:shellId (row :id) :lines 5}) :tail)))
  (def [listed] ((call rt "persistent_shells" {}) :activities))
  (is= [(row :id) "s9" "running"] [(listed :id) (listed :sessionId) (listed :status)])
  (throws (call rt "persistent_shells.tail" {:shellId "shell-nope" :lines 1}) "unknown persistent shell shell-nope")
  (is= {:shellId (row :id)} (call rt "persistent_shells.kill" {:shellId (row :id)}))
  (is= "finished" ((first ((call rt "persistent_shells" {}) :activities)) :status))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
