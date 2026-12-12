# Parallel hypotheses (pa-core's `kernel/scheme/native/hypothesis.rs`):
# `(rlm-spawn task :approaches [...] :check ...)`.
#
# Each approach gets its own worktree and one child spawned in it. Once the
# children settle (or the time runs out, and the stragglers are aborted), the
# acceptance check runs in every checkout and the approaches are ranked:
# passing first, then the ones whose child finished, then the smaller diff.
# The losing worktrees are removed; the winner's stays for the model to bring
# home with `worktree-merge`. A run that fails or is stopped midway aborts
# the children it started and removes their worktrees before it ends.
#
# The run reports its counts as the fact "hypotheses.record" (approaches,
# passed, winner: never a task, an approach, or a diff).

(import ../types :as types)
(import ../shell :as shell)
(import ../worktree :as worktree)

(def- approaches-min 2)
(def- approaches-max 6)
(def- approach-chars-max 2000)
(def- task-chars-max 20000)
(def- check-timeout "Seconds one checkout's check may run." 900)
(def- check-tail-chars "Characters of a check's output kept, from its end." 2000)
(def- preview-chars "pa-core's ANSWER_PREVIEW_MAX_CHARS." 160)

(defn- cut
  "The first `n` bytes of `s`, less a character the cut would split."
  [s n]
  (var end (min n (length s)))
  (while (and (pos? end) (< end (length s)) (= 0x80 (band 0xC0 (s end)))) (-- end))
  (string/slice s 0 end))

