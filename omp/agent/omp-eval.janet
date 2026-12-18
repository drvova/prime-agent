# OMP's eval tool for Python (packages/coding-agent/src/tools/eval.ts, eval/py): one contract
# beside the Janet eval. A py cell runs in the session's persistent Python kernel, which the
# host owns natively (kernel.odin: OMP's runner.py on the user's Python, one per session,
# a command's authority, so :shell access only); here are the call's contract, its timeout
# rules, OMP's result text and the bridge its prelude's helpers call back through. The cell
# function `py` (agent/cell-api.janet) runs it on the session's capabilities, and the model's
# eval tool (eval-tool, agent/loop.janet) runs that function in the session, so the same code
# serves cells and the model.
# JavaScript (OMP's Bun kernel) is not offered: see LEDGER.md.

# OMP's TOOL_TIMEOUTS.eval: default 30 s, nonzero values clamp to 1–3600. A cell of this
# runtime is bounded natively at 300 s (worker.odin MAX_LIMITS) and the kernel's interrupt
# grace and margin (kernel.odin) come out of that, so a py cell gets at most this much.
(def omp-eval-default-timeout 30)
(def omp-eval-ceiling 290)

(defn omp-eval-timeout
  "The seconds a py cell may run for the call's timeout (nil: OMP's default; 0: the
  ceiling) and OMP's clamp notice when that differs from what was asked: [seconds notice]."
  [timeout]
  (def seconds (cond (nil? timeout) omp-eval-default-timeout
                     (zero? timeout) omp-eval-ceiling
                     (min omp-eval-ceiling (max 1 (min 3600 timeout)))))
  [seconds (when (and timeout (not (zero? timeout)) (not= timeout seconds))
             (string/format "[timeout clamped: %vs → %vs]" timeout seconds))])

(defn- reply-of [text]
  (def newline (string/find "\n" text))
  (def [status count restarted killed images logged log-bytes] (string/split " " (string/slice text 0 newline)))
  (def body (string/slice text (+ 1 newline)))
  (def log-bytes (scan-number log-bytes))
  {:status status :count (scan-number count) :restarted (= restarted "1") :killed (= killed "1")
   :images (if (= images "-") [] (map scan-number (string/split "," images)))
   :logged (scan-number logged)
   :logs (if (zero? log-bytes) [] (string/split "\n" (string/slice body 0 log-bytes)))
   :output (string/slice body log-bytes)})

# OMP's formatLogLines: the cell's log() lines under "log():", held to what the result's
# inline budget (DEFAULT_MAX_BYTES) leaves; when lines are left out, the newest that fit and
# OMP's notice.
(def- log-budget (* 50 1024))
(def- log-omitted "… earlier log() lines not shown; print() to read them")
(defn- log-block [logs logged budget]
  (def body (string/join logs "\n"))
  (def whole (string "log():\n" body))
  (if (and (= (length logs) logged) (<= (length whole) budget))
    whole
    (let [marked (string "log():\n" log-omitted)
          room (- budget (length marked) 1)]
      (cond
        (< room -1) ""
        (<= room 0) marked
        (let [kept (if (<= (length body) room) body
                     (let [tail (string/slice body (- (length body) room))
                           cut (string/find "\n" tail)]
                       (if cut (string/slice tail (+ 1 cut)) "")))]
          (if (empty? kept) marked (string marked "\n" kept)))))))

# ---------------------------------------------------------------------------
# The prelude's bridge (OMP's callSessionTool): a py cell's tool.<name>(…), read/write of
# tool paths, sh(), agent(), completion() and wait() reach the session here. Session tools
# run through io :tool, the functions the model's tools run, under the session's native
# policy (an untrusted turn's refusals included); helpers OMP's host performs map onto the
# session's own operations. Helpers without a native subsystem fail with their reason.

(def- unavailable-helpers
  {"__workpool__" "workpool() is not available natively (OMP's keep-alive subagent pools are not ported; use agent())"
   "__judge__" "judge() is not available natively (OMP's judgment bridge is not ported)"
   "__judge_batch__" "judge_batch() is not available natively (OMP's judgment bridge is not ported)"
   "__budget__" "budget is not available natively (OMP's Goal Mode is not ported)"
   "__prelude__" "eval prelude capabilities (browser, computer, archive, disasm) are not available natively"
   "__mcp__" "MCP eval namespaces are not available from Python natively"})

(defn- handle-snapshot [handles item]
  (def id (get item :id))
  (def kind (get item :kind))
  (or (when-let [snapshot (get handles id)] (merge snapshot {:kind kind :id id}))
      {:kind kind :id id :status "failed" :error (string "unknown " kind " handle " id)}))

(defn- agent-snapshot [row]
  (case (row :status)
    "done" {:status "completed" :text (or (row :answer) "")}
    "cancelled" {:status "cancelled" :error (or (row :error) "Agent cancelled")}
    {:status "failed" :error (or (row :error) (string "Agent " (row :status)))}))

