# Spare kernels (AGENTS.md "A session never waits to build its kernel"):
# building a kernel takes about a quarter of a second, so a daemon keeps
# spares built ahead of time, from its boot and off the boot path, and
# refills them in the background as sessions take them.
#
# A spare is a kernel thread with its layout built (worker/open-spare: the
# kernel's modules and the tool modules loaded, the sandbox's base built)
# and nothing of a session: the session that takes it sends its own part
# (scope, policy, budget, ...; worker/open-kernel's :spare). Spares are
# built independently, one thread each, never copied.
#
# A take answers a built spare at once. While the spare it would take is
# still being built, it waits for that build instead of racing it with a
# second one: one session per build in progress (the refill a take starts
# is the next take's build). A take that finds no unclaimed build (a closed
# pool, other tool modules) answers nil, and its session builds its own, as
# does one whose awaited build failed. Every take refills the pool.

(import ./worker :as worker)

(defn make-pool
  ```A pool of `size` (default 1) spare kernels binding `tool-modules`.
  Nothing is built until `fill`.```
  [tool-modules &named size]
  @{:modules tool-modules :size (or size 1) :slots @[] :started 0 :closed false})

(defn- build [pool]
  (def slot @{:state :building :done (ev/chan 1)})
  (array/push (pool :slots) slot)
  (update pool :started inc)
  (ev/go (fn []
           (def [ok spare] (protect (worker/open-spare (pool :modules))))
           (cond
             (not ok) (do (put slot :state :failed)
                        (put pool :slots (filter |(not= $ slot) (pool :slots))))
             # A pool closed while this one was built: it is not kept.
             (pool :closed) (do (put slot :state :failed) (worker/close-spare spare))
             (do (put slot :spare spare) (put slot :state :ready)))
           (ev/give (slot :done) true))
         nil (ev/chan 1)))

(defn fill
  "Start building spares until the pool holds its size (built or building); returns at once."
  [pool]
  (unless (pool :closed)
    (for _ (length (pool :slots)) (pool :size) (build pool)))
  pool)

(defn take
  ```A built spare for a session binding `tool-modules`, waiting for the one
  being built if no built one is free; nil when the pool binds other
  modules, holds no unclaimed build, or the awaited build failed. The pool
  is refilled in the background.```
  [pool tool-modules]
  (when (deep= tool-modules (pool :modules))
    (when-let [slot (or (find |(= :ready ($ :state)) (pool :slots))
                        (find |(= :building ($ :state)) (pool :slots)))]
      (put pool :slots (filter |(not= $ slot) (pool :slots)))
      (fill pool)
      (when (= :building (slot :state)) (ev/take (slot :done)))
      (slot :spare))))

(defn close
  "End the pool's built spares; one still building ends once it is built."
  [pool]
  (put pool :closed true)
  (each slot (pool :slots)
    (when (= :ready (slot :state))
      (put slot :state :closed)
      (worker/close-spare (slot :spare))))
  (put pool :slots @[]))
