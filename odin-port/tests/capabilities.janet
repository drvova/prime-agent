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
  (def reply (eval-cell s code))
  (assert (reply :ok) (string code " => " (reply :error)))
  (reply :value))
(defn refusal [s code]
  (def reply (eval-cell s code))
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
  (each escape [`(fs-write "../outside.txt" "x")` `(fs-write "escape/new.txt" "x")`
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
  (assert (= "{:exit 0 :output \"\\n\"}" (value shell `(bash "echo $PRIME_TEST_KEY")`))
          "provider secrets never reach commands")
  (def started (os/clock))
  (assert (string/find "timed out" (refusal shell `(bash "sleep 30" :timeout 200)`)))
  (value shell `(bash "sleep 30 & echo started")`)
  (assert (< (- (os/clock) started) 5) "timeouts and background jobs do not hold the cell")
  (assert (string/find "[output truncated]" (value shell `(bash "head -c 400000 /dev/zero | tr '\\0' x")`)))
  (assert (= "true" (value shell `(def kept 1) true`)))
  (assert (= "1" (value shell `kept`)) "capability calls keep the session")
  (close-eval-session shell)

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
  (print "Cell capability fixtures passed"))
