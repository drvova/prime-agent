# The scheduled-jobs store: every session's jobs and the dispatches in
# flight, kept as one key of the agent store (src/log.janet), so a job and
# its claim survive a restart.
#
# The state is {:jobs [job ...] :dispatches [{:id :jobId :claimedAt
# :scheduledFor} ...]} (the Rust release's scheduled-jobs.json shape, which
# `import-file` reads). The daemon is the store's one writer (its lease on
# the agent dir), and every change is one read-modify-write under the
# store's fiber lock, so a claim and a cancel never interleave.
#
# The claim and catch-up rule: `claim-due` moves each due job's next run
# past the claim time and records a dispatch for it, in the same write. A
# job whose runs were missed (the daemon was down) is due once: its next run
# is counted from the claim, so the missed slots collapse into one firing. A
# dispatch still recorded when a daemon starts was cut off by its death:
# `recover-interrupted` releases it with lastError "Interrupted before
# scheduled operation completion" (a one-shot completes), and the job is not
# fired again for that slot.

(import ../log :as log)
(import ../types :as types)
(import ../schedule :as schedule)
(import ./jobs :as jobs)
(import ../std/json :as json)

(def interrupted-error "The lastError of a job whose dispatch a daemon's death cut off."
  "Interrupted before scheduled operation completion")

(defn make-store
  ```A job store over the agent store `log` (key "cron/jobs" unless :key).
  :on-change (fn []) is called after every write that changes the
  heartbeats or a kernel-scheduled job (the catalog a client lists).```
  [log &named key on-change]
  (def lock (ev/chan 1))
  (ev/give lock true)
  @{:log log :key (or key "cron/jobs") :lock lock :listeners (if on-change @[on-change] @[])
    :job-listeners @[]})

(defn on-change "Add a listener called when the job catalog changes." [st f] (array/push (st :listeners) f))

(defn on-jobs-change
  "Add a listener called after every write that changes any job (a run's new times included)."
  [st f]
  (array/push (st :job-listeners) f))

(defn notify "Call the store's change listeners." [st] (each f (st :listeners) (f)))

(defn state "The store's state {:jobs :dispatches}." [st]
  (def s (log/get-key (st :log) (st :key)))
  {:jobs (get s :jobs []) :dispatches (get s :dispatches [])})

(defn read-jobs "Every job, in stored order." [st] ((state st) :jobs))

(defn amend
  ```A job with the field-value pairs `changes` applied; a nil value removes
  the field (pairs, since a struct literal would drop it).```
  [job & changes]
  (def t (merge @{} job))
  (each [k v] (partition 2 changes) (put t k v))
  (table/to-struct t))

(defn- heartbeat-signature [jobs]
  (sort-by |($ :id)
           (seq [j :in jobs :when (and (jobs/heartbeat? j) (jobs/live? j))]
             (amend j :updatedAt nil :nextRunAt nil :lastRunAt nil :lastSkippedAt nil
                       :lastError nil :runCount nil))))

(defn mutate
  ```Run (f state) on a mutable copy of the state (@{:jobs @[] :dispatches
  @[]}) under the store's lock and write it when it changed; returns what f
  returns. Listeners hear a change of the heartbeats, job listeners one of
  any job.```
  [st f]
  (ev/take (st :lock))
  (defer (ev/give (st :lock) true)
    (def before (state st))
    (def s @{:jobs (array/slice (before :jobs)) :dispatches (array/slice (before :dispatches))})
    (def r (f s))
    (unless (and (deep= (tuple/slice (s :jobs)) (tuple/slice (before :jobs)))
                 (deep= (tuple/slice (s :dispatches)) (tuple/slice (before :dispatches))))
      (log/put-key (st :log) (st :key) {:jobs (tuple/slice (s :jobs)) :dispatches (tuple/slice (s :dispatches))})
      (unless (deep= (heartbeat-signature (before :jobs)) (heartbeat-signature (s :jobs)))
        (notify st))
      (unless (deep= (tuple/slice (s :jobs)) (tuple/slice (before :jobs)))
        (each g (st :job-listeners) (g))))
    r))

(defn update-jobs
  ```Replace each job for which (f job) answers a new job (nil keeps it), in
  one mutation; returns the new jobs, in order.```
  [st f]
  (mutate st (fn [s]
               (def changed @[])
               (eachp [i job] (s :jobs)
                 (when-let [n (f job)]
                   (put (s :jobs) i n)
                   (array/push changed n)))
               changed)))

