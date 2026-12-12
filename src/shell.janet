# Running commands for a session, scoped to its session scope.
#
# A command runs under /bin/sh in the scope's working directory with exactly
# the scope's environment (never the process's): the directory change happens
# in the child (`cd -- <dir> && ...`), so the daemon's own working directory
# never moves. Output is read concurrently so a chatty program cannot fill its
# pipe and stall; a timeout, a cancelled caller, or an output overflow kills
# the program and its children (it runs as its own process-group leader).
# `run-builtin` runs the same command on the built-in shell (./shell/interp)
# instead, with the same options and result.

(import ./types :as types)
(import ./kernel/orphan_journal :as orphans)
(import ./shell/interp :as interp)
(import ./shell/streams :as streams)
(import ./kernel/processes :as processes)

(def default-timeout "Seconds a command may run by default." 120)
(def max-output "Bytes of output kept per stream." (* 1024 1024))

(defn sh-quote
  "Quote a string for /bin/sh."
  [s]
  (string "'" (string/replace-all "'" `'\''` s) "'"))

(defn- read-all-stream [stream limit on-output]
  (def buf @"")
  (var dropped 0)
  (while (def chunk (ev/read stream 65536))
    (when on-output (on-output (string chunk)))
    (def room (- limit (length buf)))
    (if (>= room (length chunk))
      (buffer/push buf chunk)
      (do
        (when (pos? room) (buffer/push buf (string/slice chunk 0 room)))
        (+= dropped (- (length chunk) (max room 0))))))
  [(string buf) dropped])

(defn- kill-group [proc]
  # The child is its own process group leader (setsid below): signal the group.
  (processes/signal-group (proc :pid) "KILL")
  (try (os/proc-kill proc) ([_] nil)))

(defn run
  ```Run `command` (a shell string) for `scope`. Options: :timeout (seconds),
  :stdin (string), :env (extra variables), :journal (the session's orphan
  journal, where the program is recorded while it runs), :program (the
  shell program, /bin/sh by default), :on-output (called with each chunk of
  output as it is read, stdout and stderr alike). Returns
  {:exit code :stdout s :stderr s :timed-out bool :truncated bytes}.```
  [scope command &named timeout stdin env journal program on-output]
  (def timeout (or timeout default-timeout))
  (def script (string "cd -- " (sh-quote (scope :cwd)) " && exec " (sh-quote (or program "/bin/sh")) " -c " (sh-quote command)))
  (def full-env (merge (scope :env) (or env {})
                       {:in (if stdin :pipe nil) :out :pipe :err :pipe}))
  (def setsid (if (os/stat "/usr/bin/setsid") ["/usr/bin/setsid"] []))
  (def proc (os/spawn [;setsid "/bin/sh" "-c" script] :e full-env))
  (types/scope-log scope :debug "shell run" {:command command})
  (def journal-log |(types/scope-log scope :warn $0 $1))
  (when journal (orphans/record journal (proc :pid) true journal-log))
  (when stdin
    (ev/go (fn [] (try (do (ev/write (proc :in) stdin) (ev/close (proc :in))) ([_] nil)))))
  (def out-ch (ev/chan 2))
  (ev/go (fn [] (ev/give out-ch [:out (read-all-stream (proc :out) max-output on-output)])))
  (ev/go (fn [] (ev/give out-ch [:err (read-all-stream (proc :err) max-output on-output)])))
  (var timed-out false)
  (def results @{})
  (def done
    (try
      (ev/with-deadline timeout
        (for _ 0 2 (def [k v] (ev/take out-ch)) (put results k v))
        (os/proc-wait proc))
      ([err]
        (set timed-out (= err "deadline expired"))
        (kill-group proc)
        (try (os/proc-wait proc) ([_] nil))
        (unless timed-out
          (when journal (orphans/record journal (proc :pid) false journal-log))
          (error err))
        nil)))
  (os/proc-close proc)
  (when journal (orphans/record journal (proc :pid) false journal-log))
  (def [out out-drop] (or (results :out) ["" 0]))
  (def [err err-drop] (or (results :err) ["" 0]))
  {:exit (if timed-out -1 (proc :return-code))
   :stdout out :stderr err :timed-out timed-out
   :truncated (+ out-drop err-drop)})

(defn run-builtin
  ```Run `command` on the built-in shell for `scope`: options and result as
  `run`, with :counts, where what the script named ran ({:in-process
  :spawned :handed-over :unavailable}). `PRIME_AGENT_SHELL` is `builtin` in
  its environment. The script's programs are journaled in :journal while
  they run and killed when it ends, times out or is cancelled.```
  [scope command &named timeout stdin env journal]
  (def out (streams/buffer-output max-output))
  (def err (streams/buffer-output max-output))
  # How a script, or a program it starts, can tell which shell runs it.
  (def sh (interp/new-shell (scope :cwd) (merge (scope :env) (or env {}) {"PRIME_AGENT_SHELL" "builtin"})
                            :journal journal :log |(types/scope-log scope :warn $0 $1)))
  (types/scope-log scope :debug "builtin shell run" {:command command})
  # The script runs on a fiber of its own. A deadline, or a cancel of the
  # caller (a stopped cell), stops the shell first and only then cancels
  # that fiber, so a utility it is in sees the stop rather than an error it
  # could take for its own fault, and the script ends there.
  (def done (ev/chan 1))
  (def script
    (ev/go (fn []
             (ev/give done (try [:ok (if (get-in sh [:shared :stopped])
                                       -1
                                       (interp/run-script sh command {0 (if stdin (streams/input-of-string stdin) (streams/no-input))
                                                                      1 out 2 err}))]
                             ([e f] [:error e f]))))))
  (var ended false)
  (var timed-out false)
  (def status
    (defer (do (interp/stop sh)
             (unless ended
               (unless (= :new (fiber/status script)) (ev/cancel script "shell stopped"))
               (ev/take done)))
      (def [kind v f] (try (ev/with-deadline (or timeout default-timeout) (ev/take done))
                        ([e f]
                          (unless (= e "deadline expired") (propagate e f))
                          (set timed-out true)
                          [:ok -1])))
      (unless timed-out (set ended true))
      (if (= kind :error) (propagate v f) v)))
  {:exit status :stdout (string (out :buf)) :stderr (string (err :buf))
   :timed-out timed-out :truncated (+ (out :dropped) (err :dropped))
   :counts (table/to-struct (get-in sh [:shared :counts]))})
