# The cell loader (load-cells, below) and user cells, one of its origins. Approved
# generations (agent/generations.janet) are the other: the same loader, settings and
# reload. User cells are OMP's extension point (docs/extensions.md,
# docs/extension-loading.md) as cells of the one lifecycle (agent/lifecycle.janet). A
# user cell is a Janet file whose value is its declaration, usually written with defcell:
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
# policy. Credentials stay native: a provider names a credential, which is sent only
# to origins bound natively. Host-run cell code has no CPU budget (a gap, see omp/CELLS.md).

(defn defcell
  "A cell declaration: (defcell :id :field value ...). Validated when it is declared."
  [id & fields]
  (assert (keyword? id) "defcell takes the cell's id as a keyword, then :field value pairs")
  (assert (even? (length fields)) "defcell takes :field value pairs after the id")
  (merge (struct ;fields) {:id id}))

(def- all-capabilities (sorted (keys cell-capabilities)))
(def- max-cell-source (* 1024 1024))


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

# OMP's extension settings, declared once (agent/contracts.janet settings-section).
(def user-cell-settings
  (settings-section :extensions nil
    [["extensions" :array [] "Extension files or directories to load (~ and cwd-relative); entries not strings are skipped"]
     ["disabledExtensions" :array [] "Discovered extensions not to load: extension-module:<name>"]
     ["enabledExtensions" :array [] "Extensions loaded despite disabledExtensions"]
     ["cells" :object {} "Each cell's settings by id: cells.<id>, checked by the cell's :settings"]]))

(defn- string-list [x] (filter string? x))

