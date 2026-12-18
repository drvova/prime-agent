# Isolated evaluation of untrusted Janet source (model output, candidate definitions).
# The native worker supplies the process boundary, the sandbox and the resource
# limits; this module only frames the request and the reply.

# Trusted module files, resolved under the host's root when a worker is started. Read
# from the host's environment when called: a precompiled agent (agent_image.odin) is loaded
# into an environment other than the one it was compiled in, under another root, and
# omp/modules (the host's agent/MODULES) stands in for the file it may not have.
(def- host-env (curenv))
(defn- root [] (or (get-in host-env ['omp/root :value]) "."))
(defn agent-modules []
  (def names (or (get-in host-env ['omp/modules :value])
                 (string/split "\n" (string/trim (slurp (string (root) "/agent/MODULES"))))))
  (map |(string (root) "/" $) names))
(def- max-output 65536)

(defn- shown [value]
  (if (bytes? value) (string value) (string/format "%.20q" value)))

# Runs inside the sandboxed worker: evaluates source in a fresh environment
# whose prototype holds the trusted modules, and returns one JSON reply, which the worker
# frames natively with the parent's nonce (worker.odin).
(defn worker-main [source]
  (def output @"")
  (def env (table/setproto @{} (curenv)))
  (def reply
    (with-dyns [:out output :err output]
      (try {:ok true :value (shown (eval-string source env))}
        ([err] {:ok false :error (shown err)}))))
  (json-encode (merge reply {:output (string/slice output 0 (min max-output (length output)))})))

(def- signals {6 "aborted (likely out of memory)" 9 "killed" 14 "wall-clock limit exceeded"
               24 "CPU limit exceeded"})

# {:ok true :value s :output s} or {:ok false :error s :output s?}.
# limits: {:cpu seconds :memory-mb n :wall seconds}, clamped natively.
(defn isolated-eval [source &named limits modules]
  (def run (native/isolate (or modules (agent-modules)) source (or limits {})))
  (def output (string/trimr (run :output)))
  (def reply (when (run :reply) (try (json-decode (run :reply)) ([_] nil))))
  (cond
    (run :exceeded) {:ok false :error "output limit exceeded"}
    (and (dictionary? reply) (= 0 (run :exit))) (table/to-struct reply)
    (pos? (run :signal)) {:ok false :error (get signals (run :signal) (string "signal " (run :signal)))}
    {:ok false :error (string "worker failed (exit " (run :exit) "): "
                              (string/slice output (max 0 (- (length output) 2000))))}))

# Persistent sessions: the model-facing eval keeps definitions across cells.
# Runs inside the session worker for each cell; returns the JSON reply text. The
# worker resolves this function once, and the cell environment lives in its closure,
# so a cell cannot take over the reply channel or swap its own environment.
(def- trusted-env (curenv))
(def session-eval
  (do
    (var cell-env nil)
    (fn session-eval [source]
      (unless cell-env (set cell-env (table/setproto @{} trusted-env)))
      # Called natively without an environment; dynamic bindings (:peg-grammar, ...)
      # resolve through the trusted one.
      (fiber/setenv (fiber/current) (table/setproto @{} trusted-env))
      (def output @"")
      (def reply
        (with-dyns [:out output :err output]
          (try {:ok true :value (shown (eval-string source cell-env))}
            ([err] {:ok false :error (shown err)}))))
      (json-encode (merge reply {:output (string/slice output 0 (min max-output (length output)))})))))

# limits may grant capabilities natively: {:root dir :access :read|:write|:shell}
# (see capabilities.odin); the cell reaches them through agent/cell-api.janet.
# handlers are the hosted operations, {"name" (fn [args seconds-left] text)}, run here in
# the host when a cell asks; their names are the only ones the native side forwards.
# ask is how a question reaches the human when the host is a daemon (`serve`):
# (fn [kind text] answer) with kind :confirm (a native confirmation such as a checkpoint
# restore; only the answer "yes" approves, decided natively) or :ask (the cell's `ask`;
# the answer is a settlement {status, answer?, more?, notes?} the native side checks
# against the question the cell asked, question.odin). Without it nobody answers ("no_user").
(defn open-eval-session [&named limits timeout modules handlers ask]
  (def handlers (or handlers {}))
  @{:id nil :timeout (or timeout 30) :handlers handlers :ask ask
    :limits (merge (or limits {}) {:hosted (sort (keys handlers))})
    :modules [;(or modules (agent-modules)) (string (root) "/agent/cell-api.janet")]})

(def- no-user {:confirm "no_user" :ask `{"status":"no_user"}`})

# Runs hosted requests and questions until the cell replies or fails.
(defn- serve [session run]
  (var run run)
  (while (or (run :request) (run :question))
    (if-let [question (run :question)]
      (let [ask (session :ask)
            answer (or (when ask (try (ask (run :kind) question) ([_] nil))) (no-user (run :kind)))]
        (set run (native/session-answer (session :id) true (string answer))))
      (let [[op & args] (run :request)
            handler (get-in session [:handlers op])
            [ok text] (try [true (string (handler args (run :seconds)))] ([err] [false (string err)]))]
        (set run (native/session-answer (session :id) ok text)))))
  run)

# {:ok true :value s :output s} | {:ok false :error s :output s? :reset bool}.
# After a reset the next cell starts a fresh session; the reply says so once.
(defn- eval-running [session source timeout]
  (def fresh (nil? (session :id)))
  (when fresh (put session :id (native/session-open (session :modules) (session :limits))))
  # The session's :untrusted (the running turn's trust, agent/assembly.janet) is enforced
  # natively for the cell: only reads and the session's own state.
  (def run (serve session (native/session-eval (session :id) source (or timeout (session :timeout))
                                               (truthy? (session :untrusted)))))
  (def reply
    (if (run :reply)
      (table/to-struct (json-decode (run :reply)))
      (do (put session :id nil)
        {:ok false :reset true :cancelled (run :cancelled)
         :error (string (run :error) "; session state was reset")})))
  (if (and fresh (session :started))
    (merge reply {:notice "a new session started; earlier definitions are gone"})
    (do (put session :started true) reply)))

# Starts the worker before the first cell, so its startup (loading the trusted modules)
# overlaps other work such as the first model request. Only a session that has not run a
# cell yet is started: after a reset the next cell opens a fresh one and says so. A
# worker that cannot start is left to the first cell to report.
(defn prestart-eval-session [session]
  (unless (or (session :id) (session :started) (session :cancelled))
    (try (put session :id (native/session-open (session :modules) (session :limits))) ([_] nil))))

# A cancelled session (cancel-eval-session) runs no cells.
(defn eval-cell [session source &opt timeout]
  (if (session :cancelled)
    {:ok false :cancelled true :error "cancelled"}
    (eval-running session source timeout)))

# While on, the session's cells stop (natively, as on Ctrl-C, but for this session only)
# and new ones are refused: one daemon session's cancel.
(defn cancel-eval-session [session on]
  (put session :cancelled on)
  (when (session :id) (native/session-cancel (session :id) on)))

(defn close-eval-session [session]
  (when (session :id) (native/session-close (session :id)) (put session :id nil)))

# Adapts a session to eval-tool: printed output then the value; failures raise so the
# tool result is marked as an error.
(defn session-evaluator [session]
  (fn [code &opt timeout]
    (def reply (eval-cell session code timeout))
    (def text (string (if (reply :notice) (string "[" (reply :notice) "]\n") "")
                      (or (reply :output) "")
                      (if (reply :ok) (reply :value) (reply :error))))
    (if (reply :ok) text (error text))))
