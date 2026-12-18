# OMP's Python eval (agent/omp-eval.janet, kernel.odin): a persistent kernel per session on
# the user's python3, run natively with a command's authority; skipped without python3.

# Pure parts first: the timeout rules.
(assert (deep= [30 nil] (omp-eval-timeout nil)))
(assert (deep= [5 nil] (omp-eval-timeout 5)))
(assert (deep= [290 nil] (omp-eval-timeout 0)) "0 is the ceiling")
(assert (deep= [1 "[timeout clamped: 0.2s → 1s]"] (omp-eval-timeout 0.2)))
(assert (deep= [290 "[timeout clamped: 3600s → 290s]"] (omp-eval-timeout 3600)))

(def python (lsp-resolve-command "python3" "/"))
(if (nil? python)
  (print "eval-python: python3 not found, skipped")
  (do
    (def root (string "/tmp/omp-eval-python-" (os/getpid)))
    (os/mkdir root)
    (spit (string root "/helper.py") "VALUE = 7\n")
    (def png-hex "89504e470d0a1a0a0000000d4948445200000001000000010806000000")
    (defn session-with [access &opt py]
      (open-eval-session :timeout 60 :limits {:root root :access access :python (or py python)}))
    (def s (session-with :shell))
    (def evaluate (session-evaluator s))
    (defn run [code &opt timeout reset]
      (def [ok value] (protect (evaluate (string/format "(py %j :timeout %j :reset %j)" code timeout reset)
                                         (+ 10 (or timeout 30)))))
      [ok value])
    (defer (close-eval-session s)
      # State persists between cells; the trailing expression is echoed; cwd is the root.
      (assert (deep= [true "(no output)"] (run "x = 40")))
      (assert (deep= [true "42"] (run "x + 2")))
      (assert (deep= [true "hi\n7"] (run "print('hi')\nimport helper\nhelper.VALUE")) "the root is importable")
      (def [_ cwd] (run "import os; os.getcwd()"))
      (assert (string/find "omp-eval-python-" cwd) cwd)
      (assert (deep= [true "out\nerr"] (run "import sys\nprint('out')\nprint('err', file=sys.stderr)")))
      # Magics and shell lines are the runner's (OMP's runner.py, verbatim).
      (def [ok shell] (run "!echo from-shell"))
      (assert (and ok (string/find "from-shell" shell)) shell)
      # An exception: the traceback, then OMP's exit-code notice; the kernel keeps its state.
      (def [ok failure] (run "def f():\n    raise ValueError('bad thing')\nf()"))
      (assert (not ok))
      (assert (string/find "ValueError: bad thing" failure) failure)
      (assert (string/has-suffix? "\n\n[exit code 1]" failure) failure)
      (assert (not (string/find "omp-python-runner" failure)) "runner frames are not shown")
      (assert (deep= [true "40"] (run "x")))
      (def [ok syntax] (run "def ("))
      (assert (and (not ok) (string/find "SyntaxError" syntax)) syntax)
      # A timeout interrupts the cell; the kernel and its state stay.
      (def [ok slow] (run "import time\nprint('started', flush=True)\ntime.sleep(30)" 1))
      (assert (not ok))
      (assert (string/has-prefix? "[timed out after 1s; kernel interrupted, state kept]" slow) slow)
      (assert (string/find "started" slow) slow)
      (assert (deep= [true "40"] (run "x")) "an interrupted cell keeps the kernel")
      # A cell that ignores the interrupt is killed after the grace; the next cell says so.
      (def [ok stuck] (run "import signal, time\nsignal.signal(signal.SIGINT, signal.SIG_IGN)\nwhile True:\n    try:\n        time.sleep(0.1)\n    except BaseException:\n        pass" 1))
      (assert (and (not ok) (string/find "kernel killed, state gone" stuck)) stuck)
      (def [ok fresh] (run "'x' in globals()"))
      (assert (and ok (string/has-prefix? "[Python kernel restarted; earlier state gone]" fresh)) fresh)
      (assert (string/has-suffix? "False" fresh) fresh)
      # A kernel that exits mid-cell.
      (def [ok died] (run "import os; os._exit(0)"))
      (assert (and (not ok) (string/has-prefix? "[kernel died mid-cell" died)) died)
      # reset: a fresh kernel without the loss notice.
      (run "y = 1")
      (assert (deep= [true "False"] (run "'y' in globals()" nil true)))
      # Images: printed images attach as image blocks (attachments).
      (def tools @{})
      (define-tool tools (eval-tool evaluate :languages [["py" "Python" omp-eval-py-description
                                                           (omp-eval-py-runner evaluate |(native/session-attachment (s :id) $))]]))
      (defn call [args] (run-tool tools {:id "c" :name "eval" :arguments args}))
      (def shown (call {:language "py" :code (string "class P:\n    def _repr_png_(self):\n        return bytes.fromhex('" png-hex "')\nP()")}))
      (assert (not (shown :error)) (string/format "%j" shown))
      (assert (= :image (get-in shown [:content 1 :type])) (string/format "%j" shown))
      (assert (= "image/png" (get-in shown [:content 1 :mime])))
      # The tool: Janet stays the default language; py through the same contract.
      (assert (= "3" (get-in (call {:code "(+ 1 2)"}) [:content 0 :text])))
      (assert (= "6" (get-in (call {:language "py" :code "2 * 3"}) [:content 0 :text])))
      (def clamped (call {:language "py" :code "1" :timeout 9999}))
      (assert (= "[timeout clamped: 9999s → 290s]\n\n1" (get-in clamped [:content 0 :text])))
      (assert ((call {:language "py" :code "1/0"}) :error))
      (assert ((call {:language "js" :code "1"}) :error) "only the offered languages"))
    # Access: py cells are commands; read access, untrusted turns and sessions without a
    # Python are refused natively.
    (def reader (session-with :read))
    (assert (string/find "may not run commands" ((eval-cell reader `(py "1")`) :error)))
    (close-eval-session reader)
    (def shell (open-eval-session :timeout 10 :limits {:root "/tmp" :access :shell}))
    (assert (string/find "no Python kernel" ((eval-cell shell `(py "1")`) :error)))
    (put shell :untrusted true)
    (assert (string/find "untrusted turn" ((eval-cell shell `(py "1")`) :error)))
    (close-eval-session shell)
    (assert (fails? |(native/session-open @[] {:root "/tmp" :access :shell :python "python3"})) "an absolute interpreter")
    (def missing (session-with :shell "/nonexistent/python3"))
    (assert (string/find "cannot start" ((eval-cell missing `(py "1")`) :error)))
    (close-eval-session missing)
    # open-agent offers py beside Janet for shell sessions only.
    (defn offered [access]
      (def a (open-agent {:registry (standard-registry) :provider :openai :model "m" :root "/tmp" :access access}))
      (defer ((a :close))
        (get-in (find |(= "eval" ($ :name)) (tool-specs (get-in a [:agent :tools]))) [:parameters :properties :language :enum])))
    (assert (deep= ["janet" "py"] (offered :shell)))
    (assert (nil? (offered :write)))
    (os/execute ["rm" "-rf" root] :p)))
(print "Python eval fixtures passed")
