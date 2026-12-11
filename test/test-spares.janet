# Spare kernels (src/kernel/spares.janet, AGENTS.md "A session never waits
# to build its kernel"): built ahead of time, taken whole by a session, one
# session per build in progress.
(use ./harness)
(import ../src/kernel/spares :as spares)
(import ../src/kernel/worker :as worker)
(import ../src/engine/session :as engine)
(import ../src/runtime/runtime :as runtime)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-spares-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def mods engine/default-tool-modules)

(defn until [what probe]
  (def deadline (+ (os/clock :monotonic) 30))
  (while (not (probe))
    (when (> (os/clock :monotonic) deadline) (errorf "timed out waiting for %s" what))
    (ev/sleep 0.02)))

(deftest a-session-takes-a-built-spare-and-the-pool-refills
  (def pool (spares/fill (spares/make-pool mods)))
  (until "the spare to be built" |(= :ready (get-in pool [:slots 0 :state])))
  (def spare (spares/take pool mods))
  # The take started the next build; the session's kernel is the spare's thread.
  (is= [1 :building] [(length (pool :slots)) (get-in pool [:slots 0 :state])])
  (def k (worker/open-kernel {:scope (types/make-scope :cwd tmp :session-id "s1") :tool-modules mods :spare spare}))
  (is= ["3" (string/format "%j" tmp)]
       [((worker/kernel-eval k "(+ 1 2)") :value) ((worker/kernel-eval k "((session-info) :cwd)") :value)])
  (worker/close-kernel k)
  (spares/close pool))

(deftest a-take-waits-for-the-build-in-progress-instead-of-racing-it
  (def pool (spares/fill (spares/make-pool mods)))
  # The take comes while the one spare is still being built: it waits for
  # that build, and the only other build is the pool's refill.
  (is= :building (get-in pool [:slots 0 :state]))
  (def spare (spares/take pool mods))
  (is= [true 2] [(truthy? spare) (pool :started)])
  (worker/close-spare spare)
  (spares/close pool))

(deftest a-failed-build-leaves-the-session-to-its-own-and-other-modules-take-none
  (def broken (spares/fill (spares/make-pool [(string tmp "/no-such-module")])))
  (is= nil (spares/take broken [(string tmp "/no-such-module")]))
  (def pool (spares/make-pool mods))
  (is= nil (spares/take pool [;mods (string tmp "/another")]))
  (spares/close broken))

(deftest a-runtimes-session-opens-on-a-spare
  (def rt (runtime/make-runtime (string tmp "/rt")))
  (put rt :spares (spares/fill (spares/make-pool mods)))
  (until "the spare to be built" |(= :ready (get-in rt [:spares :slots 0 :state])))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:text "ok"}]})
  # The open took the built spare and started the next build, none of its own.
  (is= [2 :building] [((rt :spares) :started) (get-in rt [:spares :slots 0 :state])])
  (is= "done" ((runtime/wait-task rt ((runtime/prompt rt "s1" "hi") :id) 10) :status))
  (runtime/shutdown rt))

(os/execute ["rm" "-rf" tmp] :p)
(report)
