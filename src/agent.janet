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
(import ./ai/providers :as providers)
(import ./std/json :as json)
(import ./kernel/worker :as worker)
(import ./compaction :as compaction)

(def max-depth "How deep sub-agents may nest." 3)
(def inline-prompt-bytes "Prompts up to this size are also sent inline." 8000)

(def- here
  (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def- src-dir (string/slice here 0 (- (length here) (length "/agent.janet"))))

(def default-tool-modules
  "Modules whose def-tools every session binds."
  [(string src-dir "/tools") (string src-dir "/agent") (string src-dir "/continual") (string src-dir "/web")])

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

(defn open-session
  ```Open a session: its kernel and conversation. Options: :scope, :model
  (catalog id), :policy, :depth, :role, :script (faux turns), :cell-timeout,
  :max-steps, :on-event (fn [event]), :tool-modules, :host-handler, :skills
  and :notes (names and texts the prompt's tail lists), :auto-compact,
  :compact-threshold (share of the context window), :compact-keep-tokens and
  :on-compact (fn [cut summary], called before the conversation is replaced).```
  [opts]
  (def scope (or (opts :scope) (error "agent: a session needs a scope")))
  (def model-id (or (opts :model) "faux"))
  (def k (worker/open-kernel {:scope scope :policy (opts :policy) :depth (opts :depth)
                              :model model-id :host-handler (opts :host-handler)
                              :tool-modules (or (opts :tool-modules) default-tool-modules)}))
  (def help ((worker/kernel-eval k "(api-help)") :value))
  (def sys (prompt/build {:api-help (parse help) :cwd (scope :cwd) :session-id (scope :session-id)
                          :role (get opts :role :root) :skills (get opts :skills [])
                          :notes (get opts :notes [])}))
  @{:kernel k :scope scope :model-id model-id :messages @[] :system (sys :text)
    :layers (sys :layers) :script (opts :script) :usage @{:input 0 :output 0}
    :cell-timeout (get opts :cell-timeout 300) :max-steps (get opts :max-steps 50)
    :on-event (get opts :on-event (fn [_] nil))
    :auto-compact (get opts :auto-compact true) :compact-threshold (get opts :compact-threshold 0.8)
    :compact-keep-tokens (get opts :compact-keep-tokens 20000)
    :on-compact (get opts :on-compact (fn [_ _] nil))})

(defn compact
  ```Replace the older part of the conversation with a summary. Returns
  {:replaced n :kept n :summary text}, or nil when there is nothing to cut.```
  [s &named instructions]
  (def msgs (s :messages))
  (def cut (compaction/cut-point msgs (s :compact-keep-tokens)))
  (when (pos? cut)
    ((s :on-event) {:type :compaction :phase :start})
    (def r (compaction/summarize (models/target (s :scope) (s :model-id)) (slice msgs 0 cut)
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

(defn close-session "End a session's kernel." [s] (worker/close-kernel (s :kernel)))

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
  (def target (models/target (s :scope) (s :model-id)))
  (var final nil)
  (var stop nil)
  (var steps 0)
  (while (and (not stop) (< steps (s :max-steps)))
    (++ steps)
    (when (and (s :auto-compact) (over-threshold? s)) (compact s))
    (def turn (providers/stream-turn target {:system (s :system) :messages (s :messages)
                                             :script (s :script)}
                                     (s :on-event)))
    (update (s :usage) :input + (get-in turn [:usage :input] 0))
    (update (s :usage) :output + (get-in turn [:usage :output] 0))
    (def msg (turn :message))
    (array/push (s :messages) msg)
    (if (empty? (msg :calls))
      (do (set final (msg :text)) (set stop :answered))
      (each call (msg :calls)
        (def r (worker/kernel-eval k (call :code) :timeout (s :cell-timeout)))
        ((s :on-event) {:type :result :id (call :id) :result r})
        (array/push (s :messages) {:role :tool :id (call :id) :text (result-text r)})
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

(def-tool rlm-spawn
  ```Run a sub-agent on `task` and return its final answer. :agent takes a
  def-agent value (its prompt, model, reach and turn limit apply); :reach is
  :full, :read-only, :web or :worktree; :model a catalog id.```
  {:effect :spawn}
  [task :string &named agent [:maybe :any] model [:maybe :string] reach [:maybe :keyword]
   max-turns [:maybe :integer]]
  (def depth (inc (get ctx :depth 0)))
  (when (> depth max-depth) (errorf "rlm-spawn: sub-agents may nest at most %d deep" max-depth))
  (when (and agent (not= (get agent :kind) :agent)) (error "rlm-spawn: :agent must be a def-agent value"))
  (def config (if agent (agent :config) {}))
  (def child-task (if agent ((agent :prompt) task) task))
  (def parent (ctx :scope))
  (def scope (types/scope-with parent :session-id (types/new-id "session")))
  (def model-id (or model (config :model) (ctx :model) "faux"))
  (def reach (or reach (config :reach) :full))
  (def s (open-session {:scope scope :model model-id :depth depth :role :child
                        :policy (merge (ctx :policy-spec) {:reach reach})
                        :tool-modules (ctx :tool-modules)
                        :host-handler (fn [call payload] ((ctx :host-call) call payload))
                        :max-steps (or max-turns (config :max-turns) 30)
                        :script (when (= model-id "faux") (child-script parent))}))
  (defer (close-session s)
    ((run-turn s child-task) :text)))
