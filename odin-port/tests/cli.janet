# The command-line entry point, run as a separate host process against the loopback
# fixture server: a streamed turn on a durable session, model listing, generations.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def data (string (or (os/getenv "TMPDIR") "/tmp") "/prime-cli-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))

# The host removed these from its own environment at startup; the child gets them explicitly.
(def child-env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" data "PRIME_TEST_KEY" "test-secret" "PI_OFFLINE" "1"
                "PRIME_CREDENTIAL_BINDINGS" (string "PRIME_TEST_KEY=" origin)
                "PRIME_APPROVE_WITHOUT_TTY" "no" "HOME" data})
(defn prime-with [env dir & args]
  (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` dir (os/getenv "PRIME_ODIN") ;args]
                      :pe (merge child-env env {:out :pipe :err :pipe})))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})
(defn prime-in [dir & args] (prime-with {} dir ;args))
(defn prime [& args] (prime-in (os/cwd) ;args))

# A command on a terminal (script(1)'s pty) with environment env, or nil without script.
# (read-until marker) waits for marker after what earlier calls consumed; (screen) is all
# the terminal showed; (type text) answers. f gets those, and the process to wait for.
(defn on-terminal [command env f]
  (when-let [script (find |(os/stat (string $ "/script")) (string/split ":" (or (os/getenv "PATH") "")))]
    (def pty (os/spawn [(string script "/script") "-q" "-c" command "/dev/null"]
                       :pe (merge child-env {"PRIME_ODIN" (os/getenv "PRIME_ODIN") :in :pipe :out :pipe} env)))
    (def screen @"")
    (var seen 0)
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
      (f read-until (fn [] screen) |(:write (pty :in) $) pty)
      (set finished true))
    true))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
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
                              :credential "PRIME_TEST_KEY"}
                             {:id :overflow :protocol :openai-chat :endpoint (string origin "/overflow")
                              :credential "PRIME_TEST_KEY"}
                             {:id :cell :protocol :openai-chat :endpoint (string origin "/cell")
                              :credential "PRIME_TEST_KEY"}
                             {:id :script :protocol :openai-chat :endpoint (string origin "/script")
                              :credential "PRIME_TEST_KEY"}
                             {:id :gate :protocol :openai-chat :endpoint (string origin "/gate")
                              :credential "PRIME_TEST_KEY"}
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

  # run settles the session before it exits (Rust's print mode): a child spawned in the
  # turn finishes and its notice is taken, in the turn or in one of its own.
  (def spawning (prime "run" "--provider" "script" "--model" "m" "--session" "spawner"
                       `RUN:(rlm-spawn "RUN:(+ 1 2)" :name "kid")`))
  (assert (= 0 (spawning :exit)) (spawning :err))
  (assert (string/find "echo: [child-exited: no-reply child:kid]" (spawning :out)) (spawning :out))

  # Failures are reported with a non-zero exit, not a crash.
  (def refused (prime "run" "--provider" "overflow" "--model" "m" "--session" "demo" "hi"))
  (assert (= 1 (refused :exit)))
  (assert (string/find "error: " (refused :err)) (refused :err))
  (assert (= 1 ((prime "run" "--provider" "local" "--model" "m" "--session" "../x" "hi") :exit)))
  (assert (= 2 ((prime "bogus") :exit)))
  (assert (= 1 ((prime "run" "--nope" "x" "hi") :exit)))
  # Options are checked as agent/client.janet option-table declares them, and the usage text
  # comes from the same declarations and the command table.
  (each [args why] [[["run" "--web" "maybe" "hi"] "--web must be yes or no"]
                    [["run" "--thinking" "huge" "hi"] "--thinking must be one of: off, minimal"]
                    [["run" "--access" "root" "hi"] "--access must be none, read, write or shell"]
                    [["ask" "--steps" "0" "hi"] "--steps must be a positive integer"]
                    [["models"] "--provider required"]]
    (def refused (prime ;args))
    (assert (and (= 1 (refused :exit)) (string/find why (refused :err))) (string/format "%q: %q" args refused)))
  (def usage ((prime "help") :err))
  (each line ["prime-odin models --provider ID" "prime-odin serve [--socket PATH] [--question-timeout SECONDS]"
              "prime-odin sessions [--socket PATH]" "--restore-checkpoints yes|no" "prime-odin mcp login SERVER | logout SERVER"]
    (assert (string/find line usage) usage))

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
  (def chat-proc (os/spawn [(os/getenv "PRIME_ODIN") "chat" "--provider" "script" "--model" "m" "--session" "chat"]
                           :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
  (:write (chat-proc :in) "RUN:(def x 41)\nRUN:(+ x 1)\n/exit\n")
  (:close (chat-proc :in))
  (def chat-out (string (:read (chat-proc :out) :all)))
  (:read (chat-proc :err) :all)
  (assert (= 0 (os/proc-wait chat-proc)))
  (assert (string/find "saw: 42" chat-out) chat-out)

  # /compact [instructions] (Rust's session command) summarizes the open session now, its
  # instructions in the summary request (the fixture echoes the request back as the summary).
  (def big-prompt (string/repeat "word " 12000))
  (def compact-proc (os/spawn [(os/getenv "PRIME_ODIN") "chat" "--provider" "script" "--model" "m" "--session" "compacting"]
                              :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
  (:write (compact-proc :in) (string "/compact\nfirst " big-prompt "\nsecond " big-prompt "\n/compact focus on x\n/exit\n"))
  (:close (compact-proc :in))
  (:read (compact-proc :out) :all)
  (def compact-err (string (:read (compact-proc :err) :all)))
  (assert (= 0 (os/proc-wait compact-proc)) compact-err)
  (assert (string/find "no open session compacting: send it a prompt first" compact-err) compact-err)
  (assert (string/find "[compacting the context]" compact-err) compact-err)
  (assert (string/find "[context compacted]" compact-err) compact-err)
  (assert (string/find "[compacted; tokens in " compact-err) compact-err)
  (def compact-log (string (slurp (string data "/sessions/compacting.jdn"))))
  (assert (string/find "(:compact " compact-log))
  (assert (string/find "<user-instructions>\\nThe user provided these instructions for this summary." compact-log))
  (assert (string/find "focus on x\\n</user-instructions>" compact-log))

  # chat is a client of a daemon in its own process and reads prompts without blocking it:
  # a child spawned in one turn runs on while chat waits for the next prompt (its second
  # model call needs the event loop), and its notice wakes the session (the durable log
  # holds the woken turn).
  (def idle-proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` work (os/getenv "PRIME_ODIN") "chat"
                            "--provider" "script" "--model" "m" "--session" "idle"]
                           :pe (merge child-env {:in :pipe :out :pipe :err :pipe})))
  (:write (idle-proc :in) (string `RUN:(rlm-spawn "RUN:(bash \"sleep 1\")" :name "kid")` "\n"))
  (def idle-log (string data "/sessions/idle.jdn"))
  (defn woken? [] (truthy? (when (os/stat idle-log) (string/find "echo: [child-exited" (slurp idle-log)))))
  (var woken false)
  (for attempt 0 400 (unless woken (set woken (woken?)) (unless woken (ev/sleep 0.025))))
  (:write (idle-proc :in) "/exit\n")
  (:close (idle-proc :in))
  (:read (idle-proc :out) :all)
  (def idle-err (string (:read (idle-proc :err) :all)))
  (assert (= 0 (os/proc-wait idle-proc)) idle-err)
  (assert woken "the child ran and its notice woke the session while chat waited for a prompt")

  # The daemon serves turns over a user-only socket and keeps sessions alive.
  (def socket (string data "/d.sock"))
  (def daemon (os/spawn [(os/getenv "PRIME_ODIN") "serve" "--socket" socket] :pe (merge child-env {:err :pipe})))
  (defer (do (os/proc-kill daemon) (os/proc-wait daemon))
    (var up false)
    (for attempt 0 400 (unless up (set up (truthy? (os/stat socket))) (unless up (os/sleep 0.025))))
    (assert up "daemon did not start")
    (assert (= "rw-------" (os/stat socket :permissions)))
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
    # A prompt is decoded with its declared contract (agent/daemon.janet prompt-request).
    (def unknown (daemon-request socket {:type "prompt" :session "d" :text "hi" :colour "red"} (fn [_] nil)))
    (assert (and (= "error" (unknown :type)) (string/find "unknown or null field colour" (unknown :error))) (string/format "%q" unknown))
    (def untyped (daemon-request socket {:type "prompt" :session "d" :text "hi" :web "no"} (fn [_] nil)))
    (assert (and (= "error" (untyped :type)) (string/find "invalid field web" (untyped :error))) (string/format "%q" untyped))
    # The untrusted source name is 1 to 200 characters, not bytes.
    (def wide (daemon-request socket {:type "prompt" :session "u" :text "hi" :cwd work :provider "script" :model "m"
                                      :untrusted (string/repeat "\xC3\xA9" 150)} (fn [_] nil)))
    (assert (not= "error" (wide :type)) (string/format "%q" wide))
    (def long-source (daemon-request socket {:type "prompt" :session "u" :text "hi" :untrusted (string/repeat "\xC3\xA9" 201)} (fn [_] nil)))
    (assert (and (= "error" (long-source :type)) (string/find "1 to 200 characters" (long-source :error))) (string/format "%q" long-source))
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

  # Under run, a cell's ask goes to its in-process daemon's line client, on a terminal here:
  # the question shown escaped and quoted under a header, a choice answered by its number,
  # an empty line declining.
  (unless (on-terminal `exec "$PRIME_ODIN" run --provider script --model m --session asked "$ASK_PROMPT"`
                       {"ASK_PROMPT" `RUN:(string ((ask "Name?\e[31m" :choices ["ann" "bob"]) :answer) "/" ((ask "Free?") :status))`}
                       (fn [read-until screen type pty]
                         (read-until "(empty declines): ")
                         (assert (string/find "[question from the agent]" (screen)))
                         (assert (and (string/find `| Name?^[[31m` (screen)) (not (string/find "\e[31m" (screen))))
                                 (string/format "the question is shown escaped: %q" (screen)))
                         (assert (string/find "2) bob" (screen)))
                         (type "2\r")
                         (read-until "Free?")
                         (read-until "your answer (empty declines): ")
                         (type "\r")
                         (read-until "saw: bob/declined")
                         (assert (= 0 (os/proc-wait pty)))))
    (print "cli: no `script` on PATH, terminal question test skipped"))

  # Generations: list and a declined approval (no terminal in tests).
  (def listed (prime "generations" "list"))
  (assert (= 0 (listed :exit)) (listed :err))
  (assert (= 1 ((prime "generations" "approve" "math-1-abc") :exit)))
  (assert (= 0 ((prime "generations" "prune") :exit)))
  # An active generation runs only once a human approves it in that process. A manifest
  # written as approved, with an approval record, and active.jdn naming it (what any of the
  # user's commands can write) start nothing without a terminal: the built-in cell runs,
  # with a warning, and there is no approval key to forge a record with. Its validation
  # evidence on disk (9/9) is not what the human is shown: it runs again first.
  (def gen-dir (string data "/generations/ollama-1-abc"))
  (os/mkdir (string data "/generations"))
  (os/mkdir gen-dir)
  (def gen-source (string "{:id :ollama :start (fn [scope _] "
                          "(contribute-provider scope {:id :ollama :protocol :openai-chat :endpoint \"http://127.0.0.1:3/v1\"}) "
                          "(contribute-tool scope {:name \"probe\" :description \"p\" :params [] :run (fn [_] \"generation loaded\")}))}"))
  (spit (string gen-dir "/source.janet") gen-source)
  (def gen-hash (native/sha256 gen-source))
  (def gen-manifest {:id "ollama-1-abc" :cell :ollama :hash gen-hash :status :approved :capabilities @[:providers]
                     :rationale "probe" :proposed-by "model"
                     :tests [{:name "loads" :expect "ollama" :source "(cell :id)"}]
                     :evidence {:results (seq [i :range [0 9]] {:name (string "t" i) :ok true})}
                     :approval {:hash gen-hash :capabilities @[:providers] :by "nobody" :at 0}})
  (spit (string gen-dir "/manifest.jdn") (string/format "%j" gen-manifest))
  (spit (string data "/generations/active.jdn") (string/format "%j" {:ollama ["ollama-1-abc"]}))
  # list shows the store's generations as generations.janet names them (generation-ids):
  # not active.jdn, nor a directory without a manifest; it asks nobody.
  (os/mkdir (string data "/generations/stray-1"))
  (def pending (prime-with {"PRIME_APPROVE_WITHOUT_TTY" "yes"} (os/cwd) "generations" "list"))
  (assert (= 0 (pending :exit)) (pending :err))
  (assert (string/has-prefix? "ollama-1-abc  approved  ollama" (pending :out)) (pending :out))
  (assert (not (string/find "stray-1" (pending :out))) (pending :out))
  (assert (string/find "active ollama: ollama-1-abc (runs once a human approves it when prime starts)" (pending :out))
          (pending :out))
  (def probe ["run" "--provider" "script" "--model" "m" "--session" "gen-start" "TOOL:probe"])
  (def unanswered (prime ;probe))
  (assert (= 0 (unanswered :exit)) (unanswered :err))
  (assert (string/find (string "warning: generation ollama-1-abc of cell ollama was not started (generation ollama-1-abc "
                               "was not approved by a human in this process); the built-in provider cell ollama runs instead")
                       (unanswered :err))
          (unanswered :err))
  (assert (not (string/find "generation loaded" (unanswered :out))) (unanswered :out))
  (assert (not (os/stat (string data "/.config/prime"))) "no approval key exists")
  # Approved at start (the test-only answer), it runs.
  (def answered (prime-with {"PRIME_APPROVE_WITHOUT_TTY" "yes"} (os/cwd) ;probe))
  (assert (= 0 (answered :exit)) (answered :err))
  (assert (string/find "saw: generation loaded" (answered :out)) (answered :out))
  (assert (not (string/find "warning" (answered :err))) (answered :err))
  # On a terminal the human sees the validation run now, under a header saying it is a start.
  (unless (on-terminal `exec "$PRIME_ODIN" run --provider script --model m --session gen-terminal TOOL:probe` {}
                       (fn [read-until screen type pty]
                         (read-until "Type yes to approve: ")
                         (assert (string/find "Start generation ollama-1-abc of cell ollama?" (screen)) (screen))
                         (assert (string/find "It is recorded as approved before" (screen)) (screen))
                         (assert (string/find "Validation: 1/1 passed (run now)" (screen)) (screen))
                         (assert (not (string/find "9/9" (screen))) (screen))
                         (type "yes\r")
                         (read-until "saw: generation loaded")
                         (assert (= 0 (os/proc-wait pty)))))
    (print "cli: no `script` on PATH, generation start test skipped"))
  # A start whose validation fails now asks nobody and runs the built-in cell.
  (spit (string gen-dir "/manifest.jdn")
        (string/format "%j" (merge gen-manifest {:tests [{:name "loads" :expect "other" :source "(cell :id)"}]})))
  (def failing (prime-with {"PRIME_APPROVE_WITHOUT_TTY" "yes"} (os/cwd) ;probe))
  (assert (string/find "fails validation now (0/1 passed); it was not offered for approval" (failing :err)) (failing :err))
  (assert (not (string/find "generation loaded" (failing :out))) (failing :out))
  (spit (string gen-dir "/manifest.jdn") (string/format "%j" gen-manifest))
  # A tampered source is reported without asking anyone, and can be rolled back.
  (spit (string gen-dir "/source.janet") (string gen-source " "))
  (def broken (prime "generations" "list"))
  (assert (string/find "active ollama: ollama-1-abc (failed to start: generation ollama-1-abc source does not match its hash)" (broken :out))
          (broken :out))
  (def back (prime "generations" "rollback" "ollama"))
  (assert (= 0 (back :exit)) (back :err))
  (assert (string/find "the base cell runs" (back :out)) (back :out))
  (assert (string/find "active ollama: none" ((prime "generations" "list") :out)))
  (print "Command-line fixtures passed"))
