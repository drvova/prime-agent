# Cost limits: the spending caps every model request of a session family
# answers to (the settings' costLimits: perSession and perDay, in dollars).
#
# Each session has a meter. A subagent's meter names its parent's, so what a
# child spends counts toward every meter up to its root, and the root's caps
# are the family's. A request is admitted first: spend at a cap refuses it
# (after reading the caps again, in case the user raised one); spend past
# 80% of a cap warns the user once per cap. A reply's cost is recorded once
# it has arrived.
#
# The day's spend is the agent dir's: a meter with a day ledger (the
# runtime's, `usage_report/day-ledger`: today's spend of every saved session
# plus what this process billed since that was read) asks it and tells it
# each cost; a meter without one counts the day in this process.

(def warn-fraction "The share of a cap at which the user is warned." 0.8)
(def- max-family-depth 64)

(def- caps
  [[:per-session "per session (costLimits.perSession)"]
   [:per-day "per day (costLimits.perDay)"]])

(def- process-days @{})

(defn- today [] (let [d (os/date)] (string/format "%d-%02d-%02d" (d :year) (inc (d :month)) (inc (d :month-day)))))

(defn make-meter
  ```A session's meter. :parent is the parent session's meter, :limits
  {:per-session dollars :per-day dollars} (either absent for no cap),
  :read-limits (fn [] limits) reads the caps again at a cap, :spent the
  session's spend so far, :day-ledger the agent dir's day ({:spent-today
  (fn [] dollars) :record (fn [dollars])}).```
  [&named parent limits read-limits spent day-ledger]
  @{:parent parent :limits (or limits {}) :read-limits read-limits :spent (or spent 0)
    :day-ledger day-ledger :warned @{}})

(defn lineage "This meter, then its parent's, up to the root's." [m]
  (def out @[m])
  (while (and (< (length out) max-family-depth) ((last out) :parent))
    (array/push out ((last out) :parent)))
  out)

(defn spent-today "What the meter's agent dir (or process) spent today." [m]
  (if-let [ledger (m :day-ledger)]
    ((ledger :spent-today))
    (get process-days (today) 0)))

(defn record
  "Count a reply's cost on the meter and every meter up to its root, and on the day."
  [m cost]
  (when (and (number? cost) (pos? cost) (< cost math/inf))
    (each x (lineage m) (update x :spent + cost))
    (def root (last (lineage m)))
    (if-let [ledger (root :day-ledger)]
      ((ledger :record) cost)
      (update process-days (today) |(+ (or $ 0) cost)))))

(defn- spent-on [m cap] (if (= cap :per-session) (m :spent) (spent-today m)))

(defn spent-out?
  "Whether spend reached a cap of the family's root as the caps were last read."
  [m]
  (def root (last (lineage m)))
  (truthy? (some (fn [[cap _]] (when-let [limit (get-in root [:limits cap])] (>= (spent-on root cap) limit)))
                 caps)))

(defn admit
  ```Whether the next request may start: nil, or the refusal's message once
  spend reached a cap of the family's root. `warn` gets the 80% warning's
  text, once per cap.```
  [m warn]
  (def root (last (lineage m)))
  (var refusal nil)
  (each [cap describe] caps
    (when-let [first-limit (and (nil? refusal) (get-in root [:limits cap]))]
      (var limit first-limit)
      (def spent (spent-on root cap))
      (when (>= spent limit)
        (when (root :read-limits) (put root :limits ((root :read-limits))))
        (def raised (get-in root [:limits cap]))
        (cond
          (nil? raised) (set limit nil)
          (< spent raised) (set limit raised)
          (set refusal (string/format "Spending limit reached: $%.2f of $%.2f %s. Raise it in settings to continue."
                                      spent raised describe))))
      (when (and limit (nil? refusal) (>= spent (* warn-fraction limit)) (not (get-in root [:warned cap])))
        (put (root :warned) cap true)
        (warn (string/format "Spending passed 80%% of its limit: $%.2f of $%.2f %s. Model requests stop at the limit."
                             spent limit describe)))))
  refusal)
