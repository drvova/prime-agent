# Debug adapters (agent/dap.janet): the adapter registry and launch selection; the client
# against a fixture adapter (tests/fixtures/dap-adapter.janet) run as a native helper,
# through every action with OMP's texts, errors, cancellation and cleanup; the debug tool
# in a :shell agent; and, when lldb-dap and a C compiler are on PATH (e.g. `nix shell
# nixpkgs#lldb nixpkgs#clang`), a smoke test against lldb-dap.

(def tmp (or (os/getenv "TMPDIR") "/tmp"))
(defn fresh-dir [name]
  (def dir (string tmp "/omp-dap-" name "-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
  (os/mkdir dir)
  (os/realpath dir))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))
(defn has? [text part] (truthy? (string/find part text)))
(defn raises [f] (try (do (f) nil) ([err] (string err))))

(def bin (os/getenv "OMP_BIN"))
(def here (os/cwd))
(def adapter-args [(string here "/agent/json.janet") (string here "/tests/fixtures/dap-adapter.janet")])

# --- formats -------------------------------------------------------------------------------

(assert (= "Session debug-1\nAdapter: gdb\nStatus: stopped\nCWD: /p\nProgram: /p/a\nStop reason: breakpoint\nFrame: main\nLocation: /p/a.c:3:1\nExit code: 0"
           (string/join (dap-snapshot-lines {:id "debug-1" :adapter "gdb" :status "stopped" :cwd "/p" :program "/p/a"
                                             :stopReason "breakpoint" :frameName "main" :source {:path "/p/a.c"} :line 3 :column 1
                                             :exitCode 0}) "\n")))
(assert (has? (string/join (dap-snapshot-lines {:id "d" :adapter "a" :status "configuring" :cwd "/" :needsConfigurationDone true}) "\n")
              "Configuration: pending configurationDone; set breakpoints, then continue."))
(assert (= "Breakpoints for /a.c:\n- line 3: verified if x > 1\n- line 9: pending (no code)"
           (dap-format-breakpoints "/a.c" [{:line 3 :verified true :condition "x > 1"} {:line 9 :message "no code"}])))
(assert (= "Breakpoints for /a.c:\n(none)" (dap-format-breakpoints "/a.c" [])))
(assert (= "Stack trace:\n- #7 f @ <unknown>:2:4" (dap-format-stack-frames [{:id 7 :name "f" :line 2 :column 4}])))
(assert (= "Variables:\n- x = 1 (int)\n- p = {...} [ref=5]"
           (dap-format-variables [{:name "x" :value "1" :type "int" :variablesReference 0} {:name "p" :value "{...}" :variablesReference 5}])))
(assert (= "Scopes:\n- Locals: ref=10, expensive=no, hint=locals" (dap-format-scopes [{:name "Locals" :variablesReference 10 :presentationHint "locals"}])))
(assert (= "Result: 3\nType: int" (dap-format-evaluation {:result "3" :type "int" :variablesReference 0})))
(assert (= (string "Modules:\nID  Name  Path  Symbols  Range\n--  ----  ----  -------  -----\n1   libc  /l" (string/repeat " " 18))
           (dap-format-modules [{:id 1 :name "libc" :path "/l"}])))
(assert (= "No debug sessions." (dap-format-sessions [])))
(assert (= "Session s\nAdapter: a\nStatus: running\nCWD: /\nProgram is still running after 5s. Use pause to interrupt and inspect state."
           (dap-outcome-text {:snapshot {:id "s" :adapter "a" :status "running" :cwd "/"} :timed-out true} 5 "Continue")))

# --- registry ------------------------------------------------------------------------------

