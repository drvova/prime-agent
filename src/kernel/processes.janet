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

(defn signal-process
  ```Send `signal` ("TERM", "KILL" or "0") to the one process `pid`, only
  while its start identity is still `identity` (from `start-id`, or a
  lease's processStartId): a recycled pid is left alone. For a program that
  leads no group of its own, such as a daemon a keeper started. True when it
  was delivered. As in `signal-group`, the pid follows `--` and a pid of 1
  or less is refused.```
  [pid signal identity]
  (unless (and (int? pid) (> pid 1)) (errorf "signal-process: %v is not a program's pid" pid))
  (when (and identity (= identity (start-id pid)))
    (def p (os/spawn ["/bin/kill" (string "-" signal) "--" (string pid)] :p {:out :pipe :err :pipe}))
    (ev/read (p :err) :all)
    (def code (os/proc-wait p))
    (os/proc-close p)
    (zero? code)))
