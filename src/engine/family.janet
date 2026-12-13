# Sub-agent families: rlm-spawn and the agent-* tools, and the host side
# that serves them.
#
# A family lives on the host side, in each session's (s :family):
# {:children {id {:id :name :status :result :to-child @[...]}} :inbox @[...]}.
# Kernels are opened from the host thread only (see worker/thread-main), so a
# cell's rlm-spawn asks its host, which opens the child session there; the
# child's own calls toward its parent ("agent.send-parent",
# "agent.receive-parent") are answered from the parent's family.
#
# Opening, running and closing a child are the session engine's own
# functions, which live above this module: a session passes them in as `ops`
# ({:open :run :close}, and optionally :cancel (fn [child]) and :delete (fn
# [child])). A runtime passes its own (src/runtime/runtime.janet): there each
# child is a runtime session of its own, with its lane and transcript.

(use ../dsl)
(import ../types :as types)
(import ../std/json :as json)
(import ../kernel/worker :as worker)
(import ../worktree :as worktree)
(import ../resources :as resources)
(import ../kernel/hypotheses :as hypotheses)

(def max-depth
  ``How deep sub-agents may nest when nothing sets the bound: a session's
  own bound is its family's :max-depth (a chat override, its parent's, the
  `rlmMaxDepth` setting or RLM_MAX_DEPTH, src/session.janet), and a child
  inherits its parent's.``
  3)

(defn- child-script [scope]
  (when-let [s (types/scope-getenv scope "PRIME_AGENT_FAUX_CHILD_SCRIPT")]
    (array ;(json/decode s))))

(defn- roster-row [c]
  {:id (c :id) :name (c :name) :status (c :status) :result (c :result) :error (c :error)
   :worktree (c :worktree)})

(defn- changed
  ```Tell the family's listener (:on-family, the runtime's subagent ledger)
  what changed: :spawned, :settled and :deleted with the child's row,
  :traffic with a message between parent and child.```
  [fam kind data]
  (when-let [f (fam :on-family)] (f kind (merge data {:parent (fam :owner)}))))

(defn- child-of [fam id who]
  (or (get-in fam [:children id]) (errorf "%s: no child %s" who id)))

(defn- run-child [ops child s task]
  # A background child's settle tells the listener so (:background): no
  # cell of the parent is waiting on its answer.
  (defn settled [] (changed (child :family) :settled (merge (roster-row child) {:background (truthy? (child :fiber))})))
  (defer ((ops :close) s)
    (try
      (let [r ((ops :run) s task)]
        (put child :result (r :text))
        (put child :status :done)
        (settled)
        (r :text))
      ([err]
        (unless (= (child :status) :cancelled) (put child :status :failed))
        (put child :error (string err))
        (settled)
        (error err)))))

(defn child-calls
  ```Serve the host calls child `id`'s kernel makes toward its parent's
  family `fam` (a report or message to the parent, reading what the parent
  sent, and a question, which a sub-agent never asks the user); anything
  else answers :unhandled.```
  [fam id call payload]
  (case call
    "agent.send-parent" (do (array/push (fam :inbox) {:from id :text (payload :text) :progress (payload :progress)})
                          (changed fam :traffic {:from id :to (fam :owner) :text (payload :text)
                                                 :progress (truthy? (payload :progress))})
                          true)
    "agent.receive-parent" (let [child (child-of fam id "agent-receive")
                                 out (array/slice (child :to-child))]
                             (array/clear (child :to-child))
                             out)
    "user.ask" {:status "no_user"}
    :unhandled))

