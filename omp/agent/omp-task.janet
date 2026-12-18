# OMP's `task` tool (oh-my-pi, MIT: packages/coding-agent/src/task/types.ts, task/agents.ts,
# task/discovery.ts, task/result-summary.ts, prompts/tools/task.md, task-summary.md,
# prompts/system/subagent-system-prompt.md, subagent-user-prompt.md, tools/yield.ts) on the
# native subagent machinery: the cell's rlm-spawn and the host's spawn-handler/run-child
# (agent/assembly.janet), so a task is a child agent built like its parent, one level
# deeper, with the parent's reach (never more).
#
# A call is {context, tasks: [{name?, agent = "task", task, solutionSpace, isolated?}]} (or
# the single form {name?, agent, task, solutionSpace, isolated?}). Each task runs the named
# agent definition: its markdown body becomes the child's role (OMP's subagent system
# prompt, appended to the parent's), its task the child's prompt. Definitions are OMP's
# bundled agents (task, sonic, scout, reviewer, security-reviewer; agent/agents/*.md),
# then the user's (<agent dir>/agents/*.md) and the project's (nearest .omp/agents/*.md),
# a later source shadowing an earlier one by name. isolated runs the child in a git
# worktree of its own (worktree.odin); a completed child's changes are applied to the
# parent's checkout as OMP's task.isolation.apply does.
#
# Children finish with their final answer, or (agents with an `output` schema) with the
# `yield` tool, whose data becomes their result. Results come back as OMP's <task-result>
# blocks, one per task, in task order.
#
# Differences from OMP (gaps): tasks complete synchronously within the parent's tool call
# (OMP spawns them in the background, returns ids at once and delivers results later
# through async-result notices and `wait`); no agent:// or history:// handles, IRC, steps,
# per-call model, effort, outputSchema/schemaMode/tools fields, model roles (@smol, @slow:
# a child uses its parent's model), thinking levels, spawns allowlists (recursion is
# bounded by depth: the task tool is offered while depth < :task-depth, default 1), yield
# schema validation or incremental sections; at most 6 tasks per call.

(def omp-task-default-agent "task")
(def omp-task-max-tasks 6)

