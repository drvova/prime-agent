# The built-in shell's interpreter: runs a parsed script inside the daemon.
#
# A shell is data (`sh`): its working directory, variables and exported
# environment are the script's, seeded from the session scope; nothing here
# reads or changes the process's working directory or environment. Each
# stage of a pipeline runs on its own fiber with its own copy of the shell
# (a subshell, as bash runs them), connected by pipes (./streams); a stage
# that exits, returns or breaks ends only its own shell, and one whose
# reader has gone ends with status 141. Builtins (./builtins) and the
# utilities (./utilities) run in the daemon; a utility asked for what it
# does not implement hands its command to the program of the same name. Any
# other name a script runs is a program, started in its own process group
# in the script's directory with exactly the script's exported environment,
# journaled while it runs and killed when the script ends, times out or is
# cancelled. A background job (`&`) is a fiber; `$$` and `$!` are job
# numbers, never the daemon's pid. Function calls, `eval` and `source` nest
# at most `max-call-depth` deep. A process substitution `<(...)` runs to
# its end into a temporary file whose path is the word.

(import ./parse :as parse)
(import ./expand :as ex)
(import ./vars :as vars)
(import ./streams :as io)
(import ./builtins :as b)
(import ./conditions :as conditions)
(import ./utilities :as utilities)
(import ./util/invocation :as inv)
(import ../kernel/orphan_journal :as orphans)
(import ../kernel/processes :as processes)

(def max-call-depth "Function calls, eval and source nested deeper than this fail." 1000)

(defn- shell-message [e] (when (table? e) (e :shell/error)))

(defn- report
  ```Write the shell's error `msg` ("bash: ...") to `err`, naming the
  script's line as bash does.```
  [sh err msg]
  (def text (if (and (sh :line) (string/has-prefix? "bash: " msg))
              (string "bash: line " (sh :line) ": " (string/slice msg 6))
              msg))
  (try (io/write err text "\n") ([_] nil)))

(defn- fatal? [msg]
  (some |(string/find $ msg) ["unbound variable" "parameter null or not set" "parameter not set" ": syntax error" "bad substitution"]))

(defn- command-failed
  ```A command's status for its error `e` (raised on fiber `fib`): the
  shell's own error is reported on `err` and fails the command; one that is
  fatal (an unbound variable, a syntax error) ends the shell, and an
  expansion past the bounds ends the script's line. Any other error goes on.```
  [sh err e fib]
  (def m (shell-message e))
  (cond
    (nil? m) (propagate e fib)
    (e :shell/limit) (do (try (io/write err m "\n") ([_] nil)) (b/control :abort-line 1))
    (do (report sh err m)
      (if (fatal? m) (b/control :exit (if (string/find "syntax error" m) 2 1)) 1))))

(defn- spawn-fiber
  "Run `f` on a fiber the script tracks, so its end cancels it."
  [sh f]
  (def fibers (get-in sh [:shared :fibers]))
  (var fib nil)
  (set fib (ev/go (fn [] (defer (put fibers fib nil)
                           (unless (= :cancelled (get fibers fib)) (f))))))
  (put fibers fib true)
  fib)

(defn- cancel-fiber
  ```Cancel a fiber `spawn-fiber` started. One that has not run yet is
  marked instead, and ends as it starts: cancelled before its first
  resume, its error would reach no handler of the script's, and the event
  loop would print it on the process's stderr.```
  [sh fib why]
  (if (= :new (fiber/status fib))
    (put (get-in sh [:shared :fibers]) fib :cancelled)
    (ev/cancel fib why)))

(defn subshell
  "A copy of `sh` whose changes do not reach it."
  [sh]
  (merge sh {:vars (vars/copy (sh :vars)) :exported (table/clone (sh :exported))
             :funcs (table/clone (sh :funcs)) :args (array/slice (sh :args))
             :opts (table/clone (sh :opts)) :shopts (table/clone (sh :shopts))
             :locals (map table/clone (sh :locals))
             # A subshell keeps ERR with errtrace and DEBUG and RETURN with
             # functrace; it lists its parent's traps until it sets one.
             :traps (tabseq [name :in ["ERR" "DEBUG" "RETURN"]
                             :when (get-in sh [:opts (if (= name "ERR") :errtrace :functrace)])
                             :when (get-in sh [:traps name])]
                      name (get-in sh [:traps name]))
             :shown-traps (table/clone (b/visible-traps sh)) :traps-set false
             :dirstack (array/slice (sh :dirstack))}))

# ------------------------------------------------------------------
# Programs

(defn- executable? [p]
  (def st (os/stat p))
  (and st (not= (st :mode) :directory) (truthy? (string/find "x" (st :permissions)))))

