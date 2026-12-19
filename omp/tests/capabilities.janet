# Cell capabilities: performed by the host under a native policy fixed at session open.
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/prime-caps-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(def outside (string root "-outside"))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))

(defn session [access]
  (open-eval-session :timeout 10 :limits (if access {:root root :access access} {})))
(defn value [s code]
  (def reply (eval-in-session s code))
  (assert (reply :ok) (string code " => " (reply :error)))
  (reply :value))
(defn refusal [s code]
  (def reply (eval-in-session s code))
  (assert (not (reply :ok)) (string code " should fail"))
  (assert (not (reply :reset)) (string code " should not reset the session: " (reply :error)))
  (reply :error))

(defer (do (remove-tree root) (remove-tree outside))
  (os/mkdir root)
  (os/mkdir (string root "/src"))
  (os/mkdir outside)
  (spit (string root "/src/a.txt") "one\ntwo\nthree\n")
  (spit (string root "/src/b.janet") "(def x 1)\n")
  (spit (string outside "/secret.txt") "secret")
  (os/symlink outside (string root "/escape"))
  (os/symlink (string outside "/secret.txt") (string root "/linked.txt"))

  # Without a root nothing is reachable.
  (def none (session nil))
  (assert (string/find "may not read" (refusal none `(fs-read "src/a.txt")`)))
  (close-eval-session none)

  # Read access: confined reads, find and grep; writes and commands refused.
  (def reader (session :read))
  (assert (= "one\ntwo\nthree\n" (value reader `(fs-read "src/a.txt")`)))
  (assert (= "two\n" (value reader `(fs-read "src/a.txt" :start 2 :end 2)`)))
  (assert (= "@[\"src/b.janet\"]" (value reader `(fs-find :glob "*.janet")`)))
  (assert (= "@[\"src/a.txt:2:two\"]" (value reader `(fs-grep "^tw" :path "src")`)))
  (each escape [`(fs-read "../x")` `(fs-read "/etc/passwd")` `(fs-read "escape/secret.txt")`
                `(fs-read "linked.txt")` `(fs-find :path "escape")` `(fs-grep "s" :path "/etc")`]
    (assert (string/find "outside the session root" (refusal reader escape)) escape))
  (assert (string/find "may not write" (refusal reader `(fs-write "new.txt" "x")`)))
  (assert (string/find "may not write" (refusal reader `(fs-edit "src/a.txt" "one" "1")`)))
  (assert (string/find "may not run" (refusal reader `(bash "true")`)))
  (assert (string/find "unknown capability" (refusal reader `(cap/call "chmod" "x")`)))
  (assert (string/find "unavailable" (refusal reader `(native/session-open @[] {:root "/" :access :shell})`)))
  (close-eval-session reader)

  # Write access: confined writes (missing directories created) and exact edits.
  (def writer (session :write))
  (value writer `(fs-write "out/deep/new.txt" "hello")`)
  (assert (= "hello" (string (slurp (string root "/out/deep/new.txt")))))
  (value writer `(fs-edit "src/a.txt" "two" "2")`)
  (assert (= "one\n2\nthree\n" (string (slurp (string root "/src/a.txt")))))
  (assert (string/find "not found" (refusal writer `(fs-edit "src/a.txt" "two" "2")`)))
  (spit (string root "/src/dup.txt") "x x")
  (assert (string/find "exactly once" (refusal writer `(fs-edit "src/dup.txt" "x" "y")`)))
  # fs-find and fs-grep in walk order; a glob without "/" matches names at any depth, one
  # with "/" the path under :path. fs-read gives lines without their CR.
  (value writer `(each [p t] [["tree/a/x.janet" "x\r\n"] ["tree/a.janet" "a"] ["tree/b/c/y.janet" "y"]] (fs-write p t))`)
  (assert (= `@["tree/a/x.janet" "tree/a.janet" "tree/b/c/y.janet"]` (value writer `(fs-find :path "tree" :glob "*.janet")`)))
  (assert (= `@["tree/b/c/y.janet"]` (value writer `(fs-find :path "tree" :glob "b/*/*.janet")`)))
  (assert (= `@["tree/a/x.janet:1:x" "tree/a.janet:1:a"]` (value writer `(fs-grep "^[ax]$" :path "tree" :glob "*.janet")`)))
  (assert (= "x\n" (value writer `(fs-read "tree/a/x.janet")`)))  (each escape [`(fs-write "../outside.txt" "x")` `(fs-write "escape/new.txt" "x")`
                `(fs-write "linked.txt" "x")` `(fs-write "/tmp/prime-cap-escape" "x")`]
    (assert (string/find "outside the session root" (refusal writer escape)) escape))
  (assert (= "secret" (string (slurp (string outside "/secret.txt")))))
  (assert (nil? (os/stat (string outside "/new.txt"))))
  (assert (string/find "may not run" (refusal writer `(bash "true")`)))
  (close-eval-session writer)

  # Shell access: commands run in the root, in their own process group, bounded.
  (def shell (session :shell))
  (assert (= "{:exit 0 :output \"src/a.txt\\n\"}" (value shell `(bash "ls src/a.txt")`)))
  (assert (= "{:exit 3 :output \"\"}" (value shell `(bash "exit 3")`)))
  (assert (= "{:exit 0 :output \"\\n\"}" (value shell `(bash "echo $OMP_TEST_KEY")`))
          "provider secrets never reach commands")
  # Nor the host's original environment block or memory, which same-user children could read.
  (assert (= "{:exit 0 :output \"0\\n\"}"
             (value shell `(bash "cat /proc/$PPID/environ /proc/$PPID/mem 2>/dev/null | grep -ac test-secret || true")`))
          "secrets are not readable through /proc")
  (def started (os/clock))
  (assert (string/find "timed out" (refusal shell `(bash "sleep 30" :timeout 200)`)))
  (value shell `(bash "sleep 30 & echo started")`)
  (assert (< (- (os/clock) started) 5) "timeouts and background jobs do not hold the cell")
  (assert (string/find "[output truncated:" (value shell `(bash "head -c 400000 /dev/zero | tr '\\0' x")`)))
  (assert (= "true" (value shell `(def kept 1) true`)))
  (assert (= "1" (value shell `kept`)) "capability calls keep the session")
  (close-eval-session shell)

  # run: a program's streams kept whole (stdout's length first), input on stdin; one that
  # writes past the 64 MB cap is stopped as it writes, with the host's memory bounded.
  (def runner (open-eval-session :timeout 60 :limits {:root root :access :shell}))
  (assert (= "0 3\nhi\nerr\n" (value runner `(cap/call "run" "sh\x00-c\x00cat; echo err >&2" "" "" "hi\n")`)))
  (assert (= "3 0\n" (value runner `(cap/call "run" "sh\x00-c\x00exit 3" "" "" "")`)))
  (defn peak-kb [] (scan-number (last (string/split " " (string/trim ((peg/match '(* (thru "VmHWM:") '(to "kB")) (slurp "/proc/self/status")) 0))))))
  (def peak (peak-kb))
  (def began (os/clock :monotonic))
  (assert (string/find "output too large (over 64 MB); it was stopped" (refusal runner `(cap/call "run" "yes" "" "" "")`)))
  (assert (< (- (os/clock :monotonic) began) 15) "a flooding program is stopped promptly")
  (assert (< (- (peak-kb) peak) (* 400 1024)) (string/format "the host's peak memory grew %d kB" (- (peak-kb) peak)))
  (close-eval-session runner)

  # Background jobs: started at once, read while running, waited for, cancelled, and
  # all killed when their session ends.
  (def jobs (session :shell))
  (assert (= "{:job \"bash-1\"}" (value jobs `(def j (bash "echo one; sleep 0.3; echo two" :background true))`)))
  (assert (= "true" (value jobs `((job-status j) :running)`)))
  (assert (= "{:exit-code 0 :job \"bash-1\" :output \"one\\ntwo\\n\" :running false :status \"completed\"}" (value jobs `(job-wait j 5)`)))
  (assert (= "{:exit-code 0 :job \"bash-1\" :output \"two\\n\" :running false :status \"completed\"}" (value jobs `(job-status j :tail 1)`)))
  (assert (get-in jobs [:jobs :jobs 0 :delivered]) "a job whose end the cell saw is delivered")
  (value jobs `(def slow (bash "sleep 30" :background true))`)
  (assert (= "true" (value jobs `((job-wait slow 0.1) :running)`)))
  (assert (= "true" (value jobs `(job-cancel slow)`)))
  (assert (= "-9" (value jobs `((job-wait slow 5) :exit-code)`)))
  (assert (= "cancelled" (value jobs `((job-status slow) :status)`)))
  (value jobs `(def f (bash "exit 3" :background true))`) (value jobs `(job-wait f 5)`)
  (assert (= "exit 3" (value jobs `((last (job-list)) :label)`)))
  (assert (= "failed" (value jobs `((job-status f) :status)`)))
  (assert (string/find "no such job: nope" (refusal jobs `(job-wait "nope")`)))
  (value jobs `(bash "sleep 1; touch never" :background true)`)
  # A job ends with its shell even if a detached descendant keeps its output open,
  # and that descendant cannot hold up the session's end.
  (value jobs `(def detached (bash "setsid sleep 30 & echo started" :background true))`)
  (assert (= "false" (value jobs `((job-wait detached 5) :running)`)))
  (assert (= "5" (value jobs `(length (job-list))`)))
  # A job's output is kept as a foreground command's (bash's capture): past the reply's
  # budget, its start and end with the cut marked.
  (value jobs `(def big (bash "seq 1 100000" :background true))`)
  (assert (= "true" (value jobs `(truthy? (string/find "\n[output truncated: " ((job-wait big 5) :output)))`))
          "a job's cut output is marked")
  (assert (= "true" (value jobs `(let [o ((job-status big) :output)] (and (string/has-prefix? "1\n2\n" o) (string/has-suffix? "\n100000\n" o)))`)))
  (def closing (os/clock))
  (close-eval-session jobs)
  (assert (< (- (os/clock) closing) 3) "closing a session does not wait for detached processes")
  (os/sleep 1.5)
  (assert (nil? (os/stat (string root "/never"))) "a session's jobs end with it")
  (def reader (session :write))
  (assert (string/find "may not run" (refusal reader `(job-list)`)))
  (close-eval-session reader)

  # Regressions from the adversarial review.
  (os/symlink (string outside "/created.txt") (string root "/dangling"))
  (os/execute ["mkfifo" (string root "/fifo")] :p)
  (def guarded (session :write))
  (assert (string/find "outside the session root" (refusal guarded `(fs-write "dangling" "x")`)))
  (assert (nil? (os/stat (string outside "/created.txt"))) "no file is created through a dangling link")
  (def before (os/clock))
  (each probe [`(fs-read "fifo")` `(fs-write "fifo" "x")` `(fs-edit "fifo" "a" "b")`]
    (assert (string/find "not a regular file" (refusal guarded probe)) probe))
  (assert (= "@[]" (value guarded `(fs-grep "x" :path "fifo")`)))
  (assert (< (- (os/clock) before) 5) "special files never block the host")
  (assert (= "FORGED" (value guarded `(put (table/getproto (curenv)) 'session-eval @{:value (fn [_] "FORGED")}) "FORGED"`)))
  (assert (= "2" (value guarded `(+ 1 1)`)) "a cell cannot replace the reply function")
  (close-eval-session guarded)

  # Refused or answered requests release their memory as they complete.
  (defn peak-mb [] (/ (scan-number (get (peg/match '(* (thru "VmHWM:") :s* (<- :d+)) (slurp "/proc/self/status")) 0)) 1024))
  (def flood (session nil))
  (def peak (peak-mb))
  (refusal flood `(def big (string/repeat "x" 7000000)) (for i 0 60 (try (cap/call "lines" big "" "") ([e] e))) (error "done")`)
  (assert (< (- (peak-mb) peak) 100) (string "host peak grew by " (- (peak-mb) peak) " MB"))
  (close-eval-session flood)

  # Walks stop at the cell's deadline; commands get no host descriptors.
  (def wide (open-eval-session :timeout 2 :limits {:root "/" :access :shell}))
  (def walked (os/clock))
  (eval-in-session wide `(length (fs-grep "zzqq-no-such-text-qqzz"))`)
  (assert (< (- (os/clock) walked) 6) "a walk of the whole filesystem ends with the cell")
  (def fds (value wide `((bash "ls -l /proc/$$/fd") :output)`))
  (assert (= 2 (length (string/find-all "pipe:" fds))) fds)
  (close-eval-session wide)

  # A policy is validated when the session opens.
  (assert (fails? |(native/session-open @[] {:root (string root "/missing") :access :read})))
  (assert (fails? |(native/session-open @[] {:root root :access :admin})))

  # The model-facing eval tool takes a per-cell timeout.
  (def tools @{})
  (def tool-session (session :shell))
  (define-tool tools (eval-tool (session-evaluator tool-session)))
  (def slow (run-tool tools {:id "t" :name "eval" :arguments {:code `(bash "sleep 3")` :timeout 1}}))
  (assert (and (slow :error) (string/find "time limit" (get-in slow [:content 0 :text]))))
  (close-eval-session tool-session)

  # Cells run off the event loop: each of two sessions' cells waits, in a native command,
  # for a file the other's cell creates, so both finish only if they overlap.
  (def left (session :shell))
  (def right (session :shell))
  (def finished (ev/chan))
  (def met @{})
  (each [s mine theirs] [[left "left" "right"] [right "right" "left"]]
    (ev/go (fn []
             (put met mine (eval-in-session s (string/format `((bash "touch %s; i=0; until [ -e %s ]; do i=$((i+1)); [ $i -gt 400 ] && exit 1; sleep 0.01; done; echo met") :output)` mine theirs)))
             (ev/give finished true))))
  (repeat 2 (ev/take finished))
  (each side ["left" "right"]
    (assert (= "met\n" (get-in met [side :value])) (string/format "%q" met)))

  # SIGINT cancels every running cell (and does not exit the host while one runs); the
  # next cell starts a fresh session once a new turn starts.
  (def pid (first (string/split " " (slurp "/proc/self/stat"))))
  (def interrupted @{})
  (def started (os/clock :monotonic))
  (each [s name] [[left "left"] [right "right"]]
    (ev/go (fn []
             (put interrupted name (eval-in-session s (string `(bash "touch started-` name `; sleep 30")`)))
             (ev/give finished true))))
  (var waited 0)
  (while (not (and (os/stat (string root "/started-left")) (os/stat (string root "/started-right"))))
    (assert (< (++ waited) 1000) "cells did not start")
    (ev/sleep 0.01))
  (os/execute ["kill" "-INT" pid] :p)
  (repeat 2 (ev/take finished))
  (assert (< (- (os/clock :monotonic) started) 10) "cancelled cells end promptly")
  (each name ["left" "right"]
    (assert (and (get-in interrupted [name :cancelled]) (get-in interrupted [name :reset])) (string/format "%q" interrupted)))
  (native/turn-start)
  (def fresh (eval-in-session left `(+ 1 2)`))
  (assert (and (= "3" (fresh :value)) (fresh :notice)) (string/format "%q" fresh))
  (close-eval-session left)
  (close-eval-session right)
  (print "Cell capability fixtures passed"))
