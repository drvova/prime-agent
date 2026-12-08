# Saved sessions: their records and transcripts in the agent store, the
# leases that keep two processes from writing one session, and revival.
#
# A transcript is the recovery source: a session is rebuilt from it with a
# fresh kernel, and the model is told once that its kernel definitions from
# before are gone.

(import ./log :as log)
(import ./types :as types)
(import ./agent :as agent)
(import ./kernel/worker :as worker)
(import ./continual :as continual)
(import ./compaction :as compaction)
(import ./settings :as settings)
(import ./kernel/orphan_journal :as orphans)
(import ./mcp :as mcp)
(import ./checkpoints :as checkpoints)

(def kernel-reset-notice
  "The note a revived session's model gets once."
  "[harness] This session was restored from its transcript with a fresh kernel: definitions from earlier cells are gone; define again what you still need.")

(def lost-programs-notice
  "The note a session gets when programs its ended kernel left running were stopped (a count)."
  "[bash-lost] %d program(s) this session's commands started were still running when its kernel ended; they were stopped, and their output is gone. Run again what you still need.")

# ------------------------------------------------------------------
# Leases

(defn- own-pid [] (scan-number (os/readlink "/proc/self")))

(defn- alive? [pid] (and pid (os/stat (string "/proc/" pid))))

(defn acquire-lease
  ```Take the lease on session `id` under `dir`, or raise naming its holder.
  A lease whose holder process is gone is taken over.```
  [dir id]
  (def ldir (string dir "/leases"))
  (unless (os/stat ldir) (os/mkdir ldir))
  (def path (string ldir "/" id ".lock"))
  (defn try-create []
    (try (do (def f (os/open path :wce)) (ev/write f (string (own-pid))) (ev/close f) true)
      ([_] false)))
  (unless (try-create)
    (def holder (scan-number (string (or (try (slurp path) ([_] nil)) ""))))
    (if (alive? holder)
      (errorf "session %s is held by process %d" id holder)
      (do (os/rm path)
        (unless (try-create) (errorf "session %s: lost the race for its lease" id)))))
  path)

(defn release-lease "Give up a lease taken by `acquire-lease`." [path]
  (when (os/stat path) (os/rm path)))

# ------------------------------------------------------------------
# Transcripts

(defn- to-json-message [m]
  (merge m {:role (string (m :role))}))

(defn- from-json-message [m]
  (merge m {:role (keyword (m :role))
            :calls (when (m :calls) (tuple/slice (m :calls)))}))

(defn create
  "Record a new session; returns its record."
  [store &named cwd model id]
  (def id (or id (types/new-id "session")))
  (log/put-key store (string "session/" id) {:id id :cwd cwd :model (or model "faux") :created (os/time)}))

(defn record "A session's record, or nil." [store id] (log/get-key store (string "session/" id)))

(defn list-sessions "Every session record, newest first." [store]
  (reverse (sort-by |($ :created) (map |(log/get-key store $) (log/keys-with-prefix store "session/")))))

(defn save-new-messages
  "Append the session's messages not yet saved; returns how many were written."
  [store s]
  (def from (get s :saved 0))
  (def msgs (s :messages))
  (for i from (length msgs)
    (log/append store (string "transcript/" (s :id)) (to-json-message (msgs i))))
  (put s :saved (length msgs))
  (- (length msgs) from))

(defn load-messages
  "A session's conversation: its saved messages with compactions applied."
  [store id]
  (compaction/fold (map from-json-message (log/read-stream store (string "transcript/" id)))))

# ------------------------------------------------------------------
# History

(defn- snippet [text i n]
  (def start (max 0 (- i 80)))
  (string (if (pos? start) "…" "") (string/slice text start (min (length text) (+ i n 120)))))

(defn search-history
  ```Past sessions' messages containing `query` (case ignored), newest
  session first: [{:session :index :role :snippet} ...], at most `limit`.```
  [store query &opt limit]
  (def q (string/ascii-lower query))
  (def out @[])
  (each rec (list-sessions store)
    (eachp [i m] (load-messages store (rec :id))
      (def text (get m :text ""))
      (when-let [at (and (< (length out) (or limit 20)) (string/find q (string/ascii-lower text)))]
        (array/push out {:session (rec :id) :index i :role (m :role) :snippet (snippet text at (length q))}))))
  out)

(defn- history-call [store call p]
  (case call
    "history.read"
    (if (p :search)
      (search-history store (p :search) (p :limit))
      (let [msgs (load-messages store (or (p :session) (errorf "history-read: give a session id or :search")))]
        (map |{:role ($ :role) :text ($ :text)} (slice msgs (max 0 (- (length msgs) (or (p :limit) 50)))))))
    :unhandled))