(defn find-program
  "The path of program `name` for `sh` (its PATH), or nil."
  [sh name]
  (if (string/find "/" name)
    (let [p (b/path-in sh name)] (when (os/stat p) p))
    (some |(let [p (string (if (= $ "") (sh :cwd) (b/path-in sh $)) "/" name)] (when (executable? p) p))
          (string/split ":" (or (vars/scalar (get-in sh [:vars "PATH"])) "/usr/local/bin:/usr/bin:/bin")))))

(def- trampoline `cd -- "$1" && shift && exec "$@"`)
(def- setsid (when (os/stat "/usr/bin/setsid") "/usr/bin/setsid"))

(defn- kill-group
  ```Kill the process group a program this shell started leads. Only a pid
  the shell recorded in its children ever reaches here: `$$` and job pids
  are job numbers.```
  [pid]
  (processes/signal-group pid "KILL"))

(defn- count-run
  ```Count one run of `kind` (:in-process, :spawned, :handed-over or
  :unavailable) in the shell's counts, which the bash tool reports as its
  `shell.fact` (pa-shell's `Counts`).```
  [sh kind]
  (def counts (get-in sh [:shared :counts]))
  (put counts kind (+ 1 (counts kind))))

(defn- run-program [sh path argv io extra-env]
  (def shared (sh :shared))
  (def env (merge (b/env-of sh extra-env) {:in :pipe :out :pipe :err :pipe}))
  (def proc (os/spawn [;(if setsid [setsid] []) "/bin/sh" "-c" trampoline "sh" (sh :cwd) path ;(slice argv 1)] :e env))
  (def pid (proc :pid))
  (count-run sh :spawned)
  (def journal (shared :journal))
  (def log (shared :log))
  (when journal (orphans/record journal pid true log))
  (put (shared :children) pid true)
  (defer (do (put (shared :children) pid nil)
           (when journal (orphans/record journal pid false log)))
    (def done (ev/chan 3))
    (def input (io 0))
    (if (= (input :read) ((io/no-input) :read))
      (ev/close (proc :in))
      (ev/go (fn []
               (try (do (while (def c (io/read-chunk input)) (ev/write (proc :in) c)))
                 ([_] nil))
               (try (ev/close (proc :in)) ([_] nil)))))
    (each [k stream] [[1 (proc :out)] [2 (proc :err)]]
      (ev/go (fn []
               (try (while (def c (ev/read stream 65536)) (((get io k) :write) c))
                 ([e] (try (ev/close stream) ([_] nil))))
               (ev/give done k))))
    (def code (try (os/proc-wait proc)
                ([e] (kill-group pid) (try (os/proc-wait proc) ([_] nil)) (error e))))
    (ev/take done) (ev/take done)
    (os/proc-close proc)
    code))

# ------------------------------------------------------------------
# Redirections

(defn- descriptor-path [p]
  (case p
    "/dev/stdin" 0 "/dev/fd/0" 0 "/dev/stdout" 1 "/dev/fd/1" 1 "/dev/stderr" 2 "/dev/fd/2" 2
    nil))

(defn- open-output [sh path mode]
  (if (= path "/dev/null")
    (io/null-output)
    (let [p (b/path-in sh path)
          f (file/open p mode)]
      (unless f
        (ex/shell-error (string path ": " (case (os/stat p :mode)
                                            :directory "Is a directory"
                                            nil (if (os/stat (string p "/..")) "No such file or directory" "No such file or directory")
                                            "Permission denied"))))
      (io/file-output f))))

(defn- open-input [sh target]
  (def p (b/path-in sh target))
  (cond
    (= target "/dev/null") (io/no-input)
    (= :file (os/stat p :mode)) (io/input-of-string (slurp p))
    (= :directory (os/stat p :mode)) (ex/shell-error (string target ": Is a directory"))
    (ex/shell-error (string target ": No such file or directory"))))

(defn- apply-redirs
  "The streams `io` with `redirs` applied, and the outputs to close after."
  [sh redirs io]
  (def io (merge @{} io))
  (def opened @[])
  (defn fd-stream [target]
    (or (get io (scan-number target)) (ex/shell-error (string target ": Bad file descriptor"))))
  (each r redirs
    (def op (r :op))
    (def target (when (r :target) (ex/word-string sh (r :target))))
    (case op
      "<<" (put io (or (r :fd) 0) (io/input-of-string (ex/heredoc sh (r :heredoc))))
      "<<-" (put io (or (r :fd) 0) (io/input-of-string (ex/heredoc sh (r :heredoc))))
      "<<<" (put io (or (r :fd) 0) (io/input-of-string (string target "\n")))
      "<" (put io (or (r :fd) 0) (if-let [d (descriptor-path target)] (io d) (open-input sh target)))
      "<>" (put io (or (r :fd) 0) (if (os/stat (b/path-in sh target)) (open-input sh target) (io/no-input)))
      "<&" (put io (or (r :fd) 0) (if (= target "-") (io/no-input) (fd-stream target)))
      (let [fd (or (r :fd) 1)
            both (index-of op ["&>" "&>>"])]
        (defn put-out [o] (if both (do (put io 1 o) (put io 2 o)) (put io fd o)))
        (cond
          (and (= op ">&") (= target "-")) (put io fd (io/null-output))
          (and (= op ">&") (scan-number target)) (put io fd (fd-stream target))
          (descriptor-path target) (put-out (io (descriptor-path target)))
          (let [o (open-output sh target (if (index-of op [">>" "&>>"]) :ab :wb))]
            (array/push opened o)
            (if (= op ">&") (do (put io 1 o) (put io 2 o)) (put-out o)))))))
  [io opened])

