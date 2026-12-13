# The changes ledger (pa-tui `session_changes/ledger.rs`): what the chat's
# entries say about the files the agent changed and the checks that ran
# after, folded into each scope's files.
#
# Each entry is read once into its facts (an edit cell's diffs, a check's
# outcome, a prompt), kept on the entry by its version, so a fold reads only
# the entries that changed. What counts as a check, conservatively:
# - a cell whose printed output carries the kernel's test summary line
#   (`[tests: cargo · 3 passed · 0 failed]`): failed when it counts a failure;
# - a cell that ran exactly one `bash` command matching `check-kind` whose
#   value is that command's result: passed on exit 0, failed on another code
#   or a timeout;
# - the user's own `!` command matching `check-kind`, once it ended with an
#   exit code;
# - a `[bash-done exit:N]` notice (a late edit check's, which the kernel
#   prints first in the next cell's output) whose `Command: "<JSON>"` line
#   matches `check-kind`, by its exit code: the cell's earlier check, run
#   before the cell's own edits.
# A file's evidence is the latest test run in a later entry than the file's
# last edit, else the latest build there: a cell that edits and tests in one
# go does not say which came first, and a build after a failed test does not
# hide the failure.

(import ../cell_diff :as cell-diff)
(import ../std/json :as json)

(def- wrappers ["time" "env" "command" "exec" "nice" "npx" "bunx"])

(defn check-kind
  ```:test or :build when `command` runs a test suite or a build, else nil.
  One of its simple commands (split at `&&`, `||`, `;`, `|`, `&`,
  parentheses and line breaks), after leading NAME=value assignments and the
  time, env, command, exec, nice, npx, bunx and `timeout [options] DURATION`
  wrappers, is a test run (`cargo test`/`nextest`, `make test`/`tests`/`check`,
  npm/pnpm/yarn/bun `[run] test`, pytest, py.test, `python… -m
  pytest`/`unittest`, `go test`, jest, vitest) or a build (`cargo
  build`/`check`/`clippy`, npm/pnpm/yarn/bun `[run] build`, `go build`/`vet`).
  A program is matched by its file name; a test run anywhere makes the
  command a test run.```
  [command]
  (var found nil)
  (var test false)
  (each segment (peg/match ~(any (* (any (set "\n;|&()")) (<- (some (if-not (set "\n;|&()") 1))))) command)
    (def words (filter |(not (empty? $)) (peg/match ~(any (* (any (set " \t\r")) (<- (some (if-not (set " \t\r") 1))))) segment)))
    (var i 0)
    (var going true)
    (while (and going (< i (length words)))
      (def w (words i))
      (cond
        (index-of w wrappers) (++ i)
        (= w "timeout")
        (do (++ i)
          (while (and (< i (length words)) (string/has-prefix? "-" (words i)))
            (when (index-of (words i) ["-s" "-k" "--signal" "--kill-after"]) (++ i))
            (++ i))
          (++ i))
        (peg/match ~(* (some (+ (range "az" "AZ" "09") "_")) "=") w) (++ i)
        (set going false)))
    (when-let [program (get words i)]
      (def base (last (string/split "/" (last (string/split "\\" program)))))
      (def name (if (string/has-suffix? ".exe" base) (string/slice base 0 -5) base))
      (def rest (array/slice words (inc i)))
      (def subs (filter |(not (or (string/has-prefix? "+" $) (string/has-prefix? "-" $))) rest))
      (def kind
        (cond
          (= name "cargo") (case (first subs) "test" :test "nextest" :test "build" :build "check" :build "clippy" :build nil)
          (index-of name ["make" "gmake"]) (when (some |(index-of $ ["test" "tests" "check"]) rest) :test)
          (index-of name ["npm" "pnpm" "yarn" "bun"])
          (case (if (= (first subs) "run") (get subs 1) (first subs)) "test" :test "build" :build nil)
          (index-of name ["pytest" "py.test" "jest" "vitest"]) :test
          (= name "go") (case (first subs) "test" :test "build" :build "vet" :build nil)
          (string/has-prefix? "python" name)
          (when (and (= (get rest 0) "-m") (index-of (get rest 1) ["pytest" "unittest"])) :test)))
      (case kind
        :test (set test true)
        :build (set found :build)
        nil)))
  (if test :test found))

(defn- bash-outcome
  # The exit code and timeout of a `bash` result a cell printed as its value
  # ({:exit :timed-out ...}), or nil when the value is not one.
  [printed]
  (def v (when (string? printed) (try (parse printed) ([_] nil))))
  (when (and (dictionary? v) (has-key? v :exit)) {:exit (v :exit) :timed-out (v :timed-out)}))