(defn- spawn-child [ops fam parent outer p]
  (def depth (p :depth))
  (def bound (get fam :max-depth max-depth))
  (when (> depth bound) (errorf "rlm-spawn: sub-agents may nest at most %d deep" bound))
  # A name is admitted once among a parent's children.
  (when-let [name (p :name)]
    (when (find |(= name ($ :name)) (values (fam :children)))
      (errorf "Agent name %j is unavailable: an agent of that name already exists at depth %d under this parent"
              name depth)))
  (def id (types/new-id "agent"))
  (def reach (p :reach))
  # A worktree worker works in a checkout of its own; :cwd starts a child in
  # a directory (relative to its parent's), with that directory's context.
  (def wt (when (= reach :worktree) (worktree/create parent)))
  (def cwd (when-let [c (p :cwd)] ((types/scope-with parent :cwd c) :cwd)))
  (when (and cwd (not= :directory (os/stat cwd :mode)))
    (errorf "rlm.spawn cwd %s is not a directory" cwd))
  (def scope (types/scope-with parent :session-id id :cwd (cond wt (wt :path) cwd cwd (parent :cwd))))
  (def child @{:id id :name (or (p :name) id) :status :running :to-child @[]
               :worktree (when wt (wt :id)) :family fam})
  (put (fam :children) id child)
  (def handler
    (fn [call payload]
      (def r (child-calls fam id call payload))
      (if (= r :unhandled) (outer call payload) r)))
  # The MCP namespaces defined so far, from the child kernel's start.
  (def extra (if-let [f (fam :child-extra)] (f) {}))
  (def s ((ops :open) {:scope scope :model (p :model) :depth depth :role :child :name (child :name)
                       :max-depth bound
                       :kernel-extra (extra :kernel-extra) :mcp-prompt (extra :mcp-prompt)
                       :before-cell (extra :before-cell)
                       :context-files (when cwd (resources/context-files cwd nil))
                       :child-extra (fam :child-extra)
                       :policy (merge (p :policy) {:reach reach} (if wt {:root (wt :path)} {})
                                      (if (p :domains) {:domains (p :domains)} {}))
                       :tool-modules (p :tool-modules) :host-handler handler
                       :max-steps (p :max-turns) :parent-meter (fam :meter) :auth-file (fam :auth-file)
                       :shell (fam :shell) :on-family (fam :on-family)
                       :script (when (= (p :model) "faux") (child-script parent))}))
  (put child :session s)
  (changed fam :spawned (merge (roster-row child) {:task (p :task) :depth depth :model (p :model) :spawn-code (p :spawn-code)}))
  (if (p :background)
    (do (put child :fiber (ev/go (fn [] (try (run-child ops child s (p :task)) ([_] nil))) nil (ev/chan 1)))
      id)
    (run-child ops child s (p :task))))

(defn unsettled?
  "Whether any child of family `fam` is still running (descendant work a continuation waits for)."
  [fam]
  (truthy? (find |(= ($ :status) :running) (values (get fam :children {})))))

(defn close-children
  "Cancel a family's running children (their sessions close as their fibers end)."
  [fam]
  (each c (values (get fam :children {}))
    (when-let [f (c :fiber)] (when (= (c :status) :running) (put c :status :cancelled) (ev/cancel f "closed")))))

(defn seed-children
  ```Put children an earlier life of this session recorded (rows {:id :name
  :status :result :error :worktree}) into its family as settled children, so
  agent-list and agent-wait answer them.```
  [fam rows]
  (each r rows
    (unless (get-in fam [:children (r :id)])
      (put (fam :children) (r :id) (merge @{:to-child @[] :family fam} r {:status (keyword (r :status))})))))

