# Regenerates test/fixtures/rust_agent_dir/ from the Rust release binary
# (`make rust-agent-dir-fixture`): a real agent dir the Rust build made in a
# temporary HOME with its faux provider (PRIME_AGENT_FAUX_SCRIPT), and the
# Rust print and json runs of one faux conversation. test/test-rust-agent-dir.janet
# opens it with the Janet build.
#
#   janet scripts/rust-agent-dir-fixture.janet <rust prime-agent> <fixture dir>
#
# What the Rust build is driven to make:
#   alpha    a print session (named in its first cell) with two prompts, an
#            eval cell that defines a value and writes a global and a local
#            harness entry; woken by `send` in the daemon, its cell defines a
#            scheduled job and a heartbeat; `schedule add` adds another job;
#            woken again, its turn holds a cell while the daemon is killed,
#            so the next daemon revives it and records a daemon_restart crash;
#            the two daemon turns write notes.txt in ~/work, which the
#            daemons' workspace checkpoints record; woken a last time, its
#            turn holds a cell that started a program while the daemon is
#            killed, and no daemon follows: agent.db keeps that turn's task
#            running, its transcript the call without a result, and the
#            daemon's orphan journal the program (stopped here)
#   delegate a print session whose cell spawns a subagent `kid`
#   settings.json, written before the runs, and auth.json (a fake key)
# agent.db is kept as its sqlite3 dump (agent.sql), so the fixture is text;
# the test puts it under a HOME of its own.
#
# Signals reach the daemon only through src/kernel/processes.janet; run it
# in a private process namespace (the Makefile target does).

(import ../src/std/json :as json)
(import ../src/kernel/processes :as processes)

(def [rust out] (slice (dyn :args) 1))
(unless (and rust out) (error "usage: janet scripts/rust-agent-dir-fixture.janet <rust prime-agent> <fixture dir>"))
# Both absolute: the runs below change the working directory.
(def rust (if (string/has-prefix? "/" rust) rust (string (os/cwd) "/" rust)))
(def out (if (string/has-prefix? "/" out) out (string (os/cwd) "/" out)))

# A fixed HOME: agent.db keeps each transcript line's byte offset, so the
# test swaps this path for one of the same length (`fixture-home`).
(def home "/tmp/pa-rust-agent-dir-0000000000")
(def agent (string home "/.prime/agent"))
(def socket (string home "/d/daemon.sock"))
(os/execute ["rm" "-rf" home] :p)
(os/execute ["mkdir" "-p" agent (string home "/d") (string home "/work")] :p)
(def work (string home "/work"))
# Every run's working directory (os/execute takes no :cd).
(os/cd work)

# The daemon's socket by its variable: `schedule` takes no --daemon-socket.
(def base-env
  {"PRIME_AGENT_DAEMON_SOCKET" socket "HOME" home "TMPDIR" home "PATH" (os/getenv "PATH") "DO_NOT_TRACK" "1" "PI_OFFLINE" "1" "LANG" "C.UTF-8"})

(defn wait-until
  "Poll `pred` every 0.1 s until it answers truthy; raises naming `what` after 120 s."
  [pred what]
  (def deadline (+ (os/clock :monotonic) 120))
  (var v (pred))
  (while (and (not v) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.1)
    (set v (pred)))
  (or v (errorf "timed out waiting for %s" what)))

(defn run
  "Run the Rust binary with `args` under `script`; returns [code stdout stderr]."
  [args script &opt extra]
  (def o (string home "/out.txt"))
  (def e (string home "/err.txt"))
  (def code
    (with [fo (file/open o :w)]
      (with [fe (file/open e :w)]
        (os/execute [rust ;args] :pe
                    (merge base-env (or extra {})
                           (if script {"PRIME_AGENT_FAUX_SCRIPT" (string (json/encode script))} {})
                           {:out fo :err fe })))))
  [code (string (slurp o)) (string (slurp e))])

