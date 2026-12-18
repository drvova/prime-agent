# The command-line entry point, run as a separate host process against the loopback
# fixture server: a streamed turn on a durable session, model listing, generations.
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
  (spit (string data "/providers.jdn")
        (string/format "%j" [{:id :local :protocol :openai-chat :endpoint (string origin "/v1")
                              :credential "OMP_TEST_KEY"}
                             {:id :overflow :protocol :openai-chat :endpoint (string origin "/overflow")
                              :credential "OMP_TEST_KEY"}
                             {:id :cell :protocol :openai-chat :endpoint (string origin "/cell")
                              :credential "OMP_TEST_KEY"}
                             {:id :script :protocol :openai-chat :endpoint (string origin "/script")
                              :credential "OMP_TEST_KEY"}
                             {:id :gate :protocol :openai-chat :endpoint (string origin "/gate")
                              :credential "OMP_TEST_KEY"}
                             # Model metadata for a declared provider: priced, so turns report cost.
                             {:id :local :models {"glm" {:cost [1 2 0 0]}}}]))

  # A turn streams the answer to stdout and persists the session.
  (def offline-registry (standard-registry))
  (define-provider offline-registry {:id :local :protocol :openai-chat :endpoint origin})
  (def offline (provider-stream offline-registry :local))
  (feed-all offline (read-fixture "openai-chat-reasoning.sse"))
  (def answer (text-of ((stream-finish offline) :content)))
  (def first-run (prime "run" "--provider" "local" "--model" "glm" "--session" "demo" "what" "is" "7*8?"))
  (assert (= 0 (first-run :exit)) (first-run :err))
  (assert (string/find answer (first-run :out)) (first-run :out))
  (assert (string/find "[complete; tokens" (first-run :err)) (first-run :err))
  (assert (string/find "; cost $" (first-run :err)) (first-run :err))
  (def log (string data "/sessions/demo.jdn"))
  (assert (= 2 (length ((open-context log) :history))))
  (assert (= "what is 7*8?" (get-in (recall-entry (open-context log) 0) [:message :content 0 :text])))
  (def second-run (prime "run" "--provider" "local" "--model" "glm" "--session" "demo" "again"))
  (assert (= 0 (second-run :exit)) (second-run :err))
  (assert (= 4 (length ((open-context log) :history))) "the session resumes from its log")

  # Failures are reported with a non-zero exit, not a crash.
  (def refused (prime "run" "--provider" "overflow" "--model" "m" "--session" "demo" "hi"))
  (assert (= 1 (refused :exit)))
  (assert (string/find "error: " (refused :err)) (refused :err))
  (assert (= 1 ((prime "run" "--provider" "local" "--model" "m" "--session" "../x" "hi") :exit)))
  (def bogus (prime "--bogus"))
  (assert (and (= 1 (bogus :exit)) (string/find "unknown flag --bogus" (bogus :err))) (bogus :err))
  (assert (string/has-prefix? "omp " ((prime "--version") :out)))

  # OMP's launch, `omp [flags] [prompt]`: print mode (implied without a terminal) through the
  # in-process daemon, on an OMP session file of the working directory.
  (def project (string data "/project"))
  (each d [project (string project "/.omp") (string project "/.omp/commands")] (os/mkdir d))
  (spit (string project "/.omp/commands/greet.md") "---\ndescription: greet someone\n---\nSay hello to $1")
  (def launched (prime-in project "-p" "--model" "script/m" "first" "words"))
  (assert (= 0 (launched :exit)) (launched :err))
  (assert (string/find "echo: first words" (launched :out)) (launched :out))
  (def omp-dirs-here (omp-dirs :cwd project :env {"HOME" data}))
  (def listed (omp-list-sessions omp-dirs-here))
  (assert (one? (length listed)) (string/format "%q" listed))
  (defn session-texts [path]
    (map |(text-of (get-in $ [:message :content]))
         ((omp-session-context (omp-read-session path)) :entries)))
  (assert (deep= @["first words" "echo: first words"] (session-texts ((first listed) :path))))
  # -c continues it; a file command expands before the model sees it.
  (def continued (prime-in project "-c" "--model" "script/m" "/greet Bob"))
  (assert (= 0 (continued :exit)) (continued :err))
  (assert (string/find "echo: Say hello to Bob" (continued :out)) (continued :out))
  (assert (one? (length (omp-list-sessions omp-dirs-here))))
  (assert (= 4 (length (session-texts ((first listed) :path)))))
  # -r by id prefix; /compact is a session command every client shares.
  (def compacted (prime-in project "-r" (string/slice ((first listed) :id) 0 8) "--model" "script/m" "/compact"))
  (assert (= 0 (compacted :exit)) (compacted :err))
  (assert (or (string/find "Compacted" (compacted :out)) (string/find "Nothing to compact" (compacted :out))) (compacted :out))
  (assert (= 1 ((prime-in project "-r" "ffffffff" "--model" "script/m" "x") :exit)))
  # --no-tools and --tools LIST launch (the tool list itself is checked in omp-tools).
  (assert (= 0 ((prime-in project "-p" "--no-session" "--no-tools" "--model" "script/m" "hi") :exit)))
  (assert (= 0 ((prime-in project "-p" "--no-session" "--tools" "read,bash" "--model" "script/m" "hi") :exit)))
  # JSON mode: one protocol message per line.
  (def json-run (prime-in project "-p" "--no-session" "--mode" "json" "--model" "script/m" "hi"))
  (assert (= 0 (json-run :exit)) (json-run :err))
  (assert (find |(= "done" ((json-decode $) :type)) (filter |(not (empty? $)) (string/split "\n" (json-run :out)))))
  (assert (one? (length (omp-list-sessions omp-dirs-here))) "--no-session writes no OMP session")
  (assert (= 1 ((prime "run" "--nope" "x" "hi") :exit)))

  (def models (prime "models" "--provider" "local"))
  (assert (= "glm-5.3-flash\nglm-5.3\n" (models :out)) (models :err))

  # The model's cells act on the working directory with the access the operator chose.
  (def work (string data "/work"))
  (os/mkdir work)
  (def read-only (prime-in work "run" "--provider" "cell" "--model" "m" "--session" "cells" "--access" "read" "go"))
  (assert (string/find "may not write" (read-only :out)) (read-only :out))
  (assert (nil? (os/stat (string work "/made.txt"))))
  (def writing (prime-in work "run" "--provider" "cell" "--model" "m" "--session" "cells-write" "--access" "write" "go"))
  (assert (= 0 (writing :exit)) (string (writing :out) (writing :err)))
  (assert (os/stat (string work "/made.txt")) (string (writing :out) (writing :err)))
  (assert (= "made" (string (slurp (string work "/made.txt")))))
  (assert (string/find "[eval]" (writing :err)) (writing :err))

  # chat reads prompts until /exit, keeping one session (and its eval kernel).
  (def chat-proc (os/spawn [(os/getenv "OMP_BIN") "chat" "--provider" "script" "--model" "m" "--session" "chat"]
                           :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
  (:write (chat-proc :in) "RUN:(def x 41)\nRUN:(+ x 1)\n/exit\n")
  (:close (chat-proc :in))
  (def chat-out (string (:read (chat-proc :out) :all)))
  (:read (chat-proc :err) :all)
  (assert (= 0 (os/proc-wait chat-proc)))
  (assert (string/find "saw: 42" chat-out) chat-out)

  # The daemon serves turns over a user-only socket and keeps sessions alive.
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
    (def first-ask (ask "RUN:(def y 41)"))
    (assert (= 0 (first-ask :exit)) (string (first-ask :out) (first-ask :err)))
    (def second (ask "RUN:(+ y 1)"))
    (assert (string/find "saw: 42" (second :out)) (string (second :out) (second :err)))
    (assert (= 8 (length ((open-context (string data "/sessions/d.jdn")) :history))) "both turns are in the durable log")
    # ask forwards the turn's step budget: one step is not enough for a cell and its answer;
    # the next turn without --steps has the default budget again.
    (def limited (ask "--steps" "1" "--context-budget" "50000" "RUN:(+ y 1)"))
    (assert (and (= 1 (limited :exit)) (string/find "[budget;" (limited :err))) (string (limited :out) (limited :err)))
    (assert (= 0 ((ask "RUN:(+ y 1)") :exit)))
    (def refused (daemon-request socket {:type "prompt" :session "d" :text "hi" :cwd work :provider "script" :model "m"
                                         :steps 0} (fn [_] nil)))
    (assert (and (= "error" (refused :type)) (string/find "positive integer" (refused :error))) (string/format "%q" refused))
    (def listed-sessions (prime "sessions" "--socket" socket))
    (assert (string/has-prefix? "d  m  " (listed-sessions :out)) (listed-sessions :out))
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

  # Under run, a cell's ask goes to the terminal: the question shown escaped under a header,
  # a choice answered by its number, an empty line declining.
  (if-let [script (find |(os/stat (string $ "/script")) (string/split ":" (or (os/getenv "PATH") "")))]
    (let [pty (os/spawn [(string script "/script") "-q" "-c" `exec "$OMP_BIN" run --provider script --model m --session asked "$ASK_PROMPT"` "/dev/null"]
                        :pe (merge child-env {"OMP_BIN" (os/getenv "OMP_BIN") :in :pipe :out :pipe
                                              "ASK_PROMPT" `RUN:(string ((ask "Name?\e[31m" :choices ["ann" "bob"]) :answer) "/" ((ask "Free?") :status))`}))
          screen @""]
      (var seen 0)
      # Reads until marker appears after what earlier calls consumed.
      (defn read-until [marker]
        (def done (ev/chan))
        (ev/go (fn [] (try (ev/with-deadline 20 (while (and (not (string/find marker screen seen)) (:read (pty :out) 4096 screen))))
                        ([_] nil))
                 (ev/give done true)))
        (ev/take done)
        (def at (string/find marker screen seen))
        (assert at (string/format "%q" screen))
        (set seen (+ at (length marker))))
      (var finished false)
      (defer (unless finished (try (os/proc-kill pty true) ([_] nil)))
        (read-until "(empty declines): ")
        (assert (string/find "[question from the agent]" screen))
        (assert (string/find `Name?\x1b[31m` screen) (string/format "the question is shown escaped: %q" screen))
        (assert (string/find "2) bob" screen))
        (:write (pty :in) "2\r")
        (read-until "Free?")
        (read-until "Answer (empty declines): ")
        (:write (pty :in) "\r")
        (read-until "saw: bob/declined")
        (assert (= 0 (os/proc-wait pty)))
        (set finished true)))
    (print "cli: no `script` on PATH, terminal question test skipped"))

  # Generations: list and a declined approval (no terminal in tests).
  (def listed (prime "generations" "list"))
  (assert (= 0 (listed :exit)) (listed :err))
  (assert (= 1 ((prime "generations" "approve" "math-1-abc") :exit)))
  (assert (= 0 ((prime "generations" "prune") :exit)))
  (print "Command-line fixtures passed"))
