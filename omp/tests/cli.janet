# The command-line entry point, run as a separate host process against the loopback
# fixture server: a streamed turn on a durable session, model listing, generations, the
# daemon, and the verb table the host and Janet share.
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def data (string (or (os/getenv "TMPDIR") "/tmp") "/prime-cli-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))

# The host removed these from its own environment at startup; the child gets them explicitly.
(def child-env {"OMP_ROOT" (os/cwd) "OMP_DATA" data "OMP_TEST_KEY" "test-secret"
                "OMP_CREDENTIAL_BINDINGS" (string "OMP_TEST_KEY=" origin)
                "OMP_APPROVE_WITHOUT_TTY" "no" "HOME" data})
(defn prime-in [dir & args]
  (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` dir (os/getenv "OMP_BIN") ;args]
                      :pe (merge child-env {:out :pipe :err :pipe})))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})
(defn prime [& args] (prime-in (os/cwd) ;args))

(def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree data))
  (var ready false)
  (for attempt 0 200
    (unless ready
      (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (os/mkdir data)
  # The fixture providers, declared in OMP's models.yml; local's model is priced, so turns
  # report cost.
  (write-models-yml data origin {"local" "/v1" "overflow" "/overflow" "cell" "/cell" "script" "/script" "gate" "/gate"}
                    {"local" "\n      - id: glm\n        cost: {input: 1, output: 2, cacheRead: 0, cacheWrite: 0}"})

  # A turn streams the answer to stdout and persists the session; -c continues it.
  (def offline-registry (standard-registry))
  (define-provider offline-registry {:id :local :protocol :openai-chat :endpoint origin})
  (def offline (provider-stream offline-registry :local))
  (feed-all offline (read-fixture "openai-chat-reasoning.sse"))
  (def answer (text-of ((stream-finish offline) :content)))
  (def demo (string data "/demo"))
  (os/mkdir demo)
  (def first-run (prime-in demo "-p" "--model" "local/glm" "what" "is" "7*8?"))
  (assert (= 0 (first-run :exit)) (first-run :err))
  (assert (string/find answer (first-run :out)) (first-run :out))
  (assert (string/find "[complete; tokens" (first-run :err)) (first-run :err))
  (assert (string/find "; cost $" (first-run :err)) (first-run :err))
  (defn session-texts [path]
    (map |(text-of (get-in $ [:message :content]))
         ((session-context (read-session path)) :entries)))
  (defn sessions-of [dir] (list-sessions (data-dirs :cwd dir :env {"HOME" data})))
  (def demo-session ((first (sessions-of demo)) :path))
  (assert (= 2 (length (session-texts demo-session))))
  (assert (= "what is 7*8?" (first (session-texts demo-session))))
  (def second-run (prime-in demo "-c" "-p" "--model" "local/glm" "again"))
  (assert (= 0 (second-run :exit)) (second-run :err))
  (assert (= 4 (length (session-texts demo-session))) "the session resumes from its file")

  # Failures are reported with a non-zero exit, not a crash.
  (def refused (prime-in demo "-p" "--no-session" "--model" "overflow/m" "hi"))
  (assert (= 1 (refused :exit)))
  (assert (string/find "error" (refused :err)) (refused :err))
  (assert (= 1 ((prime-in demo "-r" "../x" "--model" "local/m" "hi") :exit)))
  (def bogus (prime "--bogus"))
  (assert (and (= 1 (bogus :exit)) (string/find "unknown flag --bogus" (bogus :err))) (bogus :err))
  (assert (string/has-prefix? "omp " ((prime "--version") :out)))

  # One verb table: the host's VERB_KINDS (main.odin, needed before Janet loads) restates
  # the client and plain verbs of agent/cli.janet `verbs`, and --help lists every verb.
  (def cli-verbs ((get (dofile "agent/cli.janet" :env (make-env (curenv))) 'verbs) :value))
  (def odin-kinds (peg/match ~{:main (* (thru "VERB_KINDS ::") (thru "{") (some (+ :pair (if-not "}\n}" 1))))
                               :pair (group (* "{\"" (<- (to "\"")) "\", ." (<- (to "}")) "}"))}
                             (slurp "main.odin")))
  (assert (deep= (sorted (map |(string ($ 0) " " (string/ascii-lower ($ 1))) odin-kinds))
                 (sorted (seq [v :in cli-verbs :unless (= :session (v :kind))] (string (v :name) " " (v :kind)))))
          (string/format "main.odin VERB_KINDS %q differs from agent/cli.janet verbs" odin-kinds))
  (def help ((prime "--help") :out))
  (each v cli-verbs (assert (string/find (string "omp " (v :name)) help) (v :name)))
  (assert (nil? (string/find "omp run" help)))

  # OMP's launch, `omp [flags] [prompt]`: print mode (implied without a terminal) through the
  # in-process daemon, on an OMP session file of the working directory.
  (def project (string data "/project"))
  (each d [project (string project "/.omp") (string project "/.omp/commands")] (os/mkdir d))
  (spit (string project "/.omp/commands/greet.md") "---\ndescription: greet someone\n---\nSay hello to $1")
  (def launched (prime-in project "-p" "--model" "script/m" "first" "words"))
  (assert (= 0 (launched :exit)) (launched :err))
  (assert (string/find "echo: first words" (launched :out)) (launched :out))
  (def dirs-here (data-dirs :cwd project :env {"HOME" data}))
  (def listed (list-sessions dirs-here))
  (assert (one? (length listed)) (string/format "%q" listed))
  (defn session-texts [path]
    (map |(text-of (get-in $ [:message :content]))
         ((session-context (read-session path)) :entries)))
  (assert (deep= @["first words" "echo: first words"] (session-texts ((first listed) :path))))
  # -c continues it; a file command expands before the model sees it.
  (def continued (prime-in project "-c" "--model" "script/m" "/greet Bob"))
  (assert (= 0 (continued :exit)) (continued :err))
  (assert (string/find "echo: Say hello to Bob" (continued :out)) (continued :out))
  (assert (one? (length (list-sessions dirs-here))))
  (assert (= 4 (length (session-texts ((first listed) :path)))))
  # -r by id prefix; /compact is a session command every client shares.
  (def compacted (prime-in project "-r" (string/slice ((first listed) :id) 0 8) "--model" "script/m" "/compact"))
  (assert (= 0 (compacted :exit)) (compacted :err))
  (assert (or (string/find "Compacted" (compacted :out)) (string/find "Nothing to compact" (compacted :out))) (compacted :out))
  (assert (= 1 ((prime-in project "-r" "ffffffff" "--model" "script/m" "x") :exit)))
  # --no-tools and --tools LIST launch (the tool list itself is checked in coding-tools).
  (assert (= 0 ((prime-in project "-p" "--no-session" "--no-tools" "--model" "script/m" "hi") :exit)))
  (assert (= 0 ((prime-in project "-p" "--no-session" "--tools" "read,bash" "--model" "script/m" "hi") :exit)))
  # A project's .mcp.json runs a command: only an entry point with shell access starts it
  # (the launch and the in-process tui with shell access; generations never).
  (def marker (string project "/mcp-started"))
  (spit (string project "/.mcp.json")
        (json-encode {:mcpServers {:probe {:command "/bin/sh" :args ["-c" (string ": > " marker "; exit 1")]}}}))
  (defn started? [] (when (os/stat marker) (os/rm marker) true))
  # The in-process tui, headless: it starts, reads Ctrl-C and exits.
  (defn tui-in [dir & args]
    (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` dir (os/getenv "OMP_BIN") "tui" "--provider" "script" "--model" "m" ;args]
                        :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
    (:write (proc :in) "\x03")
    (:close (proc :in))
    (:read (proc :out) :all)
    (def err (string (:read (proc :err) :all)))
    (assert (= 0 (os/proc-wait proc)) err))
  (assert (= 0 ((prime-in project "-p" "--no-session" "--access" "read" "--model" "script/m" "hi") :exit)))
  (assert (not (started?)) "a read-only launch started a project MCP server")
  (tui-in project "--access" "read")
  (assert (not (started?)) "a read-only tui started a project MCP server")
  (prime-in project "generations" "activate" "nope")
  (assert (not (started?)) "generations started a project MCP server")
  (prime-in project "-p" "--no-session" "--model" "script/m" "hi")
  (assert (started?) "a shell launch starts the project's MCP servers")
  (tui-in project)
  (assert (started?) "a shell tui starts the project's MCP servers")
  (os/rm (string project "/.mcp.json"))
  # JSON mode: one protocol message per line.
  (def json-run (prime-in project "-p" "--no-session" "--mode" "json" "--model" "script/m" "hi"))
  (assert (= 0 (json-run :exit)) (json-run :err))
  (assert (find |(= "done" ((json-decode $) :type)) (filter |(not (empty? $)) (string/split "\n" (json-run :out)))))
  (assert (one? (length (list-sessions dirs-here))) "--no-session writes no OMP session")

  (def models (prime "models" "--provider" "local"))
  (assert (= "glm-5.3-flash\nglm-5.3\n" (models :out)) (models :err))

  # The model's cells act on the working directory with the access the operator chose.
  (def work (string data "/work"))
  (os/mkdir work)
  (def read-only (prime-in work "-p" "--no-session" "--tools" "eval" "--model" "cell/m" "--access" "read" "go"))
  (assert (string/find "may not write" (read-only :out)) (read-only :out))
  (assert (nil? (os/stat (string work "/made.txt"))))
  (def writing (prime-in work "-p" "--no-session" "--tools" "eval" "--model" "cell/m" "--access" "write" "go"))
  (assert (= 0 (writing :exit)) (string (writing :out) (writing :err)))
  (assert (os/stat (string work "/made.txt")) (string (writing :out) (writing :err)))
  (assert (= "made" (string (slurp (string work "/made.txt")))))
  (assert (string/find "[eval]" (writing :err)) (writing :err))

  # The daemon serves turns over a user-only socket and keeps sessions alive. It runs on
  # the launch's base: models.yml's providers above, and the user's extension cells.
  (os/mkdir (string data "/.omp/agent/extensions"))
  (spit (string data "/.omp/agent/extensions/hello.janet")
        `(defcell :hello :commands [{:name "hello" :description "Say hello" :run (fn [_ _] "hi from a cell")}])`)
  (def socket (string data "/d.sock"))
  (def daemon (os/spawn [(os/getenv "OMP_BIN") "serve" "--socket" socket] :pe (merge child-env {:err :pipe})))
  (defer (do (os/proc-kill daemon) (os/proc-wait daemon))
    (var up false)
    (for attempt 0 400 (unless up (set up (truthy? (os/stat socket))) (unless up (os/sleep 0.025))))
    (assert up "daemon did not start")
    (assert (= "rw-------" (os/stat socket :permissions)))
    (assert (= :socket (os/stat socket :mode)))
    # The socket is made and checked natively: only this user's socket is connected to or
    # replaced, never another kind of file.
    (def plain-file (string data "/not-a-socket"))
    (spit plain-file "x")
    (assert (string/find "not this user's socket" (try (native/daemon-connect plain-file) ([e] e))))
    (assert (string/find "not this user's socket" (try (native/daemon-listen plain-file) ([e] e))))
    (assert (= "x" (string (slurp plain-file))) "a file in the way is left alone")
    (assert (string/find "no daemon" (try (native/daemon-connect (string data "/absent.sock")) ([e] e))))
    (defn ask [& words] (prime-in work "ask" "--socket" socket "--provider" "script" "--model" "m" "--session" "d" ;words))
    (def hello (ask "/hello"))
    (assert (string/find "hi from a cell" (hello :out)) (string (hello :out) (hello :err)))
    (def first-ask (ask "RUN:(def y 41)"))
    (assert (= 0 (first-ask :exit)) (string (first-ask :out) (first-ask :err)))
    (def second (ask "RUN:(+ y 1)"))
    (assert (string/find "saw: 42" (second :out)) (string (second :out) (second :err)))
    # The daemon session is an OMP session of its cwd: both turns are in its file.
    (def d-file (find |(= "RUN:(def y 41)" (first (session-texts ($ :path)))) (sessions-of work)))
    (assert (and d-file (= 8 (length (session-texts (d-file :path))))) "both turns are in the session file")
    # ask forwards the turn's step budget: one step is not enough for a cell and its answer;
    # the next turn without --steps has no step cap again.
    (def limited (ask "--steps" "1" "--context-budget" "50000" "RUN:(+ y 1)"))
    (assert (and (= 1 (limited :exit)) (string/find "[budget;" (limited :err))) (string (limited :out) (limited :err)))
    (assert (= 0 ((ask "RUN:(+ y 1)") :exit)))
    (def refused (daemon-request socket {:type "prompt" :session "d" :text "hi" :cwd work :provider "script" :model "m"
                                         :steps 0} (fn [_] nil)))
    (assert (and (= "error" (refused :type)) (string/find "positive integer" (refused :error))) (string/format "%q" refused))
    # A daemon turn has no default step cap: 30 tool steps and the answer complete.
    (def long-turn (ask "STEPS:30"))
    (assert (and (= 0 (long-turn :exit)) (string/find "steps: 30" (long-turn :out))) (string (long-turn :out) (long-turn :err)))
    # A budget that is not a positive integer is refused, never read as "no limit".
    (each [flag value] [["--steps" "abc"] ["--context-budget" "1e"]]
      (def bad (ask flag value "hi"))
      (assert (and (= 1 (bad :exit)) (string/find (string flag " must be a positive integer") (bad :err)))
              (string (bad :out) (bad :err))))
    (def bad-launch (prime-in work "-p" "--no-session" "--model" "script/m" "--steps" "abc" "hi"))
    (assert (and (= 1 (bad-launch :exit)) (string/find "--steps must be a positive integer" (bad-launch :err)))
            (string (bad-launch :out) (bad-launch :err)))
    (def listed-sessions (prime "sessions" "--socket" socket))
    (assert (string/has-prefix? "d  m  " (listed-sessions :out)) (listed-sessions :out))
    # A client that goes mid-turn takes the turn its prompt started with it: the session is
    # free for the next prompt at once, not after an endless turn.
    (try (daemon-request socket {:type "prompt" :session "o" :text "STEPS:100000000" :cwd work :provider "script" :model "m"}
                         |(when (= "tool-result" ($ :type)) (error "client gone")))
      ([err] (assert (= "client gone" err) err)))
    (def after (ev/with-deadline 60
                 (daemon-request socket {:type "prompt" :session "o" :text "hi" :cwd work :provider "script" :model "m"} (fn [_] nil))))
    (assert (= "complete" (after :status)) (string/format "%q" after))
    (assert (= 1 ((prime-in work "ask" "--socket" socket "--provider" "script" "--model" "m" "--session" "../x" "hi") :exit)))

    # Deltas reach the client while the model's response is still streaming: the fixture
    # holds its response after the first delta until the client, having seen it, opens it.
    (def streamed @[])
    (def done (daemon-request socket {:type "prompt" :session "g" :text "hi" :cwd work :provider "gate" :model "m"}
                              (fn [message]
                                (when (= "text" (message :type))
                                  (array/push streamed (message :delta))
                                  (when (= 1 (length streamed))
                                    (http-stream {:url (string origin "/gate-open")} (fn [_ _] nil)))))))
    (assert (= "complete" (done :status)) (string/format "%q" done))
    (assert (deep= @["first " "opened"] streamed) (string/format "%q" streamed))

    # Sessions are served concurrently: each session's cell waits, in a native command,
    # for a file the other session's cell creates, so both finish only if the daemon
    # serves one while the other's cell runs.
    (def finished (ev/chan))
    (def results @{})
    (each [mine theirs] [["pa" "pb"] ["pb" "pa"]]
      (ev/go (fn []
               (def code (string/format "((bash %j) :output)"
                                        (string "PATH=" (os/getenv "PATH") "; touch " mine "; i=0; until [ -e " theirs " ]; do i=$((i+1)); "
                                                "[ $i -gt 400 ] && exit 1; sleep 0.01; done; echo met")))
               (def seen @[])
               (def done (daemon-request socket {:type "prompt" :session mine :text (string "RUN:" code) :cwd work
                                                 :provider "script" :model "m"}
                                         |(when (= "tool-result" ($ :type)) (array/push seen ($ :text)))))
               (put results mine [(done :status) seen])
               (ev/give finished true))))
    (repeat 2 (ev/take finished))
    (each name ["pa" "pb"]
      (assert (deep= ["complete" @["met\n"]] (results name)) (string/format "%q" results))))

  # A daemon ended by a signal ends its sessions' background jobs with it: a job's process
  # (here a sleep in the job's group) does not outlive `serve`.
  (defn alive? [pid]
    (def stat (try (string (slurp (string "/proc/" pid "/stat"))) ([_] nil)))
    (and stat (not (string/find ") Z " stat))))
  (each sig [:term :hup :int]
    (def sock (string data "/sig-" sig ".sock"))
    (def pidfile (string work "/job-" sig ".pid"))
    (def d (os/spawn [(os/getenv "OMP_BIN") "serve" "--socket" sock] :pe (merge child-env {:err :pipe})))
    (var pid nil)
    (defer (do (unless (d :return-code) (os/proc-kill d true))
             (when (and pid (alive? pid)) (os/execute ["kill" "-9" (string pid)] :p)))
      (var up false)
      (for attempt 0 400 (unless up (set up (truthy? (os/stat sock))) (unless up (os/sleep 0.025))))
      (assert up "daemon did not start")
      (def job (string "PATH=" (os/getenv "PATH") "; sleep 300 & echo $! > " pidfile "; wait"))
      (def asked (prime-in work "ask" "--socket" sock "--provider" "script" "--model" "m" "--session" "j"
                           (string/format "RUN:(bash %j :background true)" job)))
      (assert (= 0 (asked :exit)) (string (asked :out) (asked :err)))
      (for attempt 0 400 (unless pid (set pid (scan-number (string/trim (or (try (slurp pidfile) ([_] nil)) "")))) (unless pid (os/sleep 0.025))))
      (assert (and pid (alive? pid)) "the job runs")
      (os/proc-kill d true sig)
      (var gone false)
      (for attempt 0 200 (unless gone (set gone (not (alive? pid))) (unless gone (os/sleep 0.025))))
      (assert gone (string "a job outlived serve ended by SIG" (string/ascii-upper sig))))
    (os/rm pidfile))

  # Generations: list and a declined approval (no terminal in tests).
  (def listed (prime "generations" "list"))
  (assert (= 0 (listed :exit)) (listed :err))
  (assert (= 1 ((prime "generations" "approve" "math-1-abc") :exit)))
  (assert (= 0 ((prime "generations" "prune") :exit)))
  # Only activate and rollback run cells: with an active generation whose :start hangs
  # (when its configured setting says so), the store's other verbs still answer.
  (def gstore (open-generations (string data "/generations")))
  (def hang (stage-generation gstore {:cell :hang :rationale "hangs when told" :proposed-by "test"
                                      :source `{:id :hang :settings [[:wait :boolean false "hang in :start"]] :start (fn [_ settings] (while (settings :wait) nil))}`
                                      :tests [{:name "starts" :expect "ok" :source `"ok"`}]}))
  (assert (= :validated ((validate-generation gstore hang) :status)))
  (approve-generation gstore hang)
  (activate-generation gstore (new-runtime (standard-registry)) hang)
  (spit (string data "/.omp/agent/config.yml") "cells:\n  hang:\n    wait: true\n")
  (each args [["list"] ["show" hang] ["diff" hang] ["prune"]]
    (def proc (os/spawn ["timeout" "20" (os/getenv "OMP_BIN") "generations" ;args]
                        :pe (merge child-env {"OMP_APPROVAL_KEY_FILE" (os/getenv "OMP_APPROVAL_KEY_FILE")
                                              "PATH" (os/getenv "PATH") :out :pipe :err :pipe})))
    (def out (string (:read (proc :out) :all)))
    (def err (string (:read (proc :err) :all)))
    (assert (= 0 (os/proc-wait proc)) (string/format "generations %q: %s%s" args out err))
    (unless (= "prune" (first args)) (assert (string/find hang out) out)))
  (os/rm (string data "/.omp/agent/config.yml"))
  (print "Command-line fixtures passed"))
