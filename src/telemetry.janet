# Adoption telemetry: a versioned event schema and a fire-and-forget emitter.
#
# Events are declared with `defevent`; their properties are primitives only
# (strings, numbers, booleans) so no prompt, session or file content can ride
# along. `emit` never waits: it offers the event to a bounded channel and
# drops it when full. A background worker owns delivery end to end (timeout,
# retry, ordering) — no user-facing path ever awaits a sink.

(def schema-version "Version of the event schema." 1)

(def- primitive-kinds {:string string? :number number? :boolean boolean?})

(defmacro defevent
  ```Declare an event: a name and its property kinds (:string :number :boolean).

      (defevent kernel-deprecated-alias-used {:alias :string})```
  [name props]
  (each k (values props)
    (unless (primitive-kinds k) (errorf "defevent %s: property kind %v is not a primitive" name k)))
  ~(def ,name {:event ,(string/replace-all "-" " " (string name)) :props ,props}))

(defn- check-props [ev props]
  (eachp [k v] props
    (def kind (get-in ev [:props k]))
    (unless kind (errorf "telemetry %s: undeclared property %v" (ev :event) k))
    (unless ((primitive-kinds kind) v)
      (errorf "telemetry %s: property %v must be %s" (ev :event) k kind))))

(defn emitter
  ```Start a background delivery worker around `sink` (fn [batch] ...) and
  return an emitter table. `sink` may block or hang; callers never wait for it.
  Options: :capacity (queue size, default 1024), :batch (default 32),
  :disabled (true drops everything, e.g. DO_NOT_TRACK).```
  [sink &named capacity batch disabled]
  (def ch (ev/chan (or capacity 1024)))
  (def state @{:chan ch :dropped 0 :disabled disabled :sent 0})
  (unless disabled
    (put state :worker
         (ev/go
           (fn []
             (try
              (while (not (state :stopped))
               (def first-ev (ev/take ch))
               (def out @[first-ev])
               (while (and (< (length out) (or batch 32)) (pos? (ev/count ch)))
                 (array/push out (ev/take ch)))
               (try (do (sink out) (update state :sent + (length out)))
                 ([_] (update state :dropped + (length out)))))
              # Stopped: anything undelivered is dropped.
              ([_] nil)))
           # A supervisor channel keeps a cancelled worker's exit quiet.
           nil (ev/chan 1))))
  state)

(defn emit
  "Offer an event to the emitter's worker without waiting. Returns true if queued."
  [em ev &opt props]
  (default props {})
  (check-props ev props)
  (cond
    (em :disabled) false
    (ev/full (em :chan)) (do (update em :dropped inc) false)
    (do
      (ev/give (em :chan) {:event (ev :event) :v schema-version :props props
                           :at (os/time)})
      true)))

(defn stop
  "Stop an emitter's worker; anything undelivered is dropped."
  [em]
  (put em :stopped true)
  (when-let [w (em :worker)]
    (unless (index-of (fiber/status w) [:dead :error]) (ev/cancel w "telemetry stopped")))
  (put em :disabled true))
