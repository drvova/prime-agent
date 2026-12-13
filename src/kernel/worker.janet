# A session's kernel on its own OS thread.
#
# Each session kernel is a Janet thread with its own VM and heap: the session
# environment, its tools and its cells live there, sharing Janet values
# directly. The host talks to it over two threaded channels with small
# request/reply messages; a cell's value crosses back only as rendered text.
# A busy cell starves neither the host nor another session: they are other
# threads, and the slice shim keeps the kernel thread's own loop responsive.
#
# Host side:
#   (def k (open-kernel {:scope scope :policy {:trust :owner}
#                        :tool-modules ["/abs/path/tools"]}))
#   (kernel-eval k "(+ 1 2)")            # => {:status :ok :value "3" ...}
#   (kernel-eval k code :timeout 5 :park-after 1)
#   (kernel-cancel k id) (kernel-wait k id) (close-kernel k)

(import ../types :as types)
(import ../std/natives :as natives)

(def- here
  (let [f (dyn :current-file)]
    (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))

(def- src-dir (string/slice here 0 (- (length here) (length "/kernel/worker.janet"))))

(def test-build
  ```Whether this process is a test build, where a kernel may be opened with
  the fault-injection seams (Rust keeps them to debug builds): a test build
  is the sources run by `janet` from a checkout; the release binary
  (csrc/standalone.c) binds :prime-agent-standalone in the root environment
  every module loads under, and opens no seam whatever it is asked.```
  (not (dyn :prime-agent-standalone)))

# ------------------------------------------------------------------
# Kernel thread side

(def layout-modules
  ```The modules a kernel thread loads for its layout, before its tool
  modules (the launch image keeps them compiled, src/launch_image.janet).```
  (map |(string src-dir "/" $) ["kernel/sandbox" "kernel/scheduler" "dsl" "kernel/policy" "kernel/api_help"]))

(def default-tool-modules
  "Modules whose def-tools every session binds (engine/session's default)."
  (map |(string src-dir "/" $)
       ["tools" "engine/family" "engine/todos" "engine/goals" "engine/context-edits" "continual" "web" "mcp"
        "checkpoints" "worktree" "history" "kernel/persistent_shells" "attach" "rizin" "events" "refinement"
        "engine/better" "user_questions"]))

(defn- load-native [dir name]
  (def env (native (string dir "/" name ".so")))
  (fn [fname] (get-in env [(symbol fname) :value])))

(defn run
  ```The kernel thread's main loop (runs inside the new thread). A spare
  (:spare) builds the kernel's layout (its modules and tool modules loaded,
  the sandbox's base built), says :spare-ready, and waits: an :adopt brings
  the session's own part (its scope, policy, budget, ...) and the kernel
  goes on as one opened for that session; a :close ends it unused.```
  [launch]
  (def [sandbox scheduler dsl policy api-help] (map require layout-modules))
  (defn S [env name] (get-in env [(symbol name) :value]))
  (def in-ch (launch :in))
  (def out-ch (launch :out))
  (each m (or (launch :tool-modules) []) (require m))
  (def api-help-call (S api-help "call"))
  (def base ((S sandbox "make-safe-base")))
  (def adopted (when (launch :spare)
                 (ev/give out-ch {:op :spare-ready})
                 (ev/take in-ch)))
  (when (= :close (get adopted :op))
    (ev/give out-ch {:op :closed})
    (break))
  (def msg (if adopted (merge launch (adopted :config)) launch))
  (def slice (load-native (msg :native-dir) "slice"))
  (def slice-id ((slice "register")))
  # A thread that dies leaves no slot behind: the ticker would interrupt a
  # VM that is gone.
  (array/push (msg :on-crash) (fn [] ((slice "unregister") slice-id)))
  (def slicer {:start (fn [] ((slice "start") slice-id (S scheduler "slice-ms")))
               :stop (fn [] ((slice "stop") slice-id))})
  (def scope (merge (msg :scope)
                    {:log (fn [level text data]
                            (ev/give out-ch {:op :log :level level :text text :data data}))}))
  (def env ((S sandbox "make-session-env") base))
  (def K ((S scheduler "make-kernel") env slicer :step-budget (msg :step-budget)))
  # Ticketed calls to the host (stores the daemon owns): the calling fiber
  # parks on its ticket; a stopped cell just abandons it.
  (def tickets @{})
  (var ticket-seq 0)
  # A dead kernel answers no host call: each waiting one fails, so its cell
  # ends and the thread with it (its programs stay for the reaper), and none
  # parks again.
  (var crashed false)
  (array/push (msg :on-crash)
              (fn []
                (set crashed true)
                (each ch (values tickets) (ev/give ch {:error "kernel crashed"}))))
  (defn host-call [call payload]
    (when crashed (error "kernel crashed"))
    (def t (++ ticket-seq))
    (def ch (ev/chan 1))
    (put tickets t ch)
    (ev/give out-ch {:op :host :ticket t :call call :payload payload})
    (def r (try (ev/take ch) ([err] (put tickets t nil) (error err))))
    (put tickets t nil)
    (if (r :error) (error (r :error)) (r :value)))
  # The trust gate: the session's own policy, with the running task's trust
  # set over it per turn (:set-trust); untrusted reads stay under its cwd.
  # A call is admitted by the trust its cell was started under.
  (def base-policy (merge {:cwd (scope :cwd)} (or (msg :policy) {})))
  (def gates {:owner ((S policy "policy-fn") base-policy)
              :untrusted ((S policy "policy-fn") (merge base-policy {:trust :untrusted}))})
  (def current-trust (S scheduler "current-trust"))
  (def ctx {:scope (table/to-struct scope) :kernel K :depth (or (msg :depth) 0)
            :host-call host-call
            :model (msg :model) :extra (or (msg :extra) {})
            :tool-modules (or (msg :tool-modules) []) :policy-spec (or (msg :policy) {})
            :step-budget (msg :step-budget)
            :output-store (msg :output-store) :orphan-journal (msg :orphan-journal)
            :persistent-home (msg :persistent-home) :shell (msg :shell)
            # Where edit-then-check keeps what it learned (kernel/edit_checks).
            :edit-check-dir (msg :edit-check-dir)
            # Facts for adoption telemetry: counts only, and never waited on.
            :fact (fn [name props] (ev/give out-ch {:op :fact :fact name :props props}))
            # The todo list as a cell sets it, never waited on.
            :todo-changed (fn [items] (ev/give out-ch {:op :todo :items items}))
            # What the session's host keeps beside the turn (a command a
            # cell ran, a file it read or wrote): sent, never waited on.
            :notice (fn [name payload] (ev/give out-ch {:op :notice :notice name :payload payload}))
            :policy (fn [call] ((gates (if (= (current-trust K) :untrusted) :untrusted :owner)) call))})
  # The scheduler's own facts (the step budget's) go the same way.
  (put K :fact (ctx :fact))
  (each [name m] [['def-agent (S dsl "def-agent")] ['def-skill (S dsl "def-skill")]]
    (put env name @{:value m :macro true}))
  (def bind (S dsl "bind-tool"))
  (def tools-in (S dsl "tools-in"))
  (def all-tools @[;(tools-in scheduler)])
  (each m (or (msg :tool-modules) [])
    (array/concat all-tools (tools-in (require m))))
  # A module that imports another sees its tools too: bind each once.
  (def all-tools (distinct all-tools))
  (each t all-tools
    (put env (symbol (t :name)) @{:value (bind t ctx) :doc ((S dsl "tool-doc") t)}))
  # The session-bound eval and the API's own help.
  (put env 'api-help
       @{:value (fn api-help [& args] (api-help-call all-tools args (ctx :fact)))
         :doc "(api-help [topic] :search query :limit n)"})
  # A tool module may define what the kernel holds from its start (an MCP
  # server's namespace): its `kernel-init` runs once with the call context.
  (each m (or (msg :tool-modules) [])
    (when-let [init (get-in (require m) ['kernel-init :value])] (init ctx)))
  # And what it applies between cells (an MCP server mounted or changed since
  # the last cell): its `before-cell` takes the host's data the cell came
  # with and answers what the cell prints first.
  (def before-cell-hooks (seq [m :in (or (msg :tool-modules) [])
                               :let [h (get-in (require m) ['before-cell :value])] :when h]
                           h))
  # Fault injection for tests: a cell of a kernel opened with test seams
  # kills its own kernel thread with `(test-crash)`, or holds it with
  # `(test-block fifo)`: it writes the file <fifo>.blocked and blocks the
  # whole thread in one call no cancellation reaches, opening the FIFO
  # `fifo` to read, until the test opens it to write.
  (when (get-in msg [:extra :test-seams])
    (put env 'test-crash @{:value (fn test-crash [] (ev/give in-ch {:op :test-crash :rid "test-crash"}) nil)})
    (put env 'test-block @{:value (fn test-block [fifo]
                                    (spit (string fifo ".blocked") "")
                                    (file/close (file/open fifo :r)))}))
  (ev/give out-ch {:op :ready})
  (def start-cell (S scheduler "start-cell"))
  (def wait-cell (S scheduler "wait-cell"))
  (def stop-cell (S scheduler "stop-cell"))
  (def summary (S scheduler "job-summary"))
  (defn reply [rid body] (ev/give out-ch (merge body {:op :reply :rid rid})))
  (var open true)
  (while open
    (def m (ev/take in-ch))
    (case (m :op)
      :eval
      (let [hooked (when-let [pre (m :pre)] (string ;(keep |($ ctx pre) before-cell-hooks)))
            # A late edit check's diagnostics come first, then the hooks' lines.
            late (when-let [xs (K :late-notices)] (put K :late-notices nil) (string/join xs "\n"))
            first-lines (when (or late hooked) (string (or late "") (or hooked "")))
            cell (start-cell K (m :code) :id (m :id) :timeout (m :timeout) :budget (m :budget))]
        # The cell's task has not run yet: these lines come first in its output.
        (when first-lines (buffer/push (cell :output) first-lines))
        (ev/go (fn []
                 (def r (wait-cell cell (m :park-after)))
                 # The todo list rides every reply, so the host's copy follows it.
                 (def requests {:end-turn (K :end-turn) :compact (K :compact) :todo (K :todo)
                                :images (when-let [xs (K :images)] (tuple/slice xs))})
                 (put K :end-turn nil)
                 (put K :compact nil)
                 (put K :images nil)
                 (if r
                   (reply (m :rid) (merge r requests))
                   (reply (m :rid) {:status :parked :job (cell :id)})))
               nil (ev/chan 1)))
      :cancel
      (do (when-let [c (get-in K [:jobs (m :id)])] (stop-cell c (or (m :reason) "cancelled")))
        (reply (m :rid) {:status :ok}))
      :wait
      (ev/go (fn []
               (def c (get-in K [:jobs (m :id)]))
               (if c
                 (do (wait-cell c (m :timeout)) (reply (m :rid) (summary c)))
                 (reply (m :rid) {:status :error :error (string "no job " (m :id))})))
             nil (ev/chan 1))
      :cancel-all
      (do (each c (values (K :jobs)) (stop-cell c (or (m :reason) "aborted")))
        (reply (m :rid) {:status :ok}))
      # The kernel's activity, as the agents view reads it: every cell and
      # job, and the newest lines of one's output.
      :jobs
      (reply (m :rid) {:status :ok
                       :jobs (map |(merge (summary $) {:code (string/slice ($ :code) 0 (min 512 (length ($ :code))))
                                                       :output nil :value nil})
                                  (sort-by |($ :started) (values (K :jobs))))})
      :job-tail
      (if-let [c (get-in K [:jobs (m :id)])]
        (let [out-lines (string/split "\n" (string/trimr (string (c :output)) "\n"))]
          (reply (m :rid) {:status :ok :tail (string/join (array/slice out-lines (max 0 (- (length out-lines) (m :lines)))) "\n")}))
        (reply (m :rid) {:status :error :error (string "no job " (m :id))}))
      # The reference's overview for the system prompt: not a lookup of the
      # model's, so no api-help fact.
      :reference
      (reply (m :rid) {:status :ok :text (api-help-call all-tools [])})
      :set-trust
      (do (put K :trust (m :trust))
        (reply (m :rid) {:status :ok}))
      :host-reply
      (when-let [ch (tickets (m :ticket))] (ev/give ch m))
      # Fault injection for tests: only a kernel opened with test seams has it.
      :test-crash
      (if (get-in msg [:extra :test-seams]) (error "injected crash") (reply (m :rid) {:status :error :error "no test seams"}))
      :close
      (do
        (each c (values (K :jobs)) (stop-cell c "kernel closed"))
        # What tools started for the kernel's life (rizin sessions) ends with it.
        (each f (get K :closers []) (f))
        (set open false))
      (reply (m :rid) {:status :error :error (string/format "unknown op %v" (m :op))})))
  ((slice "unregister") slice-id)
  (ev/give out-ch {:op :closed}))

# ------------------------------------------------------------------
# Host side

(defn- thread-main [msg]
  # A new thread starts with core's module paths, which read "/x" as
  # relative; the kernel loads its modules by absolute path. This function
  # is copied into the new thread, so it names only core values: nothing of
  # the opening thread's state (a kernel opening a sub-agent's kernel has
  # live fibers) may be reachable from it.
  # What the kernel asks to run when it dies (`run` registers it).
  (def on-crash @[])
  (try
    (do
      (array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)])
      # The kernel's modules come from the launch image's kernel part when
      # it was made for this tree, else they compile from source.
      (let [image (require (msg :launch-image))]
        ((get-in image ['load :value]) (get-in image ['root :value]) :kernel))
      ((get-in (require (msg :worker)) ['run :value]) (merge msg {:on-crash on-crash})))
    ([err f]
      # The hooks first, so a host that saw :failed sees what they undo.
      (each hook on-crash (hook))
      (ev/give (msg :out) {:op :failed :error (string err)}))))

(defn- kernel-launch
  "What a kernel thread is started with, before any session's part."
  [in-ch out-ch tool-modules]
  {:in in-ch :out out-ch :worker (string src-dir "/kernel/worker") :launch-image (string src-dir "/launch_image")
   :native-dir (natives/native-dir) :tool-modules tool-modules})

(defn open-spare
  ```Build a spare kernel with `tool-modules` bound, ahead of any session
  (AGENTS.md: a session never waits to build its kernel): its thread loads
  the layout and waits for the session that takes it (`open-kernel`'s
  :spare), or for `close-spare`. Returns {:in :out :tool-modules} once the
  layout is built; raises when the build failed.```
  [tool-modules]
  (def in-ch (ev/thread-chan 1024))
  (def out-ch (ev/thread-chan 1024))
  (ev/thread thread-main (merge (kernel-launch in-ch out-ch tool-modules) {:spare true}) :n)
  (def first-msg (ev/take out-ch))
  (unless (= (first-msg :op) :spare-ready) (errorf "spare kernel failed to start: %q" first-msg))
  {:in in-ch :out out-ch :tool-modules tool-modules})

(defn close-spare
  "End a spare kernel no session took."
  [spare]
  (ev/give (spare :in) {:op :close})
  (ev/take (spare :out)))

(defn open-kernel
  ```Start a session kernel thread. Options: :scope (a session scope), :policy
  (policy data), :tool-modules (absolute module paths whose def-tools to bind),
  :step-budget, :host-handler (fn [call payload] value) answering the kernel's
  host calls, :output-store (the host answers "output.keep" with a spill
  handle), :orphan-journal (where its commands' programs are journaled),
  :persistent-home (where its persistent shells are recorded), :shell (which
  shell `bash` runs on, settings/shell-choice), :on-fact (fn [name props], the kernel's adoption facts), :on-todo (fn [items], the todo list as a cell sets it), :on-notice (fn [name payload], its tools' notices: "bash.command" {:command}, "fs.read" and "fs.write" {:path}) and :before-cell (fn [] data: what each cell is sent with, for the modules' `before-cell` hooks). :spare is a spare kernel (`open-spare`, built with the same :tool-modules) the session takes in place of starting a thread. Returns the kernel handle once the thread is ready.```
  [opts]
  (def spare (opts :spare))
  (when (and spare (not (deep= (spare :tool-modules) (opts :tool-modules))))
    (error "open-kernel: a spare kernel binds other tool modules"))
  (def in-ch (if spare (spare :in) (ev/thread-chan 1024)))
  (def out-ch (if spare (spare :out) (ev/thread-chan 1024)))
  (def scope (or (opts :scope) (types/make-scope :cwd "/")))
  (def k @{:in in-ch :out out-ch :pending @{} :host-calls @{} :seq 0 :open true
           :log (scope :log) :host-handler (opts :host-handler) :on-fact (opts :on-fact) :on-todo (opts :on-todo)
           :on-notice (opts :on-notice)
           :before-cell (opts :before-cell)})
  # The session's own part of the kernel: sent to a spare it takes, or
  # started with a thread of its own.
  (def config {:scope (table/to-struct (put (merge scope) :log nil))
               :policy (opts :policy)
               :step-budget (opts :step-budget) :output-store (opts :output-store)
               :orphan-journal (opts :orphan-journal) :persistent-home (opts :persistent-home) :depth (opts :depth) :model (opts :model)
               :edit-check-dir (opts :edit-check-dir)
               :shell (opts :shell)
               :extra (if test-build (opts :extra) (put (merge (opts :extra)) :test-seams nil))})
  (if spare
    (ev/give in-ch {:op :adopt :config config})
    (ev/thread thread-main (merge (kernel-launch in-ch out-ch (opts :tool-modules)) config) :n))
  (def first-msg (ev/take out-ch))
  (unless (= (first-msg :op) :ready) (errorf "kernel failed to start: %q" first-msg))
  (put k :reader
       (ev/go (fn []
                (var going true)
                (while going
                  (def m (ev/take out-ch))
                  (case (m :op)
                    :reply (when-let [ch (get-in k [:pending (m :rid)])]
                             (put (k :pending) (m :rid) nil)
                             (ev/give ch m))
                    :log ((k :log) (m :level) (m :text) (m :data))
                    :fact (when-let [f (k :on-fact)] (f (m :fact) (m :props)))
                    :notice (when-let [f (k :on-notice)] (f (m :notice) (m :payload)))
                    :todo (when-let [f (k :on-todo)] (f (m :items)))
                    # A host call runs until it answers or the kernel ends:
                    # nothing is left to answer then, so it is cancelled.
                    :host (let [ticket (m :ticket)]
                            (put (k :host-calls) ticket
                                 (ev/go (fn []
                                          (def handler (or (k :host-handler)
                                                           (fn [call _] (errorf "no host handler for %s" call))))
                                          (def r (try {:value (handler (m :call) (m :payload))}
                                                   ([err] {:error (string err)})))
                                          (put (k :host-calls) ticket nil)
                                          (ev/give (k :in) (merge r {:op :host-reply :ticket ticket})))
                                        nil (ev/chan 1))))
                    :closed (do (set going false) (put k :open false)
                              (each f (values (k :host-calls)) (ev/cancel f "kernel closed"))
                              (each ch (values (k :pending)) (ev/give ch {:status :error :error "kernel closed"})))
                    # The thread died: every waiting call fails with the reason.
                    :failed (do (set going false) (put k :open false) (put k :crashed (m :error))
                              (each f (values (k :host-calls)) (ev/cancel f "kernel crashed"))
                              (each ch (values (k :pending))
                                (ev/give ch {:status :error :error (string "kernel crashed: " (m :error))})))
                    nil)))
              nil (ev/chan 1)))
  k)

(defn- send-request
  "Send a request to the kernel thread; returns the channel its reply comes on."
  [k body]
  (unless (k :open) (error (if (k :crashed) (string "kernel crashed: " (k :crashed)) "kernel is closed")))
  (def rid (string "req-" ((update k :seq inc) :seq)))
  (def ch (ev/chan 1))
  (put (k :pending) rid ch)
  (ev/give (k :in) (merge body {:rid rid}))
  ch)

(defn- request [k body] (ev/take (send-request k body)))

(defn kernel-eval
  ```Run a cell. Options: :id, :timeout (wall seconds before it is stopped),
  :park-after (seconds before the call returns {:status :parked :job id} and
  the cell keeps running), :budget (steps), :announce (a model's cell: it is
  sent with the kernel's :before-cell data, and prints what the modules'
  hooks answer first). Returns the cell's result.```
  [k code &named id timeout park-after budget announce]
  (request k {:op :eval :code code :id (or id (string "cell-" ((update k :seq inc) :seq)))
              :timeout timeout :park-after park-after :budget budget
              :pre (when-let [f (and announce (k :before-cell))] (f))}))

(defn kernel-cancel
  "Stop a running cell or job."
  [k id &opt reason]
  (request k {:op :cancel :id id :reason reason}))

(defn kernel-cancel-all
  "Stop every running cell and job of a kernel."
  [k &opt reason]
  (request k {:op :cancel-all :reason reason}))

(defn kernel-interrupt
  ```Stop every running cell and job of a kernel without waiting: the request
  is on the kernel's queue when this returns, ahead of any later one, and
  the returned channel gets its reply once the kernel thread took it. A
  thread blocked where no cancellation reaches never replies: the caller
  decides how long to wait (the runtime's stuck-cell grace).```
  [k &opt reason]
  (send-request k {:op :cancel-all :reason reason}))

(defn kernel-abandon
  ```Let go of a kernel whose thread does not answer (a stuck cell): every
  waiting call fails with `reason`, and the thread closes once it takes
  its queue again.```
  [k reason]
  (when (k :open)
    (put k :open false)
    (put k :crashed reason)
    (ev/give (k :in) {:op :close})
    (each f (values (k :host-calls)) (ev/cancel f "kernel abandoned"))
    (each ch (values (k :pending)) (ev/give ch {:status :error :error (string "kernel crashed: " reason)}))
    (put k :pending @{})))

(defn kernel-wait
  "Wait for a job (at most `timeout` seconds) and return its summary."
  [k id &opt timeout]
  (request k {:op :wait :id id :timeout timeout}))

(defn kernel-set-trust
  ```Set the trust the kernel's calls are admitted by: :untrusted for an
  untrusted task's turn, nil to return to the session's own policy.```
  [k trust]
  (request k {:op :set-trust :trust trust}))

(defn kernel-reference
  "The kernel's `(api-help)` overview, as the system prompt carries it, without counting a lookup."
  [k]
  ((request k {:op :reference}) :text))

(defn kernel-jobs
  "Every cell and job of a kernel, oldest first: [{:id :status :steps :code ...}]."
  [k]
  ((request k {:op :jobs}) :jobs))

(defn kernel-job-tail
  "The newest `lines` lines of a cell's or job's output; an unknown id is an error."
  [k id lines]
  (def r (request k {:op :job-tail :id id :lines lines}))
  (if (= (r :status) :ok) (r :tail) (error (r :error))))

(defn kernel-test-crash
  "Kill the kernel thread (only a test build's kernel opened with {:extra {:test-seams true}})."
  [k]
  (request k {:op :test-crash}))

(defn close-kernel
  "Stop every cell and end the kernel thread."
  [k]
  (when (k :open)
    (ev/give (k :in) {:op :close})
    (ev/take (let [ch (ev/chan 1)] (ev/go (fn [] (while (k :open) (ev/sleep 0.01)) (ev/give ch true))) ch))))
