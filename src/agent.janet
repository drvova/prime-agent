# The recursive language-model loop.
#
# A session pairs a kernel with a conversation. A turn binds the user's
# message to `prompt` in the kernel, then alternates model turns and `eval`
# cells until the model answers without code, calls `end-turn`, or the step
# limit is reached. `rlm-spawn` runs the same loop for a child session on its
# own kernel thread, with a narrower reach, and returns its final answer.

(use ./dsl)
(import ./types :as types)
(import ./prompt :as prompt)
(import ./ai/models :as models)
(import ./auth :as auth)
(import ./ai/providers :as providers)
(import ./std/json :as json)
(import ./kernel/worker :as worker)
(import ./compaction :as compaction)
(import ./worktree :as worktree)
(import ./spill :as spill)

(def max-depth "How deep sub-agents may nest." 3)
(def inline-prompt-bytes "Prompts up to this size are also sent inline." 8000)

(def- here
  (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def- src-dir (string/slice here 0 (- (length here) (length "/agent.janet"))))

(def default-tool-modules
  "Modules whose def-tools every session binds."
  [(string src-dir "/tools") (string src-dir "/agent") (string src-dir "/continual") (string src-dir "/web") (string src-dir "/mcp")
   (string src-dir "/checkpoints") (string src-dir "/worktree") (string src-dir "/history")
   (string src-dir "/kernel/persistent_shells")])

(defn- result-text [r]
  (def out (get r :output ""))
  (def body
    (case (r :status)
      :ok (r :value)
      :error (string "error: " (r :error))
      :stopped (string "stopped: " (r :error))
      :parked (string "still running as job " (r :job) "; use (job-wait \"" (r :job) "\")")
      (string/format "%q" r)))
  (if (empty? out) body (string out (if (string/has-suffix? "\n" out) "" "\n") body)))

# Serves a session's family host calls; defined with the sub-agent tools below.
(var- family-call nil)

(defn- spill-dir-of [opts scope]
  (or (opts :spill-dir)
      (string (string/trimr (get-in scope [:env "TMPDIR"] "/tmp") "/") "/prime-agent-spill/" (scope :session-id))))

(defn open-session
  ```Open a session: its kernel and conversation. Options: :scope, :model
  (catalog id), :policy, :depth, :role, :script (faux turns), :cell-timeout,
  :max-steps, :step-budget (a cell's steps), :orphan-journal, :persistent-home, :on-fact (fn [name props], the
  kernel's adoption facts), :on-event (fn [event]), :tool-modules, :host-handler, :skills
  and :notes (names and texts the prompt's tail lists), :auto-compact,
  :compact-threshold (share of the context window), :compact-keep-tokens and
  :on-compact (fn [cut summary], called before the conversation is replaced).```
  [opts]
  (def scope (or (opts :scope) (error "agent: a session needs a scope")))
  (def model-id (or (opts :model) "faux"))
  (def fam @{:children @{} :inbox @[] :auth-file (opts :auth-file)})
  (def spill-dir (spill-dir-of opts scope))
  (def outer (fn [call payload]
               (cond
                 (= call "output.read")
                 (spill/read-handle spill-dir (payload :handle) :start (payload :start)
                                    :limit (payload :limit) :grep (payload :grep))
                 (= call "output.keep") (string spill/handle-prefix (spill/spill spill-dir (payload :text)))
                 (= call "agent.notify")
                 (do ((get opts :on-event (fn [_] nil)) {:type :notify :text (payload :text)}) true)
                 (opts :host-handler) ((opts :host-handler) call payload)
                 (errorf "unknown host call %s" call))))
  (def k (worker/open-kernel {:scope scope :policy (opts :policy) :depth (opts :depth)
                              :step-budget (opts :step-budget) :output-store true :on-fact (opts :on-fact)
                              :orphan-journal (opts :orphan-journal) :persistent-home (opts :persistent-home)
                              :model model-id
                              :host-handler (fn [call payload]
                                              (def r (family-call fam scope outer call payload))
                                              (if (= r :unhandled) (outer call payload) r))
                              :extra (opts :kernel-extra)
                              :tool-modules (or (opts :tool-modules) default-tool-modules)}))
  (def help ((worker/kernel-eval k "(api-help)") :value))
  (def sys (prompt/build {:api-help (parse help) :cwd (scope :cwd) :session-id (scope :session-id)
                          :role (get opts :role :root) :skills (get opts :skills [])
                          :notes (get opts :notes [])}))
  @{:kernel k :scope scope :model-id model-id :messages @[] :system (sys :text) :family fam
    :auth-file (opts :auth-file)
    :layers (sys :layers) :script (opts :script) :usage @{:input 0 :output 0}
    :cell-timeout (get opts :cell-timeout 300) :max-steps (get opts :max-steps 50)
    :on-event (get opts :on-event (fn [_] nil))
    :auto-compact (get opts :auto-compact true) :compact-threshold (get opts :compact-threshold 0.8)
    :compact-keep-tokens (get opts :compact-keep-tokens 20000)
    :on-compact (get opts :on-compact (fn [_ _] nil))
    :spill-dir (spill-dir-of opts scope) :transcript-cap (get opts :transcript-cap spill/transcript-cap)
    :max-retries (get opts :max-retries 3) :retry-base (get opts :retry-base 1)
    :retry-abort @{:aborted false}})

(defn- session-target
  "How the session reaches its model: with its agent dir's stored credentials when it has them."
  [s]
  (if-let [path (s :auth-file)]
    (auth/target (s :scope) path (s :model-id))
    (models/target (s :scope) (s :model-id))))

(defn retryable?
  "Whether a model request's error is worth another try: rate limits, server errors, a broken connection."
  [err]
  (def e (string err))
  (truthy? (or (peg/match ~(* (thru "returned ") (+ "429" "408" (* "5" (range "09") (range "09")))) e)
               (some |(string/find $ e) ["overloaded" "connection" "reset by peer" "deadline expired"
                                         "unexpected end" "timed out"]))))

(defn- request-with-retries [s target request]
  (var attempt 0)
  (var result nil)
  (put (s :retry-abort) :aborted false)
  (while (nil? result)
    (def [ok r] (protect (providers/stream-turn target request (s :on-event))))
    (cond
      ok (set result r)
      (or (>= attempt (s :max-retries)) (not (retryable? r))) (error r)
      (do
        (def delay (* (s :retry-base) (math/pow 2 attempt)))
        (++ attempt)
        ((s :on-event) {:type :retry :attempt attempt :delay delay :error (string r)})
        # The wait ends early, and the turn with it, when the retry is aborted.
        (def deadline (+ (os/clock :monotonic) delay))
        (while (< (os/clock :monotonic) deadline)
          (when (get-in s [:retry-abort :aborted]) (errorf "retry aborted after: %s" r))
          (ev/sleep (min 0.05 delay))))))
  result)

(defn abort-retry "End a running turn's retry wait." [s] (put (s :retry-abort) :aborted true))

(defn compact
  ```Replace the older part of the conversation with a summary. Returns
  {:replaced n :kept n :summary text}, or nil when there is nothing to cut.```
  [s &named instructions]
  (def msgs (s :messages))
  (def cut (compaction/cut-point msgs (s :compact-keep-tokens)))
  (when (pos? cut)
    ((s :on-event) {:type :compaction :phase :start})
    (def r (compaction/summarize (session-target s) (slice msgs 0 cut)
                                 :instructions instructions :script (s :script)))
    (update (s :usage) :input + (get-in r [:usage :input] 0))
    (update (s :usage) :output + (get-in r [:usage :output] 0))
    ((s :on-compact) cut (r :text))
    (put s :messages (compaction/compacted msgs cut (r :text)))
    ((s :on-event) {:type :compaction :phase :end :replaced cut})
    {:replaced cut :kept (- (length msgs) cut) :summary (r :text)}))

(defn- over-threshold? [s]
  (def window (get-in (models/find-model (s :model-id)) [:context]))
  (> (compaction/estimate-tokens (s :messages) (s :system)) (* (s :compact-threshold) window)))

(defn close-session "End a session's kernel, and its children's." [s]
  (each c (values (get-in s [:family :children] {}))
    (when-let [f (c :fiber)] (when (= (c :status) :running) (put c :status :cancelled) (ev/cancel f "closed"))))
  (worker/close-kernel (s :kernel)))

(defn run-turn
  ```Run one user turn to completion. Returns {:text final-text :steps n
  :stop reason}; the conversation keeps every message.```
  [s user-text]
  (def k (s :kernel))
  (def bind (worker/kernel-eval k (string "(def prompt " (string/format "%j" user-text) ") nil")))
  (unless (= (bind :status) :ok) (errorf "agent: could not bind the prompt: %s" (bind :error)))
  (array/push (s :messages)
              {:role :user
               :text (if (<= (length user-text) inline-prompt-bytes)
                       user-text
                       (string "(Your " (length user-text) "-byte message is bound to `prompt`.)\n"
                               (string/slice user-text 0 2000) "..."))})
  (def target (session-target s))
  (var final nil)
  (var stop nil)
  (var steps 0)
  (while (and (not stop) (< steps (s :max-steps)))
    (++ steps)
    (when (and (s :auto-compact) (over-threshold? s)) (compact s))
    (def turn (request-with-retries s target {:system (s :system) :messages (s :messages)
                                              :script (s :script)}))
    (update (s :usage) :input + (get-in turn [:usage :input] 0))
    (update (s :usage) :output + (get-in turn [:usage :output] 0))
    (def msg (turn :message))
    (array/push (s :messages) msg)
    (if (empty? (msg :calls))
      (do (set final (msg :text)) (set stop :answered))
      (each call (msg :calls)
        (def r (worker/kernel-eval k (call :code) :timeout (s :cell-timeout)))
        # A dead kernel ends the turn: there is nothing left to run cells on.
        (when-let [why (k :crashed)] (errorf "kernel crashed: %s" why))
        ((s :on-event) {:type :result :id (call :id) :result r})
        (array/push (s :messages) {:role :tool :id (call :id)
                                   :text (spill/cut (s :spill-dir) (result-text r) (s :transcript-cap))})
        (when-let [req (r :compact)]
          (def c (compact s :instructions (when (string? req) req)))
          (array/push (s :messages) {:role :user :text (if c (string "(Compacted: " (c :replaced) " earlier messages summarized.)") "(Nothing to compact yet.)")}))
        (when-let [m (r :end-turn)]
          (set final (if (empty? m) (msg :text) m))
          (set stop :end-turn)))))
  {:text (or final "") :steps steps :stop (or stop :step-limit)})

# ------------------------------------------------------------------
# Sub-agents

(defn- child-script [scope]
  (when-let [s (types/scope-getenv scope "PRIME_AGENT_FAUX_CHILD_SCRIPT")]
    (array ;(json/decode s))))

# A family lives on the host side, in each session's (s :family):
# {:children {id {:id :name :status :result :to-child @[...]}} :inbox @[...]}.
# Kernels are opened from the host thread only (see worker/thread-main), so a
# cell's rlm-spawn asks its host, which opens the child session there; the
# child's own calls toward its parent ("agent.send-parent",
# "agent.receive-parent") are answered from the parent's family.

(defn- roster-row [c]
  {:id (c :id) :name (c :name) :status (c :status) :result (c :result) :error (c :error)
   :worktree (c :worktree)})

(defn- child-of [fam id who]
  (or (get-in fam [:children id]) (errorf "%s: no child %s" who id)))

(defn- run-child [child s task]
  (defer (close-session s)
    (try
      (let [r (run-turn s task)]
        (put child :result (r :text))
        (put child :status :done)
        (r :text))
      ([err]
        (unless (= (child :status) :cancelled) (put child :status :failed))
        (put child :error (string err))
        (error err)))))

(defn- spawn-child [fam parent outer p]
  (def depth (p :depth))
  (when (> depth max-depth) (errorf "rlm-spawn: sub-agents may nest at most %d deep" max-depth))
  (def id (types/new-id "agent"))
  (def reach (p :reach))
  # A worktree worker works in a checkout of its own.
  (def wt (when (= reach :worktree) (worktree/create parent)))
  (def scope (if wt
               (types/scope-with parent :session-id id :cwd (wt :path))
               (types/scope-with parent :session-id id)))
  (def child @{:id id :name (or (p :name) id) :status :running :to-child @[]
               :worktree (when wt (wt :id))})
  (put (fam :children) id child)
  (def handler
    (fn [call payload]
      (case call
        "agent.send-parent" (do (array/push (fam :inbox) {:from id :text (payload :text) :progress (payload :progress)})
                              true)
        "agent.receive-parent" (let [out (array/slice (child :to-child))] (array/clear (child :to-child)) out)
        (outer call payload))))
  (def s (open-session {:scope scope :model (p :model) :depth depth :role :child
                        :policy (merge (p :policy) {:reach reach} (if wt {:root (wt :path)} {}))
                        :tool-modules (p :tool-modules) :host-handler handler
                        :max-steps (p :max-turns) :auth-file (fam :auth-file)
                        :script (when (= (p :model) "faux") (child-script parent))}))
  (put child :session s)
  (if (p :background)
    (do (put child :fiber (ev/go (fn [] (try (run-child child s (p :task)) ([_] nil))) nil (ev/chan 1)))
      id)
    (run-child child s (p :task))))

(set family-call
  (fn family-call [fam scope outer call p]
  (case call
    "agent.spawn" (spawn-child fam scope outer p)
    "agent.list" (map roster-row (sort-by |($ :id) (values (fam :children))))
    "agent.wait" (let [c (child-of fam (p :id) "agent-wait")
                       deadline (+ (os/clock :monotonic) (or (p :timeout) 3600))]
                   (while (and (= (c :status) :running) (< (os/clock :monotonic) deadline)) (ev/sleep 0.02))
                   (roster-row c))
    "agent.cancel" (let [c (child-of fam (p :id) "agent-cancel")]
                     (when (= (c :status) :running)
                       (put c :status :cancelled)
                       (worker/kernel-cancel-all ((c :session) :kernel))
                       (when-let [f (c :fiber)] (ev/cancel f "cancelled")))
                     (roster-row c))
    "agent.send-child" (do (array/push ((child-of fam (p :id) "agent-send") :to-child)
                                       {:from "parent" :text (p :text)})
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
    :unhandled)))

(def-tool rlm-spawn
  ```Run a sub-agent on `task` and return its final answer. :agent takes a
  def-agent value (its prompt, model, reach and turn limit apply); :reach is
  :full, :read-only, :web or :worktree; :model a catalog id. With
  :background true it returns the child's id at once: follow it with
  agent-list, agent-wait, agent-cancel, agent-send and agent-receive.```
  {:effect :spawn}
  [task :string &named agent [:maybe :any] model [:maybe :string] reach [:maybe :keyword]
   max-turns [:maybe :integer] background [:maybe :boolean] name [:maybe :string]]
  (when (and agent (not= (get agent :kind) :agent)) (error "rlm-spawn: :agent must be a def-agent value"))
  (def config (if agent (agent :config) {}))
  ((ctx :host-call) "agent.spawn"
    {:task (if agent ((agent :prompt) task) task)
     :depth (inc (get ctx :depth 0))
     :model (or model (config :model) (ctx :model) "faux")
     :reach (or reach (config :reach) :full)
     :max-turns (or max-turns (config :max-turns) 30)
     :name (or name (get agent :name))
     :background background
     :policy (ctx :policy-spec) :tool-modules (ctx :tool-modules)}))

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
  "Stop a background child (its cells and its own children too)."
  {:effect :state}
  [id :string]
  ((ctx :host-call) "agent.cancel" {:id id}))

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