(def- name-peg (peg/compile '(* (some (+ :w (set "_-"))) -1)))

(defn- strings? [v] (and (indexed? v) (all string? v)))

(def- item-fields
  [[:name :string false "CamelCase ≤32, auto-generated if omitted"]
   [:agent :string false "Agent type; omit for the default (`task`)"]
   [:task :string true "Self-contained assignment"]
   [:solutionSpace :string true "How open-ended the child's problem is"]
   [:isolated :boolean false "Run in a git worktree; successful changes apply to the parent"]
   [:wake |(index-of $ ["each" "all"]) false nil {:type "string" :enum ["each" "all"]}]])

(defn- item? [v]
  (and (dictionary? v) (try (do (contract-decode item-fields v) true) ([_] false))))

(def omp-task-params
  [[:context :string true "Shared context (# Goal, # Contract); NEVER repeated per task"]
   [:wake |(index-of $ ["each" "all"]) false nil {:type "string" :enum ["each" "all"]}]
   [:tasks |(and (indexed? $) (all item? $)) true "Tasks to run concurrently"
    {:type "array" :items (contract-schema item-fields)}]])

(def omp-task-single-params
  [[:name :string false] [:agent :string false] [:task :string true] [:solutionSpace :string true]
   [:isolated :boolean false]])

# ---------------------------------------------------------------------------
# Agent definitions (task/agents.ts parseAgent, discovery/helpers.ts parseAgentFields)

(defn- list-field [v]
  (cond
    (string? v) (filter |(not (empty? $)) (map string/trim (string/split "," v)))
    (strings? v) (map string/trim v)))

(defn omp-parse-agent
  "An agent definition from markdown with frontmatter, or nil when it has no name or
  description: {:name :description :system-prompt :tools :spawns :model :output :source :path}."
  [text source &opt path]
  (def {:frontmatter fm :body body} (parse-frontmatter text))
  (def name (get fm :name))
  (def description (get fm :description))
  (when (and (string? name) (not (empty? (string/trim name))) (string? description))
    {:name (string/trim name) :description description :system-prompt body
     :tools (list-field (get fm :tools)) :spawns (get fm :spawns)
     :model (get fm :model) :output (get fm :output) :blocking (get fm :blocking)
     :source source :path path}))

(defn- md-files [dir]
  (if (= :directory (os/stat dir :mode))
    (sort (filter |(and (string/has-suffix? ".md" $) (not (string/has-prefix? "." $))) (os/dir dir)))
    @[]))

(defn- agents-in [dir source]
  (seq [f :in (md-files dir)
        :let [path (string dir "/" f)
              a (try (omp-parse-agent (string (slurp path)) source path) ([_] nil))]
        :when a]
    a))

(defn omp-bundled-agents-dir []
  (string (or (get-in (curenv) ['omp/root :value]) ".") "/agent/agents"))

# The nearest .omp/agents directory from cwd up to the repository root (or home).
(defn- project-agents-dir [cwd]
  (def stop (or (repo-root cwd) (os/getenv "HOME") "/"))
  (var dir cwd)
  (var found nil)
  (forever
    (def candidate (string (if (= dir "/") "" dir) "/.omp/agents"))
    (when (= :directory (os/stat candidate :mode)) (set found candidate) (break))
    (when (or (= dir stop) (= dir "/")) (break))
    (def i (last (string/find-all "/" dir)))
    (set dir (if (or (nil? i) (zero? i)) "/" (string/slice dir 0 i))))
  found)

(defn omp-discover-agents
  "The agent definitions a session in cwd sees, by name: bundled, then the user's, then
  the project's (each shadowing the earlier by name), in name order."
  [cwd &named bundled-dir]
  (def by-name @{})
  (each [dir source] [[(or bundled-dir (omp-bundled-agents-dir)) "bundled"]
                      [(string (omp-agent-dir) "/agents") "user"]
                      [(project-agents-dir (try (os/realpath cwd) ([_] cwd))) "project"]]
    (when dir (each a (agents-in dir source) (put by-name (a :name) a))))
  (sort-by |($ :name) (values by-name)))

(defn- read-only? [definition]
  (when-let [tools (definition :tools)]
    (not (some |(index-of $ ["write" "edit" "bash" "eval"]) tools))))

# ---------------------------------------------------------------------------
# The tool description (prompts/tools/task.md, rendered for this runtime)

(defn omp-task-description
  "OMP's task.md for the batch form, synchronous completion and the given agents;
  isolation is offered when the session can make worktrees."
  [agents &named isolation]
  (string
    "Spawn `tasks[]` concurrently; this call returns once every agent has finished, with one <task-result> per task.\n\n"
    "`completed`: subagent finished successfully; claimed artifacts unverified.\n\n"
    "# Inputs\n"
    "- `agent`: most specific, inside each `tasks[]` item, NEVER at the top level.\n"
    "  - Omit only for the default (`task`); NEVER name it.\n"
    (if (find |(= "scout" ($ :name)) agents) "  - Read-only research MUST use `scout` only when files unknown.\n" "")
    "  - Prefer one agent to investigate + edit.\n"
    "- `context`: shared (`# Goal`, `# Contract` interfaces); NEVER repeat per task.\n"
    "- `task`: self-contained (`# Target` files/non-goals, `# Change` steps/APIs, `# Acceptance` observable result).\n"
    "  - Children start blank; large payloads via files, NEVER inline.\n"
    "- `name`: CamelCase ≤32, auto-generated if omitted; address agent by name.\n"
    "- `solutionSpace`: how open-ended the child's problem is: fix or design given, or which causes or designs remain open.\n"
    "  - Volume of work does not widen it; NEVER mention sibling agents or coordination.\n"
    "  - Examples: `one fix: rename, names given`; `one fix: slice end in paginate`; `single-flight cache load; races easy to miss`;\n"
    "    `several retry API shapes; error classes to choose`; `deadlock cause open, no repro`\n"
    (if isolation "- `isolated`: worktree; successful changes apply to parent.\n" "")
    "\nShared edits need one integration owner; give each task its files.\n"
    "Tasks NEVER run full builds or whole test suites mid-flight; you run those once at the join. A check scoped to the task's own files that finishes in seconds is fine.\n\n"
    "# Available Agents\n"
    (string/join (map |(string "- `" ($ :name) "`" (if (read-only? $) " (read-only, no edits)" "")
                               (if ($ :tools) (string " (tools: " (string/join ($ :tools) ", ") ")") "")
                               ": " ($ :description))
                      agents) "\n")))

# ---------------------------------------------------------------------------
# A child's prompts (subagent-system-prompt.md, subagent-user-prompt.md)

(defn omp-task-user-prompt [assignment]
  (string "Complete assignment thoroughly:\n\n" (string/trim (string/replace-all "\r" "" assignment))))

(defn omp-task-system-prompt
  "The role section a child's system prompt ends with: the agent body, the shared
  context, where it works and how it finishes (yield when structured)."
  [definition &named context worktree cwd]
  (def structured (not (nil? (definition :output))))
  (string
    "⁂ Role\n" (definition :system-prompt) "\n\n"
    (if (and context (not (empty? (string/trim context)))) (string "⁂ Context\n" context "\n\n") "")
    "⁂ Coop\nYou are operating on a piece of work assigned to you by the main agent.\n\n"
    (cond
      worktree (string "# Working Tree\nYou are working in an isolated working tree at `" worktree "` for this sub-task.\n"
                       "You NEVER modify files outside this tree or in the original repository.\n\n")
      cwd (string "# Working Directory\nFile tools resolve relative paths against `" cwd "`, inherited from the agent that spawned you; `cd` in bash does not change that.\n"
                  "Assignment names another directory, checkout, worktree, or workspace? Use absolute paths inside it for every path-like field, overriding \"Prefer relative paths\".\n\n")
      "")
    "⁂ Completion\n"
    (if structured
      (string "No TODO tracking, no progress updates. Execute; report results with `yield`.\n\n"
              "While work remains, you MUST continue with another tool call — investigate, edit.\n\n"
              "Yield protocol: call `yield` once with `{ data: <your output> }` for success or `{ error: \"message\" }` for failure; it ends your run. "
              "This is your only way to return a final result; NEVER put JSON in plain text or substitute a text summary for `data`.\n\n"
              "Your terminal `yield` MUST put the result fields inside `data`, shaped as:\n```json\n"
              (json-encode (definition :output)) "\n```\n\n"
              "Giving up is a last resort. If truly blocked, you MUST terminal-yield `{ error }` describing what you tried and the exact blocker.\n")
      (string "No TODO tracking, no progress updates. Execute; your final message is your result.\n\n"
              "While work remains, you MUST continue with another tool call — investigate, edit. A reply without a tool call ends the run; its text reaches Main verbatim as your complete result. NEVER end on a plan, a promise of further work, or a question.\n\n"
              "No `yield` tool exists: ROLE mentions of `yield`, sections, or output fields describe what your final message covers.\n\n"
              "Giving up is a last resort. If truly blocked, your final message MUST describe what you tried and the exact blocker.\n"))
    "You NEVER give up due to uncertainty, missing information obtainable via tools or repo context, or needing a design decision you can derive yourself.\n\n"
    "You MUST keep going until this ticket is closed. This matters."))

# ---------------------------------------------------------------------------
# The child (host side, agent/assembly.janet run-child)

(def- yield-params
  [[:data (fn [_] true) false "Your output (success)" {}]
   [:error :string false "Failure reason"]])

(defn omp-task-child-config
  "child-config adjusted for definition: the role appended to the parent's system prompt,
  and read access for an agent whose tools cannot change files."
  [child-config definition task parent-system]
  (merge child-config
         {:system (string parent-system "\n\n"
                          (omp-task-system-prompt definition :context (task :context)
                                                  :worktree (when (task :isolated) (task :root))
                                                  :cwd (unless (task :isolated) (task :root))))
          :access (if (read-only? definition) :read (child-config :access))}))

(defn omp-task-prepare-child
  "Restricts an opened child (open-agent) to its definition's tools (eval and recall stay;
  the child's eval runs under its access) and gives a structured agent the yield tool,
  which ends its run: the next model request is answered without calling the model."
  [child definition]
  (def agent (child :agent))
  (def tools (agent :tools))
  (when-let [allowed (definition :tools)]
    (def allowed (if (index-of "find" allowed) [;allowed "glob"] allowed))
    (each name (keys tools)
      (unless (or (index-of name ["eval" "recall"]) (index-of name allowed)) (put tools name nil))))
  (put tools "task" nil)
  (put tools "ask" nil)
  (when (definition :output)
    (define-tool tools
      {:name "yield" :params yield-params
       :description "Submit subagent output: `{ data: <your output> }` for success, `{ error: \"message\" }` for failure. Never both. It ends your run."
       :run (fn [args]
              (cond
                (and (has-key? args :data) (args :error)) (error "Submit either data or error, not both.")
                (and (not (has-key? args :data)) (nil? (args :error)))
                (error "Submit success as {\"data\":<your output>} or failure as {\"error\":\"message\"}.")
                (do (put agent :yielded args) "Result submitted.")))})
    (def stop (fn [next request on-event]
                (if (agent :yielded)
                  {:role :assistant :content @[] :stop :stop :usage (usage)}
                  (next request on-event))))
    (put agent :hooks (merge (or (agent :hooks) {})
                             {:model-request [;(get-in agent [:hooks :model-request] []) stop]}))))

(defn omp-task-child-outcome
  "A yielded child's [answer error] (nil when it did not yield)."
  [child]
  (when-let [y (get-in child [:agent :yielded])]
    (if (y :error) [nil (y :error)] [(json-encode (y :data)) nil])))

# ---------------------------------------------------------------------------
# The call (cell side): validation, worktrees, spawning, merging, <task-result> blocks

(defn omp-format-duration
  "pi-utils formatDuration: 350ms, 1.2s, 2m5s, 1h3m."
  [ms]
  (cond
    (<= ms 0) "0ms"
    (< ms 1000) (string (math/floor ms) "ms")
    (< ms 60000) (let [tenths (math/round (/ ms 100))]
                   (if (< tenths 600) (string/format "%.1fs" (/ tenths 10)) "1m"))
    (< ms 3600000) (let [m (math/floor (/ ms 60000)) s (math/floor (/ (% ms 60000) 1000))]
                     (if (pos? s) (string m "m" s "s") (string m "m")))
    (let [h (math/floor (/ ms 3600000)) m (math/floor (/ (% ms 3600000) 60000))]
      (if (pos? m) (string h "h" m "m") (string h "h")))))

(defn- escape-harness-tags [text]
  (peg/replace-all ~(* "<" (> 0 (* (any :s) (? "/") (any :s) (+ "irc" (* "system-" (range "az")))))) "&lt;" text))

(defn omp-task-result-block
  "OMP's <task-result> envelope (task-summary.md) for one settled task."
  [r]
  (def output (let [o (string/trim (or (r :answer) ""))
                    e (string/trim (or (r :error) ""))]
                (cond (not (empty? o)) o (not (empty? e)) e "(no output)")))
  (def error (when (and (not= "completed" (r :status)) (not= "cancelled" (r :status))
                        (r :error) (not (empty? (string/trim (or (r :answer) "")))))
               (r :error)))
  (string "<task-result id=\"" (r :id) "\" agent=\"" (r :agent) "\" status=\"" (r :status) "\""
          (if (r :model) (string " model=\"" (r :model) "\"") "")
          " duration=\"" (omp-format-duration (or (r :duration) 0)) "\">\n"
          (if (= "cancelled" (r :status)) (string "<abort-reason>" (escape-harness-tags (or (r :error) "cancelled")) "</abort-reason>\n") "")
          (if error (string "<error>" (escape-harness-tags error) "</error>\n") "")
          "<output>\n" (escape-harness-tags output) "\n</output>\n"
          (if (r :merge) (string "<merge-summary>\n" (escape-harness-tags (r :merge)) "\n</merge-summary>\n") "")
          "</task-result>"))

(defn- status-of [row]
  (case (row :status)
    "done" "completed"
    "cancelled" "cancelled"
    "failed (exit 1)"))

(defn- merge-summary [io row]
  (def wt (row :worktree))
  (cond
    (nil? wt) nil
    (not= "done" (row :status))
    (string "Isolation: changes retained in worktree `" (wt :name) "` at `" (wt :path) "` (the task did not complete). Not applied.")
    (let [merged (try ((io :merge) wt) ([err] {:status "error" :error (string err)}))]
      (case (merged :status)
        "applied" (do (try ((io :remove) wt) ([_] nil))
                    (string "Isolation: applied the agent's changes to your checkout ("
                            (string/join (or (merged :files) []) ", ") ")."))
        "empty" (do (try ((io :remove) wt) ([_] nil)) "Isolation: no changes captured.")
        "conflicts" (string "Isolation: changes conflict with your checkout (" (string/join (or (merged :conflicts) []) ", ")
                            "); nothing was applied. They remain in worktree `" (wt :name) "` at `" (wt :path)
                            "`; bring them home with (worktree-merge \"" (wt :name) "\") once resolved.")
        (string "Isolation: applying the changes failed (" (or (merged :error) (merged :status)) "); they remain in worktree `"
                (wt :name) "` at `" (wt :path) "`.")))))

(defn omp-task-run
  "Runs one task call: args as the model gives them (batch or single form), io the
  session's {:spawn (fn [rows]) -> result rows (the cell's rlm-spawn with :worktree per
  row), :merge (fn [worktree]) -> worktree-merge, :remove (fn [worktree])}. Returns the
  <task-result> blocks."
  [args io]
  (def batch (has-key? args :tasks))
  (when (and batch (has-key? args :agent))
    (error "a batch with `agent` specified in `tasks[].agent`, not at the top level"))
  (def call (if batch
              (contract-decode omp-task-params args)
              (contract-decode omp-task-single-params args)))
  (def items (if batch (map |(contract-decode item-fields $) (call :tasks)) [call]))
  (when (empty? items) (error "`tasks` must hold at least one task"))
  (when (> (length items) omp-task-max-tasks) (errorf "at most %d tasks per call" omp-task-max-tasks))
  # Names: given (CamelCase), else <Agent><n>; each unique.
  (def taken @{})
  (each item items (when (item :name) (put taken (item :name) true)))
  (var n 0)
  (def rows
    (seq [item :in items]
      (def agent (or (item :agent) omp-task-default-agent))
      (def name (or (item :name)
                    (do (var candidate nil)
                      (while (or (nil? candidate) (taken candidate))
                        (++ n)
                        (set candidate (string (string/ascii-upper (string/slice agent 0 1)) (string/slice agent 1) n)))
                      (put taken candidate true)
                      candidate)))
      @{:name name :agent agent :prompt (item :task) :context (call :context)
        :solution-space (item :solutionSpace) :isolated (true? (item :isolated)) :worktree (true? (item :isolated))}))
  (def results ((io :spawn) rows))
  (string/join
    (seq [[row result] :in (map tuple rows results)]
      (omp-task-result-block
        {:id (row :name) :agent (row :agent) :status (status-of result) :model (result :model)
         :duration (result :duration) :answer (result :answer) :error (result :error)
         :merge (merge-summary io result)}))
    "\n\n"))

(defn omp-task-tool
  "The model's task tool over agents, running tool/task in the session; children share
  the cell's time (seconds)."
  [evaluate agents &named isolation seconds]
  (omp-cell-tool evaluate "task" "tool/task" (omp-task-description agents :isolation isolation)
                 omp-task-params (or seconds 600)))