(defn- exec-redirections
  ```An `exec` with only redirections: they stay for the rest of the shell. A
  file `exec` opened for a descriptor is closed when the descriptor is
  redirected again or closed (`n>&-`).```
  [sh redirs io]
  (def [new opened] (apply-redirs sh redirs io))
  (def files (get-in sh [:shared :exec-files]))
  (eachp [fd o] new
    (unless (= o (get io fd))
      (when-let [old (get files fd)]
        (when (= old (get io fd)) ((old :close)))
        (put files fd nil))
      (put io fd o)
      (when (index-of o opened) (put files fd o))))
  0)

# ------------------------------------------------------------------
# Commands

(var- run-list nil)
(var- run-source nil)
(var- run-command nil)
(var- run-argv nil)

(defn- trap-source
  ```Run trap `name`'s `action`. The shell's own error there (a syntax
  error in the handler) is reported as bash names it ("bash: error trap:
  ...") and the shell goes on.```
  [sh name action io]
  (try (run-source sh action io nil (or (sh :line) 1))
    ([e fib] (if-let [m (shell-message e)]
               (try (io/write (io 2) "bash: " (if (= name "ERR") "error" (string/ascii-lower name)) " trap: " (string/slice m 6) "\n") ([_] nil))
               (propagate e fib)))))

(defn- run-trap
  ```Run the handler of trap `name` with `$?` at `status`, unless it is
  unset, ignored ("") or a handler is already running; `$?` is `status`
  again after it.```
  [sh name io status]
  (def action (get-in sh [:traps name]))
  (unless (or (nil? action) (= action "") (sh :in-trap))
    (put sh :in-trap true)
    (put sh :status status)
    # The handler's commands count lines from the trapped command's; the
    # trapped command's line is $LINENO again after it.
    (def line (sh :line))
    (defer (do (put sh :in-trap false) (put sh :line line))
      (trap-source sh name action io))
    (put sh :status status)))

(defn- debug-trap
  "Run the DEBUG trap, with BASH_COMMAND `text`, before the command it names."
  [sh text io]
  (when (and (get-in sh [:traps "DEBUG"]) (not (sh :in-trap)))
    (b/set-var sh "BASH_COMMAND" text)
    (run-trap sh "DEBUG" io (sh :status))))

(defn- call-function [sh body argv io]
  (when (> (sh :depth) max-call-depth)
    (ex/shell-error (string (argv 0) ": maximum function nesting level exceeded (" max-call-depth ")")))
  (def saved-args (sh :args))
  (def frame @{})
  # A function does not see the ERR trap without errtrace, nor DEBUG and
  # RETURN without functrace; one it sets stays set after it returns.
  (def stashed (seq [name :in ["ERR" "DEBUG" "RETURN"]
                     :unless (get-in sh [:opts (if (= name "ERR") :errtrace :functrace)])]
                 [name (get-in sh [:traps name])]))
  (each [name _] stashed (put (sh :traps) name nil))
  (put sh :args (array/slice argv 1))
  (array/push (sh :locals) frame)
  (put sh :depth (inc (sh :depth)))
  (defer (do (put sh :args saved-args)
           (array/pop (sh :locals))
           (put sh :depth (dec (sh :depth)))
           (eachp [k [v e]] frame (put (sh :vars) k v) (put (sh :exported) k e))
           (each [name old] stashed (when (nil? (get-in sh [:traps name])) (put (sh :traps) name old))))
    (when (get-in sh [:opts :functrace]) (run-trap sh "DEBUG" io (sh :status)))
    (def status (try (run-command sh body io)
                  ([e fib] (if (b/control? e :return) (e :status) (propagate e fib)))))
    (run-trap sh "RETURN" io (sh :status))
    status))

(def- builtins (table/clone b/table))

