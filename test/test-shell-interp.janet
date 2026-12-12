# The built-in shell's own guarantees beyond the corpus (pa-shell's
# tests/mod.rs): scripts share no state with each other or the process, a
# stopped script ends wherever it is, a utility's fault is its command's
# failure, what a utility does not implement goes to the program or is
# refused, a script that signals itself ends only itself, an expansion past
# the bounds fails only its line, `sed -i` replaces its file whole, and jq
# fails as jq does or hands its command to the program.

(use ./harness)
(import ../src/shell/interp :as interp)
(import ../src/shell/streams :as streams)
(import ../src/shell/utilities :as utilities)
(import ../src/shell :as shell)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-shell-interp-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var dirs 0)

(defn- fresh-dir []
  (def d (string tmp "/d" (++ dirs)))
  (os/mkdir d)
  d)

(defn- remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each n (os/dir p) (remove-tree (string p "/" n))))
  (os/rm p))

(def- no-programs @{"PATH" "/nonexistent-bin"})
(def- janet-program (dyn *executable*))

(defn- begin
  ```Start `script` in `dir` with environment `env`: {:sh :fiber :output
  :first (given the first write) :ended (given the run's fiber event)}.```
  [script dir env]
  (def output @"")
  (def first-write (ev/chan 1))
  (var written false)
  (def out @{:write (fn [s] (buffer/push output s)
                      (unless written (set written true) (ev/give first-write true)))
             :close (fn [] nil)})
  (def sh (interp/new-shell dir env))
  # Given the script's status, or [:error e] when it raised or was cancelled.
  (def ended (ev/chan 1))
  (def fiber (ev/go (fn [] (ev/give ended (try (interp/run-script sh script {0 (streams/no-input) 1 out 2 out})
                                            ([e] [:error e]))))))
  {:sh sh :fiber fiber :output output :first first-write :ended ended})

(defn- finish
  "Wait for a started script to end: [status output]."
  [started]
  (def status (ev/take (started :ended)))
  (interp/wait-all (started :sh))
  (interp/stop (started :sh))
  [status (string (started :output))])

(defn- run [script &opt env dir]
  (ev/with-deadline 60 (finish (begin script (or dir (fresh-dir)) (or env no-programs)))))

(deftest two-scripts-in-one-process-share-no-directory-and-no-environment
  (def [a b] [(fresh-dir) (fresh-dir)])
  (def before [(os/cwd) (os/getenv "PA_SHELL_TEST_OWN") (os/getenv "PA_SHELL_TEST_GIVEN")])
  # Each waits for the other's file, so both are mid-script together.
  (defn script [own other]
    (string "mkdir sub; cd sub; export PA_SHELL_TEST_OWN=" own "; touch ../" own ".started; "
            "until [ -e \"$OTHER/" other ".started\" ]; do sleep 0.01; done; "
            "echo \"$PA_SHELL_TEST_GIVEN $PA_SHELL_TEST_OWN ${PWD##*/} $(ls ..)\""))
  (def one (begin (script "one" "two") a @{"PATH" "/nonexistent-bin" "PA_SHELL_TEST_GIVEN" "first" "OTHER" b}))
  (def two (begin (script "two" "one") b @{"PATH" "/nonexistent-bin" "PA_SHELL_TEST_GIVEN" "second" "OTHER" a}))
  (def results (ev/with-deadline 60 [(finish one) (finish two)]))
  (is= [[0 "first one sub one.started\nsub\n"] [0 "second two sub sub\ntwo.started\n"] before]
       [;results [(os/cwd) (os/getenv "PA_SHELL_TEST_OWN") (os/getenv "PA_SHELL_TEST_GIVEN")]]))

(deftest a-stopped-script-ends-in-the-interpreter-in-a-utility-and-in-a-program
  (def ends @[])
  (each script ["echo started; while :; do :; done; echo not-reached"
                "echo started; sleep 1000; echo not-reached"
                "echo started; sleep 1000 | cat; echo not-reached"
                "echo started; jq -n 'range(1e12)' > /dev/null; echo not-reached"
                "echo started; jq -n 'last(range(100000000))'; echo not-reached"
                "/bin/sh -c 'echo started; exec /bin/sleep 1000'; echo not-reached"]
    (def started (begin script (fresh-dir) no-programs))
    (ev/with-deadline 60
      (ev/take (started :first))
      (def programs (keys (get-in started [:sh :shared :children])))
      (interp/stop (started :sh))
      (ev/cancel (started :fiber) "stopped")
      (def status (ev/take (started :ended)))
      # It ended raising (the cancellation, or the stop where the program's
      # end won the race), and a program it started is gone (killed and
      # reaped) with it.
      (array/push ends [(if (indexed? status) (first status) status) (string (started :output)) (filter |(os/stat (string "/proc/" $)) programs)])))
  (is= (array/new-filled 6 [:error "started\n" @[]]) ends))

