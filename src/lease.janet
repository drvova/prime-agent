# Session leases: one process at a time writes a session. A lease is the
# directory <agent dir>/session-leases/<sha256(canonical session path)>.lock
# holding owner.json; it is taken by renaming a ready candidate directory
# onto that name (atomic: the rename fails while another owner holds it), so
# a Janet daemon and a Rust one an earlier release left running see the same
# lease. An owner whose process is gone (or whose pid now names another
# process, by its start identity) is stale and is reclaimed. Every change of
# a lease directory (take, release, reclaim) runs under its guard lock
# (`with-guard`), as the Rust and TS products' do.

(import ./std/json :as json)
(import ./std/sha256 :as sha256)

(def lease-version "The owner.json format version." 1)

(defn own-pid "This process's pid." [] (scan-number (os/readlink "/proc/self")))

(defn- proc-stat-fields
  ```The fields of /proc/<pid>/stat after the command name (the state is the
  first), or nil when there is no such process.```
  [pid]
  (when-let [text (try (slurp (string "/proc/" pid "/stat")) ([_] nil))
             close (last (string/find-all ")" text))]
    (string/split " " (string/trim (string/slice text (inc close))))))

(defn process-start-id
  "A process's start identity, `proc:<start time>`, or nil when it is gone."
  [pid]
  (when-let [fields (proc-stat-fields pid)]
    (string "proc:" (fields 19))))

(defn process-alive?
  "Whether `pid` names a running process (a zombie does not count)."
  [pid]
  (def fields (and pid (proc-stat-fields pid)))
  (and fields (not= "Z" (first fields))))

(defn canonical-session-path
  ```The canonical spelling of a session path that may not exist yet: its
  nearest existing ancestor resolved, the missing tail joined back on.```
  [path]
  (var existing path)
  (def missing @[])
  (var canonical nil)
  (while (and (not canonical) (not (empty? existing)))
    (if-let [real (try (os/realpath existing) ([_] nil))]
      (set canonical real)
      (let [cut (last (string/find-all "/" existing))]
        (if (and cut (pos? cut))
          (do (array/insert missing 0 (string/slice existing (inc cut)))
            (set existing (string/slice existing 0 cut)))
          (set existing "")))))
  (if canonical (string/join [canonical ;missing] "/") path))

(defn lease-directory
  "Where the lease on the session at `session-path` lives under `agent-dir`."
  [agent-dir session-path]
  (string agent-dir "/session-leases/" (sha256/digest (canonical-session-path session-path)) ".lock"))

(defn- remove-tree [dir]
  (when (os/stat dir)
    (each f (os/dir dir) (os/rm (string dir "/" f)))
    (os/rmdir dir)))

(defn- read-owner [dir]
  (def path (string dir "/owner.json"))
  (when (os/stat path)
    (def [ok owner] (protect (json/decode (slurp path))))
    (unless ok (errorf "Corrupt session lease owner file: %s - %s" path owner))
    owner))

(def hosted-pid-base
  ```Where the ids of sessions hosted inside a Rust daemon start (pa-core
  `session::hosted`): above every real pid, so one names no process.```
  0x40000000)

(defn- owner-alive?
  ```Whether a lease's owner lives. A session hosted inside a Rust runtime
  daemon records a hosted id as its pid and the daemon as its `host`: from
  any other process it is alive exactly while that host is (the host
  releases the leases of the sessions that died in it). A host that is this
  very process (its pid with its start identity) is not looked through, and
  a hosted id this process does not run, as a Janet process runs none, is
  gone.```
  [owner]
  (def host (owner :host))
  (def own (own-pid))
  (def via-host (and (dictionary? host)
                     (or (not= (host :pid) own)
                         (and (host :processStartId) (not= (host :processStartId) (process-start-id own))))))
  (def [pid expected] (if via-host [(host :pid) (host :processStartId)] [(owner :pid) (owner :processStartId)]))
  (and (number? pid) (< pid hosted-pid-base) (process-alive? pid)
       (or (nil? expected) (= expected (process-start-id pid)))))

(defn live-owner
  "The live owner of the lease on `session-path` (its owner.json), or nil."
  [agent-dir session-path]
  (def owner (read-owner (lease-directory agent-dir session-path)))
  (when (and owner (owner-alive? owner)) owner))

(defn- reclaim [dir]
  (def stale (string dir ".stale-" (own-pid) "-" (string/join (map |(string/format "%02x" $) (os/cryptorand 6)))))
  (when (try (do (os/rename dir stale) true) ([_] false))
    (remove-tree stale)))

(def stale-guard-after "Seconds after which a guard is stale and may be reclaimed (TS `stale: 5000`)." 5)
(def fast-guard-attempts "Attempts before a fast guard acquisition gives up (TS `withLeaseGuard`'s 100 retries)." 100)

