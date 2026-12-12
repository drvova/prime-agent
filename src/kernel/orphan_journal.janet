# The orphan journal: every program a session's commands start is journaled
# as it starts and as it ends, so the programs a crashed kernel (or a daemon
# that died) left running are reaped when the session is opened again.
#
# Ported from pa-core's `orphan_journal.rs`. A session's journal is one file of
# JSON lines, `<agent dir>/orphans/<session id>.jsonl`, appended one record per
# write: {:version 1 :pid :active :processStartId :recordedAt}. The latest
# record per pid wins; a torn last line (the process died mid-append) is
# skipped. A reap kills each group still recorded active whose leader's start
# identity still matches (a recycled pid is never signalled; a record without
# an identity is killed best-effort), then spends the journal, unless a kill
# failed for a record whose identity makes a later retry safe.

(import ../std/json :as json)
(import ./processes :as processes)

(defn journal-path
  "The journal of session `id` under the agent dir `dir`."
  [dir id]
  (string dir "/orphans/" id ".jsonl"))

(defn record
  ```Journal `pid` as running (`active` true, with its start identity) or
  ended. Best effort: a journal that cannot be written never fails the
  command, and the reason goes to `log` (fn [text data]).```
  [path pid active &opt log]
  (try
    (do
      (def dir (string/slice path 0 (last (string/find-all "/" path))))
      (unless (os/stat dir) (os/mkdir dir))
      (def rec @{:version 1 :pid pid :active active
                 :recordedAt (os/strftime "%Y-%m-%dT%H:%M:%SZ" (os/time))})
      (when active (when-let [sid (processes/start-id pid)] (put rec :processStartId sid)))
      # One write per record: a record written in pieces could interleave with another.
      (with [f (file/open path :a)]
        (file/write f (string (json/encode rec) "\n"))))
    ([err] (when log (log "orphan journal not written" {:path path :error (string err)})))))

(defn active
  ```The processes a journal still records as running: [{:pid :processStartId}
  ...] by pid. With `owner`, only the records of that owner pid (a Rust
  runtime daemon's journal, `runtime-daemon/<id>.orphans.jsonl`, names the
  daemon that wrote each record as :ownerPid).```
  [path &opt owner]
  (def latest @{})
  (when (os/stat path)
    (each line (string/split "\n" (slurp path))
      (unless (empty? line)
        # A crash can truncate only the last append.
        (when-let [r (try (json/decode line) ([_] nil))]
          (when (and (dictionary? r) (= 1 (r :version)) (int? (r :pid)) (pos? (r :pid))
                     (boolean? (r :active)) (or (nil? owner) (= owner (r :ownerPid))))
            (put latest (r :pid) r))))))
  (sort-by |($ :pid)
           (seq [r :in (values latest) :when (r :active)]
             {:pid (r :pid) :processStartId (r :processStartId)})))

(defn reap
  ```Kill the program groups journal `path` still records as running, and
  spend the journal. Returns the pids killed. `owner` as `active`'s.```
  [path &opt owner]
  (def killed @[])
  (var failed false)
  (var retry-safe true)
  (each o (active path owner)
    (def recorded (o :processStartId))
    (unless recorded (set retry-safe false))
    # Identity-free records: the best-effort kill; else only the same process.
    (when (or (nil? recorded) (= recorded (processes/start-id (o :pid))))
      (if (processes/signal-group (o :pid) "KILL")
        (array/push killed (o :pid))
        (set failed true))))
  (when (and (os/stat path) (or (not failed) (not retry-safe)))
    (os/rm path))
  killed)