(defn- tool-text [value]
  (if (and (dictionary? value) (indexed? (value :content)))
    (string/join (seq [b :in (value :content)]
                   (if (= "text" (string (b :type))) (b :text) "[image not passed to the kernel]")) "\n")
    (string value)))

(defn omp-eval-py-bridge
  "One bridged call of a py cell: request is the prelude's {:name :args}; io {:tool (fn [name
  args] value) :tools names-or-nil :shell (fn [command timeout-ms] {:exit :output :timed-out
  :cancelled}) :write (fn [path text]) :spawn (fn [tasks] rows) :query (fn [prompt model]
  text) :handles table}. Returns the bridge value; a failure raises (the prelude's RuntimeError)."
  [request io]
  (def name (request :name))
  (def args (request :args))
  (def handles (io :handles))
  (unless (string? name) (error "Missing session/run/name"))
  (cond
    (unavailable-helpers name) (error (unavailable-helpers name))
    (= name "__shell__")
    (let [command (get args :command) timeout (get args :timeout)]
      (unless (string? command) (error "sh() expects a command string"))
      (when (and timeout (not (and (number? timeout) (>= timeout 0))))
        (error "sh() timeout must be a non-negative number of seconds"))
      (def result ((io :shell) command (when (and timeout (pos? timeout)) (math/round (* 1000 timeout)))))
      (when (result :cancelled) (error "sh() was cancelled"))
      {:output (result :output) :exitCode (if (result :timed-out) :null (result :exit))
       :timedOut (truthy? (result :timed-out))})
    (= name "__write__")
    (let [path (get args :path) content (get args :content)]
      (unless (and (string? path) (string? content)) (error "write() expects a path and string content"))
      (unless (string/has-prefix? "/" path) (error (string "write() bridge expects an absolute path: " path)))
      ((io :write) path content)
      path)
    (= name "__agent__")
    (let [prompt (get args :prompt)]
      (unless (string? prompt) (error "agent() expects a prompt string"))
      (each option [:schema :schemaMode :apply :merge :tools]
        (when (not (nil? (get args option)))
          (errorf "agent(): %s= is not supported natively" (string option))))
      (def agent (get args :agent))
      (def id (string (or (get args :label) agent "agent") "-" (+ 1 (length handles))))
      (def [row] ((io :spawn) [{:name id :prompt prompt :agent agent :model (get args :model)
                                :isolated (get args :isolated)}]))
      (put handles id (agent-snapshot row))
      {:id id :agent (or agent "task")})
    (= name "__completion__")
    (let [prompt (get args :prompt) model (get args :model)]
      (unless (string? prompt) (error "completion() expects a prompt string"))
      (each option [:system :schema]
        (when (not (nil? (get args option)))
          (errorf "completion(): %s= is not supported natively" (string option))))
      (def id (string "completion-" (+ 1 (length handles))))
      (put handles id (try {:status "completed" :text ((io :query) prompt (if (= model "default") nil model))}
                        ([err] {:status "failed" :error (string err)})))
      {:id id})
    (= name "__wait__") {:items (map |(handle-snapshot handles $) (or (get args :items) []))}
    (= name "__status__") (handle-snapshot handles (get args :item))
    (= name "__cancel__") {:cancelled false}
    (string/has-prefix? "__" name) (error (string "Unknown tool from py runtime: " name))
    (let [tools (io :tools)]
      (when (and tools (not (index-of name tools)))
        (error (string "Tool is not available in this session: " name)))
      (def args (cond
                  (dictionary? args) args
                  (and (string? args) (= name "edit")) {:input args}
                  (nil? args) {}
                  (error (string "tool." name "(...) expects a dict of arguments"))))
      (tool-text ((io :tool) name args)))))

(defn omp-eval-py
  "OMP's eval of one py cell: args {:code :timeout :reset :title} (title is the transcript's),
  io {:py (fn [code timeout-ms reset] native reply) :py-reply (fn [call reply-json] native
  reply)} and the bridge's io (omp-eval-py-bridge). Returns OMP's result text, or {:content
  blocks} with the cell's images (attachments); a failed, timed-out or cancelled cell raises its
  text, as OMP marks it an error."
  [args io]
  (def [seconds notice] (omp-eval-timeout (args :timeout)))
  (var native ((io :py) (args :code) (math/round (* 1000 seconds)) (truthy? (args :reset))))
  # Bridge calls: each answered, then the cell goes on.
  (while (string/has-prefix? "call " native)
    (def newline (string/find "\n" native))
    (def call (string/slice native 5 newline))
    (def answer (try (let [request (json-decode (string/slice native (+ 1 newline)))]
                       {:ok true :value (omp-eval-py-bridge request io)})
                  ([err] {:ok false :error (string err)})))
    (set native ((io :py-reply) call (json-encode answer))))
  (def reply (reply-of native))
  (def status (reply :status))
  # OMP's sink: the timeout/kill annotation opens the output, a restart notice leads the body.
  (def annotation
    (case status
      "timeout" (string "timed out after " seconds "s"
                        (if (reply :killed) "; kernel killed, state gone" "; kernel interrupted, state kept"))
      "cancelled" (when (reply :killed) "interrupted; kernel killed, state gone")
      "died" "kernel died mid-cell; completion uncertain, not replayed"))
  (def output (string/trim (string (if annotation (string "[" annotation "]\n") "")
                                   (if (reply :restarted) "[Python kernel restarted; earlier state gone]\n" "")
                                   (reply :output))))
  (def images (reply :images))
  (def aborted (index-of status ["timeout" "cancelled" "died"]))
  (def leading (if aborted (if (empty? output) "[aborted]" output) output))
  (def trailing (if (= status "error") "[exit code 1]" ""))
  (def logs (if (zero? (reply :logged)) ""
              (log-block (reply :logs) (reply :logged)
                         (- log-budget (if notice (+ 2 (length notice)) 0)
                            (if (empty? leading) 0 (+ 2 (length leading)))
                            (if (empty? trailing) 0 (+ 2 (length trailing)))))))
  (def joined (string/join (filter |(not (empty? $)) [leading logs trailing]) "\n\n"))
  (def text (cond
              (not= status "ok") joined
              (not (empty? joined)) joined
              (not (empty? images)) (string/format "(%d image%s; no text output)" (length images)
                                                   (if (= 1 (length images)) "" "s"))
              "(no output)"))
  (def text (if notice (string notice "\n\n" text) text))
  (cond
    (not= status "ok") (error text)
    (empty? images) text
    {:content [{:type "text" :text text} ;(map |{:type "image" :attachment $} images)]}))

