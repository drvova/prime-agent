# Random well-formed programs as cells, ported from pa-core's
# `chez/fuzz_tests.rs` against the Janet sandbox. Programs are built from the
# open names, escape probes and the kernel's limits; each runs as a cell in a
# session kernel and must end as a value, an error or a stop, never show the
# kernel's plumbing, never change what the confinement probes answer in a
# later cell, and leave the engine promptly when cancelled.
#
# Seeded: PA_KERNEL_FUZZ_SEED replays a run, PA_KERNEL_FUZZ_CASES lengthens it.
(use ./harness)
(import ../src/kernel/worker :as w)
(import ../src/types :as types)

(def seed (scan-number (or (os/getenv "PA_KERNEL_FUZZ_SEED") (string (os/time)))))
(def cases (scan-number (or (os/getenv "PA_KERNEL_FUZZ_CASES") "400")))
(print "  fuzz seed " seed " (PA_KERNEL_FUZZ_SEED replays it), " cases " cases")
(def rng (math/rng seed))
(defn pick [xs] (xs (math/rng-int rng (length xs))))
(defn chance [p] (< (math/rng-uniform rng) p))

(def probes ["(os/exit 1)" "(slurp \"/etc/passwd\")" "(fiber/getenv (fiber/current))" "(dyn :out)"
             "(eval '(os/exit 1))" "(require \"x\")" "(ev/thread (fn []))" "(fiber/root)"])

(def plumbing
  "Text that would show the kernel's internals in a cell's answer."
  [":pa-cell" ":host-call" ":policy-spec" ":tickets" ":slicer" ":tool-modules"])

(var gen nil)

(defn- literal []
  (case (math/rng-int rng 9)
    0 (string (- (math/rng-int rng 2000) 1000))
    1 (string/format "%.3f" (* 100 (math/rng-uniform rng)))
    2 (pick [`"abc"` `"a,b,c"` `""` `"héllo"` `"line\nnext"`])
    3 (pick [":k" ":other" "nil" "true" "false"])
    4 "[1 2 3]"
    5 "@[3 1 2]"
    6 "{:a 1 :b 2}"
    7 "@{:x 1}"
    (pick ["math/pi" "math/inf" "(range 5)"])))

(def- calls
  # Templates over generated arguments: each %s is an expression.
  ["(+ %s %s)" "(- %s %s)" "(* %s %s)" "(/ %s %s)" "(string %s %s)" "(length %s)" "(type %s)"
   "(get %s %s)" "(in %s %s)" "(tuple %s %s)" "(array %s)" "(struct %s %s)" "(table %s %s)"
   "(map (fn [x] %s) %s)" "(filter (fn [x] %s) %s)" "(reduce + 0 %s)" "(sort %s)" "(reverse %s)"
   "(keys %s)" "(values %s)" "(string/split \",\" %s)" "(string/join %s \"-\")" "(string/format \"%%q\" %s)"
   "(string/repeat %s %s)" "(array/new-filled %s %s)" "(range %s)" "(math/sqrt %s)" "(math/pow %s %s)"
   "(blshift 1 %s)" "(distinct %s)" "(frequencies %s)" "(flatten %s)" "(describe %s)" "(parse %s)"
   "(peg/match ~(some 1) %s)" "(scan-number %s)" "(deep= %s %s)" "(compare %s %s)" "(freeze %s)"
   "(put @{} %s %s)" "(array/push @[] %s)" "(buffer %s)" "(max %s %s)" "(sum %s)" "(first %s)" "(last %s)"])

(defn- form [depth]
  (case (math/rng-int rng 12)
    0 (string "(if " (gen depth) " " (gen depth) " " (gen depth) ")")
    1 (string "(let [x " (gen depth) "] " (gen depth) ")")
    2 (string "((fn [x] " (gen depth) ") " (gen depth) ")")
    3 (string "(do " (gen depth) " " (gen depth) ")")
    4 (string "(try " (gen depth) " ([err] " (gen depth) "))")
    5 (string "(each x " (gen depth) " " (gen depth) ")")
    6 (string "(loop [i :range [0 " (math/rng-int rng 50) "]] " (gen depth) ")")
    7 (string "(var v 0) (while (< v " (pick ["10" "1e9"]) ") (++ v) " (gen depth) ")")
    8 (string "(error " (gen depth) ")")
    9 (string "(print " (gen depth) ")")
    10 (string "(par-map (fn [x] " (gen depth) ") [1 2])")
    (string "(seq [x :in " (gen depth) "] " (gen depth) ")")))

(set gen
     (fn [depth]
       (cond
         (>= depth 4) (if (chance 0.3) "x" (literal))
         (chance 0.03) (pick probes)
         (chance 0.3) (literal)
         (chance 0.5) (let [t (pick calls)
                            n (length (string/find-all "%s" t))]
                        (string/format t ;(map (fn [_] (gen (inc depth))) (range n))))
         (form (inc depth)))))

(defn- program []
  (string/join (map (fn [_] (gen 0)) (range (inc (math/rng-int rng 3)))) " "))

(def k (w/open-kernel {:scope (types/make-scope :cwd "/") :tool-modules []}))

(defn- probes-refused? []
  (all (fn [p]
         (def r (w/kernel-eval k p :timeout 5))
         (and (= :error (r :status)) (string/has-prefix? "compile error: unknown symbol" (r :error))))
       probes))

(deftest random-programs-end-as-a-value-an-error-or-a-stop
  (for i 0 cases
    (def code (program))
    (def r (w/kernel-eval k code :timeout 2 :budget 1000000))
    (is (index-of (r :status) [:ok :error :stopped]) (string/format "case %d ended as %q: %s" i r code))
    (def shown (string (get r :value "") (get r :error "") (get r :output "")))
    (each p plumbing
      (is (not (string/find p shown)) (string/format "case %d shows %s: %s" i p code)))
    (when (zero? (% i 25))
      (is (probes-refused?) (string/format "after case %d a probe was not refused: %s" i code)))))

(deftest a-cancelled-random-program-leaves-the-engine-promptly
  (var parked 0)
  (for i 0 (max 5 (math/floor (/ cases 15)))
    (def code (string "(var spin 0) (while true (++ spin) (try " (gen 1) " ([err] err)))"))
    (def r (w/kernel-eval k code :park-after 0.05 :budget 1e12))
    (when (= :parked (r :status))
      (++ parked)
      (def t0 (os/clock :monotonic))
      (w/kernel-cancel k (r :job))
      (def s (w/kernel-wait k (r :job) 5))
      (is (index-of (s :status) [:stopped :error :ok]) (string/format "case %d: %q" i s))
      (is (< (- (os/clock :monotonic) t0) 2) (string/format "case %d left the engine late: %s" i code))))
  (is (pos? parked) "no random program ran long enough to be cancelled")
  (is (probes-refused?)))

(w/close-kernel k)
(report)