(defn- run-utility [sh name argv io env]
  (def u {:name name :args (slice argv 1) :in (io 0) :out (io 1) :err (io 2) :cwd (sh :cwd)
          :env (fn [k] (or (get env k) (when (get-in sh [:exported k]) (vars/scalar (get-in sh [:vars k])))))
          :environment (fn [] (b/env-of sh env))
          :run (fn [argv io &opt cwd]
                 (def sub (subshell sh))
                 (when cwd (put sub :cwd cwd) (b/set-var sub "PWD" cwd))
                 (run-argv sub argv io {} true))
          :command? (fn [n] (truthy? (or (get builtins n) (get utilities/table n) (find-program sh n))))
          :find-program (fn [n] (find-program sh n))
          :utility? (fn [n] (truthy? (get utilities/table n)))})
  (def handed
    (if-let [p (find inv/process-path? (slice argv 1))]
      (string "the path " p)
      (try (do (put sh :util-status ((utilities/table name) u)) nil)
        ([e fib]
          (cond
            (inv/unsupported? e) (inv/unsupported? e)
            # The stream's own ends, the shell's controls, a stop and a
            # cancellation (raised where the utility waits on the event loop)
            # are not its faults.
            (or (= e io/epipe) (shell-message e) (and (table? e) (e :shell/control))
                (get-in sh [:shared :stopped])
                (let [waiting-in (get (first (debug/stack fib)) :name "")]
                  (or (string/has-prefix? "ev/" waiting-in) (= waiting-in "os/proc-wait"))))
            (propagate e fib)
            (do (put sh :util-status
                     (do (io/write (io 2) name ": Prime Agent's built-in " name " failed on an internal error: " (string e) "\n")
                       70))
              nil))))))
  (cond
    (nil? handed) (do (count-run sh :in-process) (sh :util-status))
    (find-program sh name) (do (count-run sh :handed-over) (run-program sh (find-program sh name) argv io env))
    (do (count-run sh :unavailable)
      (io/write (io 2) name ": " handed " is not supported by Prime Agent's built-in " name
                  ", and no " name " program is installed on this machine\n")
      2)))

(defn- run-external [sh argv io env]
  (def name (argv 0))
  (if-let [path (find-program sh name)]
    (if (= :directory (os/stat path :mode))
      (do (report sh (io 2) (string "bash: " name ": Is a directory")) 126)
      (run-program sh path argv io env))
    (do (report sh (io 2) (string "bash: " name ": " (if (string/find "/" name) "No such file or directory" "command not found")))
      127)))


(set run-argv
  (fn [sh argv io env no-functions]
    (def name (argv 0))
    (cond
      (and (not no-functions) (get-in sh [:funcs name])) (call-function sh (get-in sh [:funcs name]) argv io)
      (get builtins name) ((builtins name) sh argv io)
      (get utilities/table name) (run-utility sh name argv io env)
      (run-external sh argv io env))))

(defn- run-simple [sh cmd io]
  (put sh :sub-status nil)
  (def argv (ex/words sh (cmd :words)))
  (cond
    (empty? argv)
    (do (each a (cmd :assigns) (b/assign sh a))
      (def [_ opened] (apply-redirs sh (cmd :redirs) io))
      (each o opened ((o :close)))
      (or (sh :sub-status) 0))
    (and (= (argv 0) "exec") (= 1 (length argv))) (exec-redirections sh (cmd :redirs) io)
    (do
      (def [rio opened] (apply-redirs sh (cmd :redirs) io))
      (defer (each o opened ((o :close)))
        (when (get-in sh [:opts :xtrace])
          (io/write (rio 2) "+ " (string/join argv " ") "\n"))
        (try
          (if (or (get-in sh [:funcs (argv 0)]) (get builtins (argv 0)))
            # A function or builtin sees the assignments for its run.
            (let [names (map |($ :name) (cmd :assigns))
                  saved (map |[$ (get-in sh [:vars $])] names)]
              (each a (cmd :assigns) (b/assign sh a))
              (defer (each [k v] saved (put (sh :vars) k v))
                (run-argv sh argv rio {} false)))
            (let [env @{}]
              (each a (cmd :assigns) (put env (a :name) (ex/word-string sh (a :value))))
              (run-argv sh argv rio env false)))
          ([e fib] (command-failed sh (rio 2) e fib)))))))

(defn- in-cond [sh f]
  (put sh :in-cond (inc (sh :in-cond)))
  (defer (put sh :in-cond (dec (sh :in-cond))) (f)))

(defn- loop-body
  "Run a loop body; returns :break, :continue or nil, decrementing levels."
  [sh body io]
  (try (do (run-list sh body io) nil)
    ([e fib] (cond
               (b/control? e :break) (if (> (e :status) 1) (b/control :break (dec (e :status))) :break)
               (b/control? e :continue) (if (> (e :status) 1) (b/control :continue (dec (e :status))) :continue)
               (propagate e fib)))))