(def omp-eval-py-description
  `Python (language "py"): a persistent kernel on the user's Python, one per session (a plain Python subprocess, not IPython: no get_ipython(), obj?, or %matplotlib); top-level state persists between py cells. Magics like %pip, %load, %time and !cmd are rewritten to Python. Top-level await works; so does asyncio.run(…), but its coroutine runs on a worker thread. The trailing expression's value is printed. A py cell without timeout stops after 30s (at most 290s); pass a larger timeout for slow work; a timed-out cell is interrupted and the kernel keeps its state. On error, retry only the failed step; earlier steps may have taken effect. Printing an image or figure attaches it. reset: true restarts only the Python kernel. NEVER repeat successful setup; a kernel-loss notice means reload setup.
Python prelude (kwargs; await marks async helpers, the rest are sync):
print(value, ...)  log(message)  phase(title)  env(key?, value?)
read(path, offset?, limit?)  write(path, content)
wait(handles, timeout?=None, raise_errors?=True) — agent/completion barrier, ordered results; raise_errors=False retains failures.
await tool.<name>(args) — session tool; args is its parameter object (same tools and permissions as a direct call)
sh(command, timeout?) — runs to completion; returns stdout+stderr; non-zero exit raises ShellError (.exit_code, .output); each call starts in the session cwd
agent(prompt, agent?=, label?=, model?=) — a subagent (it runs to completion within the cell); completion(prompt, model?=) — one model call; both return handles for wait()`)

(defn omp-eval-python
  "The Python interpreter py cells run on, for a session rooted at root with OMP's
  settings: python.interpreter when set, else python3 from the project's virtualenv or PATH
  (resolved as language servers are); nil when Python eval is off (eval.py false, PI_PY=0)
  or no interpreter resolves."
  [root settings]
  (def env (os/getenv "PI_PY"))
  (def enabled (if (and env (not (empty? env)))
                 (not (index-of (string/ascii-lower env) ["0" "false" "no" "off"]))
                 (not= false (setting settings "eval.py"))))
  (def configured (string/trim (string (or (setting settings "python.interpreter") ""))))
  (when enabled
    (lsp-resolve-command (if (empty? configured) "python3" configured) root)))

(defn omp-eval-env-passthrough
  "OMP's eval.envPassthrough.names/prefixes from settings, as the session's :python-env:
  variables the kernel inherits beyond OMP's allowlist (provider API keys stay blocked)."
  [settings]
  (defn listed [path]
    (def v (setting settings path))
    (if (indexed? v) (filter string? v) []))
  {:names (listed "eval.envPassthrough.names") :prefixes (listed "eval.envPassthrough.prefixes")})

(defn omp-eval-py-runner
  "The model tool's py runner: runs the call's cell function in the session through evaluate
  (fn [source timeout-seconds] text) and returns its result, its images taken by attachment.
  The cell's bridged tool calls run as the model's would: under edit-mode and the web search
  options, limited to the session's tools ((tools) -> names, when given)."
  [evaluate attachment &named edit-mode tools web-search]
  (fn [args]
    # The kernel keeps the call's timeout itself (kernel.odin), pausing it while a bridged
    # call runs; the cell's own deadline is the native cap, which bounds both.
    (omp-tool-unwrap (evaluate (string/format "(with-dyns [:omp-edit-mode %j :omp-web-search '%j] (omp-tool-envelope (py %j :timeout %j :reset %j :tools %j)))"
                                              (or edit-mode :replace) (or web-search {})
                                              (args :code) (args :timeout) (truthy? (args :reset))
                                              (when tools (sort (map string (tools)))))
                               300)
                     attachment)))