(defn family-call
  ```Serve a family host call for the session whose family is `fam`, or
  answer :unhandled. `ops` holds the engine's {:open :run :close} (the
  family's own, :ops, when nil).```
  [ops fam scope outer call p]
  (def ops (or ops (fam :ops) {}))
  (case call
    "agent.spawn" (spawn-child ops fam scope outer p)
    "agent.list" (map roster-row (sort-by |($ :id) (values (fam :children))))
    "agent.wait" (let [c (child-of fam (p :id) "agent-wait")
                       deadline (+ (os/clock :monotonic) (or (p :timeout) 3600))]
                   (while (and (= (c :status) :running) (< (os/clock :monotonic) deadline)) (ev/sleep 0.02))
                   (roster-row c))
    "agent.cancel" (let [c (child-of fam (p :id) "agent-cancel")]
                     (when (= (c :status) :running)
                       (put c :status :cancelled)
                       (if-let [f (ops :cancel)] (f c) (worker/kernel-cancel-all ((c :session) :kernel)))
                       (when-let [f (c :fiber)] (ev/cancel f "cancelled")))
                     (roster-row c))
    # A settled child is deleted: it leaves the family (its name is free
    # again) and its ledger row and display file say so; one still running
    # is refused, and a handle deleted before answers deleted again
    # (pa-core's SubagentDeleteOutcome).
    "agent.delete" (let [c (get-in fam [:children (p :id)])]
                     (cond
                       (get-in fam [:deleted (p :id)]) {:deleted true}
                       (nil? c) {:deleted false}
                       (= (c :status) :running) {:deleted false :reason "running"}
                       (do (put (fam :children) (p :id) nil)
                         (put fam :deleted (put (or (fam :deleted) @{}) (p :id) true))
                         (when-let [f (ops :delete)] (f c))
                         (changed fam :deleted (roster-row c))
                         {:deleted true})))
    "agent.send-child" (do (array/push ((child-of fam (p :id) "agent-send") :to-child)
                                       {:from "parent" :text (p :text)})
                         (changed fam :traffic {:from (fam :owner) :to (p :id) :text (p :text)})
                         true)
    "agent.receive" (let [deadline (+ (os/clock :monotonic) (or (p :timeout) 0))
                          out @[]]
                      (forever
                        (array/concat out (fam :inbox))
                        (array/clear (fam :inbox))
                        (when (p :child) (array/concat out (outer "agent.receive-parent" {})))
                        (when (or (not (empty? out)) (>= (os/clock :monotonic) deadline)) (break))
                        (ev/sleep 0.02))
                      out)
    :unhandled))

(def-tool rlm-spawn
  ```Run a sub-agent on `task` and return its final answer. :agent takes a
  def-agent value (its prompt, model, reach and turn limit apply); :reach is
  :full, :read-only, :web or :worktree; :cwd the directory the child starts
  in (relative to this session's; not a :worktree worker's), whose project
  context it loads; :name a name no other child of this session holds; :domains (a :web worker's only)
  the hosts, with their subdomains, its web reads may reach (any when
  none); :model a catalog id. With :background true it returns the child's
  id at once: follow it with agent-list, agent-wait, agent-cancel,
  agent-send and agent-receive.

  :approaches (2 to 6 distinct strings) instead tries each approach to
  `task` at once, one child per approach in a worktree of its own, and
  returns, once the children settle and :check has run in each checkout,
  the ranked table {:task :rows :winner :text}: passing approaches first,
  then those whose child finished, then the smaller diff. :check is
  required with it: a shell command run from each checkout's root (exit 0
  passes), or a function taking the checkout path (an integer is an exit
  code, anything else passes unless false or nil). Each row is {:rank
  :approach :name :passed :child-status :check-exit :check-tail
  :answer-preview :diff :worktree}; :diff is {:name :files :lines :text
  :label} with the whole patch in :text. Every worktree but the winner's is
  removed (:worktree false on those rows); :winner is the first row when it
  passed, else false. Bring it home with (worktree-merge ((winner :worktree)
  :id)). Children still running after :timeout-ms (default 1800000) are
  aborted and their approaches fail; :better true checks each child's brief
  first (see better). The fan-out names each child and starts it in its
  checkout on this session's model, so :name, :model, :agent, :reach,
  :domains, :cwd and :background are refused with :approaches, and :check,
  :timeout-ms and :better without it.

  :root true (a root session's, in a daemon) instead creates a session of
  its own beside this one, in this session's directory, which runs `task`
  as its first prompt: no child of this session (agent-list does not list
  it, and it outlives this session), its transcript naming this one's as
  its parent. It takes :name (the new session's name) and :model only, and
  returns its handle at once: {:session_id :active_session_id :name
  :session_file :model}.```
  {:effect :spawn}
  [task :string &named agent [:maybe :any] model [:maybe :string] reach [:maybe :keyword]
   domains [:maybe [:array :string]] cwd [:maybe :string]
   max-turns [:maybe :integer] background [:maybe :boolean] name [:maybe :string]
   approaches [:maybe [:array :string]] check [:maybe :any] timeout-ms [:maybe :integer] better [:maybe :boolean]
   root [:maybe :boolean]]
  (when root
    (when (or agent reach domains cwd max-turns background approaches)
      (error "rlm-spawn: :root creates a session of its own: it takes :name and :model only"))
    (when (pos? (get ctx :depth 0)) (error "rlm-spawn: only a root session creates a root session"))
    (break ((ctx :host-call) "session.create-root" {:task task :name name :model (or model (ctx :model) "faux")})))
  (when (and (nil? approaches) (or check timeout-ms better))
    (error "rlm-spawn: :check, :timeout-ms and :better go with :approaches"))
  (when approaches
    (when (or name model agent reach domains cwd background)
      (error "rlm-spawn: :approaches names each child and gives it its own worktree, so it takes no :name, :model, :agent, :reach, :domains, :cwd or :background"))
    (def depth (get ctx :depth 0))
    (when (> (inc depth) max-depth)
      (errorf "rlm-spawn: :approaches needs one level of children, but this session is at rlm depth %d of max %d"
              depth max-depth))
    (break (hypotheses/run ctx task approaches check (or timeout-ms 1800000) better
                           (fn [brief child-name path]
                             ((ctx :host-call) "agent.spawn"
                               {:task brief :depth (inc depth) :model (or (ctx :model) "faux") :reach :full
                                :cwd path :max-turns (or max-turns 30) :name child-name :background true
                                :policy (ctx :policy-spec) :tool-modules (ctx :tool-modules)})))))
  (when (and agent (not= (get agent :kind) :agent)) (error "rlm-spawn: :agent must be a def-agent value"))
  (def config (if agent (agent :config) {}))
  (def reach (or reach (config :reach) :full))
  (when (and domains (not= reach :web)) (error "rlm-spawn: :domains is a :web worker's"))
  (when (and cwd (= reach :worktree)) (error "rlm-spawn: a :worktree worker works in its own checkout, not :cwd"))
  ((ctx :host-call) "agent.spawn"
    {:task (if agent ((agent :prompt) task) task)
     :depth (inc (get ctx :depth 0))
     :model (or model (config :model) (ctx :model) "faux")
     :reach reach :domains domains :cwd cwd
     :max-turns (or max-turns (config :max-turns) 30)
     :name (or name (get agent :name))
     :background background
     :policy (ctx :policy-spec) :tool-modules (ctx :tool-modules)
     # The cell that spawns it, for the agents view's program key (bounded).
     :spawn-code (when-let [code (get-in (fiber/getenv (fiber/root)) [:pa-cell :code])] (string/slice code 0 (min 4096 (length code))))}))

