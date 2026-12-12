(use ./harness)
(import ../src/kernel/orphan_journal :as orphans)
(import ../src/kernel/processes :as processes)
(import ../src/kernel/worker :as worker)
(import ../src/session :as session)
(import ../src/log :as log)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-orphans-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn running?
  "Whether `pid` names a live process (a zombie has ended)."
  [pid]
  (def stat (try (slurp (string "/proc/" pid "/stat")) ([_] nil)))
  (and stat (not= "Z" (first (string/split " " (string/slice stat (+ 2 (last (string/find-all ")" stat)))))))))

(defn wait-until [what f]
  (ev/with-deadline 10 (while (not (f)) (ev/sleep 0.02)))
  (is (f) what))

(deftest the-reader-keeps-the-latest-record-per-pid-and-skips-a-torn-line
  (def path (string tmp "/read.jsonl"))
  (spit path (string (json/encode {:version 1 :pid 10 :active true :processStartId "proc:1" :recordedAt "t"}) "\n"
                     (json/encode {:version 1 :pid 11 :active true :recordedAt "t"}) "\n"
                     (json/encode {:version 1 :pid 10 :active false :recordedAt "t"}) "\n"
                     "{\"version\":1,\"pid\":12,\"act"))
  (is= @[{:pid 11}] (orphans/active path)))

(deftest a-reap-spends-stale-and-identity-free-records
  (def path (string tmp "/stale.jsonl"))
  (def p (os/spawn ["/bin/sh" "-c" "exit 0"] :p))
  (def dead (p :pid))
  (os/proc-wait p)
  (os/proc-close p)
  (each rec [{:version 1 :pid dead :active true :recordedAt "t"}
             {:version 1 :pid dead :active true :processStartId "proc:1" :recordedAt "t"}]
    (spit path (string (json/encode rec) "\n"))
    (orphans/reap path)
    (is (not (os/stat path)) "the journal is spent, not kept for a blind retry")))

(deftest a-reopened-session-reaps-what-its-crashed-kernel-left-running
  (def dir (string tmp "/agent"))
  (os/mkdir dir)
  (def st (log/open (string dir "/agent.wal")))
  (def opts {:dir dir :create true :cwd tmp :model "faux" :kernel-extra {:test-seams true}})
  (def s (session/open st "o1" opts))
  (def journal (orphans/journal-path dir "o1"))
  (def r (worker/kernel-eval (s :kernel) `(bash "/bin/sleep 600" :timeout 600)` :park-after 0.2))
  (is= :parked (r :status))
  (wait-until "the program is journaled" |(not (empty? (orphans/active journal))))
  (def pid (get-in (orphans/active journal) [0 :pid]))
  (is (string/has-prefix? "proc:" (get-in (orphans/active journal) [0 :processStartId])))
  (try (worker/kernel-test-crash (s :kernel)) ([_] nil))
  (wait-until "the kernel thread ended" |(not (get-in s [:kernel :open])))
  (is (running? pid) "a crashed kernel's program keeps running")
  (session/close s)
  (def s2 (session/open st "o1" {:dir dir}))
  (defer (session/close s2)
    (wait-until "the program was stopped" |(not (running? pid)))
    (is (empty? (orphans/active journal)))
    (is= (string/format session/lost-programs-notice 1) ((last (s2 :messages)) :text))))

(os/execute ["rm" "-rf" tmp] :p)

# The flake a full suite showed in test-web-chromium: a stopped browser's
# group still ran at the test's check, because a SIGKILL lands
# asynchronously and the leader's children die after it. kill-group returns
# only once nothing of the group runs, and a member that ended but is not
# reaped (here the leader, a zombie until it is waited for) is not running.
(deftest a-killed-group-runs-nothing-when-the-kill-returns
  (def p (os/spawn ["/usr/bin/setsid" "/bin/sh" "-c" "/bin/sleep 600 & /bin/sleep 600 & wait"] :p))
  (wait-until "the group's members started"
              |(= 2 (length (filter |(= (string (p :pid)) (get (string/split " " (string/slice $ (+ 2 (last (string/find-all ")" $))))) 2))
                                    (seq [e :in (os/dir "/proc") :when (scan-number e)
                                          :let [s (try (slurp (string "/proc/" e "/stat")) ([_] nil))]
                                          :when (and s (string/find "sleep" s))] s)))))
  (def before (processes/group-alive? (p :pid)))
  (def gone (processes/kill-group (p :pid)))
  # The leader, unwaited, still answers a signal 0 as a zombie.
  (def after [(processes/group-alive? (p :pid)) (processes/signal-group (p :pid) "0")])
  (os/proc-wait p)
  (os/proc-close p)
  (is= [true true [false true]] [before gone after]))

(report)