(def home (fresh-dir "home"))
(def agent-dir (string home "/agent"))
(os/mkdir agent-dir)
(def project (fresh-dir "project"))
(def nobin (fresh-dir "nobin"))
(defer (each d [home project nobin] (remove-tree d))
  (def defaults ((dap-load-config project :home home :agent-dir agent-dir) :adapters))
  (each name ["gdb" "lldb-dap" "codelldb" "debugpy" "dlv" "js-debug-adapter" "netcoredbg" "rdbg"]
    (assert (defaults name) name))
  (assert (= "socket" (get-in defaults ["dlv" :connectMode])))
  (assert (deep= @["-m" "debugpy.adapter"] (get-in defaults ["debugpy" :args])))
  (assert (= true (get-in defaults ["debugpy" :launchDefaults "stopOnEntry"])))
  # A project file adds an adapter and overrides a default's fields, merging its launch defaults.
  (spit (string project "/dap.json")
        (json-encode {:adapters {:toy {:command bin :args adapter-args :fileTypes [".TOY"] :rootMarkers ["toy.json"]
                                       :launchDefaults {:request "launch" :stopOnEntry true}}
                                 :debugpy {:launchDefaults {:justMyCode true}}
                                 :broken {:args ["x"]}}}))
  (spit (string agent-dir "/dap.yml") "adapters:\n  gdb:\n    args: [\"-i\", \"dap\", \"-q\"]\n")
  (def loaded (dap-load-config project :home home :agent-dir agent-dir))
  (def configs (loaded :adapters))
  (assert (deep= @["Ignoring invalid DAP adapter config: broken"] (loaded :errors)) (string/format "%q" (loaded :errors)))
  (assert (deep= @[".toy"] (get-in configs ["toy" :fileTypes])) "file types are lowercased")
  (assert (deep= @{"request" "launch" "justMyCode" true "stopOnEntry" true} (get-in configs ["debugpy" :launchDefaults])))
  (assert (deep= @["-i" "dap" "-q"] (get-in configs ["gdb" :args])) "the user's file applies too")
  (spit (string project "/prog.toy") "set x 1\nprint hello\nset y 2\nprint after\nspin\nexit 3\n")
  (def prog (string project "/prog.toy"))
  (let [[kind adapter] (dap-select-launch-adapter prog project nil :file configs)]
    (assert (= :adapter kind))
    (assert (= "toy" (adapter :name)))
    (assert (= bin (adapter :resolved))))
  # Without the commands on PATH: a configured adapter is reported unavailable; nothing at all is :none.
  (def path (os/getenv "PATH"))
  (os/setenv "PATH" nobin)
  (defer (os/setenv "PATH" path)
    (assert (deep= [:unavailable "debugpy" "python"] (dap-select-launch-adapter (string project "/x.py") project nil :file configs)))
    (assert (deep= [:none] (dap-select-launch-adapter (string project "/x.unknown") project nil :file configs)))
    (assert (deep= [:unavailable "gdb" "gdb"] (dap-select-launch-adapter (string project "/x.unknown") project "gdb" :file configs)))
    (assert (= "toy" ((dap-select-attach-adapter project "toy" {} configs) :name)))
    (assert (= "toy" ((dap-select-attach-adapter project nil {:pid 1} configs) :name)) "the only adapter available"))

  # --- client ------------------------------------------------------------------------------

  (spit (string project "/toy.json") "{}")
  (def dap (new-dap :home home :agent-dir agent-dir))
  (defn op [args &opt cancel] (dap-operation dap project args 60 cancel))
  (defer (dap-close dap)
    (assert (= "No active debug session. Launch or attach first." (raises |(op {:action "threads"}))))
    (assert (= "No debug session to terminate." (op {:action "terminate"})))
    (assert (= "program is required for launch" (raises |(op {:action "launch"}))))
    (assert (= "launch program resolves to a directory: ./. Pass an executable file path or choose an adapter that supports package directories."
               (raises |(op {:action "launch" :program "." :adapter "toy"}))))
    (def missing (raises |(op {:action "launch" :program "gone.toy"})))
    (assert (= (string "program not found: " project "/gone.toy") missing) missing)
    (assert (= "No debug sessions." (op {:action "sessions"})) "a failed launch leaves no session")
    (assert (has? (raises |(op {:action "launch" :program "prog.toy" :adapter "nope"})) "No debugger adapter available") "unknown adapter")

    (def launched (op {:action "launch" :program "prog.toy"}))
    (assert (= (string "Session debug-2\nAdapter: toy\nStatus: stopped\nCWD: " project "\nProgram: " prog
                       "\nStop reason: entry\nFrame: main\nLocation: " prog ":1:1")
               launched) launched)
    (assert (= "Debug session debug-2 is still active. Terminate it before launching another."
               (raises |(op {:action "launch" :program "prog.toy"}))))
    (assert (= (string "Breakpoints for " prog ":\n- line 3: verified") (op {:action "set_breakpoint" :file "prog.toy" :line 3})))
    (assert (= (string "Breakpoints for " prog ":\n- line 3: verified\n- line 99: pending (line out of range)")
               (op {:action "set_breakpoint" :file "prog.toy" :line 99})))
    (assert (= (string "Breakpoints for " prog ":\n- line 3: verified") (op {:action "remove_breakpoint" :file "prog.toy" :line 99})))
    (assert (= "set_breakpoint requires file+line or function" (raises |(op {:action "set_breakpoint" :file "prog.toy"}))))
    (assert (= "Function breakpoints:\n- main: pending (no functions in toy)" (op {:action "set_breakpoint" :function "main"})))
    (assert (= "Function breakpoints:\n(none)" (op {:action "remove_breakpoint" :function "main"})))
    (def continued (op {:action "continue"}))
    (assert (string/has-suffix? (string "\nContinue stopped at " prog ":3:1.") continued) continued)
    (assert (has? continued "Stop reason: breakpoint") continued)
    (assert (= "Threads:\n- 1: main" (op {:action "threads"})))
    (assert (= (string "Stack trace:\n- #1 main @ " prog ":3:1") (op {:action "stack_trace"})))
    (assert (= "Scopes:\n- Locals: ref=1000, expensive=no" (op {:action "scopes"})))
    (assert (= "Variables:\n- x = 1 (str)" (op {:action "variables" :scope_id 1000})))
    (assert (= "variables requires variable_ref or scope_id" (raises |(op {:action "variables"}))))
    (assert (= "Result: 1\nType: str" (op {:action "evaluate" :expression "x"})))
    (assert (= "cannot evaluate nope" (raises |(op {:action "evaluate" :expression "nope"}))))
    (assert (= (string "Loaded sources:\n- " prog) (op {:action "loaded_sources"})))
    (assert (= "Current adapter does not support module introspection" (raises |(op {:action "modules"}))))
    (assert (= "threads response:\n{\n  \"threads\": [\n    {\n      \"id\": 1,\n      \"name\": \"main\"\n    }\n  ]\n}"
               (op {:action "custom_request" :command "threads"})))
    (assert (string/has-suffix? (string "Step over stopped at " prog ":4:1.") (op {:action "step_over"})))
    (assert (= "hello\n" (op {:action "output"})))
    # Running on: the call returns at its timeout, still running; pause stops it.
    (def started (os/clock :monotonic))
    (def running (op {:action "continue" :timeout 5}))
    (assert (string/has-suffix? "Program is still running after 5s. Use pause to interrupt and inspect state." running) running)
    (assert (< (- (os/clock :monotonic) started) 8))
    (def paused (op {:action "pause"}))
    (assert (string/has-suffix? (string "Stop reason: pause\nFrame: main\nLocation: " prog ":5:1\nProgram paused.") paused) paused)
    # A cancelled call stops waiting at once.
    (def cancel @{:cancelled false})
    (ev/spawn (ev/sleep 0.3) (put cancel :cancelled true))
    (def cancel-started (os/clock :monotonic))
    (assert (= "cancelled" (raises |(op {:action "continue"} cancel))))
    (assert (< (- (os/clock :monotonic) cancel-started) 3) "the cancel ended the wait")
    (op {:action "pause"})
    (assert (string/has-suffix? (string "Step in stopped at " prog ":6:1.") (op {:action "step_in"})))
    (def ended (op {:action "continue"}))
    (assert (string/has-suffix? "Exit code: 3\nProgram terminated with exit code 3." ended) ended)
    (assert (= (string "debug-2: terminated\n  adapter=toy\n  cwd=" project "\n  program=" prog) (op {:action "sessions"})))
    (def terminated (op {:action "terminate"}))
    (assert (string/has-suffix? "Debug session terminated." terminated) terminated)
    (assert (= "No debug sessions." (op {:action "sessions"})))
    # The adapter's reverse requests are refused; a running program is ended with the session.
    (assert (has? (op {:action "launch" :program "prog.toy" :args ["--ask-terminal"]}) "Status: stopped"))
    (assert (= "Result: runInTerminal is not supported by this client" (op {:action "evaluate" :expression "__terminal"})))
    (def process (get-in dap [:sessions "debug-3" :process]))
    (assert process))
  (assert (empty? (dap :order)) "dap-close ended every session")

  # --- the tool in an agent ----------------------------------------------------------------

  (def registry (standard-registry))
  (def shell-agent (open-agent {:registry registry :provider :none :model "m" :root project :access :shell
                                :system "test" :agents []}))
  (defer ((shell-agent :close))
    (def tools (get-in shell-agent [:agent :tools]))
    (assert (tools "debug") "a :shell agent has the debug tool")
    (assert (= dap-description (get-in tools ["debug" :description])))
    (def said ((get-in tools ["debug" :run]) {:action "launch" :program "prog.toy" :args ["a"]}))
    (assert (has? said "Stop reason: entry") said)
    (assert (= "Threads:\n- 1: main" ((get-in tools ["debug" :run]) {:action "threads"})))
    (def cell (eval-in-session (shell-agent :session) `(tool/debug "evaluate" :expression "x")`))
    (assert (string/has-prefix? "cannot evaluate x" (cell :error)) (string/format "%q" cell))
    (assert (has? ((get-in tools ["debug" :run]) {:action "terminate"}) "Debug session terminated.")))
  (def write-agent (open-agent {:registry registry :provider :none :model "m" :root project :access :write
                                :system "test" :agents []}))
  (defer ((write-agent :close))
    (assert (nil? (get-in write-agent [:agent :tools "debug"])) "no debug tool without :shell")
    (def refused (eval-in-session (write-agent :session) `(tool/debug "sessions")`))
    (assert (= "unknown capability request" (refused :error)) (string/format "%q" refused)))

  # --- smoke test: lldb-dap ------------------------------------------------------------------

  (def lldb (lsp-resolve-command "lldb-dap" project))
  (def cc (or (lsp-resolve-command "cc" project) (lsp-resolve-command "clang" project)))
  (if (and lldb cc)
    (do
      (spit (string project "/hello.c") "#include <stdio.h>\nint main(void) {\n  int answer = 41;\n  answer += 1;\n  printf(\"%d\\n\", answer);\n  return 0;\n}\n")
      (def compiled (os/execute [cc "-g" "-O0" "-o" (string project "/hello") (string project "/hello.c")] :p))
      (assert (zero? compiled) "cc failed")
      (def real (new-dap :home home :agent-dir agent-dir))
      (defn run [args] (dap-operation real project args 120))
      (defer (dap-close real)
        (def started (run {:action "launch" :program "hello" :adapter "lldb-dap"}))
        (assert (has? started "Adapter: lldb-dap") started)
        (def bp (run {:action "set_breakpoint" :file "hello.c" :line 4}))
        (assert (has? bp "- line 4: verified") bp)
        (def stopped (run {:action "continue"}))
        (assert (has? stopped "hello.c:4") stopped)
        (def frames (run {:action "stack_trace"}))
        (assert (has? frames "main") frames)
        (def scopes (run {:action "scopes"}))
        (def ref (scan-number ((peg/match ~(* (thru "ref=") (<- :d+)) scopes) 0)))
        (def vars (run {:action "variables" :scope_id ref}))
        (assert (has? vars "answer = 41") vars)
        (def evaluated (run {:action "evaluate" :expression "answer + 1"}))
        (assert (and (has? evaluated "Result: ") (has? evaluated "42")) evaluated)
        (def ended (run {:action "continue"}))
        (assert (has? ended "Program terminated") ended)
        (assert (has? (run {:action "output"}) "42"))
        (run {:action "terminate"}))
      (print "lldb-dap smoke test passed"))
    (print "lldb-dap or a C compiler not on PATH: smoke test skipped")))

(print "DAP fixtures passed")
