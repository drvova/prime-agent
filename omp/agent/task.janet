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
# worktree of its own (agent/worktree.janet); a completed child's changes are applied to the
# parent's checkout as OMP's task.isolation.apply does.
#
# Children finish with their final answer, or (agents with an `output` schema) with the
# `yield` tool, whose data becomes their result. Results come back as OMP's <task-result>
# blocks, one per task, in task order.
#
# The model's task tool runs asynchronously, as OMP's does: the call returns `Spawned agent
# `X` (job `X`).` at once; the children run in the host's background (one task job each of
# agent/jobs.janet, at most 4 at once); finished results reach the conversation as OMP's async-result <system-notice>
# at the next model request, or through the `wait` tool. A task's `wake: "all"` holds its
# result for its siblings of the call (a wave) for a while (OMP's defaultWaveHoldMs). A turn
# that ends while results are owed is held open until they arrive (OMP holds the run for
# its jobs); when the turn ends otherwise (cancel, budget, deadline), its running children
# are cancelled and their worktrees removed. The cell function (tool/task ...) stays
# synchronous: a cell gets its <task-result> blocks back.
#
# Differences from OMP (gaps): no agent:// or history:// handles, proc://, IRC, steps,
# per-call model, effort, outputSchema/schemaMode/tools fields, model roles (@smol, @slow:
# a child uses its parent's model), thinking levels, spawns allowlists (recursion is
# bounded by depth: the task tool is offered while depth < :task-depth, default 1), yield
# schema validation or incremental sections; at most 6 tasks per call.

(def task-default-agent "task")
(def task-max-tasks 6)

