# Opening and closing an engine session: its kernel, system prompt,
# conversation and the host calls its cells make.

(import ../web_identity :as web-identity)
(import ../prompt :as prompt)
(import ../kernel/worker :as worker)
(import ../kernel/spares :as spares)
(import ../spill :as spill)
(import ./family :as family)
(import ./turn :as turn)
(import ./cost :as cost)
(import ./todos :as todos)
(import ./goals :as goals)
(import ./context-edits :as context-edits)
(import ./context-thinning :as context-thinning)
(import ./better :as better)
(import ../ai/models :as models)
(import ../autonomous :as autonomous)
(import ./auto_refine :as auto-refine)
(import ./refine_flight :as refine-flight)
(import ./cache-warming :as cache-warming)
(import ../ai/providers :as providers)
(import ../ai/responses-websocket :as responses-websocket)
(import ../ai/gemini-cache :as gemini-cache)

(def- here
  (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def- src-dir (string/slice here 0 (- (length here) (length "/engine/session.janet"))))

(def default-tool-modules
  "Modules whose def-tools every session binds."
  [(string src-dir "/tools") (string src-dir "/engine/family") (string src-dir "/engine/todos") (string src-dir "/engine/goals") (string src-dir "/engine/context-edits") (string src-dir "/continual") (string src-dir "/web") (string src-dir "/mcp")
   (string src-dir "/checkpoints") (string src-dir "/worktree") (string src-dir "/history")
   (string src-dir "/kernel/persistent_shells") (string src-dir "/attach") (string src-dir "/rizin") (string src-dir "/events") (string src-dir "/refinement") (string src-dir "/engine/better")
   (string src-dir "/user_questions")])

(defn- spill-dir-of [opts scope]
  (or (opts :spill-dir)
      (string (string/trimr (get-in scope [:env "TMPDIR"] "/tmp") "/") "/prime-agent-spill/" (scope :session-id))))

(defn close-session "End a session's kernel, and its children's." [s]
  # Its refinement runs end with it, committing nothing more.
  (put s :closed true)
  (refine-flight/cancel s "session closed")
  # A background summary still running ends with the session.
  (when-let [b (s :background-compaction)]
    (unless (get b :result) (ev/cancel (b :fiber) "session closed")))
  # The armed cache warmer ends with it.
  (cache-warming/begin-request (s :cache-warmer))
  (family/close-children (s :family))
  # So does its kept websocket connection (ai/responses-websocket).
  (responses-websocket/close-session (get-in s [:scope :session-id]))
  # And its Gemini cache entry, deleted off its path (ai/gemini-cache).
  (gemini-cache/end-session (get-in s [:scope :session-id]))
  (worker/close-kernel (s :kernel)))

(defn open-session
  ```Open a session: its kernel and conversation. Options: :scope, :model
  (catalog id), :policy, :depth, :role, :script (faux turns), :cell-timeout,
  :max-steps, :step-budget (a cell's steps), :orphan-journal, :persistent-home, :shell (the `bash` shell, settings/shell-choice), :on-fact (fn [name props], the
  kernel's adoption facts), :on-notice (fn [name payload], its tools' notices: worker/open-kernel), :auth-file, :on-event (fn [event]), :tool-modules, :host-handler, :skills
  and :notes (names and texts the prompt's tail lists), :auto-compact,
  :compact-threshold (share of the context window; compaction/threshold
  floors and caps it), :compact-keep-tokens, :compact-reserve-tokens,
  :compact-native (`compaction.native`: false keeps the provider's own
  compaction off), :compact-strategy (`compaction.strategy`: "stub" stands
  the removed rows in for a summary, engine/compaction-stub),
  :compact-background-percent (the background summary's start, off when nil)
  and :on-compact (fn [cut summary carried native], called before the conversation
  is replaced; carried is engine/compaction-carry's state, native the
  provider's own compaction or nil);
  :cost-limits {:per-session :per-day}, :read-cost-limits (fn [] limits),
  :day-ledger and :parent-meter for the spending caps (see engine/cost);
  :max-depth bounds how deep its sub-agents nest (engine/family);
  :on-family (fn [kind data]) hears the sub-agent family's changes
  (engine/family), and :family-ops replaces how its children are opened,
  run and ended (engine/family's `ops`);
  :todo-eager and :todo-reminders-max (engine/todos); :goal-backoff-base
  (seconds, engine/goals); :context-thinning is the `contextThinning`
  block (engine/context-thinning, off unless enabled);
  :images-max-in-context caps a request's images (engine/image-budget);
  :preview-noise is the project's noise learner thinned previews fold
  (src/preview_noise.janet, none without it);
  :transport is the `transport` setting (ai/responses-websocket);
  :gemini-explicit-cache false (`geminiExplicitCache`) keeps the session's
  Gemini requests off explicit context caching;
  :cache-warming and :cache-retention are the `cacheWarming` and
  `cacheRetention` settings (engine/cache-warming; nil warms nothing);
  :auxiliary-model and :model-allowlist pick the model one-off passes run on
  (engine/auxiliary-model); :agent-dir keeps `better`'s learning and
  :on-checks-failed (fn [notice]) takes a failed acceptance round
  (engine/better);
  :context-edits false
  turns context-edit off; :harness-state (fn [] entries) is the continual
  harness's state the digest renders (engine/digest), none without it;
  :mcp-prompt is the MCP servers' part of the prompt's tail;
  :child-extra (fn [] {:kernel-extra :mcp-prompt :before-cell}) is what each
  child's kernel starts with, its prompt names (the MCP namespaces defined so
  far) and each of its cells is sent with; :before-cell (fn [] data) is what
  each cell of the session's kernel is sent with (worker/open-kernel);
  :project-card, :host and :todo-eager are prompt lines (src/prompt.janet);
  :autonomous is the autonomous run's configuration (off without it; see
  src/autonomous.janet) and :gate-runner its gate runner (the shell's in the
  session's directory without it); :harness-store is the agent store whose
  continual harness a `refine` pass edits (none without it), :harness-local
  the key prefix of the session's own entries there (continual/local-prefix;
  none for a session kept nowhere, whose passes are global only), and
  :harness-note (fn [event keys]) hears the entries a pass creates and
  deletes (the reuse ledger's); :auto-refine is the settings' `autoRefine`
  block, whose review runs only when it is enabled (engine/auto_refine);
  :spares is a pool of spare kernels (src/kernel/spares.janet) the
  session's kernel is taken from when one fits;
  :reload (fn [s] report) answers `(session-info "reload")` (src/skill_reload.janet);
  :refinements-enabled (fn [] bool) reads the `harnessRefinements` switch
  live (engine/refine_flight; on without it).```

  [opts]
  (def scope (or (opts :scope) (error "agent: a session needs a scope")))
  (def model-id (or (opts :model) "faux"))
  (def meter (cost/make-meter :parent (opts :parent-meter) :limits (opts :cost-limits)
                              :read-limits (opts :read-cost-limits) :day-ledger (opts :day-ledger)))
  (def fam @{:children @{} :inbox @[] :meter meter :auth-file (opts :auth-file) :shell (opts :shell)
             :owner (scope :session-id) :on-family (opts :on-family) :child-extra (opts :child-extra)
             :max-depth (get opts :max-depth family/max-depth)})
  (def spill-dir (spill-dir-of opts scope))
  # A runtime opens, runs and ends its sessions' children itself (:family-ops).
  (def ops (or (opts :family-ops) {:open open-session :run turn/run-turn :close close-session}))
  (put fam :ops ops)
  (def s @{:scope scope :model-id model-id :auth-file (opts :auth-file) :messages @[] :family fam
           :depth (get opts :depth 0) :on-fact (opts :on-fact) :preview-noise (opts :preview-noise)
           :script (opts :script) :usage @{:input 0 :output 0} :service-tier (opts :service-tier)
           :transport (responses-websocket/transport-setting (opts :transport))
           :gemini-explicit-cache (opts :gemini-explicit-cache)
           :cell-timeout (get opts :cell-timeout 300) :max-steps (get opts :max-steps 50)
           :on-event (get opts :on-event (fn [_] nil))
           :auto-compact (get opts :auto-compact true) :compact-threshold (get opts :compact-threshold 0.8)
           :compact-keep-tokens (get opts :compact-keep-tokens 20000)
           :on-compact (get opts :on-compact (fn [_ _ _ _] nil))
           :compact-reserve-tokens (opts :compact-reserve-tokens) :compact-native (opts :compact-native)
           :compact-strategy (opts :compact-strategy)
           :compact-background-percent (opts :compact-background-percent)
           :spill-dir spill-dir :transcript-cap (get opts :transcript-cap spill/transcript-cap)
           :max-retries (get opts :max-retries 3) :retry-base (get opts :retry-base 1)
           :retry-abort @{:aborted false} :meter meter
           :todos @[] :todo-reminder (todos/make-reminder :watched (zero? (get opts :depth 0))
                                                          :eager (opts :todo-eager)
                                                          :turn-end-max (opts :todo-reminders-max))
           :context-edits (context-edits/make-edits (opts :context-edits))
           # The request view's thinning of aged results (a `contextThinning` block).
           :thinning (context-thinning/resolve (opts :context-thinning))
           # `images.maxInContext`: the most images one request carries (engine/image-budget).
           :images-max-in-context (opts :images-max-in-context)
           # Custom transcript entries owed to the saved session (context edits).
           :custom-entries @[]
           :goal (goals/make-goal) :goal-backoff-base (opts :goal-backoff-base)
           :harness-state (opts :harness-state)
           :autonomous (autonomous/make-state (opts :autonomous))
           :gate-runner (or (opts :gate-runner) (autonomous/shell-runner scope))
           :harness-store (opts :harness-store) :harness-local (opts :harness-local)
           :harness-note (opts :harness-note)
           # The automatic review's gates (an `autoRefine` block) and its counts (engine/auto_refine).
           :auto-refine (auto-refine/gates (opts :auto-refine)) :auto-refine-state (auto-refine/make-state)
           :refinements-enabled (opts :refinements-enabled)
           # The model one-off passes run on (engine/auxiliary-model).
           :auxiliary-model (opts :auxiliary-model) :model-allowlist (opts :model-allowlist)
           # `better`'s armed acceptance checks, rows owed to the next turn,
           # and where a failed round goes (engine/better).
           :better-checks nil :owed-rows @[] :on-checks-failed (opts :on-checks-failed)
           :agent-dir (opts :agent-dir)})
  # The prompt-cache seam (`cacheWarming`, `cacheRetention`): a refresh
  # repeats a settled round; it is warmed while a child or a background job
  # of the session still runs.
  (put s :cache-warmer
       (cache-warming/make-warmer
         :mode (opts :cache-warming) :retention (opts :cache-retention)
         :role (if (pos? (get opts :depth 0)) :subagent :root)
         :pending-work (fn []
                         (truthy? (or (find |(= ($ :status) :running) (values (fam :children)))
                                      (find |(= ($ :status) :running) (worker/kernel-jobs (s :kernel))))))
         :send (fn [target request] (providers/stream-turn target request))
         :on-event |((s :on-event) $)))
  (defn judge-with [objective]
    (def target (turn/session-target s))
    (def v (goals/judge target (s :system) (s :messages) objective :script (s :script)))
    (when-let [u (v :usage)]
      (cost/record meter (models/cost (target :model) u)))
    v)
  (def outer (fn [call payload]
               (case call
                 "output.read"
                 (spill/read-handle spill-dir (payload :handle) :start (payload :start)
                                    :limit (payload :limit) :grep (payload :grep))
                 "output.keep" (string spill/handle-prefix (spill/spill spill-dir (payload :text)))
                 "agent.notify"
                 (do ((s :on-event) {:type :notify :text (payload :text) :ping true}) true)
                 "context.edit" (context-edits/serve s payload)
                 "goal" (goals/serve s payload judge-with)
                 "session.reload" (if-let [reload (opts :reload)]
                                    (reload s)
                                    (error "session-info: this session reads no resources to reload"))
                 "refine.status" {:pending (truthy? (s :pending-refine)) :in-flight (refine-flight/in-flight s)}
                 "web.crawl" (web-identity/serve (opts :agent-dir) scope payload)
                 "better.run" (better/run s (turn/session-target s) payload)
                 "better.checks" (better/checks-status s)
                 "refine.run" (if (s :harness-store)
                                (do (put s :pending-refine payload) {:scheduled true})
                                {:scheduled false :reason "this session keeps no harness store"})
                 (if (opts :host-handler)
                   ((opts :host-handler) call payload)
                   (errorf "unknown host call %s" call)))))
  (def tool-modules (or (opts :tool-modules) default-tool-modules))
  (def k (worker/open-kernel {:scope scope :policy (opts :policy) :depth (opts :depth)
                              # A spare built ahead of time, when the runtime keeps them.
                              :spare (when-let [pool (opts :spares)] (spares/take pool tool-modules))
                              :step-budget (opts :step-budget) :output-store true :on-fact (opts :on-fact)
                              # The list reaches the user as a cell sets it (engine/turn checks the cell's copy too).
                              :on-todo (fn [items]
                                         (unless (deep= items (s :todos))
                                           (put s :todos items)
                                           ((s :on-event) {:type :todo-update :items items})))
                              :on-notice (opts :on-notice)
                              :orphan-journal (opts :orphan-journal) :persistent-home (opts :persistent-home)
                              :edit-check-dir (opts :edit-check-dir)
                              :shell (opts :shell) :model model-id :before-cell (opts :before-cell)
                              :host-handler (fn [call payload]
                                              (def r (family/family-call ops fam scope outer call payload))
                                              (if (= r :unhandled) (outer call payload) r))
                              :extra (opts :kernel-extra)
                              :tool-modules tool-modules}))
  (def help (worker/kernel-reference k))
  (def info {:api-help help :cwd (scope :cwd) :session-id (scope :session-id)
             :role (get opts :role :root) :skills (get opts :skills [])
             :notes (get opts :notes []) :depth (opts :depth)
             :disk-skills (get opts :disk-skills []) :skill-standings (opts :skill-standings)
             :context-files (get opts :context-files [])
             :custom-prompt (opts :custom-prompt) :model-extras (opts :model-extras)
             :append-prompt (opts :append-prompt) :mcp (opts :mcp-prompt)
             :project-card (opts :project-card) :host (opts :host) :todo-eager (opts :todo-eager)})
  (def sys (prompt/build info))
  (merge-into s {:kernel k :system (sys :text) :layers (sys :layers) :prompt-info info
                 :system-prefix-len (sys :cached-prefix-len)}))

(defn rebuild-prompt
  ```Build session `s`'s system prompt again with `changes` to what it was
  built from (e.g. {:mcp text} when a client's MCP servers changed); the
  next request carries it.```
  [s changes]
  (def sys (prompt/build (merge (s :prompt-info) changes)))
  (merge-into s {:system (sys :text) :layers (sys :layers) :prompt-info (merge (s :prompt-info) changes)
                 :system-prefix-len (sys :cached-prefix-len)}))
