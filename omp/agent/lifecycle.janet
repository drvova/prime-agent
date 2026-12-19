# Cell lifecycle: declared cells, active registration scopes and the contribution
# tables they write (providers, tools, commands, around-hooks).
#
# A cell is one declaration of identity, dependencies, settings and contributions:
#   {:id kw :version "1.2.0"? :description s? :requires [id | [id "min-version"]]?
#    :settings contract-fields? :tools [tool]? :commands [command]?
#    :hooks {point wrapper-or-[wrappers]}? :providers [provider]? :start (fn [scope settings])?}
# Starting registers the declared providers, tools, commands and hooks (in that order),
# then runs :start, which contributes only through its scope. Each registration records
# its inverse as it succeeds, and a failed start or a stop unwinds newest first, so a
# stop restores the tables exactly. Starting and stopping return {:id id} or a refusal
# {:id id :error message}; refusals leave other cells intact.

(def- version-peg (peg/compile ~(* (some (range "09")) (at-most 2 (* "." (some (range "09")))) -1)))
(defn version? [x] (and (string? x) (truthy? (peg/match version-peg x))))
(defn- version-parts [v] (map scan-number (string/split "." v)))
# a >= b, comparing dotted numbers part by part (missing parts are 0).
(defn version-at-least? [a b]
  (def [x y] [(version-parts a) (version-parts b)])
  (var result true)
  (for i 0 (max (length x) (length y))
    (def [p q] [(get x i 0) (get y i 0)])
    (when (not= p q) (set result (> p q)) (break)))
  result)

(defn- requirement? [x]
  (or (keyword? x) (and (indexed? x) (= 2 (length x)) (keyword? (x 0)) (version? (x 1)))))
(defn- requirements? [x] (and (indexed? x) (all requirement? x)))
(defn requirement-id [r] (if (keyword? r) r (r 0)))
(defn- hooks? [x]
  (and (dictionary? x) (all |(or (function? $) (and (indexed? $) (all function? $))) (values x))))

(def cell-fields [[:id keyword? true] [:version version? false] [:description string? false]
                  [:requires requirements? false] [:settings indexed? false]
                  [:tools indexed? false] [:commands indexed? false] [:hooks hooks? false]
                  [:providers indexed? false] [:start function? false]])

# A tool is {:name s :description s :params contract-fields :run (fn [args] text)};
# its JSON schema and argument validation both derive from :params. Instead of :params a
# tool may give :schema, a JSON schema owned by whoever answers the call (an MCP server's
# inputSchema, agent/mcp.janet): it is sent as is and the arguments pass unchecked. A
# cell's tool may give :worker, Janet source run in the calling session's sandboxed worker
# with `args` bound, instead of :run (agent/assembly.janet binds it to the session,
# agent/worker-tool.janet), within :timeout seconds (default the session's); a :worker tool
# naming the :hosted operation it needs is offered only to sessions that host it.
(def tool-fields [[:name string? true] [:description string? true]
                  [:params indexed? false] [:schema dictionary? false]
                  [:run function? true] [:worker string? false]
                  [:timeout number? false] [:hosted string? false]])

(defn define-tool [tools declaration]
  (def tool (contract-decode tool-fields declaration))
  (assert (= 1 (length (filter truthy? [(tool :params) (tool :schema)])))
          (string "tool " (tool :name) ": one of :params or :schema"))
  (when (tool :params) (contract-schema (tool :params)))
  (put tools (tool :name) tool)
  (tool :name))

# Approved extension points. Wrappers compose around the base, newest outermost:
#   :model-request (fn [next request on-event] assistant-message)   OMP before_provider_request,
#                                                 after_provider_response, context
#   :tool          (fn [next call] tool-result)   OMP tool_call / tool_result
#   :turn          (fn [next prompt] turn-result) OMP agent_start / agent_end / turn_end
#   :input         (fn [next text] turn-result)   OMP input: a submitted prompt or command
#   :session-start (fn [next info] nil)           OMP session_start: {:session :cwd :provider :model}
# Native authorization is deliberately not a hook point.
(def hook-points [:model-request :tool :turn :input :session-start])

# A runtime's :settings-of (fn [id] raw-settings), when set (agent/user-cells.janet sets
# it from `cells.<id>` in config.yml), gives every cell it starts its configured settings.
(defn new-runtime [registry]
  @{:registry registry :tools @{} :commands @{} :hooks (tabseq [key :in hook-points] key @[])
    :cells @{} :active @{} :host @{} :serial 0})

