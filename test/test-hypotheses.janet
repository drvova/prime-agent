# Parallel hypotheses (src/kernel/hypotheses.janet), ported from pa-core's
# `kernel/scheme/native/hypothesis.rs` tests: a host whose children do their
# approach at once. One that says "marker" writes fixed.txt into its
# checkout, one that says "big" also writes three more lines; a child whose
# approach says "slow" stays running.

(use ./harness)
(import ../src/kernel/worker :as w)
(import ../src/types :as types)
(import ../src/shell :as shell)

(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def test-dir (string/slice here 0 (- (length here) (length "/test-hypotheses.janet"))))
(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-hypotheses-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def env {"PATH" (os/getenv "PATH")})

(defn repo [name]
  # A throwaway repository; its commit carries a test identity.
  (def d (string tmp "/" name))
  (os/mkdir d)
  (def r (shell/run (types/make-scope :cwd d :env env)
                    "git init -q && echo base > base.txt && git add -A && git -c user.name=t -c user.email=t@t.invalid commit -qm init"))
  (unless (zero? (r :exit)) (error (r :stderr)))
  d)

(defn lane-of [name] (last (string/split "-" name)))

(defn host
  ```A host whose children act at once (see above); with `hold`, its waits
  announce themselves there and never answer. Returns the handler and what
  it heard, each reduced to what identifies it.```
  [&opt hold]
  (def heard @[])
  (def children @{})
  [(fn [call p]
     (case call
       "agent.spawn"
       (let [approach (some |(when (string/has-prefix? "Approach to take: " $) (string/slice $ 18))
                            (string/split "\n" (p :task)))]
         (when (string/find "marker" approach) (spit (string (p :cwd) "/fixed.txt") "fixed\n"))
         (when (string/find "big" approach) (spit (string (p :cwd) "/more.txt") "a\nb\nc\n"))
         (put children (p :name) (if (string/find "slow" approach) :running :done))
         (array/push heard {:call call :lane (lane-of (p :name)) :approach approach
                            :names-its-checkout (truthy? (string/find (string "checkout: " (p :cwd)) (p :task)))
                            :background (p :background)})
         (p :name))
       "agent.wait"
       (do (when hold (ev/give hold true) (ev/take (ev/chan)))
         {:id (p :id) :status (children (p :id)) :result (when (= :done (children (p :id))) "did it")})
       "agent.cancel"
       (do (array/push heard {:call call :lane (lane-of (p :id))})
         {:id (p :id) :status :cancelled})
       (errorf "unknown host call %s" call)))
   heard])

(def facts @[])
# The record each run sends (a check on the built-in shell also sends its shell.fact).
(defn hypothesis-facts [] (filter |(= "hypotheses.record" ($ 0)) facts))
(defn open [cwd handler]
  (w/open-kernel {:scope (types/make-scope :cwd cwd :env env)
                  :tool-modules [(string test-dir "/../src/engine/family") (string test-dir "/../src/tools")]
                  :on-fact (fn [name props] (array/push facts [name props]))
                  :host-handler handler}))

(defn value [k code]
  (def r (w/kernel-eval k code :timeout 60))
  (if (= (r :status) :ok) (parse (r :value)) (error (string/format "%q" r))))

(defn decided
  "A table reduced to what a run decides, then the winner's approach, the kept worktrees and the text's lines."
  [run]
  (string `(let [table ` run `]
             [[;(map |[($ :rank) ($ :approach) ($ :passed) ($ :child-status) ($ :check-exit)
                     (get-in $ [:diff :files]) ($ :answer-preview) (truthy? ($ :worktree))]
                   (table :rows))]
              (if (table :winner) ((table :winner) :approach) false)
              (length (string/split "\n" (string/trim ((bash "git worktree list") :stdout))))
              (length (string/split "\n" (table :text)))])`))