(deftest jq-fails-as-a-command-with-its-reason-and-jqs-exit-code
  # On a machine with no jq program: each failure is that command's, with
  # jq's exit code and jq 1.7's words (its output written at exit, after
  # its errors), and the script goes on. A filter that recurses runs
  # here; one that recurses without end fails at the call bound.
  (def script ```
echo '{"a":[1,2]}' > f.json
jq '.a | .[' f.json; echo "syntax rc=$?"
jq 'nosuch(1), $undefined' f.json; echo "undefined rc=$?"
echo '[1] {"a":' | jq -c .; echo "input rc=$?"
jq '.a.b' f.json; echo "filter rc=$?"
jq -c '.a[] | if . == 1 then error({code: .}) else . end' f.json; echo "thrown rc=$?"
printf '[%.0s' {1..10001} | jq .; echo "depth rc=$?"
jq -n '"[" * 300 | fromjson'; echo "fromjson rc=$?"
jq -c 'def walk_all: .[]? | walk_all; [walk_all], ([.a[] | def up: if . < 5 then . + 1 | up else . end; up])' f.json; echo "recursion rc=$?"
jq -n 'def f: 1 + f; f'; echo "endless rc=$?"
jq -a . f.json; echo "option rc=$?"```)
  (is= [0 (string "jq: error: syntax error: unexpected end of the filter\njq: 1 compile error\nsyntax rc=3\n"
                  "jq: error: nosuch/1 is not defined\njq: error: $undefined is not defined\njq: 2 compile errors\nundefined rc=3\n"
                  "jq: parse error: Unfinished JSON term at EOF at line 2, column 0\n[1]\ninput rc=5\n"
                  "jq: error (at f.json:1): Cannot index array with string \"b\"\nfilter rc=5\n"
                  "jq: error (at f.json:1) (not a string): {\"code\":1}\nthrown rc=5\n"
                  "jq: parse error: Exceeds depth limit for parsing at line 1, column 257\ndepth rc=5\n"
                  "jq: error (at <unknown>): Exceeds depth limit for parsing at line 1, column 257 (while parsing '"
                  (string/repeat "[" 300) "')\nfromjson rc=5\n"
                  "[]\n[5,5]\nrecursion rc=0\n"
                  "jq: error (at <unknown>): the filter's functions call each other more than 50000 deep\nendless rc=5\n"
                  "jq: option -a is not supported by Prime Agent's built-in jq, and no jq program is installed on this machine\noption rc=2\n")]
       (run script)))

(deftest jq-hands-what-it-does-not-run-to-the-program-with-its-input
  # An option it does not implement and a function it lacks go to the jq
  # program, which reads the command's input unread.
  (def dir (fresh-dir))
  (def programs (string dir "/bin"))
  (os/mkdir programs)
  (spit (string programs "/jq") "#!/bin/sh\nread -r input\necho \"the program got: $* < $input\"\n")
  (os/chmod (string programs "/jq") 8r755)
  (is= [0 "the program got: -a -c . < [1]\nthe program got: -c frexp < [2]\n[5]\n"]
       (run "echo '[1]' | jq -a -c .\necho '[2]' | jq -c 'frexp'\necho '[4]' | jq -c 'map(. + 1)'"
            @{"PATH" programs} dir)))

(deftest a-fault-in-a-utility-is-that-commands-failure
  (put utilities/table "pa-test-fault" (fn [u] (error "a utility failed")))
  (def result (defer (put utilities/table "pa-test-fault" nil)
                (run "pa-test-fault; echo \"rc=$?\"; pa-test-fault | cat; echo after")))
  (def says "pa-test-fault: Prime Agent's built-in pa-test-fault failed on an internal error: a utility failed\n")
  (is= [0 (string says "rc=70\n" says "after\n")] result))

(deftest an-unimplemented-option-goes-to-the-program-or-is-refused
  (def dir (fresh-dir))
  (def programs (string dir "/bin"))
  (os/mkdir programs)
  (spit (string programs "/ls") "#!/bin/sh\necho \"the program got: $*\"\n")
  (os/chmod (string programs "/ls") 8r755)
  (def script "touch here; ls; ls --zero; echo \"rc=$?\"")
  (is= [[0 "bin\nhere\nthe program got: --zero\nrc=0\n"]
        [0 "bin\nhere\nls: option --zero is not supported by Prime Agent's built-in ls, and no ls program is installed on this machine\nrc=2\n"]]
       [(run script @{"PATH" programs} dir) (run script no-programs dir)]))