(defn compare-iso
  "Order two optional ISO times, an absent one last."
  [a b]
  (cond (= a b) false
        (nil? a) false
        (nil? b) true
        (< (or (jobs/instant a) 0) (or (jobs/instant b) 0))))

(defn list-jobs "Every job, soonest next run first." [st] (sort (array/slice (read-jobs st)) |(compare-iso ($0 :nextRunAt) ($1 :nextRunAt))))

(defn- normalize-label [label]
  (when label (let [t (string/trim label)] (unless (empty? t) t))))

(defn new-job
  ```A new active job from `input` ({:activeSessionId :sessionId :sessionFile
  :cwd :label :prompt :schedule (text) :source :runtimeKind :deliveryMode
  :now}), its schedule already read as [sched first-run]. Raises `empty-error`
  for a blank prompt.```
  [input [sched first-run] now empty-error]
  (def prompt (string/trim (or (input :prompt) "")))
  (when (empty? prompt) (error empty-error))
  (def now-iso (schedule/iso now))
  {:id (types/new-id) :status "active" :source (or (input :source) "cron")
   :runtimeKind (input :runtimeKind) :deliveryMode (input :deliveryMode)
   :activeSessionId (input :activeSessionId) :sessionId (input :sessionId)
   :sessionFile (input :sessionFile) :cwd (input :cwd) :label (normalize-label (input :label))
   :prompt prompt :schedule sched :createdAt now-iso :updatedAt now-iso
   :nextRunAt (schedule/iso first-run) :runCount 0})

(defn add-job
  "Append a job to the store; returns it."
  [st job]
  (mutate st (fn [s] (array/push (s :jobs) job) job)))

(defn create
  "Create a plain scheduled job (source \"cron\" unless the input names one); returns it."
  [st input]
  (def now (or (input :now) (jobs/now-ms)))
  (when (empty? (string/trim (or (input :prompt) ""))) (error "Cron job prompt cannot be empty"))
  (add-job st (new-job (amend input :deliveryMode nil) (jobs/parse-job-schedule (or (input :schedule) "") now) now
                       "Cron job prompt cannot be empty")))

(defn- cancelled [job now]
  (amend job :status "cancelled" :nextRunAt nil :updatedAt (schedule/iso now)))

(defn resolve-path
  ```A path made absolute and lexically clean, as the Rust store compares
  session files: "." parts dropped, ".." taking off the part before it,
  rooted at "/". Links are not followed.```
  [path]
  (def parts @[])
  (each part (string/split "/" (or path ""))
    (case part
      "" nil
      "." nil
      ".." (array/pop parts)
      (array/push parts part)))
  (string "/" (string/join parts "/")))

(defn rebind-session-jobs
  ```Bind jobs stored for a session file to a live session (`binding`
  {:activeSessionId :sessionId :sessionFile :cwd}) on restore, or move a
  live session's jobs to a new file; returns the jobs rebound.```
  [st binding]
  (def target (resolve-path (binding :sessionFile)))
  (update-jobs st (fn [job]
                    (def same-file (= (resolve-path (job :sessionFile)) target))
                    (when (or (= (job :activeSessionId) (binding :activeSessionId)) same-file)
                      (unless (and (= (job :activeSessionId) (binding :activeSessionId))
                                   (= (job :sessionId) (binding :sessionId))
                                   same-file
                                   (= (job :cwd) (binding :cwd)))
                        (amend job ;(kvs binding)))))))

(defn cancel-jobs-for-session
  ```Cancel the live jobs of the session `filter` names by any of
  {:activeSessionId :sessionId :sessionFile}; returns them.```
  [st filter now]
  (update-jobs st (fn [job]
                    (when (and (jobs/live? job)
                               (or (some |(and (filter $) (= (filter $) (job $))) [:activeSessionId :sessionId])
                                   (and (filter :sessionFile)
                                        (= (resolve-path (filter :sessionFile)) (resolve-path (job :sessionFile))))))
                      (cancelled job now)))))

(defn cancel
  "Cancel a job; returns it, or nil when there is none or it was cancelled already."
  [st id now]
  (first (update-jobs st |(when (and (= ($ :id) id) (not= ($ :status) "cancelled")) (cancelled $ now)))))