# A cell the host declares itself (:host true; the daemon's :core) owns its id: no other
# declaration (a generation, an extension directory, -e) may take that id, so no loaded
# cell can replace or stop the host's. (runtime :host) holds the owned ids.
(defn- host-owned [runtime id]
  (when (get-in runtime [:host id]) (string "cell id " id " is owned by the host")))

(defn declare-cell [runtime declaration &named host]
  (def cell (contract-decode cell-fields declaration))
  (when-let [refusal (host-owned runtime (cell :id))] (error refusal))
  (put (runtime :cells) (cell :id) cell)
  (when host (put (runtime :host) (cell :id) true))
  (cell :id))

(defn- open-runtime [scope]
  (assert (scope :live) (string "scope of " (scope :id) " is closed"))
  (scope :runtime))

(defn- record [scope inverse]
  (array/push (scope :undo) inverse)
  nil)

(defn- unwind [scope]
  (put scope :live false)
  (each inverse (reverse (scope :undo)) (inverse))
  (array/clear (scope :undo)))

(defn- worker-only [_] (error "this tool runs in a session's worker"))

(defn contribute-tool [scope declaration]
  (def tools ((open-runtime scope) :tools))
  (def name (get declaration :name))
  (assert (nil? (get tools name)) (string "duplicate tool " name))
  (def declaration (if (get declaration :worker)
                     (do (assert (nil? (get declaration :run)) (string "tool " name ": :run or :worker, not both"))
                       (merge declaration {:run worker-only}))
                     declaration))
  (define-tool tools declaration)
  # Like a command, a tool records its cell (/mcp lists a server cell's tools).
  (put (tools name) :cell (scope :id))
  (record scope |(put tools name nil)))

# One contribution a starting cell leaves out, with why (an MCP server's tool that a
# provider would refuse, or whose name is taken): the rest of the cell runs, and the
# loader reports it as a refusal of that part (agent/user-cells.janet load-cells).
(defn refuse-contribution [scope message]
  (open-runtime scope)
  (array/push (scope :refused) message)
  nil)

(defn contribute-provider [scope declaration]
  (def registry ((open-runtime scope) :registry))
  (def id (define-provider registry declaration))
  (record scope (fn [] (put (registry :providers) id nil) (put (registry :models) id nil))))

# The one command registry: the daemon's own commands (its core cell, agent/daemon.janet)
# and every cell's. A command is {:name s :description s :args hint? :aliases [s]?
# :subcommands [s]? :run (fn [arg info] reply)} or :worker source (run in the session's
# worker with `arg` bound) instead of :run. info is {:session :cwd :provider :model
# :interactive :local}; a reply is text, or {:text report? :prompt p? :actions [a]?} where
# :prompt is then sent to the model as the user's message (OMP's sendUserMessage) and
# :actions are client requests (a picker, a session switch). Help, completion and
# dispatch all read the registry; a name or alias is taken once.
(def- command-name-peg (peg/compile ~(* (range "az" "09") (any (+ (range "az" "09") (set "-_:"))) -1)))
(defn- command-name? [x] (and (string? x) (truthy? (peg/match command-name-peg x))))
(def command-fields [[:name command-name? true] [:description string? true] [:args string? false]
                     [:aliases |(and (indexed? $) (all command-name? $)) false]
                     [:subcommands |(and (indexed? $) (all string? $)) false]
                     [:run function? false] [:worker string? false]])

(defn contribute-command [scope declaration]
  (def runtime (open-runtime scope))
  (def command (contract-decode command-fields declaration))
  (def name (command :name))
  (assert (= 1 (length (filter truthy? [(command :run) (command :worker)])))
          (string "command " name ": one of :run or :worker"))
  (def taken (tabseq [[n c] :pairs (runtime :commands) a :in [n ;(or (c :aliases) [])]] a true))
  (each n [name ;(or (command :aliases) [])]
    (assert (not (taken n)) (string "duplicate command /" n)))
  # :serial keeps registration order for help and completion.
  (put (runtime :commands) name (merge command {:aliases (or (command :aliases) []) :cell (scope :id)
                                                :serial (++ (runtime :serial))}))
  (record scope |(put (runtime :commands) name nil)))

(defn around [scope key wrapper]
  (def wrappers (get-in (open-runtime scope) [:hooks key]))
  (assert wrappers (string "unknown hook point " key))
  (assert (function? wrapper) "hook wrapper must be a function")
  # A fresh closure per registration, so the inverse removes exactly this one.
  (def entry (fn [& args] (wrapper ;args)))
  (array/push wrappers entry)
  (record scope |(array/remove wrappers (index-of entry wrappers))))