(deftest approaches-are-ranked-by-a-shell-check-and-only-the-winner-is-kept
  # Passing approaches rank first and the smaller diff wins among them; a
  # child that ran out of time is aborted and fails unchecked, whatever its
  # checkout holds.
  (def [handler heard] (host))
  (def k (open (repo "ranked") handler))
  (array/clear facts)
  (def table (value k (decided `(rlm-spawn "make the check pass"
                                          :approaches ["change nothing" "big marker" "slow marker" "marker"]
                                          :check "test -f fixed.txt" :timeout-ms 5000)`)))
  (is= [[[1 "marker" true "done" 0 ["fixed.txt"] "did it" true]
         [2 "big marker" true "done" 0 ["fixed.txt" "more.txt"] "did it" false]
         [3 "change nothing" false "done" 1 [] "did it" false]
         [4 "slow marker" false "timeout" false ["fixed.txt"] false false]]
        "marker" 2 5]
       table)
  (is= @[{:call "agent.spawn" :lane "1" :approach "change nothing" :names-its-checkout true :background true}
         {:call "agent.spawn" :lane "2" :approach "big marker" :names-its-checkout true :background true}
         {:call "agent.spawn" :lane "3" :approach "slow marker" :names-its-checkout true :background true}
         {:call "agent.spawn" :lane "4" :approach "marker" :names-its-checkout true :background true}
         {:call "agent.cancel" :lane "3"}]
       heard)
  (is= @[["hypotheses.record" {:approaches 4 :passed 2 :winner true}]] (hypothesis-facts))
  (w/close-kernel k))

(deftest a-function-check-decides-each-checkout-and-no-pass-keeps-nothing
  (def [handler heard] (host))
  (def k (open (repo "function") handler))
  (array/clear facts)
  (def tables
    (seq [check :in [`(fn [path] (not (empty? (fs-find "fixed.txt" :dir path))))`
                     `(fn [path] (if (empty? (fs-find "fixed.txt" :dir path)) (error "no marker") 3))`]]
      (value k (decided (string `(rlm-spawn "make the check pass" :approaches ["change nothing" "marker"] :check ` check `)`)))))
  (is= @[[[[1 "marker" true "done" 0 ["fixed.txt"] "did it" true]
           [2 "change nothing" false "done" 1 [] "did it" false]]
          "marker" 2 3]
         [[[1 "change nothing" false "done" false [] "did it" false]
           [2 "marker" false "done" 3 ["fixed.txt"] "did it" false]]
          # The first run's winner is still kept.
          false 2 3]]
       tables)
  (is= @[["hypotheses.record" {:approaches 2 :passed 1 :winner true}]
         ["hypotheses.record" {:approaches 2 :passed 0 :winner false}]]
       (hypothesis-facts))
  (w/close-kernel k))

(deftest a-stopped-run-aborts-its-children-and-removes-their-worktrees
  (def hold (ev/chan 1))
  (def [handler heard] (host hold))
  (def k (open (repo "stopped") handler))
  (def ended (ev/chan 1))
  (ev/go (fn [] (ev/give ended (w/kernel-eval k `(rlm-spawn "make the check pass" :approaches ["marker" "big marker"] :check "test -f fixed.txt")`
                                             :timeout 60))))
  (ev/take hold)
  (w/kernel-cancel-all k)
  (is= :stopped ((ev/take ended) :status))
  (is= @[{:call "agent.cancel" :lane "1"} {:call "agent.cancel" :lane "2"}]
       (filter |(= "agent.cancel" ($ :call)) heard))
  (is= 1 (value k `(length (string/split "\n" (string/trim ((bash "git worktree list") :stdout))))`))
  (w/close-kernel k))

(deftest a-run-that-cannot-have-children-is-refused-before-it-starts
  (def [handler heard] (host))
  (def k (open (repo "refused") handler))
  (defn refusal [code] ((w/kernel-eval k code :timeout 30) :error))
  (is= @["rlm-spawn: approaches must be distinct"
        "rlm-spawn: :approaches needs :check, a shell command string or a function taking the checkout path"
        "rlm-spawn: :approaches names each child and gives it its own worktree, so it takes no :name, :model, :agent, :reach, :domains, :cwd or :background"
        "rlm-spawn: :check, :timeout-ms and :better go with :approaches"]
       (map refusal [`(rlm-spawn "task" :approaches ["one way" "one way"] :check "true")`
                     `(rlm-spawn "task" :approaches ["one way" "another"])`
                     `(rlm-spawn "task" :approaches ["one way" "another"] :check "true" :name "lane")`
                     `(rlm-spawn "task" :name "lane" :check "true")`]))
  (w/close-kernel k)
  # A session at its depth bound refuses too.
  (def deep (w/open-kernel {:scope (types/make-scope :cwd (repo "deep") :env env) :depth 3
                            :tool-modules [(string test-dir "/../src/engine/family")] :host-handler handler}))
  (is= "rlm-spawn: :approaches needs one level of children, but this session is at rlm depth 3 of max 3"
       ((w/kernel-eval deep `(rlm-spawn "task" :approaches ["one way" "another"] :check "true")` :timeout 30) :error))
  (w/close-kernel deep)
  (is= @[] heard))

(os/execute ["rm" "-rf" tmp] :p)
(report)
