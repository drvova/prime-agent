# Processes the kernel starts, as the host sees them after the fact: their
# pid-reuse identity, whether they still run, and signalling their group.
#
# Every command runs as the leader of its own process group, so a group is
# signalled by the leader's pid. A pid is only signalled while its recorded
# start identity proves it still names the same process: a recycled pid is
# left alone.

(defn start-id
  ```A process's pid-reuse identity: `proc:<starttime>` from /proc on Linux,
  else `ps:<lstart>`; nil when the process does not exist.```
  [pid]
  (when (and (int? pid) (pos? pid))
    (if (os/stat "/proc/self/stat")
      (when-let [stat (try (slurp (string "/proc/" pid "/stat")) ([_] nil))]
        # The fields after the command's closing parenthesis; starttime is the 22nd field overall.
        (def close (last (string/find-all ")" stat)))
        (def fields (filter |(not (empty? $)) (string/split " " (string/slice stat (+ close 2)))))
        (when-let [t (get fields 19)] (string "proc:" t)))
      (let [p (os/spawn ["ps" "-o" "lstart=" "-p" (string pid)] :p {:out :pipe :err :pipe})
            out (string/trim (string (ev/read (p :out) :all)))]
        (os/proc-wait p)
        (os/proc-close p)
        (unless (empty? out) (string "ps:" out))))))

(defn running?
  "Whether `pid` names a live process (a zombie, one that ended unwaited, does not)."
  [pid]
  (if (os/stat "/proc/self/stat")
    (if-let [stat (try (slurp (string "/proc/" pid "/stat")) ([_] nil))]
      (not= "Z" (first (string/split " " (string/slice stat (+ 2 (last (string/find-all ")" stat)))))))
      false)
    (truthy? (start-id pid))))

(defn signal-group
  ```Send `signal` ("TERM", "KILL" or "0") to the process group led by
  `pid`; true when it was delivered. The one place a group is signalled: a
  negative pid must follow `--`, because procps-ng's kill reads
  `kill -KILL -11` as `kill(-1)`, every process there is; and a pid of 1 or
  less is never a program the agent started.```
  [pid signal]
  (unless (and (int? pid) (> pid 1)) (errorf "signal-group: %v is not a program's pid" pid))
  (def p (os/spawn ["/bin/kill" (string "-" signal) "--" (string "-" pid)] :p {:out :pipe :err :pipe}))
  (ev/read (p :err) :all)
  (def code (os/proc-wait p))
  (os/proc-close p)
  (zero? code))

(defn group-alive?
  "Whether any process of the group led by `pid` still runs."
  [pid]
  (signal-group pid "0"))

(defn signal-child
  ```Send `signal` (:term, :kill, :int, ...) to `proc`, a child this process
  spawned (os/spawn) and has not yet waited for: the one way a single child
  is signalled. Its pid comes from the spawn, so it is never a group, never
  -1, and never a recycled pid while the child is unwaited (a zombie keeps
  it). Returns whether it was sent.```
  [proc signal]
  (def pid (get proc :pid))
  (unless (and (int? pid) (> pid 1)) (errorf "signal-child: %v is not a child's pid" pid))
  (if (nil? (get proc :return-code))
    (do (os/proc-kill proc false signal) true)
    false))

(defn signal-process
  ```Send `signal` ("TERM" or "KILL") to the one process `pid`, only while
  its start identity is `expected` (start-id): a recycled pid is left
  alone. The pid follows `--` and must be over 1, as in signal-group.
  Returns whether it was delivered.```
  [pid expected signal]
  (unless (and (int? pid) (> pid 1)) (errorf "signal-process: %v is not a program's pid" pid))
  (if (and expected (= expected (start-id pid)))
    (let [p (os/spawn ["/bin/kill" (string "-" signal) "--" (string pid)] :p {:out :pipe :err :pipe})]
      (ev/read (p :err) :all)
      (def code (os/proc-wait p))
      (os/proc-close p)
      (zero? code))
    false))