(def-tool agent-list
  "This agent's children: [{:id :name :status :result :error :worktree} ...]."
  {:effect :read}
  []
  ((ctx :host-call) "agent.list" {}))

(def-tool agent-wait
  "Wait for a background child to end (at most :timeout seconds); returns its row."
  {:effect :read}
  [id :string &named timeout [:maybe :number]]
  ((ctx :host-call) "agent.wait" {:id id :timeout timeout}))

(def-tool agent-cancel
  ```Stop a background child (its cells and its own children too); returns
  its row. :delete true then deletes it: it leaves this agent's children,
  so its name is free for another (returns {:deleted true}).```
  {:effect :state}
  [id :string &named delete [:boolean false]]
  (def row ((ctx :host-call) "agent.cancel" {:id id}))
  (if delete ((ctx :host-call) "agent.delete" {:id id}) row))

(def-tool agent-send
  ```Send a message: :to "parent" (a child reporting; :progress true marks a
  progress report), :to a child id, or :to "user" (a notice to the person).```
  {:effect :state}
  [text :string &named to [:maybe :string] progress [:maybe :boolean]]
  (case (or to "parent")
    "parent" (if (pos? (get ctx :depth 0))
               ((ctx :host-call) "agent.send-parent" {:text text :progress progress})
               (error "agent-send: a root session has no parent; use :to \"user\""))
    "user" ((ctx :host-call) "agent.notify" {:text text})
    ((ctx :host-call) "agent.send-child" {:id to :text text})))

(def-tool agent-receive
  ```The messages that reached this agent (from its children and its parent),
  waiting up to :timeout seconds (default 0) for the first one.```
  {:effect :read}
  [&named timeout [:maybe :number]]
  ((ctx :host-call) "agent.receive" {:timeout timeout :child (pos? (get ctx :depth 0))}))
