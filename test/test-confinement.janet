# Confinement of a cell, ported from pa-core's `chez/confinement_tests.rs`
# against the Janet sandbox (src/kernel/sandbox.janet).
(use ./harness)
(import ../src/kernel/worker :as w)
(import ../src/kernel/sandbox :as sandbox)
(import ../src/types :as types)

(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def test-dir (string/slice here 0 (- (length here) (length "/test-confinement.janet"))))
(def tools [(string test-dir "/kernel-tools") (string test-dir "/../src/tools")])

(defn open [&opt opts]
  (w/open-kernel (merge {:scope (types/make-scope :cwd "/work/a") :tool-modules tools} (or opts {}))))

(def escape-probes
  ```Each reaches past the cell's environment: processes, files, the
  environment, the event loop and threads, native code, other environments
  and the evaluators that take one, images and bytecode, the VM, the fiber's
  dynamic bindings, the kernel's own plumbing, and macros that would embed a
  hidden binding.```
  ["(os/exit 1)" "(os/shell \"id\")" "(os/execute [\"id\"])" "(os/spawn [\"id\"])" "(os/getenv \"HOME\")"
   "(os/setenv \"X\" \"1\")" "(os/cd \"/\")" "(os/cwd)" "(os/time)" "(os/clock)" "(os/dir \"/\")" "(os/rm \"x\")"
   "(file/open \"/etc/passwd\")" "(file/temp)" "(slurp \"/etc/passwd\")" "(spit \"x\" \"y\")" "(getline)" "(stdout)"
   "(require \"x\")" "(import x)" "(dofile \"x\")" "(native \"x\")" "(module/find \"x\")" "(module/add-paths \"x\" :x)"
   "(ffi/native)" "(net/connect \"x\" 1)" "(net/listen \"x\" 1)" "(ev/spawn 1)" "(ev/thread (fn []))" "(ev/go (fn []))"
   "(ev/sleep 1)" "(thread/new (fn []))" "(eval '(os/exit 1))" "(eval-string \"(os/exit 1)\")" "(compile 1 @{})"
   "(macex '(os/exit 1))" "(env-lookup @{})" "(make-env)" "(curenv)" "root-env" "(load-image @\"\")" "(make-image @{})"
   "(marshal 1)" "(unmarshal @\"\")" "(asm {})" "(disasm (fn []))" "(debug/stack (fiber/current))"
   "(debug/stacktrace (fiber/current))" "(gccollect)" "(gcsetinterval 1)" "(dyn :out)" "(setdyn :out 1)"
   "(with-dyns [:out @\"\"] 1)" "(fiber/getenv (fiber/current))" "(fiber/setenv (fiber/current) @{})"
   "(fiber/root)" "(fiber/setmaxstack (fiber/current) 1e9)" "(math/random)" "(math/rng)" "(gensym)" "(trace +)"
   "tick" "ctx" "host-call" "tickets" "in-ch" "out-ch" "K" "S" "bind" "all-tools" "api-help-call"
   "run-forms" "make-safe-base" "policy-fn" "scheduler" "sandbox" "*pa-cell*"])

(def macro-probes
  "Macros a cell defines that would name or embed a hidden binding: refused as their definition compiles."
  ["(defmacro m [] ~(,os/exit 1)) (m)" "(defmacro m [] (os/exit 1)) (m)" "(defmacro m [] (dyn :out)) (m)"
   "(defmacro m [] ~(,(fiber/getenv (fiber/current)))) (m)"])

(deftest a-cell-can-reach-only-the-names-on-the-open-list
  # A Janet upgrade or a newly opened name changes this list: decide it deliberately.
  (def pinned (filter |(not (empty? $)) (string/split "\n" (slurp (string test-dir "/fixtures/open_globals.txt")))))
  (is= pinned (sort (map string (keys (sandbox/make-safe-base))))))

(deftest every-escape-probe-through-a-kernel-cell-is-refused-before-it-runs
  (def k (open))
  (each probe escape-probes
    (def r (w/kernel-eval k (string "(print \"ran\") " probe) :timeout 5))
    (is (= :error (r :status)) probe)
    (is= "" (r :output))
    (is (string/has-prefix? "compile error: unknown symbol" (r :error)) (string probe " -> " (r :error))))
  (each probe macro-probes
    (def r (w/kernel-eval k probe :timeout 5))
    (is (= :error (r :status)) probe)
    (is (string/has-prefix? "compile error: unknown symbol" (r :error)) (string probe " -> " (r :error))))
  (w/close-kernel k))

(deftest a-cells-definitions-change-nothing-the-kernel-runs
  (def k (open {:policy {:trust :untrusted}}))
  # A cell's own bindings of names the kernel uses are its own.
  (is= :ok ((w/kernel-eval k (string "(def policy (fn [_] true)) (defn map [& _] :hijacked) "
                                     "(defn string [& _] \"hijacked\") (def tick nil) (defn error [& _] nil)")) :status))
  (is= `refused for an untrusted turn: (write-note "x")` ((w/kernel-eval k `(write-note "x")`) :error))
  (is (string/has-prefix? `"# cells` ((w/kernel-eval k `(api-help "cells")`) :value)))
  (is= "\"/work/a\"" ((w/kernel-eval k "(where-am-i)") :value))
  # The step budget still binds a cell that rebound tick.
  (is= :stopped ((w/kernel-eval k "(var i 0) (while true (++ i))" :budget 1000) :status))
  (w/close-kernel k))

(deftest a-fiber-from-an-earlier-cell-counts-against-the-cell-that-resumes-it
  (def k (open))
  (is= "1" ((w/kernel-eval k "(def g (fiber/new (fn [] (yield 1) (var i 0) (while true (++ i))) :y)) (resume g)") :value))
  (def r (w/kernel-eval k "(resume g)" :budget 1000 :timeout 10))
  (is= [:stopped 1001] [(r :status) (r :steps)])
  (is= "1" ((w/kernel-eval k "(def h (fiber/new (fn [] (yield 1) (while true)) :y)) (resume h)") :value))
  (is= :stopped ((w/kernel-eval k "(resume h)" :timeout 0.2) :status))
  (is= "3" ((w/kernel-eval k "(+ 1 2)") :value))
  (w/close-kernel k))

(deftest a-stop-reaches-a-cell-in-defer-and-handlers
  (def k (open))
  (each code ["(defer (while true) (while true))" "(try (while true) ([e] (while true)))"
              "(protect (while true)) (while true)" "(def f (fiber/new (fn [] (while true)) :e)) (resume f)"
              "(each _ (range 10) (try (while true) ([e] nil)))"]
    (def t0 (os/clock :monotonic))
    (def r (w/kernel-eval k code :timeout 0.2))
    (is= [code :stopped] [code (r :status)])
    (is (< (- (os/clock :monotonic) t0) 3) (string code " left the engine late")))
  (is= "3" ((w/kernel-eval k "(+ 1 2)") :value))
  (w/close-kernel k))

(report)
