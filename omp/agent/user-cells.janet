# User cells: OMP's extension point (docs/extensions.md, docs/extension-loading.md) as
# cells of the one lifecycle (agent/lifecycle.janet). A user cell is a Janet file whose
# value is its declaration, usually written with defcell:
#   (defcell :hello :version "1.0.0" :requires [:base [:util "1.2"]]
#     :settings [[:greeting :string false "what to say"]]
#     :tools [{:name "hello" :description "..." :params [...] :run (fn [args] text)}]
#     :commands [{:name "hello" :description "..." :run (fn [arg info] text)}]
#     :hooks {:tool (fn [next call] (next call))}
#     :providers [...] :start (fn [scope settings] ...))
# Registration, validation, the settings contract, /help and /extensions text and the
# reversible lifecycle all derive from that declaration.
#
# Where they come from, in order (OMP's extension-module discovery; first path wins):
#   <cwd>/.omp/extensions/   and   <agent dir>/extensions/   (~/.omp/agent/extensions)
#     each *.janet file, and each directory holding a cell.janet
#   the `extensions:` setting (paths, ~ and cwd-relative; a directory is a cell.janet or
#     is scanned as above)
#   -e/--extension PATH (always; --no-extensions drops all of the above)
# `disabledExtensions: [extension-module:<name>]` (unless `enabledExtensions` names it)
# drops discovered ones; <name> is the file's name without .janet, or the directory's.
# Settings: `cells: {<id>: {...}}` in OMP's config.yml, checked by the cell's contract.
#
# Authority. A user cell is the owner's code, as an OMP extension is, but it is not given
# the owner's authority: its source is evaluated in the capability environment
# (cell_env.odin, agent/generations.janet load-cell-source) with every cell capability
# (json, hooks, providers, commands) and defcell: pure data and control functions, no
# os/file/net/ffi/ev/module loading/eval and no native/*. What it can reach beyond that is
# what the session already has: a :worker tool or command runs its source in the
# session's sandboxed eval worker under the session's native policy (access, web, trust
# gate), exactly as the model's eval does; a hook sees and may rewrite model requests,
# tool calls and results, and calls tools only through `next`, so through the same native
# policy. Credentials stay native: a provider cell names a credential, which is sent only
# to origins bound natively. Host-run cell code has no CPU budget (a gap, see omp/CELLS.md).

(defn defcell
  "A cell declaration: (defcell :id :field value ...). Validated when it is declared."
  [id & fields]
  (assert (keyword? id) "defcell takes the cell's id as a keyword, then :field value pairs")
  (assert (even? (length fields)) "defcell takes :field value pairs after the id")
  (merge (struct ;fields) {:id id}))

(def- all-capabilities (sorted (keys cell-capabilities)))
(def- max-cell-source (* 1024 1024))

(defn- dir? [p] (= :directory (os/stat p :mode)))
(defn- file? [p] (= :file (os/stat p :mode)))

# The cell entries of a directory, sorted: *.janet files and <dir>/cell.janet.
(defn- cell-entries [dir]
  (if (dir? dir)
    (seq [name :in (sort (os/dir dir))
          :let [p (string dir "/" name)]
          :when (or (and (string/has-suffix? ".janet" name) (file? p)) (file? (string p "/cell.janet")))]
      (if (file? p) p (string p "/cell.janet")))
    @[]))

(defn- entry-name [path]
  (def parts (string/split "/" path))
  (if (= "cell.janet" (last parts))
    (get parts (- (length parts) 2))
    (string/slice (last parts) 0 -7)))

(defn- resolve-configured [dirs path]
  (def path (string path))
  (cond
    (or (= path "~") (string/has-prefix? "~/" path)) (string (dirs :home) (string/slice path 1))
    (string/has-prefix? "/" path) path
    (string (dirs :cwd) "/" path)))

(defn- string-list [x] (if (indexed? x) (filter string? x) []))

