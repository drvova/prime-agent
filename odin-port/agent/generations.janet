# Durable, versioned behavioural improvement (RSI) for cells.
#
# A generation is a candidate cell's source plus a manifest (provenance, rationale,
# content hash, validation evidence, approval). It moves staged -> validated|rejected
# -> approved, and only an approved generation whose source still matches its
# approved hash can be activated. Candidate code never runs in the host before
# approval: validation happens in the sandboxed worker, against the candidate's own
# tests plus the store's fixed regression fixtures. Approval comes from an approver
# outside the candidate (by default a human at the terminal, native/confirm).
#
# Layout: <root>/<id>/source.janet, <root>/<id>/manifest.jdn, and <root>/active.jdn
# mapping each cell to its activation history (last is active), the single record
# of what is active. Every file is written atomically by the native store.

(def proposal-fields
  [[:cell keyword? true] [:source string? true] [:rationale string? true]
   [:proposed-by string? true] [:tests indexed? false]])

(def test-fields [[:name string? true] [:source string? true]])

(defn open-generations [root &named regressions]
  (os/mkdir root)
  (each test (or regressions []) (contract-decode test-fields test))
  @{:root root :regressions (or regressions [])})

(defn- path [store & parts] (string/join [(store :root) ;parts] "/"))
(defn- read-jdn [file] (when (os/stat file) (parse (slurp file))))
(defn- write-jdn [file value] (native/write-atomic file (string/format "%j" value)))

(defn read-generation [store id]
  (def manifest (read-jdn (path store id "manifest.jdn")))
  (assert manifest (string "unknown generation " id))
  manifest)

(defn- update-manifest [store id changes]
  (def manifest (merge (read-generation store id) changes))
  (write-jdn (path store id "manifest.jdn") manifest)
  manifest)

(defn- verified-source [store manifest]
  (def source (slurp (path store (manifest :id) "source.janet")))
  (assert (= (manifest :hash) (native/sha256 source))
          (string "generation " (manifest :id) " source does not match its hash"))
  (string source))

(defn active-history [store] (or (read-jdn (path store "active.jdn")) {}))

(defn active-generation [store cell] (last (get (active-history store) cell [])))

(defn stage-generation [store proposal]
  (def p (contract-decode proposal-fields proposal))
  (each test (or (p :tests) []) (contract-decode test-fields test))
  (def hash (native/sha256 (p :source)))
  (def id (string (p :cell) "-" (os/time) "-" (string/slice hash 0 12)))
  (os/mkdir (path store id))
  (native/write-atomic (path store id "source.janet") (p :source))
  (write-jdn (path store id "manifest.jdn")
             {:id id :cell (p :cell) :hash hash :rationale (p :rationale)
              :proposed-by (p :proposed-by) :tests (or (p :tests) []) :status :staged
              :parent (active-generation store (p :cell)) :staged-at (os/time)})
  id)

# Runs in the sandboxed worker: the candidate must evaluate to a cell declaration
# that starts in a fresh runtime; each test runs with `cell` and `runtime` bound.
(defn validate-candidate [source tests]
  (def results @[])
  (try
    (do
      (def cell (eval-string source (table/setproto @{} (curenv))))
      (def runtime (new-runtime (standard-registry)))
      (declare-cell runtime cell)
      (def started (start-cell runtime (cell :id)))
      (assert (nil? (started :error)) (started :error))
      (each test tests
        (def env (table/setproto @{'cell @{:value cell} 'runtime @{:value runtime}} (curenv)))
        (array/push results
          (try (do (eval-string (test :source) env) {:name (test :name) :ok true})
            ([err] {:name (test :name) :ok false :error (string err)})))))
    ([err] (array/push results {:name "load" :ok false :error (string err)})))
  (json-encode results))

(defn validate-generation [store id &named limits]
  (def manifest (read-generation store id))
  (assert (= :staged (manifest :status)) "only staged generations are validated")
  (def tests @[;(manifest :tests) ;(store :regressions)])
  (def program (string/format "(validate-candidate %j %j)" (verified-source store manifest) tests))
  (def run (isolated-eval program :limits limits))
  (def results (if (run :ok) (json-decode (run :value)) @[{:name "worker" :ok false :error (run :error)}]))
  (def passed (and (not (empty? results)) (all |($ :ok) results)))
  (update-manifest store id {:status (if passed :validated :rejected)
                             :evidence {:results results :validated-at (os/time)}}))

(defn approval-summary [store id]
  (def manifest (read-generation store id))
  (def results (get-in manifest [:evidence :results] []))
  (string "Activate generation " id " of cell " (manifest :cell) "?\n"
          "Proposed by: " (manifest :proposed-by) "\nRationale: " (manifest :rationale) "\n"
          "Replaces: " (or (manifest :parent) "nothing") "\nSHA-256: " (manifest :hash) "\n"
          "Validation: " (length (filter |($ :ok) results)) "/" (length results) " passed\n"
          "--- source ---\n" (verified-source store manifest) "--- end source ---"))

# approve receives the summary and returns true to approve; it defaults to a human
# at the controlling terminal. The approved hash pins exactly what was reviewed.
(defn approve-generation [store id &named approve by]
  (def manifest (read-generation store id))
  (assert (= :validated (manifest :status)) "only validated generations can be approved")
  (def summary (approval-summary store id))
  (if ((or approve native/confirm) summary)
    (update-manifest store id {:status :approved
                               :approval {:hash (manifest :hash) :by (or by "terminal")
                                          :at (os/time)}})
    (update-manifest store id {:status :declined})))

(defn- load-cell [store id]
  (def manifest (read-generation store id))
  (assert (= :approved (manifest :status)) (string "generation " id " is not approved"))
  (assert (= (manifest :hash) (get-in manifest [:approval :hash]))
          (string "generation " id " approval does not cover its source"))
  (def cell (eval-string (verified-source store manifest) (table/setproto @{} (curenv))))
  (assert (= (manifest :cell) (get cell :id)) "generation declares a different cell")
  cell)

# Replaces the running cell with generation id; on failure the previous cell is restarted.
(defn- switch-to [store runtime cell-id id previous]
  (def cell (load-cell store id))
  (def stopped (stop-cell runtime cell-id))
  (assert (nil? (stopped :error)) (stopped :error))
  (declare-cell runtime cell)
  (def started (start-cell runtime cell-id))
  (when (started :error)
    (when previous
      (declare-cell runtime (load-cell store previous))
      (start-cell runtime cell-id))
    (error (started :error))))

(defn activate-generation [store runtime id]
  (def cell-id ((read-generation store id) :cell))
  (def history (active-history store))
  (def previous (last (get history cell-id [])))
  (switch-to store runtime cell-id id previous)
  (write-jdn (path store "active.jdn")
             (merge history {cell-id [;(get history cell-id []) id]}))
  id)

(defn rollback-generation [store runtime cell-id]
  (def history (active-history store))
  (def stack (get history cell-id []))
  (assert (>= (length stack) 2) (string "no earlier generation of " cell-id))
  (def previous (stack (- (length stack) 2)))
  (switch-to store runtime cell-id previous (last stack))
  (write-jdn (path store "active.jdn") (merge history {cell-id (tuple/slice stack 0 -2)}))
  previous)

# At boot: start the active generation of every cell, verifying approval and hash.
(defn restore-active [store runtime]
  (seq [[cell-id stack] :pairs (active-history store) :when (not (empty? stack))]
    (def id (last stack))
    (declare-cell runtime (load-cell store id))
    (start-cell runtime cell-id)))
