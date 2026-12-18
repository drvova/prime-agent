# Durable, versioned behavioural improvement (RSI) for cells.
#
# A generation is a candidate cell's source plus a manifest (provenance, rationale,
# content hash, validation evidence, approval). It moves staged -> validated|rejected
# -> approved, and only an approved generation whose source still matches its
# approved hash can be activated. Candidate code never runs in the host before
# approval: validation happens in the sandboxed worker, against the candidate's own
# tests plus the store's fixed regression fixtures. A test is {:name :source :expect}:
# the worker only reports what each source evaluated to and the host compares it with
# the expectation, which never enters the worker, so a candidate cannot forge a pass
# by redefining assertions. Approval is a native token minted by native/confirm after
# a human approves on the terminal; activation verifies it natively.
#
# An activated cell runs in the host, so it is compiled against a capability environment
# (native/cell-env, cell_env.odin): a fixed core of data and control functions, no
# prototype, plus only the host functions its declared :capabilities grant. The
# capabilities are shown to the reviewer and pinned by the approval with the source hash.
# Validation loads the candidate the same way, so what passed is what can be activated.
#
# Layout: <root>/<id>/source.janet, <root>/<id>/manifest.jdn, and <root>/active.jdn
# mapping each cell to its activation history (last is active), the single record
# of what is active. Every file is written atomically by the native store.

(def- name-peg (peg/compile ~(* (range "az") (any (+ (range "az" "09") "-")) -1)))
(defn- cell-name? [x] (and (keyword? x) (truthy? (peg/match name-peg x))))
# Ids and cell names become path segments: lowercase letters, digits and dashes only.
(def- id-peg (peg/compile ~(* (some (+ (range "az" "09") "-")) -1)))

