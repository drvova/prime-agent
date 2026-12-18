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
    # OMP's prelude and its bridge: helpers reach the session's tools and capabilities
    # through the same functions and native policy as the model's tool calls.
    (os/setenv "OPENAI_API_KEY" "sk-hidden")
    (os/setenv "OMP_EVAL_PASSED" "passed")
    (os/setenv "OMP_EVAL_HIDDEN" "hidden")
    (def spawned @[])
    (def b (open-eval-session :timeout 60
                              :limits {:root root :access :shell :python python
                                       :python-env {:names ["OMP_EVAL_PASSED"] :prefixes []}}
                              :handlers {"rlm-query" (fn [[prompt] _] (string "answer to " prompt))
                                         "rlm-spawn" (fn [[tasks] _]
                                                       (def rows (json-decode tasks))
                                                       (array/concat spawned rows)
                                                       (json-encode (map |{:name ($ :name) :status "done"
                                                                           :answer (string "child did " ($ :prompt))} rows)))}))
    (def bridged (session-evaluator b))
    (defn brun [code &opt timeout tools]
      (protect (bridged (string/format "(py %j :timeout %j :tools %j)" code timeout tools) 120)))
    (defer (close-eval-session b)
      # OMP's filterEnv: provider keys and unlisted variables stay out; passthrough names come in.
      (assert (deep= [true "None passed None"]
                     (brun "import os\nprint(os.environ.get('OPENAI_API_KEY'), os.environ.get('OMP_EVAL_PASSED'), os.environ.get('OMP_EVAL_HIDDEN'))")))
      (assert (deep= [true "True"] (brun "print('PATH' in os.environ)")))
      # write() inside the root goes through the session's native write; read() is local.
      (assert (deep= [true "hello"] (brun "write('made/out.txt', 'hello')\nprint(read('made/out.txt'))")))
      (assert (= "hello" (string (slurp (string root "/made/out.txt")))))
      (def outside (string root "-outside.txt"))
      (assert (deep= [true "x"] (brun (string/format "write(%j, 'x')\nprint(read(%j))" outside outside))))
      (os/rm outside)
      # sh(): the session's command capability; a non-zero exit raises ShellError.
      (assert (deep= [true "'hi\\n'"] (brun "print(repr(sh('echo hi')))")))
      (def [ok failed] (brun "try:\n    sh('echo oops; exit 3')\nexcept ShellError as e:\n    print(e.exit_code, e.output.strip())"))
      (assert (and ok (= "3 oops" failed)) failed)
      # Bridged time does not count against the cell's timeout (OMP pauses it).
      (assert (deep= [true "slept"] (brun "print(sh('sleep 2; echo slept').strip())" 1)))
      # tool.<name>(...): the session's tools; their refusals are the native policy's.
      (def [ok listing] (brun "r = await tool.read({'path': 'helper.py'})\nprint(r)"))
      (assert (and ok (string/find "VALUE = 7" listing)) listing)
      (def [ok echoed] (brun "print(await tool.bash(command='echo bridged'))"))
      (assert (and ok (string/find "bridged" echoed)) echoed)
      # Concurrent calls from several threads queue and are answered one at a time.
      (def [ok both] (brun "import asyncio\nrs = await asyncio.gather(tool.bash(command='echo one'), tool.bash(command='echo two'))\nprint(['one' in rs[0], 'two' in rs[1]])"))
      (assert (and ok (= "[True, True]" both)) both)
      (def [ok refused] (brun "await tool.write(path='/etc/omp-eval-test', content='x')"))
      (assert (and (not ok) (string/find "outside the session root" refused)) refused)
      (def [ok unknown] (brun "await tool.nope()"))
      (assert (and (not ok) (string/find "Unknown tool from py runtime: nope" unknown)) unknown)
      (def [ok limited] (brun "await tool.bash(command='true')" nil @["read"]))
      (assert (and (not ok) (string/find "not available in this session: bash" limited)) limited)
      # log(): OMP's log block after the output; phase() is display only.
      (assert (deep= [true "done\n\nlog():\nstep one\nstep two"]
                     (brun "phase('work')\nlog('step one')\nlog('step two')\nprint('done')")))
      (def [ok logged-error] (brun "log('before')\n1/0"))
      (assert (and (not ok) (string/find "ZeroDivisionError" logged-error)
                   (string/has-suffix? "\n\nlog():\nbefore\n\n[exit code 1]" logged-error)) logged-error)
      # agent() and completion(): the session's subagents and model queries, as handles.
      (assert (deep= [true "['answer to hi', 'child did look around']"]
                     (brun "c = completion('hi')\na = agent('look around', agent='scout')\nprint(wait([c, a]))")))
      (assert (= "scout" ((first spawned) :agent)))
      (def [ok pool] (brun "workpool('task')"))
      (assert (and (not ok) (string/find "workpool() is not available natively" pool)) pool)
      # A bridge reply with no call waiting is refused; so is either op on an untrusted turn.
      (assert (string/find "no Python bridge call is waiting" ((eval-cell b `(cap/call "py-reply" "1" "{}")`) :error)))
      (put b :untrusted true)
      (assert (string/find "untrusted turn" ((eval-cell b `(cap/call "py-reply" "1" "{}")`) :error)))
      (put b :untrusted false))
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
