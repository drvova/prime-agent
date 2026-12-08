# A session's own usage from its transcript rows (`pa_core::session::
# usage_scan`, `billed_row`): each assistant row's usage keyed by its entry
# id (a child's attribution replaces it with the aggregate), plus the model
# calls rows besides messages bill (compactions, branch summaries,
# `model_usage` custom rows), minus every attributed child block, so a
# family's rollups never count a child twice. Rows fold in file order.

(def- usage-fields [:input :output :cacheRead :cacheWrite :totalTokens])
(def- cost-fields [:input :output :cacheRead :cacheWrite :total])

(defn- number-or-0 [x] (if (number? x) x 0))

(defn- usage-of
  "A usage block as a table; a field it lacks is 0 (stored blocks may be partial)."
  [block]
  (def cost (if (dictionary? (get block :cost)) (block :cost) {}))
  @{:input (number-or-0 (get block :input)) :output (number-or-0 (get block :output))
    :cacheRead (number-or-0 (get block :cacheRead)) :cacheWrite (number-or-0 (get block :cacheWrite))
    :totalTokens (number-or-0 (get block :totalTokens))
    :cost (tabseq [k :in cost-fields] k (number-or-0 (get cost k)))
    :billing (get block :billing)})

(defn- zero-usage [] (usage-of {}))

(defn- add-usage [total u]
  (each k usage-fields (put total k (+ (total k) (u k))))
  (each k cost-fields (put (total :cost) k (+ (get-in total [:cost k]) (get-in u [:cost k])))))

(defn- subtract-usage
  "Remove a block from a total, each field clamped at zero (absorbs attribution drift)."
  [total u]
  (each k usage-fields (put total k (max 0 (- (total k) (u k)))))
  (each k cost-fields (put (total :cost) k (max 0 (- (get-in total [:cost k]) (get-in u [:cost k]))))))

(defn scanner
  "An empty usage scan, to fold rows into with `fold-row`."
  []
  @{:order @[] :by-id @{} :recorded @{} :child (zero-usage) :child-ids @{}
    :billed (zero-usage) :billed-count 0})

(defn- billed-usage
  "The usage block of a row that bills a model call outside the agent loop, or nil."
  [row]
  (case (row :type)
    "compaction" (get row :usage)
    "branch_summary" (get row :usage)
    "custom" (let [data (get row :data)]
               (when (and (= (row :customType) "model_usage") (dictionary? data)
                          (string? (data :provider)) (string? (data :modelId)))
                 (data :usage)))
    nil))

(defn fold-row
  "Fold one transcript row into a scan."
  [scan row]
  (def id (get row :id ""))
  (case (row :type)
    "message"
    (let [m (row :message)]
      (when (and (dictionary? m) (= (m :role) "assistant") (dictionary? (m :usage)))
        (unless ((scan :by-id) id) (array/push (scan :order) id))
        (put (scan :by-id) id (usage-of (m :usage)))
        (put (scan :recorded) id (usage-of (m :usage)))))
    "child_usage_attributed"
    (let [target (row :targetId) child (row :childUsage) aggregate (row :aggregateUsage)]
      # An attribution folds only once its target is in the map; a stable
      # row id subtracts its child's spend once, rows without one each time.
      (when (and (string? target) (dictionary? child) (dictionary? aggregate) ((scan :by-id) target))
        (put (scan :by-id) target (usage-of aggregate))
        (when (or (not (string? id)) (empty? id) (not ((scan :child-ids) id)))
          (when (and (string? id) (not (empty? id))) (put (scan :child-ids) id true))
          (add-usage (scan :child) (usage-of child)))))
    (when-let [block (billed-usage row)]
      (when (dictionary? block)
        (add-usage (scan :billed) (usage-of block))
        (update scan :billed-count inc)))))

(defn totals
  ```The scan's totals: {:own :total}, `own` without the attributed child
  spend. Each is {:input :output :cacheRead :cacheWrite :totalTokens :cost}.```
  [scan]
  (def total (zero-usage))
  (each id (scan :order) (add-usage total ((scan :by-id) id)))
  (add-usage total (scan :billed))
  (def own (zero-usage))
  (add-usage own total)
  (subtract-usage own (scan :child))
  (defn frozen [u] (struct ;(kvs u) :cost (table/to-struct (u :cost)) :billing nil))
  {:own (frozen own) :total (frozen total)})

(def- split-keys
  {"pay_as_you_go" :payAsYouGo "plan" :plan "flat_rate" :flatRate "free" :free "unknown" :unknown})

(defn summary
  ```The session's own-usage summary, {:inputTokens :outputTokens :cost} with
  :billing (calls and cost per billing mode) when any call was classified;
  nil when the session recorded no billable work.```
  [scan]
  (def own ((totals scan) :own))
  (def input (+ (own :input) (own :cacheRead) (own :cacheWrite)))
  (unless (and (zero? input) (zero? (own :output)) (zero? (get-in own [:cost :total])))
    (def split (tabseq [k :in [:payAsYouGo :plan :flatRate :free :unknown :unclassified]] k @{:calls 0 :cost 0}))
    (each id (scan :order)
      (def u ((scan :recorded) id))
      (def mode (get-in u [:billing :mode]))
      (def spend (split (get split-keys mode :unclassified)))
      (update spend :calls inc)
      (update spend :cost + (get-in u [:cost :total])))
    (def classified (some |(pos? (get-in split [$ :calls])) [:payAsYouGo :plan :flatRate :free :unknown]))
    (update-in split [:unclassified :calls] + (scan :billed-count))
    (update-in split [:unclassified :cost] + (get-in scan [:billed :cost :total]))
    (def base {:inputTokens input :outputTokens (own :output) :cost (get-in own [:cost :total])})
    (if classified
      (struct ;(kvs base) :billing (table/to-struct (tabseq [[k v] :pairs split] k (table/to-struct v))))
      base)))

(defn scan-rows
  "The own-usage summary of transcript rows (file order)."
  [rows]
  (def scan (scanner))
  (each r rows (fold-row scan r))
  (summary scan))