(defn- outcome [sh f]
  (try (f)
    ([e fib] (cond
               (b/control? e :exit) (e :status)
               (b/control? e :return) (e :status)
               (or (b/control? e :break) (b/control? e :continue)) (sh :status)
               (propagate e fib)))))

(defn- exit-trap
  ```A shell (the script's, or a subshell) ends with `status`: its EXIT
  trap runs once, with `$?` at it, and an `exit` there gives the status
  the shell ends with.```
  [sh io status]
  (if-let [action (get-in sh [:traps "EXIT"])]
    (do (put (sh :traps) "EXIT" nil)
      (put sh :status status)
      # bash counts an EXIT handler's lines from 1.
      (put sh :line nil)
      (outcome sh |(do (trap-source sh "EXIT" action io) status)))
    status))

(defn- run-compound [sh cmd io]
  (case (cmd :type)
    :group (run-list sh (cmd :body) io)
    :subshell (let [sub (subshell sh)]
                (exit-trap sub io (try (run-list sub (cmd :body) io)
                                    ([e fib] (if (b/control? e :exit) (e :status) (propagate e fib))))))
    :if (do (var result nil)
          (each [c body] (cmd :clauses)
            (when (and (nil? result) (= 0 (in-cond sh |(run-list sh c io))))
              (set result (run-list sh body io))))
          (or result (if (cmd :else) (run-list sh (cmd :else) io) 0)))
    :while (do (var status 0) (var going true)
             (while (and going (= (not (cmd :negate)) (= 0 (in-cond sh |(run-list sh (cmd :cond) io)))))
               (when (= :break (loop-body sh (cmd :body) io)) (set going false))
               (set status (sh :status)))
             status)
    :until (run-compound sh (merge cmd {:type :while :negate true}) io)
    :for (do (def items (if (cmd :words) (ex/words sh (cmd :words)) (sh :args)))
           (var going true)
           (var status 0)
           (each v items
             (when going
               (debug-trap sh (cmd :text) io)
               (b/set-var sh (cmd :name) v)
               (when (= :break (loop-body sh (cmd :body) io)) (set going false))
               (set status (sh :status))))
           status)
    # The DEBUG trap runs before each of the three parts, an empty one
    # shown as bash evaluates it, `((1))`.
    :arith-for (let [part (fn [src]
                            (def blank (= "" (string/trim src)))
                            (debug-trap sh (string "((" (if blank "1" src) "))") io)
                            (if blank 1 (ex/arith-text sh src)))]
                 (part (cmd :init))
                 (var going true)
                 (var status 0)
                 (while (and going (not= 0 (part (cmd :cond))))
                   (when (= :break (loop-body sh (cmd :body) io)) (set going false))
                   (set status (sh :status))
                   (when going (part (cmd :step))))
                 status)
    :arith (if (= 0 (ex/arith-text sh (cmd :src))) 1 0)
    :cond (if (conditions/cond-eval sh (cmd :expr)) 0 1)
    :case (do (def subject (ex/word-string sh (cmd :word)))
            (var result nil)
            (each [pats body] (cmd :items)
              (when (and (nil? result) (some |(ex/pattern-match? (ex/pattern sh $) subject) pats))
                (set result (run-list sh body io))))
            (or result 0))))

(def- yield-every "Commands a script runs between yields to the event loop." 128)

(set run-command
  (fn [sh cmd io]
    # A script that never waits still yields now and then, so a deadline or
    # a stop reaches it and other sessions' fibers run.
    (def shared (sh :shared))
    (def steps (inc (or (shared :steps) 0)))
    (put shared :steps steps)
    (when (zero? (% steps yield-every)) (ev/sleep 0))
    # A stopped shell starts no further command, even where the stop's
    # cancellation lost the race with a program's end.
    (when (shared :stopped) (error "shell stopped"))
    (put sh :cur-err (io 2))
    (when-let [line (cmd :line)] (put sh :line line))
    # The DEBUG trap runs before a simple command, a `((...))`, a `[[...]]`
    # and a `case` (and before each round of a `for` and each part of a
    # `for ((...))`, in run-compound).
    (case (cmd :type)
      :simple (debug-trap sh (cmd :text) io)
      :arith (debug-trap sh (string "((" (cmd :src) "))") io)
      :cond (debug-trap sh (cmd :text) io)
      :case (debug-trap sh (cmd :text) io)
      nil)
    (try
      (case (cmd :type)
        :simple (run-simple sh cmd io)
        :function (do (put (sh :funcs) (cmd :name) (cmd :body)) 0)
        (let [[io opened] (apply-redirs sh (or (cmd :redirs) []) io)]
          (defer (each o opened ((o :close)))
            (run-compound sh cmd io))))
      ([e f]
        (cond
          # A command whose reader has gone ends its shell, as SIGPIPE does.
          (= e io/epipe) (b/control :exit 141)
          (and (table? e) (e :shell/status)) (e :shell/status)
          (command-failed sh (io 2) e f))))))

