# The session todo list as OMP's `todo` tool keeps it (oh-my-pi, MIT:
# packages/coding-agent/src/tools/todo.ts, tools/details/todo.ts, prompts/tools/todo.md):
# phases of tasks, each task "pending", "in_progress", "completed" or "abandoned", changed by
# ops init, start, done, drop, rm, append and view, with OMP's auto-start rule (after a
# change, no active task starts the earliest pending one; several active keep the earliest)
# and OMP's model-facing summary text. A batch with any error changes nothing.
#
# The list lives in the agent's context (set-todos) as {:phases [{:name :tasks [{:content
# :status}]}]} and is persisted with it: the JDN log's [:todos list] record, or in an OMP
# session a `user_todo_edit` custom entry (OMP itself restores its list from those, and the
# reopen here restores from them and from OMP's own todo tool results). Lists recorded in
# the older {:items [{:id :text :status :phase}]} shape are read as phases.
#
# Cells reach it as (todo op :task t ...) (cell-api.janet tool/todo, the same function the
# model's `todo` tool runs); the host side is todo-handler below.

(def omp-todo-ops ["init" "start" "done" "rm" "drop" "append" "view"])
(def- todo-statuses ["pending" "in_progress" "completed" "abandoned"])
(def omp-default-todo-phase "Tasks")
(def- not-found-label-limit 5)
(def- init-shape-hint
  `init wants list: [{"phase": "Name", "items": ["task", ...]}] or flat items: ["task", ...] (JSON arrays, not strings)`)

(defn- strings? [v] (and (indexed? v) (all string? v)))
(defn- field [v k] (when (dictionary? v) (get v k)))

(def omp-todo-params
  [[:op |(index-of $ omp-todo-ops) true nil {:type "string" :enum omp-todo-ops}]
   [:list |(and (indexed? $) (all (fn [e] (and (string? (field e :phase)) (strings? (field e :items))
                                                (not (empty? (field e :items)))
                                                (all |(index-of $ [:phase :items "phase" "items"]) (keys e))))
                                   $))
    false "phases for init"
    {:type "array" :items {:type "object" :additionalProperties false :required ["phase" "items"]
                           :properties {:phase {:type "string"}
                                        :items {:type "array" :items {:type "string"} :minItems 1}}}}]
   [:task |(or (string? $) (strings? $)) false
    "exact task text, never an index or ID; array targets several (not start)"
    {:anyOf [{:type "string"} {:type "array" :items {:type "string"}}]}]
   [:phase :string false]
   [:items strings? false "tasks for flat init or append" {:type "array" :items {:type "string"}}]])