(defn- notice-checks
  # The checks the `[bash-done exit:N]` notices in a cell's printed output
  # report: each notice's command is its first `Command: ` line, JSON-encoded.
  [output]
  (def checks @[])
  (var exit nil)
  (each line (string/split "\n" output)
    (if-let [m (peg/match ~(* "[bash-done" (thru "exit:") (number (* (? "-") (some (range "09")))) "]") line)]
      (set exit (first m))
      (when-let [_ exit
                 encoded (when (string/has-prefix? "Command: " line) (string/slice line (length "Command: ")))
                 command (let [[ok c] (protect (json/decode encoded))] (when (and ok (string? c)) c))]
        (when-let [kind (check-kind command)] (array/push checks {:kind kind :passed (= 0 exit)}))
        (set exit nil))))
  checks)

(defn facts
  ```What chat entry `e` says: :prompt for a prompt; {:edits [{:path :added
  :removed}] :check :earlier} for a settled cell that edited a file or ran a
  check (:earlier, the checks its `[bash-done]` notices report, ran before
  it); {:check} for the user's finished `!` command; nil for anything else.
  A check is {:kind :test|:build :passed}.```
  [e]
  (case (e :kind)
    :user :prompt
    :call
    (when-let [r (e :result)]
      (def edits (seq [d :in (or (r :diffs) []) :when (and (string? (d :path)) (string? (d :diff)))
                       :let [[a rm] (cell-diff/count-changes (d :diff))]]
                   {:path (d :path) :added a :removed rm}))
      # The kernel's own test summary lines, one per run the cell waited for.
      (def failed (seq [line :in (string/split "\n" (or (r :output) ""))
                        :let [m (peg/match ~(* "[tests: " (thru (* (number (some (range "09"))) " failed"))) line)]
                        :when m]
                    (first m)))
      (def tests (unless (empty? failed) {:kind :test :passed (all zero? failed)}))
      # The one command the cell ran, when its value is that command's result.
      (def b (r :bash-commands))
      (def returned
        (when-let [kind (and b (= 1 (b :count)) (check-kind (or (b :first) "")))
                   o (bash-outcome (r :returned))]
          {:kind kind :passed (and (not (o :timed-out)) (= 0 (o :exit)))}))
      (def check (cond (and tests returned) {:kind :test :passed (and (tests :passed) (returned :passed))}
                       (or tests returned)))
      (def earlier (notice-checks (or (r :output) "")))
      (when (or check (not (empty? edits)) (not (empty? earlier)))
        {:edits edits :check check :earlier (tuple/slice earlier)}))
    :bash
    (when (and (not (e :running)) (not (e :cancelled)) (number? (e :exit-code)))
      (when-let [kind (check-kind (or (e :command) ""))]
        {:check {:kind kind :passed (= 0 (e :exit-code))}}))
    nil))

(defn- facts-of
  # An entry's facts, read again only once the entry changed.
  [e]
  (def key (e :version))
  (if (and (e :ledger-facts) (= key ((e :ledger-facts) 0)))
    ((e :ledger-facts) 1)
    (let [f (facts e)] (put e :ledger-facts [key f]) f)))

(defn summary
  ```Scope `scope`'s (:turn or :session) files in `entries`, the most
  recently changed first: [{:path :added :removed :edits :evidence (a check,
  or nil when none ran after its last edit) :entries (the indexes of the
  cells that edited it, oldest first)}].```
  [entries scope]
  (defn fresh [] @{:files @[] :by-path @{} :last-test nil :last-build nil})
  (def session (fresh))
  (var turn (fresh))
  (eachp [index e] entries
    (def f (facts-of e))
    (if (= f :prompt)
      (set turn (fresh))
      (when f
        (each s [session turn]
          (each edit (or (f :edits) [])
            (def file (or (get-in s [:by-path (edit :path)])
                          (let [file @{:path (edit :path) :added 0 :removed 0 :edits 0 :entries @[]}]
                            (array/push (s :files) file)
                            (put (s :by-path) (edit :path) file)
                            file)))
            (update file :added + (edit :added))
            (update file :removed + (edit :removed))
            (update file :edits inc)
            (put file :last-edit index)
            (unless (= index (last (file :entries))) (array/push (file :entries) index)))
          # A notice's check ran before the cell's edits, so it is evidence
          # only for earlier edits (a check counts after a strictly earlier
          # edit); the cell's own check is the newer one.
          (each c [;(or (f :earlier) []) (f :check)]
            (when c (put s (if (= (c :kind) :test) :last-test :last-build) [index c])))))))
  (def s (if (= scope :turn) turn session))
  # The newest edit first; files last edited in one cell keep their order.
  (seq [file :in (sort-by |[(- ($ :last-edit)) (index-of $ (s :files))] (array/slice (s :files)))]
    {:path (file :path) :added (file :added) :removed (file :removed) :edits (file :edits)
     :entries (tuple/slice (file :entries))
     # A test run after the edit says more than a build after it.
     :evidence (when-let [[_ c] (find |(and $ (> ($ 0) (file :last-edit))) [(s :last-test) (s :last-build)])] c)}))

(defn row-diffs
  "The diff texts of `row`'s file in `entries`, in the order its cells made them."
  [entries row]
  (seq [i :in (row :entries) :let [r (get-in entries [i :result])] :when r
        d :in (or (r :diffs) []) :when (and (= (d :path) (row :path)) (string? (d :diff)))]
    (d :diff)))