(defn- set-pipestatus [sh statuses]
  (vars/put-array (sh :vars) "PIPESTATUS" (map string statuses) false))

(defn- run-pipeline [sh pl io]
  (def cmds (pl :cmds))
  (def statuses
    (if (= 1 (length cmds))
      [(run-command sh (cmds 0) io)]
      (do
        (def n (length cmds))
        (def pipes (seq [_ :range [1 n]] (io/pipe)))
        (def done (ev/chan n))
        (each i (range n)
          (def stage-io (merge io {0 (if (= i 0) (io 0) ((pipes (dec i)) 0))
                                   1 (if (= i (dec n)) (io 1) ((pipes i) 1))}))
          (def sub (subshell sh))
          (spawn-fiber sh
                       (fn []
                         # A stage is a subshell: exit, return, break and
                         # continue end only it.
                         (def s (try (run-command sub (cmds i) stage-io)
                                  ([e f] (cond (b/control? e :exit) (e :status)
                                               (b/control? e :return) (e :status)
                                               (b/control? e :break) 0
                                               (b/control? e :continue) 0
                                               (= e io/epipe) 141
                                               (do (ev/give done [i e f]) nil)))))
                         (when (< i (dec n)) ((((pipes i) 1) :close)))
                         (when (> i 0) ((((pipes (dec i)) 0) :close)))
                         (when s (ev/give done [i s])))))
        (def statuses (array/new-filled n 0))
        (for _ 0 n
          (def [i s f] (ev/take done))
          (if f (propagate s f) (put statuses i s)))
        statuses)))
  (set-pipestatus sh statuses)
  (def status (if (get-in sh [:opts :pipefail])
                (or (find |(not= $ 0) (reverse statuses)) 0)
                (last statuses)))
  (if (pl :bang) (if (= status 0) 1 0) status))

(defn- run-and-or [sh item io]
  (def chain [[nil (item :first)] ;(item :rest)])
  (var status 0)
  (var ran-last false)
  (eachp [k [op pl]] chain
    (def final (= k (dec (length chain))))
    (when (or (nil? op) (and (= op "&&") (= status 0)) (and (= op "||") (not= status 0)))
      (set status (if final (run-pipeline sh pl io) (in-cond sh |(run-pipeline sh pl io))))
      (put sh :status status)
      (set ran-last (and final (not (pl :bang))))))
  # A failure that `set -e` would end the shell on runs the ERR trap first,
  # unless the failure is a compound command's whose own last command ran
  # it already (bash runs it for simple commands, subshells, `((...))` and
  # `[[...]]`, not for a group, `if`, a loop or `case`).
  (def last-cmds (get-in chain [(dec (length chain)) 1 :cmds]))
  (when (and ran-last (not= status 0) (= 0 (sh :in-cond)))
    (unless (and (= 1 (length last-cmds))
                 (index-of ((last-cmds 0) :type) [:group :if :while :until :for :arith-for :case]))
      (run-trap sh "ERR" io status))
    (when (get-in sh [:opts :errexit]) (b/control :exit status)))
  status)

(defn- start-job [sh item io]
  (def shared (sh :shared))
  (def n (shared :next-job))
  (put shared :next-job (inc n))
  (def job @{:done (ev/chan 1)})
  (put (shared :jobs) n job)
  (def sub (subshell sh))
  (put sub :pid n)
  (put job :fiber (spawn-fiber sh (fn []
                    (def status (try (run-and-or sub (merge item {:background false}) (merge io {0 (io/no-input)}))
                                  ([e] (if (b/control? e :exit) (e :status) 1))))
                    # A `kill` already gave the job its status (143).
                    (unless (job :status) (put job :status status))
                    (ev/give (job :done) :done))))
  (put sh :last-job n)
  0)

(set run-list
  (fn [sh items io]
    (each item items
      (put sh :status (if (item :background) (start-job sh item io) (run-and-or sh item io))))
    (sh :status)))

(defn- parse-source
  "Parse `src` whose first line is `first-line` (`squeeze`: a `$(...)` body, see parse/parse)."
  [src first-line &opt squeeze]
  (try (parse/parse src first-line squeeze) ([e] (ex/shell-error (string/replace "bash: " "" e)))))