# ------------------------------------------------------------------
# Opening, running and reviving

(defn open
  ```Open a saved session (creating it when :create is set) under its lease:
  a fresh kernel, the transcript's messages, the stored skills loaded, and
  the kernel-reset notice when it had history. Options as agent/open-session,
  plus :dir (lease directory), :env, :script.```
  [store id opts]
  (def known (record store id))
  (def conf (settings/load (opts :dir) (if known (known :cwd) (opts :cwd))))
  (settings/register-models conf)
  (def rec (or known
               (if (opts :create)
                 (create store :cwd (opts :cwd) :id id
                         :model (settings/assert-model-allowed conf (or (opts :model) (conf :defaultModel))))
                 (errorf "no saved session %s" id))))
  (def lease (acquire-lease (opts :dir) id))
  # Programs an ended kernel of this session left running are stopped first.
  (def journal (orphans/journal-path (opts :dir) id))
  (def reaped (orphans/reap journal))
  (def scope (types/make-scope :cwd (rec :cwd) :env (get opts :env {}) :session-id id))
  (def servers (mcp/connect-all (mcp/manager scope (conf :mcpServers))))
  (def s (agent/open-session
           (merge {:auto-compact (conf :autoCompaction) :compact-threshold (conf :compactionThreshold)
                   :compact-keep-tokens (conf :compactionKeepTokens) :cell-timeout (conf :cellTimeout)
                   :max-steps (conf :maxSteps) :step-budget (conf :kernelCellStepBudget)
                   :orphan-journal journal :persistent-home (string (opts :dir) "/persistent-shells")
                   :cost-limits (settings/cost-limits (opts :dir))
                   :read-cost-limits |(settings/cost-limits (opts :dir)) :spend-dir (opts :dir)}
                  opts {:scope scope :model (rec :model)
                        :spill-dir (string (opts :dir) "/spill/" id)
                        :auth-file (string (opts :dir) "/auth.json")
                        :host-handler (fn [call payload]
                                        (var r (continual/handle store call payload))
                                        (when (= r :unhandled) (set r (mcp/handle servers call payload)))
                                        (when (= r :unhandled) (set r (checkpoints/handle (opts :dir) scope call payload)))
                                        (when (= r :unhandled) (set r (history-call store call payload)))
                                        (if (= r :unhandled) (errorf "unknown host call %s" call) r))
                        :skills (map |($ :name) (continual/entries store "skill"))
                        :notes (map |($ :text) (continual/entries store "prompt"))
                        :harness-state |(mapcat |(continual/entries store $) continual/kinds)})))
  (put s :id id)
  (put s :lease lease)
  (put s :mcp servers)
  (put s :checkpoints (when (conf :checkpoints) (opts :dir)))
  (let [src (mcp/kernel-source servers)]
    (unless (empty? src)
      (def r (worker/kernel-eval (s :kernel) src :timeout 30))
      (unless (= (r :status) :ok) (errorf "mcp: could not define the MCP functions: %s" (r :error)))))
  (put s :on-compact
       (fn [cut summary]
         (save-new-messages store s)
         (log/append store (string "transcript/" id)
                     {:role "compaction" :summary summary :kept (- (length (s :messages)) cut)})
         # The compacted conversation is cut + 1 shorter, and all of it is saved.
         (put s :saved (inc (- (length (s :messages)) cut)))))
  (put s :skill-loads (continual/load-skills store (s :kernel)))
  (def history (load-messages store id))
  (array/concat (s :messages) history)
  (put s :saved (length history))
  (unless (empty? history)
    (array/push (s :messages) {:role :user :text kernel-reset-notice}))
  (unless (empty? reaped)
    (array/push (s :messages) {:role :user :text (string/format lost-programs-notice (length reaped))}))
  s)

(defn turn
  "Run a user turn and save the transcript (also when the turn fails)."
  [store s text]
  (when-let [dir (s :checkpoints)]
    # A workspace that cannot be recorded still runs its turn.
    (try (checkpoints/record dir (s :scope) (string "before: " (string/slice text 0 (min 60 (length text)))))
      ([err] (types/scope-log (s :scope) :warn "checkpoint not recorded" {:error (string err)}))))
  (defer (save-new-messages store s)
    (agent/run-turn s text)))

(defn close "Close a session's kernel, its MCP servers, and release its lease." [s]
  (agent/close-session s)
  (mcp/close (s :mcp))
  (release-lease (s :lease)))