(def omp-todo-description
  "`todo` NEVER takes a turn of its own: emit it in the same response as your next real tool call (parallel tool calls), `init` beside the first read or action, `done`/`start` beside the next action or check. A response whose only call is `todo` wastes a full model round trip.
Params: `op` plus `list`, `items`, `task`, `phase` only (no `tasks` field). Examples:
- `{\"op\":\"init\",\"list\":[{\"phase\":\"Investigate\",\"items\":[\"Read config\",\"Reproduce bug\"]},{\"phase\":\"Fix\",\"items\":[\"Patch parser\"]}]}`
- `{\"op\":\"init\",\"items\":[\"Read config\",\"Patch parser\"]}`
- `{\"op\":\"done\",\"task\":\"Read config\"}`
`task` is a task's verbatim text string (or array of them), NEVER a list index (1) or generated ID (task-1). Unique, stable task/phase names; lost text: view, NEVER guess.
`append` requires `items`; omitted `phase` uses the in-progress task's phase, else the first pending task's phase, else the last phase, else a new `Tasks` phase. Supply `phase` to target another phase.
Before work, init for 3+ steps, requested task sets, or new instructions. MUST list EVERY user item separately (phased/numbered/bulleted/N); NEVER omit or remember leftovers.
After successful mutation: no active means earliest pending starts (phase order); multiple active means only earliest stays. Done out of order may rewind pointer but NEVER reopen completed. Mark done immediately; follow phase order.")

# ---------------------------------------------------------------------------
# The stored shape

(defn- legacy-status [s]
  (case s "done" "completed" "dropped" "abandoned" "in_progress" "in_progress" "pending"))

(defn omp-todo-phases
  "The phases of a stored todo list (any recorded shape) as fresh mutable tables."
  [list]
  (cond
    (indexed? (field list :phases))
    (seq [p :in (field list :phases) :when (string? (field p :name))]
      @{:name (field p :name)
        :tasks (seq [t :in (or (field p :tasks) []) :when (string? (field t :content))]
                 (def status (field t :status))
                 # Lists saved before OMP removed `blocked` read back with those tasks pending.
                 @{:content (field t :content) :status (if (index-of status todo-statuses) status "pending")})})
    (indexed? (field list :items))
    (let [phases @[]]
      (each item (field list :items)
        (def text (if (string? item) item (field item :text)))
        (when (string? text)
          (def name (or (field item :phase) omp-default-todo-phase))
          (def phase (or (find |(= name ($ :name)) phases)
                         (let [p @{:name name :tasks @[]}] (array/push phases p) p)))
          (array/push (phase :tasks) @{:content text :status (legacy-status (field item :status))})))
      phases)
    @[]))

(defn omp-todo-record
  "The stored (immutable) form of phases."
  [phases]
  {:phases (tuple ;(map (fn [p] {:name (p :name)
                                  :tasks (tuple ;(map |{:content ($ :content) :status ($ :status)} (p :tasks)))})
                        phases))})

(defn todo-from-items
  "A list in the older {:items [...]} shape (Rust sessions, earlier logs) as a stored list."
  [list]
  (omp-todo-record (omp-todo-phases {:items (or (field list :items) [])})))

# ---------------------------------------------------------------------------
# Ops (todo.ts applyEntry)

(defn- all-tasks [phases] (mapcat |($ :tasks) phases))

(defn- find-task [phases content]
  (var hit nil)
  (each phase phases
    (unless hit
      (when-let [task (find |(= content ($ :content)) (phase :tasks))] (set hit [task phase]))))
  hit)

(defn- normalize-in-progress [phases]
  (def tasks (all-tasks phases))
  (def active (filter |(= "in_progress" ($ :status)) tasks))
  (each task (drop 1 active) (put task :status "pending"))
  (when (empty? active)
    (when-let [first-pending (find |(= "pending" ($ :status)) tasks)]
      (put first-pending :status "in_progress"))))

(defn- next-actionable [phases]
  (or (find |(= "in_progress" ($ :status)) (all-tasks phases))
      (find |(= "pending" ($ :status)) (all-tasks phases))))

(defn- unquote-part [part]
  (def trimmed (string/trim part))
  (if (and (>= (length trimmed) 2) (index-of (trimmed 0) (string/bytes "\"'`")) (= (trimmed 0) (last trimmed)))
    (string/trim (string/slice trimmed 1 -2))
    trimmed))

# details/todo.ts TASK_LIST_DELIMITERS: newline, ";", "," (partial matches allowed), then
# whitespace runs and mixed separators (every part must name a task).
(def- task-delimiters
  [[~(* (? "\r") "\n") true] [";" true] ["," true]
   [~(some (set " \t\r\n\v\f")) false] [~(some (set " \t\r\n\v\f,;")) false]])

(defn- split-on [pattern text]
  (def parts @[])
  (var start 0)
  (var at 0)
  (while (< at (length text))
    (if-let [[end] (peg/match ~(* ,pattern ($)) text at)]
      (do (array/push parts (string/slice text start at)) (set start end) (set at (max end (+ at 1))))
      (++ at)))
  (array/push parts (string/slice text start))
  parts)

(defn- split-task-list [content known]
  (if (known content)
    [content]
    (do
      (var partial nil)
      (var whole nil)
      (each [pattern allow-partial] task-delimiters
        (unless whole
          (def parts (filter |(not (empty? $)) (map unquote-part (split-on pattern content))))
          (def named (count known parts))
          (cond
            (and (pos? named) (= named (length parts))) (set whole parts)
            (and (nil? partial) allow-partial (pos? named) (> (length parts) 1)) (set partial parts))))
      (or whole partial [content]))))

(defn- task-targets [phases task]
  (if (or (nil? task) (= "" task))
    @[]
    (let [known (tabseq [t :in (all-tasks phases)] (t :content) true)]
      (mapcat |(split-task-list $ known) (if (string? task) [task] task)))))

(defn- not-found-hint [phases missing]
  (def tasks (all-tasks phases))
  (def open (seq [t :in tasks :when (index-of (t :status) ["pending" "in_progress"])] (t :content)))
  (if (empty? tasks)
    "The todo list is empty — was it replaced or not yet created?"
    (let [lead (if (some |(peg/match ~(* (? "task-") :d+ -1) $) missing)
                 "Tasks are referenced by their exact text, not by index or ID (task-1)."
                 "`task` must be a task's exact text.")]
      (if (empty? open)
        (string lead " No open tasks remain; use view to list all tasks.")
        (string lead " Open tasks: " (string/join (map json-encode (take not-found-label-limit open)) ", ")
                (if (> (length open) not-found-label-limit)
                  (string " (+" (- (length open) not-found-label-limit) " more; use view)") ""))))))

(defn- resolve-tasks [phases contents errors]
  (if (empty? contents)
    (do (array/push errors "Missing task content") @[])
    (let [hits @[] missing @[]]
      (each content contents
        (if-let [hit (find-task phases content)]
          (array/push hits hit)
          (do (array/push missing content) (array/push errors (string "Task \"" content "\" not found")))))
      (unless (empty? missing) (array/push errors (not-found-hint phases missing)))
      hits)))

(defn- resolve-phase [phases name errors]
  (if (or (nil? name) (empty? name))
    (do (array/push errors "Missing phase name") nil)
    (or (find |(= name ($ :name)) phases)
        (do (array/push errors (string "Phase \"" name "\" not found")) nil))))

(defn- named-contents [phases entry]
  (def contents (task-targets phases (entry :task)))
  (if (empty? contents) (or (entry :items) @[]) contents))

(defn- target-tasks [phases entry errors]
  (def contents (named-contents phases entry))
  (cond
    (not (empty? contents)) (map first (resolve-tasks phases contents errors))
    (entry :phase) (if-let [phase (resolve-phase phases (entry :phase) errors)] (array ;(phase :tasks)) @[])
    (do (array/push errors (string (entry :op) " needs a task, items or a phase")) @[])))

(defn- encoded-container? [content]
  (def trimmed (string/trim content))
  (and (or (string/has-prefix? "{" trimmed) (string/has-prefix? "[" trimmed))
       (try (let [v (json-decode trimmed)] (or (dictionary? v) (indexed? v))) ([_] false))))

(defn- reject-non-text [items errors]
  (var rejected false)
  (each content items
    (when (encoded-container? content)
      (def preview (if (> (length content) 80) (string (string/slice content 0 80) "…") content))
      (array/push errors (string "Task entries must be plain strings, got " preview
                                 "; group tasks into phases with list: [{phase, items: [...]}]"))
      (set rejected true)))
  rejected)

(defn- init-phases [entry errors]
  (def items (entry :items))
  (def flat (when (and items (not (empty? items))) [{:phase (entry :phase) :items items}]))
  (def given (entry :list))
  (def list (if (and given (not (empty? given))) given (or flat given)))
  (if (nil? list)
    (do (array/push errors (string "Missing list for init operation; " init-shape-hint)) @[])
    (let [phases @[] seen-phases @{} seen-tasks @{}]
      (each e list
        (def entry-items (field e :items))
        (unless (reject-non-text entry-items errors)
          (def phase-name (field e :phase))
          (def name (if (or (nil? phase-name) (empty? phase-name)) omp-default-todo-phase phase-name))
          (when (seen-phases name) (array/push errors (string "Duplicate phase \"" name "\" in init list")))
          (put seen-phases name true)
          (def tasks @[])
          (each content entry-items
            (when (seen-tasks content) (array/push errors (string "Duplicate task \"" content "\" in init list")))
            (put seen-tasks content true)
            (array/push tasks @{:content content :status "pending"}))
          (array/push phases @{:name name :tasks tasks})))
      phases)))

(defn- append-items [phases entry errors]
  (def items (entry :items))
  (cond
    (or (nil? items) (empty? items)) (do (array/push errors "Missing items for append operation") phases)
    (reject-non-text items errors) phases
    (let [seen @{}]
      (var duplicate false)
      (each content items
        (when (or (seen content) (find-task phases content))
          (array/push errors (string "Task \"" content "\" already exists"))
          (set duplicate true))
        (put seen content true))
      (unless duplicate
        # A blank phase is how schema-filling models spell "omitted".
        (def requested (when (and (entry :phase) (not (empty? (string/trim (entry :phase))))) (entry :phase)))
        (def active (unless requested (next-actionable phases)))
        (def name (or requested
                      (if active
                        (get (find |(index-of active ($ :tasks)) phases) :name)
                        (get (last phases) :name))
                      omp-default-todo-phase))
        (def phase (or (find |(= name ($ :name)) phases)
                       (let [p @{:name name :tasks @[]}] (array/push phases p) p)))
        (each content items (array/push (phase :tasks) @{:content content :status "pending"})))
      phases)))

(defn- remove-tasks [phases entry errors]
  (def contents (named-contents phases entry))
  (cond
    (not (empty? contents))
    (each [task phase] (resolve-tasks phases contents errors)
      (put phase :tasks (filter |(not= task $) (phase :tasks))))
    (entry :phase) (when-let [phase (resolve-phase phases (entry :phase) errors)] (put phase :tasks @[]))
    (array/push errors "rm needs a task, items or a phase"))
  phases)

(defn- apply-entry [phases entry errors]
  (case (entry :op)
    "init" (init-phases entry errors)
    "start"
    (let [contents (task-targets phases (entry :task))]
      (if (> (length contents) 1)
        (array/push errors "start takes a single task: only one task can be in progress")
        (each [hit] (resolve-tasks phases (if (empty? contents) [] [(first contents)]) errors)
          (each task (all-tasks phases)
            (when (and (= "in_progress" (task :status)) (not= task hit)) (put task :status "pending")))
          (put hit :status "in_progress")))
      phases)
    "done" (do (each task (target-tasks phases entry errors) (put task :status "completed")) phases)
    "drop" (do (each task (target-tasks phases entry errors) (put task :status "abandoned")) phases)
    "rm" (remove-tasks phases entry errors)
    "append" (append-items phases entry errors)
    phases))

(defn omp-todo-apply
  "Applies one todo call (a dictionary of OMP's params) to phases (mutable tables):
  [phases errors]. On errors the returned phases are not to be kept."
  [phases entry]
  (def errors @[])
  (def next (apply-entry phases entry errors))
  (normalize-in-progress next)
  [next errors])

# ---------------------------------------------------------------------------
# The summary (todo.ts formatTodoSummary)

(defn omp-todo-summary
  "OMP's model-facing summary of phases, with errors (a list) and read-only (view)."
  [phases errors &opt read-only]
  (def tasks (all-tasks phases))
  (if (empty? tasks)
    (cond
      (not (empty? errors)) (string "Errors: " (string/join errors "; "))
      read-only "Todo list is empty."
      "Todo list cleared.")
    (do
      (def open? |(index-of ($ :status) ["pending" "in_progress"]))
      (def closed? |(index-of ($ :status) ["completed" "abandoned"]))
      (def remaining (seq [p :in phases t :in (p :tasks) :when (open? t)] [t (p :name)]))
      (var current (find-index (fn [p] (some |(= "in_progress" ($ :status)) (p :tasks))) phases))
      (when (nil? current) (set current (find-index (fn [p] (some |(= "pending" ($ :status)) (p :tasks))) phases)))
      (when (nil? current) (set current (- (length phases) 1)))
      (def phase (phases current))
      (def done (count closed? (phase :tasks)))
      (def lines @[])
      (unless (empty? errors) (array/push lines (string "Errors: " (string/join errors "; "))))
      (if (empty? remaining)
        (array/push lines "Remaining items: none.")
        (do
          (array/push lines (string "Remaining items (" (length remaining) "):"))
          (each [t name] remaining
            (array/push lines (string "  - " (t :content) " [" (t :status) "] (" name ")")))))
      (def worked-ahead (some truthy? (seq [[i p] :pairs phases] (and (> i current) (some closed? (p :tasks))))))
      (array/push lines (string "Overall: " (count closed? tasks) "/" (length tasks) " done, "
                                (length remaining) " open."))
      (array/push lines (string "Active phase " (+ current 1) "/" (length phases) " \"" (phase :name) "\" ("
                                done "/" (length (phase :tasks)) ")"
                                (if worked-ahead
                                  " — the in-progress pointer auto-advances to the earliest open task on each completion, so it can sit behind out-of-order work (nothing was un-completed)."
                                  ".")))
      (each p phases
        (array/push lines (string "  " (p :name) ":"))
        (each t (p :tasks)
          (array/push lines (string "    - " (if (= "completed" (t :status)) "[X]" "[ ]") " " (t :content)
                                    (case (t :status) "in_progress" " (in progress)" "abandoned" " (dropped)" "")))))
      (string/join lines "\n"))))

# ---------------------------------------------------------------------------
# The hosted operation

# OMP repairs an omitted op when the payload is unambiguous (todo.ts inferTodoOp).
(defn- infer-op [args has-phases]
  (cond
    (and (indexed? (args :list)) (not (empty? (args :list)))) "init"
    (and (indexed? (args :items)) (not (empty? (args :items))))
    (cond (and (string? (args :phase)) (not (empty? (args :phase)))) "append"
          (not has-phases) "init")))

(defn omp-todo-run
  "One todo call against ctx: the summary text, raising it (OMP's error result) when the
  call fails. A successful change is persisted (set-todos) before it is reported."
  [ctx raw]
  (def previous (omp-todo-phases (ctx :todos)))
  (def raw (if (dictionary? raw) raw (error "Invalid todo arguments: expected an object")))
  (def raw (if (and (nil? (raw :op)) (infer-op raw (not (empty? previous))))
             (merge raw {:op (infer-op raw (not (empty? previous)))})
             raw))
  (def entry (try (contract-decode omp-todo-params raw)
               ([err] (error (string "Invalid todo arguments: " err)))))
  (if (= "view" (entry :op))
    (omp-todo-summary previous [] true)
    (let [[next errors] (omp-todo-apply (omp-todo-phases (ctx :todos)) entry)]
      (if (empty? errors)
        (do (set-todos ctx (omp-todo-record next)) (omp-todo-summary next []))
        (error (omp-todo-summary previous errors))))))

# Requests: ("get") -> the stored list as JSON; ("apply" args-json) -> the summary text.
(defn todo-handler [ctx]
  (fn [[op data] _]
    (case op
      "get" (json-encode (omp-todo-record (omp-todo-phases (ctx :todos))))
      "apply" (omp-todo-run ctx (json-decode data))
      (error "unknown todo request"))))

(defn omp-todo-tool "The model's todo tool, running tool/todo in the session." [evaluate]
  (omp-cell-tool evaluate "todo" "tool/todo" omp-todo-description omp-todo-params 30))