(defn- ran [job now err]
  (amend job :status (if (= (get-in job [:schedule :kind]) "once") "completed" (job :status))
              :lastRunAt (schedule/iso now) :lastError err :runCount (inc (job :runCount))
              :updatedAt (schedule/iso now)))

(defn record-run
  ```Record one run of an active job: count it, roll its next run, complete a
  one-shot. Returns the job (unchanged when it is not active), or nil.```
  [st id &named now error]
  (def now (or now (jobs/now-ms)))
  (mutate st (fn [s]
               (prompt :done
                 (eachp [i job] (s :jobs)
                   (when (= (job :id) id)
                     (unless (= (job :status) "active") (return :done job))
                     (def sched (job :schedule))
                     (def next (case (sched :kind)
                                 "cron" (jobs/next-run-iso sched (inc now))
                                 "interval" (jobs/next-run-iso sched now)))
                     (put (s :jobs) i (amend (ran job now error) :nextRunAt next))
                     (return :done ((s :jobs) i))))
                 nil))))

(defn record-skip
  "Record a skipped run of an active job: roll its next run and stamp lastSkippedAt."
  [st id now]
  (mutate st (fn [s]
               (prompt :done
                 (eachp [i job] (s :jobs)
                   (when (= (job :id) id)
                     (unless (= (job :status) "active") (return :done job))
                     (put (s :jobs) i (amend job :nextRunAt (jobs/next-run-iso (job :schedule) now)
                                                  :lastSkippedAt (schedule/iso now)
                                                  :updatedAt (schedule/iso now)))
                     (return :done ((s :jobs) i))))
                 nil))))

(defn defer-next-run
  ```Push an active job's next run to `until` (the scheduler's failure
  backoff), never earlier: a later next run wins. Returns the job deferred,
  or nil.```
  [st id until]
  (first (update-jobs st (fn [job]
                           (when (and (= (job :id) id) (= (job :status) "active"))
                             (def current (jobs/instant (job :nextRunAt)))
                             (unless (and current (>= current until))
                               (amend job :nextRunAt (schedule/iso until) :updatedAt (schedule/iso (jobs/now-ms)))))))))

(defn due "The jobs due at `now`." [st now] (filter |(jobs/due? $ now) (read-jobs st)))

(defn due-job "Job `id` when it is due at `now`, else nil." [st id now]
  (find |(and (= ($ :id) id) (jobs/due? $ now)) (read-jobs st)))

(defn next-active-run-at
  "The soonest next run of an active job (ms), or nil."
  [st]
  (def times (seq [j :in (read-jobs st) :when (= (j :status) "active")
                   :let [t (jobs/instant (j :nextRunAt))] :when t] t))
  (unless (empty? times) (min ;times)))

(defn claim-due
  ```Claim every job due at `due-at`: roll its next run past `claimed-at` and
  record a dispatch, in one write. A job that already has a dispatch in
  flight is not dispatched twice: its slot is rolled and stamped skipped.
  Returns the dispatches [{:id :job} ...].```
  [st due-at claimed-at]
  (def claimed-iso (schedule/iso claimed-at))
  (mutate st (fn [s]
               (def in-flight (tabseq [d :in (s :dispatches)] (d :jobId) true))
               (def out @[])
               (eachp [i job] (s :jobs)
                 (when (jobs/due? job due-at)
                   (def rolled (amend job :nextRunAt (jobs/next-run-iso (job :schedule) claimed-at)
                                           :updatedAt claimed-iso))
                   (if (in-flight (job :id))
                     (put (s :jobs) i (amend rolled :lastSkippedAt claimed-iso))
                     (let [d {:id (types/new-id) :jobId (job :id) :claimedAt claimed-iso
                              :scheduledFor (or (job :nextRunAt) "")}]
                       (put (s :jobs) i rolled)
                       (array/push (s :dispatches) d)
                       (array/push out {:id (d :id) :job rolled})))))
               out)))

(defn claimed-job
  "The active job `id` while a dispatch of it is in flight, else nil."
  [st id]
  (def s (state st))
  (when (find |(= ($ :jobId) id) (s :dispatches))
    (find |(and (= ($ :id) id) (= ($ :status) "active")) (s :jobs))))

