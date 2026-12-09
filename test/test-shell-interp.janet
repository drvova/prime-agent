# The built-in shell's own guarantees beyond the corpus (pa-shell's
# tests/mod.rs): scripts share no state with each other or the process, a
# stopped script ends wherever it is, a utility's fault is its command's
# failure, what a utility does not implement goes to the program or is
# refused, a script that signals itself ends only itself, an expansion past
# the bounds fails only its line, and `sed -i` replaces its file whole.

(use ./harness)
(import ../src/shell/interp :as interp)
(import ../src/shell/streams :as streams)
(import ../src/shell/utilities :as utilities)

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
  (is= (array/new-filled 4 [:error "started\n" @[]]) ends))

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

(remove-tree tmp)
(report)
