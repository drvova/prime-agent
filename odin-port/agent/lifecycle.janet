# Cell lifecycle: declared cells, active registration scopes and the contribution
# tables they write (providers, tools, around-hooks).
#
# A cell is {:id kw :requires [ids]? :settings contract-fields? :start (fn [scope settings])}.
# :start contributes only through its scope, which the cell holds as an opaque handle (a
# function that does nothing): the scope's table (its runtime, undo log and liveness) stays
# here, so cell code (an activated generation, agent/generations.janet) never reaches the
# host runtime, its registry, hooks or other cells; each registration records its inverse as
# it succeeds, and a failed start or a stop unwinds newest first. Starting and stopping
# return {:id id} or a refusal {:id id :error message}; refusals leave other cells intact.

(defn- ids? [x] (and (indexed? x) (all keyword? x)))

(def cell-fields [[:id keyword? true] [:requires ids? false]
                  [:settings indexed? false] [:start function? true]])

# A tool is {:name s :description s :params contract-fields :run (fn [args] text)};
# its JSON schema and argument validation both derive from :params.
(def tool-fields [[:name string? true] [:description string? true]
                  [:params indexed? true] [:run function? true]])

(defn define-tool [tools declaration]
  (def tool (contract-decode tool-fields declaration))
  (contract-schema (tool :params))
  (put tools (tool :name) tool)
  (tool :name))

# Approved extension points. Wrappers compose around the base, newest outermost:
#   :model-request (fn [next request on-event] assistant-message)
#   :tool          (fn [next call] tool-result)
# Native authorization is deliberately not a hook point.
(def hook-points [:model-request :tool])

(defn new-runtime [registry]
  @{:registry registry :tools @{} :hooks (tabseq [key :in hook-points] key @[])
    :cells @{} :active @{}})

(defn declare-cell [runtime declaration]
  (def cell (contract-decode cell-fields declaration))
  (put (runtime :cells) (cell :id) cell)
  (cell :id))

# Handle -> scope table, for the scopes of started cells; a stopped cell's handle names none.
(def- scopes @{})

(defn- scope-of [handle]
  (def scope (get scopes handle))
  (assert scope "the scope is closed")
  scope)

(defn- open-runtime [handle]
  (def scope (scope-of handle))
  (assert (scope :live) (string "scope of " (scope :id) " is closed"))
  (scope :runtime))

(defn- record [handle inverse]
  (array/push ((scope-of handle) :undo) inverse)
  nil)

(defn- unwind [scope]
  (put scope :live false)
  (put scopes (scope :handle) nil)
  (each inverse (reverse (scope :undo)) (inverse))
  (array/clear (scope :undo)))

(defn contribute-tool [scope declaration]
  (def tools ((open-runtime scope) :tools))
  (def name (get declaration :name))
  (assert (nil? (get tools name)) (string "duplicate tool " name))
  (define-tool tools declaration)
  (record scope |(put tools name nil)))

(defn contribute-provider [scope declaration]
  (def providers (get-in (open-runtime scope) [:registry :providers]))
  (def id (define-provider ((open-runtime scope) :registry) declaration))
  (array/push ((scope-of scope) :providers) id)
  (record scope |(put providers id nil)))

# The provider ids the active cell id contributed (none when it is not active).
(defn cell-providers [runtime id] (tuple ;(get-in runtime [:active id :providers] [])))

(defn around [scope key wrapper]
  (def wrappers (get-in (open-runtime scope) [:hooks key]))
  (assert wrappers (string "unknown hook point " key))
  (assert (function? wrapper) "hook wrapper must be a function")
  # A fresh closure per registration, so the inverse removes exactly this one.
  (def entry (fn [& args] (wrapper ;args)))
  (array/push wrappers entry)
  (record scope |(array/remove wrappers (index-of entry wrappers))))

(defn run-hook [runtime key base & args]
  (def wrappers (get-in runtime [:hooks key]))
  (assert wrappers (string "unknown hook point " key))
  (var call base)
  (each wrapper wrappers
    (def inner call)
    (set call (fn [& args] (wrapper inner ;args))))
  (call ;args))

# Inactive cells needed to start id, dependencies first.
(defn- start-order [runtime id order visiting]
  (unless (or (get-in runtime [:active id]) (has-value? order id))
    (assert (get-in runtime [:cells id]) (string "unknown cell " id))
    (assert (not (visiting id)) (string "dependency cycle through " id))
    (put visiting id true)
    (each dep (or (get-in runtime [:cells id :requires]) [])
      (start-order runtime dep order visiting))
    (array/push order id))
  order)

(defn- activate [runtime id settings]
  (def cell (get-in runtime [:cells id]))
  # A fresh closure per activation: unforgeable, and calling it does nothing.
  (def handle (fn scope [] nil))
  (def scope @{:runtime runtime :id id :requires (or (cell :requires) []) :undo @[] :live true
               :handle handle :providers @[]})
  (put scopes handle scope)
  (try ((cell :start) handle settings)
    ([err] (unwind scope) (error (string id " failed to start: " err))))
  (put (runtime :active) id scope))

# Starting an active cell is a no-op. Dependencies start with empty settings;
# every settings contract is checked before anything starts.
(defn start-cell [runtime id &opt settings]
  (try
    (do
      (def order (start-order runtime id @[] @{}))
      (def decoded
        (tabseq [cell-id :in order]
          cell-id (try (contract-decode (or (get-in runtime [:cells cell-id :settings]) [])
                                        (if (= cell-id id) (or settings {}) {}))
                    ([err] (error (string cell-id " settings: " err))))))
      (each cell-id order (activate runtime cell-id (decoded cell-id)))
      {:id id})
    ([err] {:id id :error (string err)})))

(defn stop-cell [runtime id]
  (def scope (get-in runtime [:active id]))
  (def dependents (seq [[other s] :pairs (runtime :active)
                        :when (has-value? (s :requires) id)] other))
  (cond
    (nil? scope) {:id id}
    (not (empty? dependents))
    {:id id :error (string id " is required by " (string/join (map string (sort dependents)) ", "))}
    (do (unwind scope) (put (runtime :active) id nil) {:id id})))

# Puts declaration in place of the cell declared under its :id (a built-in provider cell,
# agent/cells/providers.janet, or an earlier generation, agent/generations.janet): the
# running cell stops and the new one starts; if it fails to start, the cell it replaced is
# declared and started again. Returns {:id id} or a refusal {:id id :error message}.
(defn replace-cell [runtime declaration]
  (def id (get (contract-decode cell-fields declaration) :id))
  (def previous (get-in runtime [:cells id]))
  (def stopped (stop-cell runtime id))
  (if (stopped :error)
    stopped
    (do
      (declare-cell runtime declaration)
      (def started (start-cell runtime id))
      (when (and (started :error) previous)
        (declare-cell runtime previous)
        (start-cell runtime id))
      started)))