(defn record-dispatch-result
  ```Record a claimed dispatch's outcome (:outcome "ran" or "skipped", with
  :error when it failed): release the claim, count the run or stamp the
  skip, complete a one-shot. Returns the job, or nil.```
  [st dispatch-id &named now outcome error]
  (def now (or now (jobs/now-ms)))
  (def now-iso (schedule/iso now))
  (mutate st (fn [s]
               (prompt :done
                 (def i (find-index |(= ($ :id) dispatch-id) (s :dispatches)))
                 (unless i (return :done nil))
                 (def d ((s :dispatches) i))
                 (array/remove (s :dispatches) i)
                 (eachp [j job] (s :jobs)
                   (when (and (= (job :id) (d :jobId)) (= (job :status) "active"))
                     (def status (if (= (get-in job [:schedule :kind]) "once") "completed" (job :status)))
                     (put (s :jobs) j
                          (if (and (= outcome "skipped") (nil? error))
                            (amend job :status status :nextRunAt (jobs/next-run-iso (job :schedule) now)
                                        :lastSkippedAt now-iso :updatedAt now-iso)
                            (ran job now error)))
                     (return :done ((s :jobs) j))))
                 nil))))

(defn recover-interrupted
  ```Release the dispatches a previous process left in flight (only those in
  `ids` when given): each job is marked interrupted (lastError) and a
  one-shot completes; nothing is fired again. Returns the jobs recovered.```
  [st now &opt ids]
  (mutate st (fn [s]
               (def gone (filter |(or (nil? ids) (index-of ($ :id) ids)) (s :dispatches)))
               (def job-ids (tabseq [d :in gone] (d :jobId) true))
               (def kept (filter |(not (index-of $ gone)) (s :dispatches)))
               (array/clear (s :dispatches))
               (array/concat (s :dispatches) kept)
               (def out @[])
               (eachp [i job] (s :jobs)
                 (when (and (job-ids (job :id)) (= (job :status) "active"))
                   (def r (amend job :status (if (= (get-in job [:schedule :kind]) "once") "completed" "active")
                                      :lastError interrupted-error :updatedAt (schedule/iso now)))
                   (put (s :jobs) i r)
                   (array/push out r)))
               out)))

(defn- without-nulls [x]
  (cond
    (dictionary? x) (table/to-struct (tabseq [[k v] :pairs x :unless (= v :null)] k (without-nulls v)))
    (indexed? x) (tuple/slice (map without-nulls x))
    x))

(defn import-state
  ```Bring the jobs and dispatches of a parsed scheduled-jobs.json (the Rust
  release's) into the store, skipping a record that is not a job and a job
  it holds already, unless the incoming copy was updated later (an agent.db
  partition is newer than the file it replaced), which takes the held one's
  place; returns how many jobs came in.```
  [st parsed]
  (def valid? |(and (dictionary? $) (string? ($ :id)) (string? ($ :status)) (dictionary? ($ :schedule))
                    (string? ($ :prompt)) (string? ($ :activeSessionId))))
  (mutate st (fn [s]
               (def known (tabseq [[i j] :pairs (s :jobs)] (j :id) i))
               (def incoming (seq [j :in (get parsed :jobs []) :let [j (without-nulls j)]
                                   :when (valid? j)
                                   :let [held (known (j :id))]
                                   :when (or (nil? held)
                                             (> (or (jobs/instant (j :updatedAt)) 0)
                                                (or (jobs/instant (get-in s [:jobs held :updatedAt])) 0)))]
                               (amend j :runCount (get j :runCount 0))))
               (def ids (tabseq [j :in incoming] (j :id) true))
               (each j incoming
                 (if-let [held (known (j :id))] (put (s :jobs) held j) (array/push (s :jobs) j)))
               (when (some |(known ($ :id)) incoming)
                 (put s :dispatches (filter |(not (and (ids ($ :jobId)) (known ($ :jobId)))) (s :dispatches))))
               (each d (get parsed :dispatches [])
                 (when (and (dictionary? d) (ids (d :jobId))) (array/push (s :dispatches) (without-nulls d))))
               (length incoming))))

(defn import-file
  "import-state from the JSON file at `path`; 0 when it is absent or not JSON."
  [st path]
  (def parsed (when (os/stat path) (try (json/decode (slurp path)) ([_] nil))))
  (if (dictionary? parsed) (import-state st parsed) 0))
