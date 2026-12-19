# Evaluation of untrusted Janet source (model output, candidate definitions) in sandboxed
# session workers (session.odin): the native side supplies the process boundary, the
# sandbox, the resource limits and the capabilities; this module frames the cells, serves
# the hosted operations and relays questions to the human.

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
# (see capabilities.odin); the cell reaches them through agent/worker-api.janet.
# handlers are the hosted operations, {"name" (fn [args seconds-left] text)}, run here in
# the host when a cell asks; their names are the only ones the native side forwards.
# Every session also hosts the cell's `ask` (agent/question.janet), whose time waiting for
# the human is given back to the cell (:human-hosted), and the cell's job operations over
# jobs, a registry (agent/jobs.janet; by default its own).
# ask is how a question reaches the human when the host is a daemon (`serve`):
# (fn [kind text] answer) with kind :confirm (a native confirmation such as a checkpoint
# restore; only the answer "yes" approves, decided natively) or :ask (the cell's `ask`,
# text its question normalized; the answer is a settlement {status, answer?, more?, notes?}
# that question-settle checks against that question). Without it nobody answers ("no_user").
(defn- session-files [modules] [;(or modules (agent-modules)) (string (root) "/agent/worker-api.janet")])

(defn- ask-handler [session]
  (fn [args _]
    (def q (question-parse (when (one? (length args)) (try (json-decode (first args)) ([_] nil)))))
    (def ask (session :ask))
    (json-encode (question-settle q (or (when ask (try (ask :ask q) ([_] nil))) {:status "no_user"})))))

(defn open-eval-session [&named limits timeout modules handlers ask jobs]
  (def session @{:id nil :timeout (or timeout 30) :ask ask :modules (session-files modules)
                 :jobs (or jobs (jobs-new))})
  (def handlers (merge (or handlers {}) {"ask" (ask-handler session)} (job-handlers session)))
  (put session :handlers handlers)
  (put session :limits (merge (or limits {}) {:hosted (sort (keys handlers)) :human-hosted ["ask"]})))

# Runs hosted requests and confirmations until the cell replies or fails.
(defn- serve [session run]
  (var run run)
  (while (or (run :request) (run :question))
    (if-let [question (run :question)]
      (let [ask (session :ask)
            answer (or (when ask (try (ask :confirm question) ([_] nil))) "no_user")]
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
(defn eval-in-session [session source &opt timeout]
  (if (session :cancelled)
    {:ok false :cancelled true :error "cancelled"}
    (eval-running session source timeout)))

# While on, the session's cells stop (natively, as on Ctrl-C, but for this session only)
# and new ones are refused: one daemon session's cancel.
(defn cancel-eval-session [session on]
  (put session :cancelled on)
  (when (session :id) (native/session-cancel (session :id) on)))

# Isolated evaluation (validating a generation's candidate): one cell in a fresh session
# with no capabilities (no root, no web, no hosted operation, not even `ask`) under tighter
# limits {:cpu seconds :memory-mb n :wall seconds}, by default 5, 512 and 10.
# {:ok true :value s :output s} or {:ok false :error s :output s?}.
(defn isolated-eval [source &named limits modules]
  (def {:cpu cpu :memory-mb memory :wall wall} (or limits {}))
  (def id (native/session-open (session-files modules) {:cpu (or cpu 5) :memory-mb (or memory 512)}))
  (defer (native/session-close id)
    (def run (native/session-eval id source (or wall 10)))
    (if (run :reply) (table/to-struct (json-decode (run :reply))) {:ok false :error (run :error)})))

(defn close-eval-session [session]
  (when (session :id) (native/session-close (session :id)) (put session :id nil)))

# Adapts a session to eval-tool: printed output then the value; failures raise so the
# tool result is marked as an error.
(defn session-evaluator [session]
  (fn [code &opt timeout]
    (def reply (eval-in-session session code timeout))
    (def text (string (if (reply :notice) (string "[" (reply :notice) "]\n") "")
                      (or (reply :output) "")
                      (if (reply :ok) (reply :value) (reply :error))))
    (if (reply :ok) text (error text))))