(set run-source
  (fn [sh src io args first-line]
    (when (> (sh :depth) max-call-depth) (ex/shell-error (string "maximum eval/source nesting level exceeded (" max-call-depth ")")))
    (def items (parse-source src first-line))
    (def saved (sh :args))
    (when args (put sh :args (array/slice args)))
    (put sh :depth (inc (sh :depth)))
    (defer (do (put sh :depth (dec (sh :depth))) (when args (put sh :args saved)))
      (try (run-list sh items io)
        ([e fib] (if (b/control? e :return) (e :status) (propagate e fib)))))))

(defn- cmdsub-run [sh src]
  (def out (io/buffer-output (inc ex/max-cmdsub-bytes)))
  (def sub (subshell sh))
  (def items (parse-source src (or (sh :line) 1) :squeeze))
  (def status (try (run-list sub items @{0 (io/no-input) 1 out 2 (or (sh :cur-err) (get-in sh [:shared :err]))})
                ([e fib] (if (b/control? e :exit) (e :status) (propagate e fib)))))
  (put sh :sub-status status)
  (put sh :status status)
  (string (out :buf)))

(defn- procsub-run
  ```A process substitution's path: `<(...)` runs to its end into a
  temporary file the shell removes when it stops.```
  [sh src dir]
  (when (= dir ">") (ex/shell-error ">(...): output process substitution is not supported by the built-in shell"))
  (def path (string "/tmp/pa-shell-" (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))
  (def f (or (file/open path :wb) (ex/shell-error (string path ": cannot create a temporary file"))))
  (array/push (get-in sh [:shared :temps]) path)
  (def out (io/file-output f))
  (defer ((out :close))
    (def sub (subshell sh))
    (try (run-list sub (parse-source src (or (sh :line) 1)) @{0 (io/no-input) 1 out 2 (or (sh :cur-err) (get-in sh [:shared :err]))})
      ([e fib] (unless (b/control? e :exit) (propagate e fib)))))
  path)

# ------------------------------------------------------------------
# Builtins that run commands

(defn- wait-job [sh n]
  (if-let [job (get-in sh [:shared :jobs n])]
    (do (when (nil? (job :status)) (ev/take (job :done)) (ev/give (job :done) :done))
      (put (get-in sh [:shared :jobs]) n nil)
      (job :status))
    127))

(defn- type-of [sh name]
  (cond
    (get-in sh [:funcs name]) [:function (string name " is a function")]
    (or (get builtins name) (get utilities/table name)) [:builtin (string name " is a shell builtin")]
    (find-program sh name) [:file (string name " is " (find-program sh name))]))

(merge-into builtins
  @{"source" (fn [sh argv io]
               (def path (or (get argv 1) (ex/shell-error "source: filename argument required")))
               (def p (b/path-in sh path))
               (unless (os/stat p) (ex/shell-error (string path ": No such file or directory")))
               (def status (run-source sh (slurp p) io (when (> (length argv) 2) (slice argv 2)) 1))
               # A sourced file's end runs the RETURN trap, as a function's does.
               (run-trap sh "RETURN" io (sh :status))
               status)
    "." (fn [sh argv io] ((builtins "source") sh argv io))
    "eval" (fn [sh argv io] (run-source sh (string/join (slice argv 1) " ") io nil (or (sh :line) 1)))
    "exec" (fn [sh argv io] (b/control :exit (run-argv sh (slice argv 1) io {} true)))
    "type" (fn [sh argv io]
             (var status 0)
             (each n (filter |(not (string/has-prefix? "-" $)) (slice argv 1))
               (if-let [[_ text] (type-of sh n)] (io/write (io 1) text "\n")
                 (do (report sh (io 2) (string "bash: type: " n ": not found")) (set status 1))))
             status)
    "command" (fn [sh argv io]
                (if (index-of (get argv 1) ["-v" "-V"])
                  (do (var status 0)
                    (each n (slice argv 2)
                      (if-let [[kind text] (type-of sh n)]
                        (io/write (io 1) (if (= (argv 1) "-V") text (if (= kind :file) (find-program sh n) n)) "\n")
                        (set status 1)))
                    status)
                  (run-argv sh (slice argv 1) io {} true)))
    "builtin" (fn [sh argv io]
                (if-let [f (get builtins (get argv 1))]
                  (f sh (slice argv 1) io)
                  (ex/shell-error (string "builtin: " (get argv 1 "") ": not a shell builtin"))))
    # `$$`, `$!` and a job's pid are job numbers, so `kill` never hands one to
    # the system: `kill $$` and `kill 0` end the script, a job number (or
    # `%n`) cancels that job, and only a program this script started is
    # signalled. Anything else is refused. Signal 0 only asks whether the
    # target is still there, and a job that has ended keeps its status.
    "kill" (fn [sh argv io]
             (def words (slice argv 1))
             (def first-word (get words 0 ""))
             (def [spec at] (cond
                              (index-of first-word ["-s" "-n"]) [(get words 1) 2]
                              (= first-word "--") [nil 1]
                              (and (string/has-prefix? "-" first-word) (> (length first-word) 1)) [(string/slice first-word 1) 1]
                              [nil 0]))
             (def probe (= spec "0"))
             (def targets (slice words at))
             (when (empty? targets) (ex/shell-error "kill: usage: kill [-s sigspec | -signum] pid | jobspec ..."))
             (var status 0)
             (defn gone [t] (io/write (io 2) "bash: kill: (" t ") - No such process\n") (set status 1))
             (each t targets
               (def n (scan-number (string/triml t "%")))
               (def job (when n (get-in sh [:shared :jobs n])))
               (cond
                 (nil? n) (do (io/write (io 2) "bash: kill: " t ": arguments must be process or job IDs\n") (set status 1))
                 (or (= n 0) (= n (sh :pid))) (unless probe (b/control :exit 143))
                 job (cond
                       (job :status) (when probe (gone t))
                       probe nil
                       (do (when-let [f (job :fiber)] (cancel-fiber sh f "killed"))
                         (put job :status 143)))
                 (get-in sh [:shared :children n]) (if probe
                                                     (unless (processes/group-alive? n) (gone t))
                                                     (kill-group n))
                 (gone t)))
             status)
    "wait" (fn [sh argv io]
             (if (> (length argv) 1)
               (last (map |(wait-job sh (scan-number (string/triml $ "%"))) (slice argv 1)))
               (do (each n (sort (keys (get-in sh [:shared :jobs]))) (wait-job sh n)) 0)))})

# What cannot be done to one script of a shared process (pa-shell's
# shims.rs `refuse`).
(each name ["umask" "ulimit" "suspend"]
  (put builtins name
       (fn [sh argv io]
         (io/write (io 2) name ": not available in Prime Agent's built-in shell: it would change the process every session shares (run the script under a system shell with `bash -c` or `sh -c` instead)\n")
         1)))

# ------------------------------------------------------------------
# Shells

(defn new-shell
  ```A shell for a script: working directory `cwd`, environment `env` (all
  exported), its programs journaled in `journal` with `log`.```
  [cwd env &named journal log err]
  (def vars @{})
  (eachp [k v] env (put vars k v))
  (unless (vars "IFS") (put vars "IFS" " \t\n"))
  (put vars "PWD" cwd)
  @{:vars vars :exported (tabseq [k :keys env] k true) :funcs @{} :args @[] :status 0
    :opts @{} :shopts @{} :traps @{} :dirstack @[] :cwd cwd :pid 1 :depth 0 :in-cond 0
    :locals @[] :name "bash"
    :cmdsub cmdsub-run :procsub procsub-run :job-pid (fn [sh n] (string n))
    :shared @{:children @{} :fibers @{} :jobs @{} :next-job 2 :journal journal :log log :err err
              :exec-files @{} :temps @[]
              :counts @{:in-process 0 :spawned 0 :handed-over 0 :unavailable 0}}})

(defn stop
  ```Stop everything a shell started: its fibers and its programs' process
  groups; remove its temporary files.```
  [sh]
  (def shared (sh :shared))
  (put shared :stopped true)
  (eachk f (table/clone (shared :fibers)) (cancel-fiber sh f "shell stopped"))
  (eachk pid (table/clone (shared :children)) (kill-group pid))
  (eachp [_ o] (shared :exec-files) (try ((o :close)) ([_] nil)))
  (each p (shared :temps) (try (os/rm p) ([_] nil))))

(defn wait-all
  "Wait until every background job the shell started has ended."
  [sh]
  (each n (sort (keys (get-in sh [:shared :jobs]))) (wait-job sh n)))

(defn run-script
  ```Run `src` on shell `sh` with streams `io` ({0 input 1 output 2 output});
  returns its exit status. A syntax error is status 2, reported on io 2. An
  expansion past the bounds fails the rest of its line, and the script goes
  on with the next. An EXIT trap runs as the script ends.```
  [sh src io]
  (def io (merge @{} io))
  (put (sh :shared) :err (io 2))
  (def items (try (parse/parse src)
               ([e] (io/write (io 2) e "\n") nil)))
  (if (nil? items)
    2
    (do
      # An expansion past the bounds ends the rest of its line only.
      (defn run-lines []
        (var skip-line nil)
        (each item items
          (unless (and skip-line (= (item :line) skip-line))
            (set skip-line nil)
            (try (run-list sh [item] io)
              ([e fib] (if (b/control? e :abort-line)
                         (do (put sh :status (e :status)) (set skip-line (item :line)))
                         (propagate e fib))))))
        (sh :status))
      (exit-trap sh io (outcome sh run-lines)))))