# [sources refusals]: sources are {:path :name :origin}, in load order without duplicates.
(defn user-cell-sources [dirs settings &named extensions no-extensions]
  (def sources @[])
  (def refusals @[])
  (def seen @{})
  (def disabled (if no-extensions {}
                  (tabseq [id :in (string-list (setting settings "disabledExtensions"))
                           :unless (has-value? (string-list (setting settings "enabledExtensions")) id)]
                    id true)))
  (defn add [path origin filtered]
    (def real (or (os/realpath path) path))
    (def name (entry-name path))
    (unless (or (seen real) (and filtered (disabled (string "extension-module:" name))))
      (put seen real true)
      (array/push sources {:path real :name name :origin origin})))
  (defn add-configured [path origin]
    (def p (resolve-configured dirs path))
    (cond
      (file? p) (add p origin false)
      (file? (string p "/cell.janet")) (add (string p "/cell.janet") origin false)
      (dir? p) (each e (cell-entries p) (add e origin true))
      (array/push refusals @{:path p :error "no such extension path"})))
  (unless no-extensions
    (each e (cell-entries (string (dirs :project-dir) "/extensions")) (add e :project true))
    (each e (cell-entries (string (dirs :agent-dir) "/extensions")) (add e :user true))
    (each p (string-list (setting settings "extensions")) (add-configured p :settings)))
  (each p (or extensions []) (add-configured p :flag))
  [sources refusals])