(defn must
  "Run, and fail on a non-zero exit."
  [args script &opt extra]
  (def [code stdout stderr] (run args script extra))
  (unless (zero? code) (errorf "%j exited %d:\n%s\n%s" args code stdout stderr))
  stdout)

(defn eval-step [code] {"content" [{"type" "toolCall" "name" "eval" "arguments" {"code" code}}]})

# Settings as a user leaves them (auth.json comes last: a signed-in
# provider would be the runs' default model instead of the faux one).
(spit (string agent "/settings.json")
      (json/encode {"theme" "light" "defaultThinkingLevel" "high" "hideThinkingBlock" true
                    "compactionThreshold" 0.7}))

# alpha: two print prompts, its first cell names it and writes harness entries.
(must ["-p" "set things up"]
      {"responses" [(eval-step (string "(session-info \"name\" \"alpha\")\n"
                                       "(define greeting \"hello from the cell\")\n"
                                       "(harness-put \"memory\" \"fixture-note\" \"The fixture's global memory.\" global: #t)\n"
                                       "(harness-put \"memory\" \"local-note\" \"The fixture's local memory.\")\n"
                                       "(display greeting)"))
                    "first answer"]})
(must ["--continue" "-p" "and again"] {"responses" ["second answer"]})

# delegate: a cell that spawns a subagent, which answers.
(must ["-p" "delegate the work"]
      {"responses" [(eval-step "(session-info \"name\" \"delegate\")\n(rlm-spawn \"run the kid task\" name: \"kid\")")
                    "WAITING" "KID DONE"]
       "repeatLastResponse" true
       "children" {"kid" {"responses" ["kid finished"]}}})

# The Rust print and json runs of one faux conversation (a cell whose code
# reads the same in Scheme and Janet), for the Janet build to match.
(def conversation {"responses" [(eval-step "(+ 1 2)") "the sum is 3"]})
(def print-out (must ["--no-session" "-p" "add one and two"] conversation))
(def json-out (must ["--no-session" "--mode" "json" "-p" "add one and two"] conversation))

# The daemon: a process of its own, started on the fixed socket.
(defn start-daemon [script]
  (def p (os/spawn [rust "--mode" "daemon"] :pe
                   (merge base-env {"PRIME_AGENT_FAUX_SCRIPT" (string (json/encode script))
                                    :out (file/open "/dev/null" :w) :err (file/open "/dev/null" :w)})))
  (wait-until |(os/stat (string home "/d/daemon2.sock")) "the daemon's socket")
  # Answering: list succeeds.
  (wait-until |(zero? (first (run ["list"] nil))) "the daemon to answer")
  p)

(defn cli [& args] (must args nil))

(defn stop-daemon [p]
  (cli "shutdown" "--force")
  (os/proc-wait p))

(defn idle? [name]
  (def listing (cli "list"))
  (some |(and (string/has-prefix? name $) (string/find " idle " $)) (string/split "\n" listing)))

# Daemon 1: alpha, woken, defines a scheduled job and a heartbeat; the CLI adds a job.
(def d1 (start-daemon
          {"responses" [(eval-step (string "(event-define \"nightly\" #f kind: \"schedule\" prompt: \"run the nightly check\" timer: '((cron . \"0 3 * * *\")))\n"
                                           "(event-define \"pulse\" #f kind: \"heartbeat\" prompt: \"check in on the work\")\n"
                                           "(fs-write \"notes.txt\" \"the jobs' turn wrote this\")"))
                        "jobs set"]}))
(cli "send" "alpha" "set up the jobs")
(wait-until |(string/find "run the nightly check" (cli "schedule" "list")) "the scheduled job")
(wait-until |(idle? "alpha") "alpha's turn to end")
(cli "schedule" "add" "alpha" "every 5 minutes" "--" "do the thing")
(stop-daemon d1)