(defn with-guard
  ```Run (f) while holding the guard of the lease directory `dir`: a bare
  <dir>.guard directory (it stays empty: the TS product reclaims a foreign
  guard by rmdir), so lease changes by any process, Janet's, Rust's or the
  TS product's, never interleave. `wait` is :fast (the release path holds
  the guard only for bookkeeping, so after 100 tries it fails) or
  :through-stale (the open path outlasts the stale window, since a holder
  killed mid-change never releases its guard). A guard older than the
  window is reclaimed, but only while the lease's owner is provably gone (a
  live owner may hold it mid-release). Raises "Could not coordinate session
  lease: <dir>" when the guard stays busy.```
  [dir wait f]
  (def guard (string dir ".guard"))
  # A guard's age is read in whole seconds, so it is seen stale up to a
  # second after the window: the open path waits that second too.
  (def deadline (when (= wait :through-stale) (+ (os/clock :monotonic) stale-guard-after 1.5)))
  (var acquired false)
  (var attempt 0)
  (var exhausted false)
  (while (not (or acquired exhausted))
    (if (os/mkdir guard)
      (set acquired true)
      (do
        # Every contention spends the budget, stale or not.
        (++ attempt)
        (set exhausted (if deadline (>= (os/clock :monotonic) deadline) (>= attempt fast-guard-attempts)))
        (unless exhausted
          (def modified (os/stat guard :modified))
          (unless (and modified (> (- (os/time) modified) stale-guard-after)
                       (let [[ok owner] (protect (read-owner dir))]
                         (and ok (or (nil? owner) (not (owner-alive? owner)))))
                       (try (do (os/rmdir guard) true) ([_] false)))
            (ev/sleep (/ (+ 10 (% attempt 5)) 1000)))))))
  (unless acquired (errorf "Could not coordinate session lease: %s" dir))
  (defer (try (os/rmdir guard) ([_] nil)) (f)))

(defn acquire
  ```Take the lease on the session at `session-path` for this process, naming
  the session `session-id` in it. Raises "Session is already active in
  <owner>: <path>" while a live owner holds it; a stale owner is reclaimed.
  Returns the lease: {:dir :token :session-path}.```
  [agent-dir session-path &opt session-id]
  (def dir (lease-directory agent-dir session-path))
  (def parent (string agent-dir "/session-leases"))
  (unless (os/stat agent-dir) (os/mkdir agent-dir))
  (unless (os/stat parent) (os/mkdir parent))
  (def token (string/join (map |(string/format "%02x" $) (os/cryptorand 16))))
  (def pid (own-pid))
  (def owner {:version lease-version :token token :pid pid :processStartId (process-start-id pid)
              :activeSessionId session-id :sessionPath (canonical-session-path session-path)
              :createdAt (os/strftime "%Y-%m-%dT%H:%M:%SZ")})
  # The open path outlasts a guard a dead holder left (see with-guard).
  (with-guard dir :through-stale
    (fn []
      (var lease nil)
      (var attempts 0)
      (while (not lease)
        (when (>= attempts 8) (errorf "Could not take the session lease: %s" dir))
        (++ attempts)
        (def candidate (string dir ".candidate-" pid "-" token "-" attempts))
        (os/mkdir candidate)
        (spit (string candidate "/owner.json") (json/encode owner))
        (if (try (do (os/rename candidate dir) true) ([_] false))
          (set lease {:dir dir :token token :session-path (owner :sessionPath)})
          (do
            (remove-tree candidate)
            (def holder (read-owner dir))
            (when (and holder (owner-alive? holder))
              (let [sid (get holder :activeSessionId)]
                (errorf "Session is already active in %s: %s"
                        (if (and (string? sid) (not (empty? sid))) sid (string "another process (pid " (holder :pid) ")"))
                        (owner :sessionPath))))
            (reclaim dir))))
      lease)))

(defn release
  "Give up a lease taken by `acquire`, if this process still owns it."
  [lease]
  (try
    (with-guard (lease :dir) :fast
      (fn []
        (def owner (try (read-owner (lease :dir)) ([_] nil)))
        (when (and owner (= (owner :token) (lease :token)))
          (reclaim (lease :dir)))))
    # A guard busy past its budget leaves the lease to the stale reclaim.
    ([_] nil)))

(defn reclaim-dead-owner-leases
  ```Remove every lease under `agent-dir` whose owner is gone, each under its
  guard, and the directories interrupted reclaims left; returns how many.```
  [agent-dir]
  (def parent (string agent-dir "/session-leases"))
  (var n 0)
  (when (os/stat parent)
    (each name (os/dir parent)
      (def dir (string parent "/" name))
      (cond
        (string/has-suffix? ".lock" name)
        (when (try (with-guard dir :fast
                     (fn []
                       (def owner (try (read-owner dir) ([_] nil)))
                       (unless (and owner (owner-alive? owner))
                         (reclaim dir)
                         true)))
                ([_] nil))
          (++ n))
        # What an interrupted reclaim left.
        (string/find ".lock.stale-" name)
        (do (remove-tree dir) (++ n)))))
  n)