# [sources refusals]: sources are {:path :name :origin}, in load order without duplicates.
(defn user-cell-sources [dirs settings &named extensions no-extensions]
  (def sources @[])
  (def refusals @[])
  (def seen @{})
  (def configured (settings-read user-cell-settings settings))
  (def disabled (if no-extensions {}
                  (tabseq [id :in (string-list (configured :disabled-extensions))
                           :unless (has-value? (string-list (configured :enabled-extensions)) id)]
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
    (each p (string-list (configured :extensions)) (add-configured p :settings)))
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
  (def value (get-in (settings-read user-cell-settings settings) [:cells (string id)]))
  (if (dictionary? value) (tabseq [[k v] :pairs value] (keyword k) v) value))

# The one cell loader. Sources come from the origins in order, first id wins: approved
# generations (options :store, agent/generations.janet generation-sources), then the user
# cells discovered for options :dirs (user-cell-sources), then the configured MCP servers
# of the client options :mcp (agent/mcp.janet mcp-cell-sources). Each source is {:path :name
# :origin :load?}; :load gives the declaration (default: read the file). Every cell starts
# with its `cells.<id>` settings (the runtime's :settings-of), dependencies first (lifecycle
# start-order); one cell's failure is a refusal, never the others'. previous, when
# reloading, maps an id to the [declaration source] that ran before: a cell that now
# refuses runs that again (lifecycle replace-cell). Returns the state kept as
# (runtime :loaded):
#   {:options :cells {id source+{:id}} :order [started ids] :refusals [{:path :id? :error :kept? :part?}]
#    :errors [text]}
# A started cell's refused contributions (lifecycle refuse-contribution) are refusals with
# :part: the rest of that cell runs.
(defn load-cells [runtime options &opt previous]
  (assert (nil? (runtime :loaded)) "cells are already loaded; reload them")
  (def previous (or previous {}))
  (def dirs (options :dirs))
  (def settings (if dirs (load-settings dirs) @{}))
  (put runtime :settings-of |(cell-settings settings $))
  (def [user-sources refusals]
    (if dirs
      (user-cell-sources dirs settings :extensions (options :extensions) :no-extensions (options :no-extensions))
      [@[] @[]]))
  (def sources [;(if-let [store (options :store)] (generation-sources store) []) ;user-sources
                ;(if-let [mcp (options :mcp)] (mcp-cell-sources mcp) [])])
  (def state @{:options options :cells @{} :order @[] :refusals refusals :errors @[]})
  (put runtime :loaded state)
  (def previous-by-path (tabseq [[id [_ source]] :pairs previous] (source :path) id))
  (def candidates @{})
  (def unread @{})
  (def ids @[])
  (defn refuse [path id err &opt kept part] (array/push refusals @{:path path :id id :error (string err) :kept kept :part part}))
  (each source sources
    (try
      (do
        (def declaration (if-let [load (source :load)] (load) (read-cell (source :path))))
        (def id (declaration :id))
        (assert (nil? (candidates id)) (string "cell " id " is also declared by " (get-in state [:cells id :path])))
        (assert (nil? (get-in runtime [:cells id])) (string "cell " id " is already declared"))
        (declare-cell runtime declaration)
        (put candidates id declaration)
        (put (state :cells) id (merge source {:id id}))
        (array/push ids id))
      ([err]
        # A source that no longer reads keeps the cell it declared before, if any.
        (def id (previous-by-path (source :path)))
        (def [declaration before] (get previous id [nil nil]))
        (if (and declaration (nil? (candidates id)) (nil? (get-in runtime [:cells id])))
          (do (declare-cell runtime declaration)
            (put candidates id declaration)
            (put (state :cells) id (merge before {:id id}))
            (array/push ids id)
            (put unread id err))
          (refuse (source :path) id err)))))
  (def order @[])
  (each id ids (protect (start-order runtime id order)))
  (def refused @{})
  (each id [;(filter |(candidates $) order) ;(filter |(not (has-value? order $)) ids)]
    (def path (get-in state [:cells id :path]))
    (def missing (find |(refused $) (map requirement-id (or (get-in candidates [id :requires]) []))))
    (def started (if missing
                   {:id id :error (string id " requires " missing ", which did not start")}
                   (replace-cell runtime (candidates id) (get-in previous [id 0]))))
    (def started (if (and (unread id) (nil? (started :error))) {:id id :error (unread id) :kept true} started))
    (if (and (started :error) (not (started :kept)))
      (do (put refused id true) (refuse path id (started :error)))
      (do (array/push (state :order) id)
        (when (started :error) (refuse path id (started :error) true))
        (each part (get-in runtime [:active id :refused] []) (refuse path id part nil true)))))
  state)

# Stops the loaded cells newest first and removes their declarations: the runtime is as it
# was before they loaded. Returns the stops that were refused (a cell something else needs).
(defn unload-cells [runtime]
  (def state (runtime :loaded))
  (def problems @[])
  (when state
    (each id (reverse (state :order))
      (def stopped (stop-cell runtime id))
      (when (stopped :error) (array/push problems stopped)))
    (each id (keys (state :cells))
      (unless (get-in runtime [:active id]) (put (runtime :cells) id nil)))
    (put runtime :settings-of nil)
    (put runtime :loaded nil))
  problems)

# /reload: unloads and loads again (sources, settings, active generations, the MCP config
# files, each server opened and listed anew). A cell that was running and now refuses keeps
# its previous declaration running, and the refusal says so.
(defn reload-cells [runtime]
  (def loaded (runtime :loaded))
  (assert loaded "no cells were loaded in this process")
  (def previous (tabseq [id :in (loaded :order)] id [(get-in runtime [:cells id]) (get-in loaded [:cells id])]))
  (def problems (unload-cells runtime))
  (when-let [mcp (get-in loaded [:options :mcp])] (mcp-reread mcp))
  (def state (load-cells runtime (loaded :options) previous))
  (each p problems (array/push (state :errors) (string "stop " (p :id) ": " (p :error))))
  state)

# One source's cell in place of the running one (lifecycle replace-cell), recorded as
# loaded: a generation's activation or rollback. Raises the refusal (the previous cell
# keeps running).
(defn- run-source [runtime source]
  (def cell ((source :load)))
  (def started (replace-cell runtime cell))
  (assert (nil? (started :error)) (started :error))
  (when-let [state (runtime :loaded)]
    (put (state :cells) (cell :id) (merge source {:id (cell :id)}))
    (unless (has-value? (state :order) (cell :id)) (array/push (state :order) (cell :id)))))

(defn activate-generation [store runtime id]
  (def cell-id ((read-generation store id) :cell))
  (def stack (get (active-history store) cell-id []))
  (run-source runtime (generation-source store id))
  (set-active-stack store cell-id [;stack id])
  id)

(defn rollback-generation [store runtime cell-id]
  (def stack (get (active-history store) cell-id []))
  (assert (>= (length stack) 2) (string "no earlier generation of " cell-id))
  (def previous (stack (- (length stack) 2)))
  (run-source runtime (generation-source store previous))
  (set-active-stack store cell-id (tuple/slice stack 0 -2))
  previous)

(defn cell-error
  "Records an error a cell's hook raised where nobody waits for it (session-start)."
  [runtime text]
  (when-let [state (get runtime :loaded)]
    (array/push (state :errors) text)))

(defn- cell-line [runtime id]
  (def cell (get-in runtime [:cells id]))
  (string id (if (cell :version) (string " " (cell :version)) "")
          (if (cell :description) (string " - " (cell :description)) "")))

# A refusal's message and what still runs.
(defn refusal-note [r]
  (string (r :error) (cond (r :kept) " (the previous version keeps running)"
                           (r :part) " (the rest of the cell runs)"
                           "")))

(defn cells-report
  "The loaded cells, refusals and recorded errors, one per line."
  [runtime]
  (def state (runtime :loaded))
  (if (nil? state)
    "No cells are loaded (omp loads them from .omp/extensions and ~/.omp/agent/extensions)."
    (string/join
      [(if (empty? (state :order)) "Cells: none" (string "Cells (" (length (state :order)) "):"))
       ;(seq [id :in (state :order)]
          (string "  " (cell-line runtime id) "  [" (get-in state [:cells id :origin]) " " (get-in state [:cells id :path]) "]"))
       ;(seq [r :in (state :refusals)]
          (string "  refused " (or (r :id) (r :path)) ": " (refusal-note r)))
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
  (def path (get-in runtime [:loaded :cells id :path]))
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