# base wrapped by wrappers, newest outermost.
(defn wrap-hooks [wrappers base]
  (var call base)
  (each wrapper wrappers
    (def inner call)
    (set call (fn [& args] (wrapper inner ;args))))
  call)

(defn run-hook [runtime key base & args]
  (def wrappers (get-in runtime [:hooks key]))
  (assert wrappers (string "unknown hook point " key))
  ((wrap-hooks wrappers base) ;args))

# The registered commands in registration order.
(defn commands-of [runtime] (sort-by |($ :serial) (values (runtime :commands))))

# The command a name or alias names, or nil.
(defn command-named [runtime name]
  (find |(or (= name ($ :name)) (has-value? ($ :aliases) name)) (values (runtime :commands))))

# Inactive cells needed to start id, dependencies first, appended to order (the one
# dependency ordering: start-cell and the loader, agent/user-cells.janet, use it); a
# versioned requirement must find at least that version declared.
(defn start-order [runtime id &opt order visiting]
  (default order @[])
  (default visiting @{})
  (unless (or (get-in runtime [:active id]) (has-value? order id))
    (assert (get-in runtime [:cells id]) (string "unknown cell " id))
    (assert (not (visiting id)) (string "dependency cycle through " id))
    (put visiting id true)
    (each requirement (or (get-in runtime [:cells id :requires]) [])
      (def dep (requirement-id requirement))
      (when (indexed? requirement)
        (def found (get-in runtime [:cells dep :version]))
        (assert (and found (version-at-least? found (requirement 1)))
                (string id " requires " dep " >= " (requirement 1) ", found " (or found "no version"))))
      (start-order runtime dep order visiting))
    (array/push order id))
  order)

# The declared contributions, then :start, all through the cell's scope.
(defn- contribute-declared [scope cell settings]
  (each p (or (cell :providers) []) (contribute-provider scope p))
  (each t (or (cell :tools) []) (contribute-tool scope t))
  (each c (or (cell :commands) []) (contribute-command scope c))
  (eachp [point wrappers] (or (cell :hooks) {})
    (each w (if (function? wrappers) [wrappers] wrappers) (around scope point w)))
  (when-let [start (cell :start)] (start scope settings)))

(defn- activate [runtime id settings]
  (def cell (get-in runtime [:cells id]))
  (def scope @{:runtime runtime :id id :requires (map requirement-id (or (cell :requires) []))
               :undo @[] :refused @[] :live true})
  (try (contribute-declared scope cell settings)
    ([err] (unwind scope) (error (string id " failed to start: " err))))
  (put (runtime :active) id scope))

(defn- configured [runtime id]
  (if-let [settings-of (runtime :settings-of)] (or (settings-of id) {}) {}))

# Starting an active cell is a no-op. settings (else the configured ones) are id's;
# dependencies start with their configured settings. Every settings contract is checked
# before anything starts.
(defn start-cell [runtime id &opt settings]
  (try
    (do
      (def order (start-order runtime id))
      (def decoded
        (tabseq [cell-id :in order]
          cell-id (try (contract-decode (or (get-in runtime [:cells cell-id :settings]) [])
                                        (if (and settings (= cell-id id)) settings (configured runtime cell-id)))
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

# The one "replace a cell, keep the previous one if the new one fails": declaration runs
# as its id's cell in place of the running one (stopped first; a cell others require, or
# one the host owns, is not replaced). If it does not start, fallback (default: the declaration that was
# running) is declared and started again, and the refusal says whether it was kept:
# {:id id} or {:id id :error message :kept bool}. Generations activate and roll back
# through it, and /reload keeps a cell's previous version through it.
(defn replace-cell [runtime declaration &opt fallback]
  (def id (get declaration :id))
  (when-let [refusal (host-owned runtime id)] (break {:id id :error refusal :kept true}))
  (def fallback (or fallback (when (get-in runtime [:active id]) (get-in runtime [:cells id]))))
  (def stopped (stop-cell runtime id))
  (if (stopped :error)
    stopped
    (let [started (try (do (declare-cell runtime declaration) (start-cell runtime id))
                    ([err] {:id id :error (string err)}))]
      (cond
        (nil? (started :error)) started
        (or (nil? fallback) (= fallback declaration)) (merge started {:kept false})
        (do (declare-cell runtime fallback)
          (merge started {:kept (nil? ((start-cell runtime id) :error))}))))))