(def- name-peg (peg/compile '(* (some (+ :w (set "_-"))) -1)))


(def- item-fields
  [[:name :string false "CamelCase ≤32, auto-generated if omitted"]
   [:agent :string false "Agent type; omit for the default (`task`)"]
   [:task :string true "Self-contained assignment"]
   [:solutionSpace :string true "How open-ended the child's problem is"]
   [:isolated :boolean false "Run in a git worktree; successful changes apply to the parent"]
   [:wake |(index-of $ ["each" "all"]) false nil {:type "string" :enum ["each" "all"]}]])

(defn- item? [v]
  (and (dictionary? v) (try (do (contract-decode item-fields v) true) ([_] false))))

(def task-params
  [[:context :string true "Shared context (# Goal, # Contract); NEVER repeated per task"]
   [:wake |(index-of $ ["each" "all"]) false nil {:type "string" :enum ["each" "all"]}]
   [:tasks |(and (indexed? $) (all item? $)) true "Tasks to run concurrently"
    {:type "array" :items (contract-schema item-fields)}]])

(def task-single-params
  [[:name :string false] [:agent :string false] [:task :string true] [:solutionSpace :string true]
   [:isolated :boolean false]])

# ---------------------------------------------------------------------------
# Agent definitions (task/agents.ts parseAgent, discovery/helpers.ts parseAgentFields)

(defn- list-field [v]
  (cond
    (string? v) (filter |(not (empty? $)) (map string/trim (string/split "," v)))
    (strings? v) (map string/trim v)))

(defn parse-agent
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

(defn- md-texts [dir]
  (seq [f :in (md-files dir)] [f (try (string (slurp (string dir "/" f))) ([_] nil))]))

(defn- agents-in [dir source &opt texts]
  (seq [[f text] :in (or texts (md-texts dir))
        :let [path (string dir "/" f)
              a (when text (try (parse-agent text source path) ([_] nil)))]
        :when a]
    a))

(defn bundled-agents-dir []
  (string (or (get-in (curenv) ['omp/root :value]) ".") "/agent/agents"))

# The bundled definitions ([file text] pairs), read as the module loads in the host
# (workers have no omp/root), so a precompiled agent carries them (agent_image.odin).
(def- bundled-agent-texts (when (get-in (curenv) ['omp/root :value]) (md-texts (bundled-agents-dir))))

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

(defn discover-agents
  "The agent definitions a session in cwd sees, by name: bundled, then the user's, then
  the project's (each shadowing the earlier by name), in name order."
  [cwd &named bundled-dir]
  (def by-name @{})
  (each [dir source texts] [[(or bundled-dir (bundled-agents-dir)) "bundled" (unless bundled-dir bundled-agent-texts)]
                            [(string (current-agent-dir) "/agents") "user"]
                            [(project-agents-dir (try (os/realpath cwd) ([_] cwd))) "project"]]
    (when dir (each a (agents-in dir source texts) (put by-name (a :name) a))))
  (sort-by |($ :name) (values by-name)))

(defn- read-only? [definition]
  (when-let [tools (definition :tools)]
    (not (some |(index-of $ ["write" "edit" "bash" "eval"]) tools))))

# ---------------------------------------------------------------------------
# The tool description (prompts/tools/task.md, rendered for this runtime)

(defn task-description
  "OMP's task.md for the batch form and the given agents: with async, background spawns
  (task-async-contract.md, `wake`), else synchronous completion; isolation is offered when
  the session can make worktrees."
  [agents &named isolation async]
  (string
    (if async
      (string "Spawn `tasks[]` concurrently; IDs return immediately.\n\n"
              "Results auto-deliver; NEVER poll. Completely blocked? Call `wait` until it returns the first settled job you started.\n"
              "`completed`: subagent yielded successfully; claimed artifacts unverified.\n\n")
      (string "Spawn `tasks[]` concurrently; this call returns once every agent has finished, with one <task-result> per task.\n\n"
              "`completed`: subagent finished successfully; claimed artifacts unverified.\n\n"))
    "# Inputs\n"
    "- `agent`: most specific, inside each `tasks[]` item, NEVER at the top level.\n"
    "  - Omit only for the default (`task`); NEVER name it.\n"
    (if (find |(= "scout" ($ :name)) agents) "  - Read-only research MUST use `scout` only when files unknown.\n" "")
    "  - Prefer one agent to investigate + edit.\n"
    "- `context`: shared (`# Goal`, `# Contract` interfaces); NEVER repeat per task.\n"
    (if async
      (string "- `wake`: `\"each\"` (default) delivers results as they land; `\"all\"` holds each briefly for its siblings (a slow one never holds the rest), then delivers them as one follow-up, and `wait` returns the batch.\n"
              "  - `\"each\"`: each result actionable alone (integrate a slice while others run; act on the first finisher).\n"
              "  - `\"all\"`: you act only on the set (merge scout or reviewer findings, compare designs, verify slices at the join). One result alone would get only \"noted, waiting on the others\" → `\"all\"`.\n"
              "  - Top level: call default; a `tasks[]` item's `wake` overrides it (e.g. `\"each\"` for the result that unblocks you).\n")
      "")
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

(defn task-user-prompt [assignment]
  (string "Complete assignment thoroughly:\n\n" (string/trim (string/replace-all "\r" "" assignment))))

(defn task-system-prompt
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

(defn task-child-config
  "child-config adjusted for definition: the role appended to the parent's system prompt,
  and read access for an agent whose tools cannot change files."
  [child-config definition task parent-system]
  (merge child-config
         {:system (string parent-system "\n\n"
                          (task-system-prompt definition :context (task :context)
                                                  :worktree (when (task :isolated) (task :root))
                                                  :cwd (unless (task :isolated) (task :root))))
          :access (if (read-only? definition) :read (child-config :access))}))

(defn task-prepare-child
  "Restricts an opened child (open-agent) to its definition's tools (eval and recall stay;
  the child's eval runs under its access) and gives a structured agent the yield tool,
  which ends its run: the next model request is answered without calling the model."
  [child definition]
  (def agent (child :agent))
  (def tools (agent :tools))
  (when-let [allowed (definition :tools)]
    (put agent :cell-tools nil)  # a definition's tool list leaves out extension cells' tools too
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

(defn task-child-outcome
  "A yielded child's [answer error] (nil when it did not yield)."
  [child]
  (when-let [y (get-in child [:agent :yielded])]
    (if (y :error) [nil (y :error)] [(json-encode (y :data)) nil])))

# OMP's soft per-subagent request budget (task/executor.ts SOFT_REQUEST_BUDGET,
# resolveSoftRequestBudget, buildBudgetNotice; task/settings.ts): crossing it injects a
# wrap-up notice, and at 1.5x the run is stopped (the child's turn ends :budget). OMP then
# drives the stopped child to one forced final yield; that ladder is not ported, so the
# notice leaves out its "you will be asked to report" clause. Budgets are request counts,
# non-negative integers (0: none); a value that is not one is the default, as OMP's
# settings validation refuses it.
(defn- request-count? [v] (and (int? v) (>= v 0)))
(def task-settings
  (settings-section :task "task"
    [["task.softRequestBudget" request-count? 200 "Soft per-subagent request budget: a wrap-up notice when crossed, stopped at 1.5x (0: none)"]
     ["task.softRequestBudgetNotice" :boolean true "Inject the wrap-up notice when a subagent crosses its soft request budget"]
     ["task.agentSoftRequestBudget" (fn [m] (and (dictionary? m) (all |(or (nil? $) (request-count? $)) (values m)))) {}
      "Soft request budget by agent name, replacing task.softRequestBudget (0: none; null: unset)"]]))

# Bundled agents' ceilings; the configured budget can only lower them.
(def- soft-request-budgets {"scout" 100 "sonic" 100})

(defn task-request-budget
  "OMP resolveSoftRequestBudget: the soft request budget of a child running agent name
  under settings (0: none)."
  [name settings]
  (def s (settings-read task-settings settings))
  (def configured (s :soft-request-budget))
  (cond
    (get-in s [:agent-soft-request-budget name]) (get-in s [:agent-soft-request-budget name])
    (zero? configured) 0
    (min configured (get soft-request-budgets name configured))))

(defn task-budget-child
  "Bounds an opened child's turn by its soft request budget (task-request-budget): a stop at
  1.5x it (its turn then ends :budget) and, unless task.softRequestBudgetNotice is false,
  OMP's notice injected once before the request after it. Returns the budget."
  [child name settings]
  (def agent (child :agent))
  (def budget (task-request-budget name settings))
  (def stop (math/ceil (* 1.5 budget)))
  (put agent :budget (when (pos? budget) stop))
  (when (and (pos? budget) ((settings-read task-settings settings) :soft-request-budget-notice))
    (var requests 0)
    (var sent false)
    (def text (string "[budget notice] You have used " budget " requests in this run (soft budget: " budget
                      "). Wrap up now: finish the current step and deliver your final report. At " stop
                      " requests the run is force-stopped."))
    # Innermost (agent/lifecycle.janet wrap-hooks): what reaches it reaches the model, so it
    # counts model requests only.
    (def notice
      (fn [next request on-event]
        (if (and (= requests budget) (not sent))
          (do (set sent true)
            {:inject [{:message {:role :user :content [{:type :text :text text}]}}] :content @[] :usage (usage)})
          (do (++ requests) (next request on-event)))))
    (put agent :hooks (merge (or (agent :hooks) {})
                             {:model-request [notice ;(get-in agent [:hooks :model-request] [])]})))
  budget)

(defn task-child-report
  "A finished child's {:status :answer :error}: its yield, if it yielded, wins over how its
  turn ended (a yield on the last allowed request ends it :budget); a child stopped by its
  soft request budget (task-budget-child, budget) says so."
  [child result budget]
  (def [yielded failed] (or (task-child-outcome child) []))
  (def done (or failed (not (nil? yielded))))
  {:status (cond failed "error"
                 yielded "done"
                 (case (result :status) :complete "done" :aborted "cancelled" (string (result :status))))
   :answer (or yielded (when (result :message) (text-of (get-in result [:message :content]))))
   :error (or failed
              (unless done
                (or (get-in result [:failure :message])
                    (when (= :budget (result :status))
                      (string "Soft request budget exceeded (" (math/ceil (* 1.5 budget)) " requests; budget " budget ")")))))})

# ---------------------------------------------------------------------------
# The call (cell side): validation, worktrees, spawning, merging, <task-result> blocks

(defn format-duration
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

(defn task-result-block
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
          " duration=\"" (format-duration (or (r :duration) 0)) "\">\n"
          (if (= "cancelled" (r :status)) (string "<abort-reason>" (escape-harness-tags (or (r :error) "cancelled")) "</abort-reason>\n") "")
          (if error (string "<error>" (escape-harness-tags error) "</error>\n") "")
          "<output>\n" (escape-harness-tags output) "\n</output>\n"
          (if (r :merge) (string "<merge-summary>\n" (escape-harness-tags (r :merge)) "\n</merge-summary>\n") "")
          "</task-result>"))

(defn task-status
  "A child's row status as a <task-result> status: completed, cancelled or failed (exit 1)."
  [row]
  (case (row :status)
    "done" "completed"
    "cancelled" "cancelled"
    "failed (exit 1)"))

(defn task-merge-summary
  "What became of a finished row's worktree (:worktree, absent without isolation): applied
  home (then removed) when it completed, else retained; io {:merge :remove} as run-task's."
  [io row]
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

(defn task-block
  "The <task-result> block of a spawned row and its child's result row, merge the merge summary."
  [row result merge]
  (task-result-block
    {:id (row :name) :agent (row :agent) :status (task-status result) :model (result :model)
     :duration (result :duration) :answer (result :answer) :error (result :error) :merge merge}))

(defn task-rows
  "A task call's rows to spawn, from args as the model gives them (batch or single form):
  validated, names given or generated (<Agent><n>), each unique; wake is the item's, else the call's."
  [args]
  (def batch (has-key? args :tasks))
  (when (and batch (has-key? args :agent))
    (error "a batch with `agent` specified in `tasks[].agent`, not at the top level"))
  (def call (if batch
              (contract-decode task-params args)
              (contract-decode task-single-params args)))
  (def items (if batch (map |(contract-decode item-fields $) (call :tasks)) [call]))
  (when (empty? items) (error "`tasks` must hold at least one task"))
  (when (> (length items) task-max-tasks) (errorf "at most %d tasks per call" task-max-tasks))
  (def taken @{})
  (each item items (when (item :name) (put taken (item :name) true)))
  (var n 0)
  (seq [item :in items]
    (def agent (or (item :agent) task-default-agent))
    (def name (or (item :name)
                  (do (var candidate nil)
                    (while (or (nil? candidate) (taken candidate))
                      (++ n)
                      (set candidate (string (string/ascii-upper (string/slice agent 0 1)) (string/slice agent 1) n)))
                    (put taken candidate true)
                    candidate)))
    @{:name name :agent agent :prompt (item :task) :context (call :context)
      :solution-space (item :solutionSpace) :isolated (true? (item :isolated)) :worktree (true? (item :isolated))
      :wake (or (item :wake) (call :wake) "each")}))

(defn run-task
  "Runs one task call synchronously: args as the model gives them (batch or single form),
  io the session's {:spawn (fn [rows]) -> result rows (the cell's rlm-spawn with :worktree
  per row), :merge (fn [worktree]) -> worktree-merge, :remove (fn [worktree])}. Returns the
  <task-result> blocks."
  [args io]
  (def rows (task-rows args))
  (def results ((io :spawn) rows))
  (string/join
    (seq [[row result] :in (map tuple rows results)]
      (task-block row result (task-merge-summary io result)))
    "\n\n"))

# ---------------------------------------------------------------------------
# Background spawns (task-spawn-feedback.md); their jobs, the wait tool and the async-result
# notice are agent/jobs.janet's.

(defn spawn-task
  "Spawns one task call in the background: io {:spawn (fn [rows]) -> a row per task,
  {:name :job} when it started, else {:name :status \"refused\" :error why}}. Returns OMP's
  spawn feedback."
  [args io]
  (def rows (task-rows args))
  (def replies ((io :spawn) rows))
  (def started (seq [[row reply] :in (map tuple rows replies) :when (reply :job)] [row reply]))
  (def failed (seq [[row reply] :in (map tuple rows replies) :unless (reply :job)]
                (string (row :name) ": " (or (reply :error) "not started"))))
  (def waves (length (filter |(= "all" (($ 0) :wake)) started)))
  (cond
    (empty? started)
    (string "Failed to start background task job" (if (one? (length failed)) "" "s") ": " (string/join failed "; "))
    (and (one? (length rows)) (empty? failed))
    (string "Spawned agent `" ((first rows) :name) "` (job `" ((first replies) :job) "`).")
    (string "Spawned " (length started) " background agent" (if (one? (length started)) "" "s") " using "
            (string/join (distinct (map |(($ 0) :agent) started)) ", ") "."
            (if (empty? failed) ""
              (string " Failed to schedule " (length failed) " spawn" (if (one? (length failed)) "" "s") ": "
                      (string/join failed "; ") "."))
            (string/join (map |(string "\n- `" (($ 0) :name) "` (job `" (($ 1) :job) "`)") started))
            (if (> waves 1)
              (string "\n" waves " of them share one wave (`wake: \"all\"`): results that land close together deliver as one batch.")
              ""))))

(defn task-tool
  "The model's task tool over agents, running tool/task in the session (a worker tool,
  agent/worker-tool.janet); children share the cell's time (seconds). With async,
  tool/task-spawn returns at once (background jobs)."
  [agents &named isolation seconds async]
  {:name "task" :fn (if async "tool/task-spawn" "tool/task")
   :description (task-description agents :isolation isolation :async async)
   :params task-params :timeout (if async 120 (or seconds 600))})