(defn- preview
  "A child's answer as a roster shows it: whitespace collapsed, capped."
  [text]
  (def compact (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\t" " " (string/replace-all "\n" " " text)))) " "))
  (if (<= (length compact) preview-chars)
    compact
    (string (string/trimr (cut compact (- preview-chars 3))) "...")))

(defn- validate [task approaches check timeout-ms]
  (when (empty? (string/trim task)) (error "rlm-spawn: task must be a non-empty string"))
  (when (> (length task) task-chars-max)
    (errorf "rlm-spawn: task is at most %d characters (got %d)" task-chars-max (length task)))
  (unless (<= approaches-min (length approaches) approaches-max)
    (errorf "rlm-spawn: approaches must hold %d to %d entries (got %d)" approaches-min approaches-max (length approaches)))
  (eachp [i a] approaches
    (when (empty? (string/trim a)) (error "rlm-spawn: every approach must be a non-empty string"))
    (when (> (length a) approach-chars-max)
      (errorf "rlm-spawn: an approach is at most %d characters (got %d)" approach-chars-max (length a)))
    (when (index-of a (slice approaches 0 i)) (error "rlm-spawn: approaches must be distinct")))
  (unless (or (and (string? check) (not (empty? (string/trim check)))) (function? check))
    (error "rlm-spawn: :approaches needs :check, a shell command string or a function taking the checkout path"))
  (unless (and (int? timeout-ms) (pos? timeout-ms)) (error "rlm-spawn: :timeout-ms must be a positive integer")))

(defn- shell-verdict
  "Run the shell `check` from the checkout at `path`: {:passed :check-exit :check-tail}."
  [scope path check]
  (def r (shell/run (types/scope-with scope :cwd path) (string "exec 2>&1; eval " (shell/sh-quote check))
                    :timeout check-timeout))
  (if (r :timed-out)
    {:passed false :check-exit false :check-tail (string "check timed out after " check-timeout "s")}
    (let [out (string (r :stdout) (r :stderr))]
      {:passed (zero? (r :exit)) :check-exit (r :exit)
       :check-tail (string/slice out (max 0 (- (length out) check-tail-chars)))})))

(defn- function-verdict
  ```Run the function `check` on the checkout `path`: an integer is an exit
  code (0 passes), anything else passes unless false or nil, and a check
  that raises fails its approach with the error as its tail.```
  [path check]
  (def [ok v] (try [true (check path)] ([err] [false err])))
  (cond
    (not ok) {:passed false :check-exit false :check-tail (string v)}
    (int? v) {:passed (zero? v) :check-exit v :check-tail ""}
    {:passed (truthy? v) :check-exit (if v 0 1) :check-tail ""}))

(defn- ranked
  ```Rank the checked rows into the table, remove every worktree but the
  winner's, and report the run's counts.```
  [ctx task rows]
  (def order (sort-by (fn [[i row]] [(if (row :passed) 0 1) (if (= (row :child-status) "done") 0 1)
                                     (get-in row [:diff :lines]) i])
                      (pairs rows)))
  (def won (truthy? (get-in order [0 1 :passed])))
  (def passed (count |($ :passed) rows))
  (def lines @[])
  (def out
    (tuple/slice (seq [[rank [_ row]] :pairs order]
      (def keep (and won (zero? rank)))
      # Losers go whatever they hold.
      (unless keep (worktree/remove (ctx :scope) (row :name)))
      (def verdict (if (row :passed) "pass" (string "fail(" (if (int? (row :check-exit)) (row :check-exit) "none") ")")))
      (def approach (if (<= (length (row :approach)) 48) (row :approach) (string (cut (row :approach) 47) "…")))
      (array/push lines (string (inc rank) ". " (row :name) "  " verdict "  child:" (row :child-status) "  "
                                (get-in row [:diff :label]) "  " approach))
      (merge row {:rank (inc rank) :worktree (if keep (row :worktree) false)}))))
  (def winner (if won (first out) false))
  (when-let [f (ctx :fact)]
    (f "hypotheses.record" {:approaches (length rows) :passed passed :winner won}))
  {:task task :rows out :winner winner
   :text (string/join [(string "[hypotheses] " (length rows) " approaches · " passed " passed · winner: "
                               (if won (string "#1 " (winner :name)) "none"))
                       ;lines] "\n")})

(defn run
  ```Try each of `approaches` to `task`, one child per approach in its own
  worktree; once they settle (children still running after `timeout-ms`
  are aborted and fail), run `check` in each checkout and return the ranked
  table {:task :rows :winner :text}. `spawn` (fn [brief name path] id)
  starts a background child; `host-call` answers "agent.wait",
  "agent.cancel" and "better.run" (`better` checks each brief first).```
  [ctx task approaches check timeout-ms better spawn]
  (validate task approaches check timeout-ms)
  (def scope (ctx :scope))
  (def host-call (ctx :host-call))
  (def run-id (string/slice (string/join (map |(string/format "%02x" $) (os/cryptorand 2))) 0 4))
  (def lanes @[])
  (try
    (do
      (eachp [i approach] approaches
        (def tree (worktree/create scope (string "hyp-" run-id "-" (inc i))))
        (array/push lanes @{:approach approach :tree tree}))
      (each lane lanes
        (def path (get-in lane [:tree :path]))
        (def shown (if (string? check) (string "`" check "`") "a check the parent runs"))
        (var brief (string task "\n\nApproach to take: " (lane :approach)
                           "\n\nWork only in this checkout: " path
                           " (an isolated git worktree; the parent merges it if this approach wins). The acceptance check, run from the checkout root, is "
                           shown ". Make it pass with this approach and no other; do not commit. Answer with one line on what you changed."))
        (when better
          (set brief ((host-call "better.run" {:task brief :mode "brief" :cwd path}) :rewrite)))
        (put lane :child (spawn brief (get-in lane [:tree :id]) path)))
      (def deadline (+ (os/clock :monotonic) (/ timeout-ms 1000)))
      (def rows
        (seq [lane :in lanes]
          (def settled (host-call "agent.wait" {:id (lane :child) :timeout (max 0 (- deadline (os/clock :monotonic)))}))
          (def status (if (= (settled :status) :running)
                        (do (host-call "agent.cancel" {:id (lane :child)}) "timeout")
                        (string (settled :status))))
          (def name (get-in lane [:tree :id]))
          (def patch (worktree/diff scope name))
          (def files (tuple/slice (seq [line :in (string/split "\n" patch) :when (string/has-prefix? "diff --git a/" line)]
                                    (string/slice line (+ 3 (last (string/find-all " b/" line)))))))
          (def line-count (length (string/find-all "\n" patch)))
          (def row {:approach (lane :approach) :name name :child-status status
                    :answer-preview (if (and (= status "done") (settled :result)) (preview (settled :result)) false)
                    :diff {:name name :files files :lines line-count :text patch
                           :label (if (empty? patch)
                                    (string "[diff:" name " · empty]")
                                    (string "[diff:" name " · " (length files) " files · " line-count " lines]"))}
                    :worktree (lane :tree)})
          # A child that ran out of time fails without its check running.
          (merge row (cond
                       (= status "timeout") {:passed false :check-exit false :check-tail ""}
                       (string? check) (shell-verdict scope (get-in lane [:tree :path]) check)
                       (function-verdict (get-in lane [:tree :path]) check)))))
      (ranked ctx task rows))
    ([err fib]
      # What the run began is ended before its error surfaces; the run's own
      # error is the one to report.
      (each lane lanes
        (when-let [child (lane :child)]
          (try (host-call "agent.cancel" {:id child})
            ([left] (types/scope-log scope :warn "child was not aborted" {:child child :error (string left)}))))
        (try (worktree/remove scope (get-in lane [:tree :id]))
          ([left] (types/scope-log scope :warn "worktree was not removed" {:worktree (get-in lane [:tree :id]) :error (string left)}))))
      (propagate err fib))))