(deftest a-script-that-kills-itself-ends-only-itself
  # `$$` is a job number, never the daemon's pid.
  (is= @[[143 "1\n"] [143 ""] [0 ""]]
       (map |(run $ @{"PATH" "/bin:/usr/bin"})
            ["echo $$; kill $$; echo not-reached"
             "kill 0; echo not-reached"
             "exec true; echo not-reached"])))

(deftest a-job-killed-or-stopped-before-it-starts-writes-nothing-to-the-process
  # A job's fiber is cancelled before it ever ran: its end is the script's
  # business, never an uncaught error the event loop prints on the
  # process's (the daemon's) stderr.
  (def interp-file (string (os/realpath (string (os/cwd) "/src/shell/interp.janet"))))
  (def streams-file (string (os/realpath (string (os/cwd) "/src/shell/streams.janet"))))
  (def child (string/format ```
(def interp (dofile %q))
(def streams (dofile %q))
(defn f [m name] ((m (symbol name)) :value))
(def out ((f streams "buffer-output") 100000))
(each script ["sleep 600 & kill $!; echo killed" "sleep 600 & echo started"]
  (def sh ((f interp "new-shell") %q @{"PATH" "/nonexistent-bin"}))
  ((f interp "run-script") sh script {0 ((f streams "no-input")) 1 out 2 out})
  ((f interp "stop") sh))
(ev/sleep 0)
(prin (out :buf))```
    interp-file streams-file (fresh-dir)))
  (def p (os/spawn [janet-program "-e" child] :p {:out :pipe :err :pipe}))
  (def [out err] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
  (os/proc-wait p)
  (os/proc-close p)
  (is= ["killed\nstarted\n" ""] [(string out) (string (or err ""))]))

(deftest a-timeout-or-a-cancel-ends-bash-even-inside-a-utility
  # The deadline and a stopped cell cancel the fiber `bash` runs on; the
  # utility it is in must not take that for its own fault, or the loop
  # around it would go on with nothing left to end it.
  (def scope (types/make-scope :cwd (fresh-dir) :env @{"PATH" "/nonexistent-bin"}))
  (def script "touch started; while :; do jq -n 'last(range(100000000))'; done; echo not-reached")
  # Each runs on a fiber of its own, so the test's deadline is not the
  # one a swallowing utility could take for its fault.
  (def timed-ch (ev/chan 1))
  (ev/go (fn [] (ev/give timed-ch (shell/run-builtin scope script :timeout 0.5))))
  (def timed (ev/with-deadline 60 (ev/take timed-ch)))
  (os/rm (string (scope :cwd) "/started"))
  (def ended (ev/chan 1))
  (def cell (ev/go (fn [] (ev/give ended (try (shell/run-builtin scope script) ([e] [:error e]))))))
  # Cancelled once the loop has begun, so inside jq.
  (ev/with-deadline 60 (while (not (os/stat (string (scope :cwd) "/started"))) (ev/sleep 0.01)))
  (ev/cancel cell "cell stopped")
  (is= [{:exit -1 :stdout "" :stderr "" :timed-out true :truncated 0} [:error "cell stopped"]]
       # Its counts depend on how far the loop got.
       [(table/to-struct (put (merge timed) :counts nil)) (ev/with-deadline 60 (ev/take ended))]))

(deftest kill-0-only-asks-and-an-ended-job-keeps-its-status
  # `kill -0` probes a job without ending it (and is how the script waits
  # here for a job's end); `kill` of a job that already ended leaves its
  # status to `wait`; a killed job's status stays 143 however late `wait`
  # asks; `kill -0 $$` does not end the script.
  (is= [0 (string "probe=0\nwaited=0\nbash: kill: (2) - No such process\nafter=1\n"
                  "kill=0\nrc=3\n"
                  "killed rc=143\n"
                  "self=0\n")]
       (run (string "sleep 0.3 & kill -0 $!; echo \"probe=$?\"; wait $!; echo \"waited=$?\"; kill -0 2; echo \"after=$?\"\n"
                    "(exit 3) & while kill -0 $! 2>/dev/null; do sleep 0.01; done\n"
                    "kill $!; echo \"kill=$?\"; wait $!; echo \"rc=$?\"\n"
                    "sleep 5 & sleep 0.05; kill $!; sleep 0.05; wait $!; echo \"killed rc=$?\"\n"
                    "kill -0 $$; echo \"self=$?\""))))

(deftest umask-and-ulimit-are-refused-as-they-would-change-the-shared-process
  (def says ": not available in Prime Agent's built-in shell: it would change the process every session shares (run the script under a system shell with `bash -c` or `sh -c` instead)\n")
  (is= [0 (string "umask" says "rc=1\nulimit" says "rc=1\n")]
       (run "umask 077; echo rc=$?; ulimit -n; echo rc=$?")))

(deftest a-trap-handler-that-does-not-parse-is-reported-and-the-script-goes-on
  # bash names the trap ("bash: error trap: ...") and runs on; the handler's
  # error never ends the script itself.
  # A handler's lines count from its trapped command's, as bash's do (an
  # EXIT handler's from 1).
  (def unterminated "syntax error: unterminated ' (line 1)\n")
  (def on-line-2 "syntax error: unterminated ' (line 2)\n")
  (is= [3 (string "bash: error trap: " unterminated "after 1\n"
                  "bash: debug trap: " on-line-2 "next\n"
                  # DEBUG runs before the `trap - DEBUG` that removes it.
                  "bash: debug trap: " on-line-2
                  "bash: exit trap: " unterminated)]
       (run "trap \"echo it's\" ERR; false; echo after $?; trap - ERR\ntrap \"echo it's\" DEBUG; echo next; trap - DEBUG\ntrap \"echo it's\" EXIT; exit 3")))

(deftest a-directory-is-not-copied-or-moved-into-itself
  (is= [0 (string "cp: cannot copy a directory, 'a', into itself, 'a/sub'\ncp=1\n"
                  "mv: cannot move 'a' to a subdirectory of itself, 'a/sub/a'\nmv=1\n"
                  "a\na/f\n")]
       (run "mkdir a; touch a/f; cp -r a a/sub; echo cp=$?; mkdir a/sub; mv a a/sub; echo mv=$?; rmdir a/sub; find a | sort")))

(deftest an-expansion-past-the-limits-fails-its-line-and-the-script-goes-on
  (is= [0 (string "bash: brace expansion: 2000000 words is more than this shell expands (at most 1000000 words and 33554432 bytes)\n"
                  "rc=1\n"
                  "bash: expansion: a word of 67108864 bytes is longer than this shell expands (at most 33554432 bytes)\n"
                  "rc=1 length 33554432\n"
                  "bash: command substitution: the command wrote more than this shell captures (at most 33554432 bytes)\n"
                  "rc=1 length 0\n"
                  "rc=0 length 999999\n")]
       (run (string "echo {1..2000000}; echo not-reached\n"
                    "echo \"rc=$?\"\n"
                    "x=0123456789abcdef; while :; do x=$x$x; done\n"
                    "echo \"rc=$? length ${#x}\"\n"
                    "y=$(yes | head -c 40000000)\n"
                    "echo \"rc=$? length ${#y}\"\n"
                    "z=$(yes | head -c 1000000); echo \"rc=$? length ${#z}\""))))

(deftest sed-in-place-replaces-its-file-whole
  (def dir (fresh-dir))
  (def file (string dir "/run.sh"))
  (spit file "old\n")
  (os/chmod file 8r751)
  (os/link file (string dir "/linked"))
  (os/symlink "run.sh" (string dir "/pointer"))
  (def [_ output] (run "sed -i s/old/new/ pointer; echo rc=$?" no-programs dir))
  (is= ["rc=0\n" "new\n" 8r751 "old\n" :link @["linked" "pointer" "run.sh"]]
       [output (string (slurp file)) (os/stat file :int-permissions) (string (slurp (string dir "/linked")))
        (os/lstat (string dir "/pointer") :mode) (sort (os/dir dir))]))

(deftest find-lists-a-directorys-entries-in-the-directorys-order
  # GNU find walks each directory in the order the directory gives its
  # entries (readdir), not sorted by name.
  (def dir (fresh-dir))
  (each n ["m" "b" "z" "a" "q"] (spit (string dir "/" n) ""))
  (os/mkdir (string dir "/sub"))
  (each n ["y" "c" "x"] (spit (string dir "/sub/" n) ""))
  (def walked @["."])
  (each n (os/dir dir)
    (array/push walked (string "./" n))
    (when (= n "sub") (each m (os/dir (string dir "/sub")) (array/push walked (string "./sub/" m)))))
  (is= [0 (string (string/join walked "\n") "\n")] (run "find ." no-programs dir)))

(remove-tree tmp)
(report)