# What a generation may declare it needs. Every cell has the core and contribute-tool.
(def cell-capabilities
  {:json {:doc "encode and decode JSON (json-encode, json-decode)"
          :grants {'json-encode json-encode 'json-decode json-decode}}
   :hooks {:doc (string "wrap model requests and tool calls (around): sees every request and result "
                        "and can make tool calls with the session's access")
           :grants {'around around}}
   :providers {:doc "contribute provider endpoints (contribute-provider); credentials still reach only natively bound origins"
               :grants {'contribute-provider contribute-provider}}
   :commands {:doc "contribute slash commands (contribute-command), run on the operator's prompt"
              :grants {'contribute-command contribute-command}}})

# A declaration's contributions that need a capability: declaring them as data needs the
# same capability as contributing them from :start.
(def- declared-needs {:hooks :hooks :providers :providers :commands :commands})

(defn- capabilities? [x]
  (and (indexed? x) (<= (length x) (length cell-capabilities))
       (all |(and (bytes? $) (get cell-capabilities (keyword $))) x)))
(defn- capability-list [x] (sorted (distinct (map keyword (or x [])))))

(defn- capability-env [capabilities macros extras]
  (native/cell-env macros (merge {'contribute-tool contribute-tool}
                                 ;(map |(get-in cell-capabilities [$ :grants]) capabilities)
                                 (or extras {}))))

(defn- in-env [env f]
  (def fiber (fiber/new f :e env))
  (def value (resume fiber))
  (if (= :error (fiber/status fiber)) (error value) value))

# Evaluates cell source in its capability environment: each form is expanded with the
# allowed macros, then compiled against an environment without them (a macro's
# expansion may hold core values the cell must not get hold of directly). extras are
# further host functions to bind (agent/user-cells.janet: defcell). A declaration whose
# contributions need a capability it was not given is refused.
(defn load-cell-source [source capabilities &opt extras]
  (assert (capabilities? capabilities) "unknown capability")
  (def capabilities (capability-list capabilities))
  (def expand-env (capability-env capabilities true extras))
  (def env (capability-env capabilities false extras))
  (var value nil)
  (each form (parse-all source)
    (def expanded (in-env expand-env |(macex form)))
    (def thunk (compile expanded env "generation"))
    (unless (function? thunk) (error (string "compile error: " (get thunk :error))))
    (set value (in-env env thunk)))
  (when (dictionary? value)
    (eachp [field capability] declared-needs
      (when (and (get value field) (not (has-value? capabilities capability)))
        (errorf "declaring %s needs the %s capability" field capability))))
  value)

# Bounds on what proposals may put in the store; open-generations :quota overrides them.
#   :pending  generations awaiting validation or review (staged or validated)
#   :per-hour generations staged in the last hour, all sessions together
#   :total    generations kept;  :bytes  bytes of sources and manifests kept
#   :source   bytes of one candidate's source;  :tests  tests of one candidate
(def default-quota {:pending 20 :per-hour 30 :total 500 :bytes (* 32 1024 1024)
                    :source (* 256 1024) :tests 32})

(def proposal-fields
  [[:cell cell-name? true] [:source string? true] [:rationale string? true]
   [:proposed-by string? true] [:tests indexed? false] [:capabilities capabilities? false]])

(def test-fields [[:name string? true] [:source string? true] [:expect (fn [_] true) true]])

(defn open-generations [root &named regressions quota]
  (os/mkdir root)
  (each test (or regressions []) (contract-decode test-fields test))
  @{:root root :regressions (or regressions []) :quota (merge default-quota (or quota {}))})

(defn- path [store & parts] (string/join [(store :root) ;parts] "/"))
(defn- read-jdn [file] (when (os/stat file) (parse (slurp file))))
(defn- write-jdn [file value] (native/write-atomic file (string/format "%j" value)))

(defn read-generation [store id]
  (assert (and (string? id) (peg/match id-peg id)) (string "invalid generation id " id))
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

(defn- generation-ids [store]
  (filter |(and (peg/match id-peg $) (os/stat (path store $ "manifest.jdn")))
          (or (os/dir (store :root)) [])))

# Every generation's manifest, oldest first (by staging time, then id).
(defn list-generations [store]
  (sort-by |[(or ($ :staged-at) 0) ($ :id)]
           (seq [id :in (generation-ids store) :let [m (try (read-generation store id) ([_] nil))] :when m] m)))

# Refuses a proposal that would exceed the store's quota, with the reason.
(defn- check-quota [store p]
  (def quota (store :quota))
  (def tests (or (p :tests) []))
  (when (> (length (p :source)) (quota :source))
    (errorf "proposal refused: the source is %d bytes, at most %d" (length (p :source)) (quota :source)))
  (when (> (length tests) (quota :tests))
    (errorf "proposal refused: %d tests, at most %d" (length tests) (quota :tests)))
  (var pending 0) (var recent 0) (var bytes 0)
  (def ids (generation-ids store))
  (def hour-ago (- (os/time) 3600))
  (each id ids
    (def m (try (read-generation store id) ([_] {})))
    (when (index-of (m :status) [:staged :validated]) (++ pending))
    (when (>= (or (m :staged-at) 0) hour-ago) (++ recent))
    (each file ["source.janet" "manifest.jdn"]
      (+= bytes (or (os/stat (path store id file) :size) 0))))
  (when (>= pending (quota :pending))
    (errorf "proposal refused: %d generations already await validation or review (at most %d); approve or decline them, or `omp generations prune`" pending (quota :pending)))
  (when (>= recent (quota :per-hour))
    (errorf "proposal refused: %d generations were staged in the last hour (at most %d); try again later" recent (quota :per-hour)))
  (when (>= (length ids) (quota :total))
    (errorf "proposal refused: the store keeps %d generations (at most %d); `omp generations prune` removes rejected and declined ones" (length ids) (quota :total)))
  (when (> (+ bytes (length (p :source)) (length (string/format "%j" tests))) (quota :bytes))
    (errorf "proposal refused: the store would exceed %d bytes" (quota :bytes))))

(defn stage-generation [store proposal]
  (def p (contract-decode proposal-fields proposal))
  (each test (or (p :tests) []) (contract-decode test-fields test))
  (check-quota store p)
  (def hash (native/sha256 (p :source)))
  # Unique even for the same source staged twice in one second.
  (def id (string (p :cell) "-" (os/time) "-" (string/slice hash 0 12) "-"
                  (string/join (map |(string/format "%02x" $) (os/cryptorand 3)))))
  (assert (not (os/stat (path store id))) "generation id collision")
  (os/mkdir (path store id))
  (native/write-atomic (path store id "source.janet") (p :source))
  (write-jdn (path store id "manifest.jdn")
             {:id id :cell (p :cell) :hash hash :rationale (p :rationale)
              :proposed-by (p :proposed-by) :tests (or (p :tests) []) :status :staged
              :capabilities (capability-list (p :capabilities))
              :parent (active-generation store (p :cell)) :staged-at (os/time)})
  id)

# Runs in the sandboxed worker: the candidate must evaluate to a cell declaration
# that starts in a fresh runtime; each test source runs with `cell` and `runtime`
# bound and its value is reported. Judging happens in the host.
(defn observe-candidate [source capabilities tests]
  (def observations @[])
  (try
    (do
      (def cell (load-cell-source source capabilities))
      (def runtime (new-runtime (standard-registry)))
      (declare-cell runtime cell)
      (def started (start-cell runtime (cell :id)))
      (assert (nil? (started :error)) (started :error))
      (each test tests
        (def env (table/setproto @{'cell @{:value cell} 'runtime @{:value runtime}} (curenv)))
        (array/push observations
          (try {:name (test :name) :value (json-encode (eval-string (test :source) env))}
            ([err] {:name (test :name) :error (string err)})))))
    ([err] (array/push observations {:name "load" :error (string err)})))
  (json-encode observations))

(defn- judge [tests observations]
  (def seen (tabseq [o :in observations] (o :name) o))
  (def load-error (get-in seen ["load" :error]))
  (seq [test :in tests]
    (def observed (get seen (test :name)))
    (def expected (json-encode (test :expect)))
    (cond
      load-error {:name (test :name) :ok false :error load-error}
      (nil? observed) {:name (test :name) :ok false :error "no observation"}
      (observed :error) {:name (test :name) :ok false :error (observed :error)}
      (= expected (observed :value)) {:name (test :name) :ok true}
      {:name (test :name) :ok false :error (string "expected " expected ", observed " (observed :value))})))

# Validation needs at least one test; with none the candidate is rejected.
(defn validate-generation [store id &named limits]
  (def manifest (read-generation store id))
  (assert (= :staged (manifest :status)) "only staged generations are validated")
  (def tests @[;(manifest :tests) ;(store :regressions)])
  (def probes (map |{:name ($ :name) :source ($ :source)} tests))
  (def program (string/format "(observe-candidate %j %j %j)" (verified-source store manifest)
                              (or (manifest :capabilities) []) probes))
  (def run (isolated-eval program :limits limits))
  (def observations (or (and (run :ok) (try (json-decode (run :value)) ([_] nil)))
                        @[{:name "load" :error (or (run :error) "malformed observations")}]))
  (def results (judge tests observations))
  (def passed (and (not (empty? results)) (all |($ :ok) results)))
  (update-manifest store id {:status (if passed :validated :rejected)
                             :evidence {:results results :validated-at (os/time)}}))

# What an approval pins: the source hash and the declared capabilities, under a label.
# New approvals sign the "omp generation" label. A token signed before the rename under
# the Prime-era "prime generation" label still verifies: it pins the very same hash and
# capabilities with the same approval key, so nothing is accepted that a human did not
# approve; no record is re-signed without a new approval.
(def- approval-label "omp generation")
(def- legacy-approval-label "prime generation")

(defn- approved-content [manifest &opt label]
  (def capabilities (capability-list (manifest :capabilities)))
  (assert (capabilities? capabilities) "unknown capability")
  (native/sha256 (string (or label approval-label) "\nsource " (manifest :hash)
                         "\ncapabilities " (string/join (map string capabilities) " "))))

(defn- approval-valid? [manifest]
  (def token (get-in manifest [:approval :token] ""))
  (or (native/approved? (approved-content manifest) token)
      (native/approved? (approved-content manifest legacy-approval-label) token)))

# The candidate's source against the generation it would replace (the cell's active one,
# else the one active when it was staged): a line diff ("-", "+", " " rows, 2 lines of
# context, "…" where unchanged lines are skipped) after a header naming both.
(defn generation-diff [store id]
  (def manifest (read-generation store id))
  (def active (active-generation store (manifest :cell)))
  (def base-id (if (and active (not= active id)) active (manifest :parent)))
  (def old (if base-id (verified-source store (read-generation store base-id)) ""))
  (def new (verified-source store manifest))
  (defn lines [text]
    (def rows (string/split "\n" text))
    (if (and (not (empty? rows)) (empty? (last rows))) (array/slice rows 0 -2) rows))
  (def a (lines old))
  (def b (lines new))
  (def runs (or (omp-diff-runs a b 250000)
                [{:count (length a) :removed true} {:count (length b) :added true}]))
  (def out @[(string "--- " (or base-id "(no earlier generation)")) (string "+++ " id)])
  (unless (some |(or ($ :added) ($ :removed)) runs)
    (break (string/join [;out "(identical sources)"] "\n")))
  (var i 0) (var j 0)
  (eachp [k run] runs
    (def n (run :count))
    (cond
      (run :removed) (do (for x i (+ i n) (array/push out (string "-" (a x)))) (+= i n))
      (run :added) (do (for x j (+ j n) (array/push out (string "+" (b x)))) (+= j n))
      (let [first-run (zero? k) last-run (= k (- (length runs) 1))
            head (if first-run 0 (min n 2))
            tail (if last-run 0 (min (- n head) 2))]
        (for x i (+ i head) (array/push out (string " " (a x))))
        (when (> n (+ head tail)) (array/push out "…"))
        (for x (- (+ i n) tail) (+ i n) (array/push out (string " " (a x))))
        (+= i n) (+= j n))))
  (string/join out "\n"))

(defn approval-summary [store id]
  (def manifest (read-generation store id))
  (def results (get-in manifest [:evidence :results] []))
  (def capabilities (capability-list (manifest :capabilities)))
  (string "Activate generation " id " of cell " (manifest :cell) "?\n"
          "Proposed by: " (manifest :proposed-by) "\nRationale: " (manifest :rationale) "\n"
          "Replaces: " (or (manifest :parent) "nothing") "\nSHA-256: " (manifest :hash) "\n"
          "Capabilities: the cell core and contribute-tool"
          (if (empty? capabilities) " only" "")
          (string/join (map |(string "\n  " $ ": " (get-in cell-capabilities [$ :doc])) capabilities)) "\n"
          "Validation: " (length (filter |($ :ok) results)) "/" (length results) " passed\n"
          "--- source ---\n" (verified-source store manifest) "--- end source ---"))

# A human reviews the summary on the terminal; the native token pins the reviewed hash
# and capabilities.
(defn approve-generation [store id &named by]
  (def manifest (read-generation store id))
  (assert (= :validated (manifest :status)) "only validated generations can be approved")
  (if-let [token (native/confirm (approval-summary store id) (approved-content manifest))]
    (update-manifest store id {:status :approved
                               :approval {:hash (manifest :hash) :token token
                                          :capabilities (capability-list (manifest :capabilities))
                                          :by (or by "terminal") :at (os/time)}})
    (update-manifest store id {:status :declined})))

(defn- load-cell [store id]
  (def manifest (read-generation store id))
  (assert (= :approved (manifest :status)) (string "generation " id " is not approved"))
  (assert (approval-valid? manifest)
          (string "generation " id " has no valid approval for its source and capabilities"))
  (def cell (load-cell-source (verified-source store manifest) (manifest :capabilities)))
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

# Removes rejected and declined generations that no activation history names.
(defn prune-generations [store]
  (def kept (tabseq [[_ stack] :pairs (active-history store) id :in stack] id true))
  (seq [id :in (generation-ids store)
        :when (and (not (kept id)) (index-of ((read-generation store id) :status) [:rejected :declined]))]
    (each file ["source.janet" "manifest.jdn"] (os/rm (path store id file)))
    (os/rmdir (path store id))
    id))

# The model-facing side of RSI: stage a candidate and validate it in isolation.
# It never approves or activates; that needs the operator (`omp generations`).
# One tool (one session) stages at most :count proposals per :window seconds (rate);
# the store's quota bounds all sessions together. turn, when given, is the agent's
# turn state: an untrusted turn (agent/assembly.janet) may not propose.
(def default-proposal-rate {:count 5 :window 3600})
(defn proposal-tool [store &named proposed-by limits rate turn]
  (def rate (merge default-proposal-rate (or rate {})))
  (def staged @[])
  {:name "propose-improvement"
   :description (string "Propose a new version of a behaviour cell. It is staged and validated "
                        "in isolation against its tests and the regression suite; a human "
                        "must approve it before it can be activated.")
   :params [[:cell :string true "cell id, lowercase letters, digits and dashes"]
            [:source :string true "Janet source evaluating to the cell declaration"]
            [:rationale :string true "why this change is an improvement"]
            [:tests :array true "[{name, source, expect}]: source is evaluated with `cell` and `runtime` bound; its JSON value must equal expect"]
            [:capabilities :array false (string "what the cell needs beyond the core and contribute-tool, from: "
                                                (string/join (map string (sort (keys cell-capabilities))) ", "))]]
   :run (fn [args]
          (when (and turn (turn :untrusted)) (error "refused for an untrusted turn: propose-improvement"))
          (def now (os/clock :monotonic))
          (while (and (not (empty? staged)) (<= (first staged) (- now (rate :window)))) (array/remove staged 0))
          (when (>= (length staged) (rate :count))
            (errorf "proposal refused: this session proposed %d improvements in the last %d seconds (at most %d)"
                    (length staged) (rate :window) (rate :count)))
          (array/push staged now)
          (def id (stage-generation store {:cell (keyword (args :cell)) :source (args :source)
                                           :rationale (args :rationale)
                                           :proposed-by (or proposed-by "model")
                                           :tests (args :tests) :capabilities (args :capabilities)}))
          (def manifest (validate-generation store id :limits limits))
          (json-encode {:id id :status (manifest :status)
                        :results (get-in manifest [:evidence :results])
                        :next (if (= :validated (manifest :status))
                                "awaiting human approval"
                                "rejected; revise and propose again")}))})