(defn- read-cell [path]
  (def text (slurp path))
  (assert (<= (length text) max-cell-source) (string "a cell's source is at most " max-cell-source " bytes"))
  (def value (load-cell-source (string text) all-capabilities {'defcell defcell}))
  (assert (dictionary? value) "a cell file evaluates to its declaration, e.g. (defcell :name ...)")
  (assert (keyword? (get value :id)) "a cell declares its :id as a keyword")
  value)

(defn- cell-settings [settings id]
  (def value (setting settings (string "cells." id)))
  (if (dictionary? value) (tabseq [[k v] :pairs value] (keyword k) v) (or value {})))

# User cells in dependency order (otherwise source order); cycles are left to start-cell.
(defn- dependency-order [ids declared]
  (def order @[])
  (def seen @{})
  (defn visit [id]
    (unless (seen id)
      (put seen id true)
      (each r (or (get-in declared [id :requires]) [])
        (when (declared (requirement-id r)) (visit (requirement-id r))))
      (array/push order id)))
  (each id ids (visit id))
  order)

# Discovers, declares and starts the user cells for options
#   {:dirs omp-dirs :extensions [path]? :no-extensions bool?}
# (settings are read from dirs). One cell's failure is a refusal, never the others'.
# Returns the state kept as (runtime :user-cells):
#   {:options :cells {id {:path :name :origin :id}} :order [started ids] :refusals [{:path :id? :error}]
#    :errors [text]}
(defn load-user-cells [runtime options]
  (assert (nil? (runtime :user-cells)) "user cells are already loaded; reload them")
  (def dirs (options :dirs))
  (def settings (omp-settings dirs))
  (def [sources refusals] (user-cell-sources dirs settings :extensions (options :extensions)
                                             :no-extensions (options :no-extensions)))
  (def state @{:options options :cells @{} :order @[] :refusals refusals :errors @[]})
  (put runtime :user-cells state)
  (def declared @{})
  (def ids @[])
  (each source sources
    (try
      (do
        (def declaration (read-cell (source :path)))
        (def id (declaration :id))
        (assert (nil? (declared id)) (string "cell " id " is also declared by " (get-in state [:cells id :path])))
        (assert (nil? (get-in runtime [:cells id])) (string "cell " id " is already declared"))
        (declare-cell runtime declaration)
        (put declared id (get-in runtime [:cells id]))
        (put (state :cells) id (merge source {:id id}))
        (array/push ids id))
      ([err] (array/push refusals @{:path (source :path) :error (string err)}))))
  (each id (dependency-order ids declared)
    (def missing (find |(and (declared $) (not (get-in runtime [:active $])))
                       (map requirement-id (or (get-in declared [id :requires]) []))))
    (def started (if missing
                   {:id id :error (string id " requires " missing ", which did not start")}
                   (start-cell runtime id (cell-settings settings id))))
    (if (started :error)
      (array/push refusals @{:path (get-in state [:cells id :path]) :id id :error (started :error)})
      (array/push (state :order) id)))
  state)

# Stops the user cells newest first and removes their declarations: the runtime is as it
# was before they loaded. Returns the stops that were refused (a cell something else needs).
(defn unload-user-cells [runtime]
  (def state (runtime :user-cells))
  (def problems @[])
  (when state
    (each id (reverse (state :order))
      (def stopped (stop-cell runtime id))
      (when (stopped :error) (array/push problems stopped)))
    (each id (keys (state :cells))
      (unless (get-in runtime [:active id]) (put (runtime :cells) id nil)))
    (put runtime :user-cells nil))
  problems)

# /reload: unloads and loads again from disk (sources, settings). A cell that was running
# and now refuses keeps its previous declaration running, and the refusal says so.
(defn reload-user-cells [runtime]
  (def previous (runtime :user-cells))
  (assert previous "no user cells were loaded in this process (the omp launch command loads them)")
  (def old (tabseq [id :in (previous :order)] id [(get-in runtime [:cells id]) (get-in previous [:cells id])]))
  (def old-by-path (tabseq [[id meta] :pairs (previous :cells)] (meta :path) id))
  (def problems (unload-user-cells runtime))
  (def state (load-user-cells runtime (previous :options)))
  (def settings (omp-settings (get-in previous [:options :dirs])))
  (each refusal (state :refusals)
    (def id (or (refusal :id) (old-by-path (refusal :path))))
    (when-let [[declaration meta] (old id)]
      (when (and (not (get-in runtime [:active id]))
                 (or (nil? (get-in runtime [:cells id])) (get-in state [:cells id])))
        (declare-cell runtime declaration)
        (when (nil? ((start-cell runtime id (cell-settings settings id)) :error))
          (put (state :cells) id meta)
          (array/push (state :order) id)
          (put refusal :kept true)))))
  (each p problems (array/push (state :errors) (string "stop " (p :id) ": " (p :error))))
  state)

(defn user-cell-error
  "Records an error a user cell's hook raised where nobody waits for it (session-start)."
  [runtime text]
  (when-let [state (get runtime :user-cells)]
    (array/push (state :errors) text)))

(defn- cell-line [runtime id]
  (def cell (get-in runtime [:cells id]))
  (string id (if (cell :version) (string " " (cell :version)) "")
          (if (cell :description) (string " - " (cell :description)) "")))

(defn user-cells-report
  "The loaded cells, refusals and recorded errors, one per line."
  [runtime]
  (def state (runtime :user-cells))
  (if (nil? state)
    "No user cells are loaded (omp loads them from .omp/extensions and ~/.omp/agent/extensions)."
    (string/join
      [(if (empty? (state :order)) "Cells: none" (string "Cells (" (length (state :order)) "):"))
       ;(seq [id :in (state :order)]
          (string "  " (cell-line runtime id) "  [" (get-in state [:cells id :origin]) " " (get-in state [:cells id :path]) "]"))
       ;(seq [r :in (state :refusals)]
          (string "  refused " (or (r :id) (r :path)) ": " (r :error)
                  (if (r :kept) " (the previous version keeps running)" "")))
       ;(seq [e :in (state :errors)] (string "  error: " e))]
      "\n")))

(defn- field-line [[name check required description]]
  (string "    " name " (" (if (keyword? check) check "custom") (if required ", required" "") ")"
          (if description (string " - " description) "")))

(defn cell-help
  "One cell's contract as text: identity, requirements, settings, contributions."
  [runtime id]
  (def cell (get-in runtime [:cells id]))
  (assert cell (string "no cell " id))
  (def active (get-in runtime [:active id]))
  (def path (get-in runtime [:user-cells :cells id :path]))
  (string/join
    [(string (cell-line runtime id) (if active "" " (not running)"))
     ;(if path [(string "  file: " path)] [])
     ;(if-let [r (cell :requires)]
        [(string "  requires: " (string/join (map |(if (keyword? $) (string $) (string ($ 0) " >= " ($ 1))) r) ", "))] [])
     ;(if-let [s (cell :settings)]
        [(string "  settings (cells." id " in config.yml):") ;(map field-line s)] [])
     ;(seq [t :in (or (cell :tools) [])]
        (string "  tool " (t :name) (if (t :worker) " (session worker)" "") " - " (t :description)))
     ;(seq [c :in (or (cell :commands) [])]
        (string "  command /" (c :name) (if (c :args) (string " " (c :args)) "") " - " (c :description)))
     ;(if-let [h (cell :hooks)] [(string "  hooks: " (string/join (map string (sort (keys h))) ", "))] [])
     ;(seq [p :in (or (cell :providers) [])] (string "  provider " (p :id) " " (p :endpoint)))]
    "\n"))
