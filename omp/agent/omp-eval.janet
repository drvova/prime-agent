# OMP's eval tool for Python (packages/coding-agent/src/tools/eval.ts, eval/py): one contract
# beside the Janet eval. A py cell runs in the session's persistent Python kernel, which the
# host owns natively (kernel.odin: OMP's runner.py on the user's Python, one per session,
# a command's authority, so :shell access only); here are the call's contract, its timeout
# rules and OMP's result text. The cell function `py` (agent/cell-api.janet) runs it on the
# session's capabilities, and the model's eval tool (eval-tool, agent/loop.janet) runs
# that function in the session, so the same code serves cells and the model.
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
  (def [status count restarted killed images] (string/split " " (string/slice text 0 newline)))
  {:status status :count (scan-number count) :restarted (= restarted "1") :killed (= killed "1")
   :images (if (= images "-") [] (map scan-number (string/split "," images)))
   :output (string/slice text (+ 1 newline))})

(defn omp-eval-py
  "OMP's eval of one py cell: args {:code :timeout :reset :title} (title is the transcript's),
  io {:py (fn [code timeout-ms reset] native reply)}. Returns OMP's result text, or
  {:content blocks} with the cell's images (attachments); a failed, timed-out or cancelled cell
  raises its text, as OMP marks it an error."
  [args io]
  (def [seconds notice] (omp-eval-timeout (args :timeout)))
  (def reply (reply-of ((io :py) (args :code) (math/round (* 1000 seconds)) (truthy? (args :reset)))))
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
  (def text (cond
              aborted (if (empty? output) "[aborted]" output)
              (= status "error") (string/join (filter |(not (empty? $)) [output "[exit code 1]"]) "\n\n")
              (not (empty? output)) output
              (not (empty? images)) (string/format "(%d image%s; no text output)" (length images)
                                                   (if (= 1 (length images)) "" "s"))
              "(no output)"))
  (def text (if notice (string notice "\n\n" text) text))
  (cond
    (not= status "ok") (error text)
    (empty? images) text
    {:content [{:type "text" :text text} ;(map |{:type "image" :attachment $} images)]}))

(def omp-eval-py-description
  `Python (language "py"): a persistent kernel on the user's Python, one per session (a plain Python subprocess, not IPython: no get_ipython(), obj?, or %matplotlib); top-level state persists between py cells. Magics like %pip, %load, %time and !cmd are rewritten to Python. Top-level await works; so does asyncio.run(…), but its coroutine runs on a worker thread. The trailing expression's value is printed. A py cell without timeout stops after 30s (at most 290s); pass a larger timeout for slow work; a timed-out cell is interrupted and the kernel keeps its state. On error, retry only the failed step; earlier steps may have taken effect. Printing an image or figure attaches it. reset: true restarts only the Python kernel. NEVER repeat successful setup; a kernel-loss notice means reload setup.`)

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

(defn omp-eval-py-runner
  "The model tool's py runner: runs the call's cell function in the session through evaluate
  (fn [source timeout-seconds] text) and returns its result, its images taken by attachment."
  [evaluate attachment]
  (fn [args]
    (def [seconds] (omp-eval-timeout (args :timeout)))
    # The cell's deadline leaves room for the kernel's interrupt grace (kernel.odin).
    (omp-tool-unwrap (evaluate (string/format "(omp-tool-envelope (py %j :timeout %j :reset %j))"
                                              (args :code) (args :timeout) (truthy? (args :reset)))
                               (+ seconds 10))
                     attachment)))