# Daemon 2: alpha's turn holds in a cell; the daemon dies under it.
(def started (string work "/started"))
(def go (string work "/go"))
(def d2 (start-daemon {"responses" [(eval-step "(bash \"echo changed by the held turn > notes.txt; touch started; until [ -f go ]; do sleep 0.05; done; echo released\")")
                                    "released"]}))
(cli "send" "alpha" "hold on")
(wait-until |(os/stat started) "the held cell")
(processes/signal-child d2 :kill)
(os/proc-wait d2)
(spit go "")

# Daemon 3: revives alpha (a daemon_restart crash) and settles its turn.
(def d3 (start-daemon {"responses" ["recovered after the restart"] "repeatLastResponse" true}))
(wait-until |(idle? "alpha") "alpha's revival")
(stop-daemon d3)

# Daemon 4: alpha's turn holds in a cell that started a program; the daemon
# dies under it and no daemon follows.
(def started2 (string work "/started2"))
(def go2 (string work "/go2"))
(def d4 (start-daemon {"responses" [(eval-step "(bash \"/bin/sleep 600 & touch started2; until [ -f go2 ]; do sleep 0.05; done\")")
                                    "never read"]}))
(cli "send" "alpha" "hold on again")
(wait-until |(os/stat started2) "the second held cell")
(processes/signal-child d4 :kill)
(os/proc-wait d4)
(spit go2 "")
# The program the dead daemon's journal lists is stopped (its group, as the
# built-in shell started it), so nothing outlives the run.
(def journals (string agent "/runtime-daemon"))
(each name (filter |(string/has-suffix? ".orphans.jsonl" $) (os/dir journals))
  (each line (string/split "\n" (string/trimr (slurp (string journals "/" name))))
    (def pid ((json/decode line) :pid))
    (when (processes/running? pid) (processes/signal-group pid "KILL"))))

(spit (string agent "/auth.json")
      (json/encode {"anthropic" {"type" "api_key" "key" "sk-ant-fixture-not-a-key"}}))
(os/chmod (string agent "/auth.json") 8r600)

# The fixture: the agent dir's files (the checkpoints' shadow store
# included) and agent.db as its dump.
(os/execute ["rm" "-rf" out] :p)
(os/execute ["mkdir" "-p" out] :p)
(def dump (let [p (os/spawn ["sqlite3" "-readonly" (string agent "/agent.db") ".dump"] :p {:out :pipe})
                text (ev/read (p :out) :all)]
            (unless (zero? (os/proc-wait p)) (error "sqlite3 .dump failed"))
            text))
(def version (let [p (os/spawn ["sqlite3" "-readonly" (string agent "/agent.db") "PRAGMA user_version;"] :p {:out :pipe})
                   text (string/trim (ev/read (p :out) :all))]
               (os/proc-wait p)
               text))
(spit (string out "/agent.sql") (string dump "PRAGMA user_version=" version ";\n"))
(def skipped-names ["agent.db" "agent.db-wal" "agent.db-shm" "logs" "runtime-daemon.lock"])
# Not the shadow git dir's sample hooks (git's templates, never run there).
(defn copy-tree [from to]
  (each name (filter |(not= "hooks" $) (sort (os/dir from)))
    (def src (string from "/" name))
    (def dst (string to "/" name))
    (case (os/lstat src :mode)
      :directory (do (os/mkdir dst) (copy-tree src dst))
      :file (spit dst (slurp src))
      nil)))
(os/mkdir (string out "/agent"))
(each name (sort (os/dir agent))
  (unless (index-of name skipped-names)
    (def src (string agent "/" name))
    (case (os/lstat src :mode)
      :directory (do (os/mkdir (string out "/agent/" name)) (copy-tree src (string out "/agent/" name)))
      :file (spit (string out "/agent/" name) (slurp src))
      nil)))
(spit (string out "/print.txt") print-out)
(spit (string out "/json.jsonl") json-out)
(os/execute ["rm" "-rf" home] :p)
(print "wrote " out)
