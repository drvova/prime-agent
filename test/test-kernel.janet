(use ./harness)
(import ../src/kernel/worker :as w)
(import ../src/kernel/policy :as policy)
(import ../src/types :as types)

(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def test-dir (string/slice here 0 (- (length here) (length "/test-kernel.janet"))))
(def tools (string test-dir "/kernel-tools"))
(def builtin-tools (string test-dir "/../src/tools"))

(defn open [&opt opts]
  (w/open-kernel (merge {:scope (types/make-scope :cwd "/work/a") :tool-modules [tools]}
                        (or opts {}))))

(def k (open))
(defn run [code & opts] (w/kernel-eval k code ;opts))
(defn value [code] (let [r (run code)] (if (= (r :status) :ok) (r :value) r)))

(deftest bindings-persist-across-cells
  (is= "42" (value "(def x 40) (defn add2 [n] (+ n 2)) (add2 x)"))
  (is= "@[1 2 42]" (value "(def xs @[1 2]) (array/push xs (add2 x))"))
  (def r (run "(print \"hi\") (pp {:a 1}) :done"))
  (is= ":done" (r :value))
  (is= "hi\n{:a 1}\n" (r :output)))

(deftest sessions-do-not-share-bindings
  (def k2 (open {:scope (types/make-scope :cwd "/work/b")}))
  (is= :error ((w/kernel-eval k2 "x") :status))
  (is= "\"/work/b\"" ((w/kernel-eval k2 "(where-am-i)") :value))
  (is= "\"/work/a\"" (value "(where-am-i)"))
  (w/close-kernel k2))

(deftest escapes-are-refused-before-the-cell-runs
  (each probe ["(os/exit 1)" "(file/open \"/etc/passwd\")" "(os/shell \"id\")" "(require \"x\")"
               "(dyn :out)" "(setdyn :out 1)" "(ev/spawn 1)" "(net/connect \"x\" 1)"
               "(ffi/native)" "(marshal 1)" "(unmarshal @\"\")" "(fiber/getenv (fiber/current))"
               "(compile 1 @{})" "(eval '(os/exit 1))" "(debug/stack (fiber/current))"
               "(with-dyns [:out @\"\"] 1)" "(curenv)" "(fiber/setmaxstack (fiber/current) 1e9)"
               "(import x)" "(module/find \"x\")" "(gccollect)" "(math/random)" "root-env"]
    (def r (run (string "(print \"ran\") " probe)))
    (is (= :error (r :status)) probe)
    (is= "" (r :output))
    (is (string/has-prefix? "compile error: unknown symbol" (r :error)) (string probe " -> " (r :error)))))

(deftest a-cell-cannot-catch-its-way-past-a-stop
  (def r (run "(var i 0) (while true (try (while true (++ i)) ([e] nil)))" :timeout 0.2))
  (is= :stopped (r :status))
  (is= "deadline of 0.2s expired" (r :error)))

(deftest a-spinning-cell-blocks-neither-the-host-nor-another-session
  (def k2 (open))
  (def started (os/clock :monotonic))
  (def spun (ev/chan 1))
  (ev/go (fn [] (ev/give spun (run "(while true)" :timeout 1))))
  (ev/sleep 0.05)
  (is (< (- (os/clock :monotonic) started) 0.5) "host loop was blocked")
  (def t0 (os/clock :monotonic))
  (is= "3" ((w/kernel-eval k2 "(+ 1 2)") :value))
  (is (< (- (os/clock :monotonic) t0) 0.5) "another session waited on the spinning one")
  (is= :stopped ((ev/take spun) :status))
  (w/close-kernel k2))

(deftest the-step-budget-stops-a-cell
  (def r (run "(defn f [n] (f (inc n))) (f 0)" :budget 10000))
  (is= {:status :stopped
        :error (string "cell stopped: step budget of 10000 steps exhausted (computation; waiting in "
                       "kernel functions takes none). What it printed is kept. Raise the budget with "
                       "(session-info \"step-budget\" steps), or make the work smaller.")}
       {:status (r :status) :error (r :error)}))

(deftest the-session-step-budget-is-a-setting-a-cell-can-raise
  (def kb (open {:step-budget 200000 :tool-modules [builtin-tools]}))
  (def count-to "(var i 0) (while (< i 300000) (++ i)) i")
  (def spun (w/kernel-eval kb (string "(print \"spinning\") " count-to)))
  (is= [:stopped "spinning\n"] [(spun :status) (spun :output)])
  (is= "300000" ((w/kernel-eval kb (string "(session-info \"step-budget\" 1000000) " count-to)) :value))
  (is= "{:limit 1000000 :used 0}" ((w/kernel-eval kb "(session-info \"step-budget\")") :value))
  (is= ":none" ((w/kernel-eval kb "((session-info \"step-budget\" 0) :limit)") :value))
  (w/close-kernel kb)
  # An untrusted turn may lower its budget, never raise it.
  (def ku (open {:step-budget 200000 :policy {:trust :untrusted} :tool-modules [builtin-tools]}))
  (is= "{:limit 1000 :used 0}" ((w/kernel-eval ku "(session-info \"step-budget\" 1000)") :value))
  (is= `refused for an untrusted turn: (session-info "step-budget" 5000)`
       ((w/kernel-eval ku "(session-info \"step-budget\" 5000)") :error))
  (w/close-kernel ku))

(deftest stacks-are-bounded-even-inside-try
  (is= "stack overflow" ((run "(defn g [n] (+ 1 (g n))) (g 0)") :error))
  # Each try is a nested resume: Janet's C recursion guard ends it first.
  (is= "C stack recursed too deeply"
       ((run "(defn h [n] (+ 1 (try (h n) ([e] (error e))))) (h 0)") :error)))

(deftest allocation-guards
  (is (string/find "exceeds the allocation limit" ((run "(string/repeat \"ab\" 100000000)") :error)))
  (is (string/find "exceeds the allocation limit" ((run "(array/new-filled 1e9 0)") :error)))
  (is (string/find "exceeds the allocation limit" ((run "(range 1e12)") :error)))
  (is (string/find "field width" ((run "(string/format \"%100000d\" 1)") :error)))
  (is (string/find "may not block interrupt" ((run "(fiber/new (fn [] 1) :r)") :error)))
  (is= "\"ababab\"" (value "(string/repeat \"ab\" 3)")))

(deftest par-map-runs-in-order-and-propagates-failure
  (is= "@[1 4 9 16]" (value "(par-map (fn [n] (* n n)) [1 2 3 4])"))
  (is= "@[:a :b]" (value "(par (fn [] :a) (fn [] :b))"))
  (is= "boom 2" ((run "(par-map (fn [n] (if (= n 2) (errorf \"boom %d\" n) (while true))) [1 2 3])"
                      :timeout 5) :error)))

(deftest par-map-children-stop-with-their-cell
  (def r (run "(par-map (fn [_] (while true)) [1 2 3])" :timeout 0.2))
  (is= :stopped (r :status)))

(deftest tool-contracts-are-checked-in-cells
  (is (string/find "write-note: unknown option :nope" ((run "(write-note \"x\" :nope 1)") :error)))
  (is (string/find "write-note: expected 1 argument, got 0" ((run "(write-note)") :error)))
  (is= "\"wrote 2 bytes to /work/a/n.md\"" (value "(write-note \"hi\" :path \"n.md\")")))

(deftest an-untrusted-turn-is-refused-side-effects
  (def k2 (open {:policy {:trust :untrusted}}))
  (is= "\"/work/a\"" ((w/kernel-eval k2 "(where-am-i)") :value))
  (is= `refused for an untrusted turn: (write-note "x")` ((w/kernel-eval k2 `(write-note "x")`) :error))
  (w/close-kernel k2))

(deftest parked-cells-keep-running-and-can-be-waited-or-cancelled
  (def r (run "(var n 0) (while (< n 2000000) (++ n)) n" :park-after 0.01))
  (is= :parked (r :status))
  (is= "2000000" ((w/kernel-wait k (r :job)) :value))
  (def r2 (run "(while true)" :park-after 0.01))
  (is= :parked (r2 :status))
  (w/kernel-cancel k (r2 :job))
  (is= {:status :stopped :error "cancelled"}
       (let [s (w/kernel-wait k (r2 :job) 2)] {:status (s :status) :error (s :error)})))

(deftest a-cell-runs-background-jobs
  (is= "{:id \"cell-1\" :status :ok :value \"6\"}"
       (value "(def j (job-spawn \"(* 2 3)\")) (def s (job-wait j)) {:id (s :id) :status (s :status) :value (s :value)}")))

(deftest api-help-is-generated-from-the-declarations
  (is (string/find `(write-note text :path \"notes.txt\")` (value "(api-help \"write-note\")")))
  # The overview names every function by its call form, under its topic.
  (def overview (value "(api-help)"))
  (is (string/find `[cells] Cells, background jobs and concurrency.\n` overview))
  (is (string/find "(par-map f xs)" overview))
  (is (string/find `[other] Functions the session added (skills, MCP and other modules).\n  (where-am-i)` overview))
  # A topic is its introduction and its functions' entries.
  (is (string/has-prefix? `"# cells\n\nCells, background jobs` (value `(api-help "cells")`)))
  (is (string/find `(job-wait id :timeout [:maybe :number])\n  Wait for a job to end` (value `(api-help "cells")`)))
  # A search ranks the entries by the query's words.
  (is (string/has-prefix? `"(write-note text` (value `(api-help :search "note bytes" :limit 1)`)))
  (is (string/find "nothing in the reference matches" (value `(api-help :search "zzzz")`)))
  (is (string/find "api-help: no topic or kernel function nope (topics: cells, other)" ((run `(api-help "nope")`) :error)))
  (is (string/find "api-help: pass a topic or :search, not both" ((run `(api-help "cells" :search "x")`) :error))))

(deftest policy-reaches
  (def p (policy/policy-fn {:reach :read-only :cwd "/work/a"}))
  (is= true (p {:tool "fs-read" :effect :read :args ["n.txt"] :call "(fs-read \"n.txt\")"}))
  (is= "refused for a read-only worker: (bash)" (p {:tool "bash" :effect :exec :args [] :call "(bash)"}))
  (is= "refused for a read-only worker: (fs-read)"
       ((policy/policy-fn {:reach :web}) {:tool "fs-read" :effect :read :args ["n.txt"] :call "(fs-read)"})))

(w/close-kernel k)
(report)
