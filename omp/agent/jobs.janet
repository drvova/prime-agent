# Background jobs (OMP's async jobs: async/job-manager.ts, async/job-control.ts,
# tools/wait.ts, async-result.md): one registry per agent, whose jobs are of two kinds,
# seen, waited for and delivered the same way.
#   :task  a background subagent (agent/omp-task.janet, assembly's spawn handler): a
#          fiber runs it, at most :parallelism at once. While its result is owed it holds
#          the turn open (:hold); a turn's end cancels it (omp-jobs-reap).
#   :bash  a cell's (bash command :background true): the process is the host's (jobs.odin,
#          native/session-job), polled when the registry is read. It lives as long as its
#          eval session (across turns) and holds no turn, as OMP's observed shell jobs.
# A settled job is delivered once: as OMP's async-result notice at the next model request,
# in the wait tool's report, or (a bash job) to a cell that saw it end. Cells reach the
# registry through the hosted job operations (omp-job-handlers): one id space, ids the
# registry's ("Name", "Name-2", "bash-1"), statuses OMP's (running completed failed
# cancelled).

(defn omp-jobs-new
  "A registry; stop (fn [cancel on]), assembly's cancel-tree, cancels a task job."
  [&named parallelism stop]
  @{:jobs @[] :slots (ev/chan (or parallelism 4)) :ids @{} :waves 0 :bash 0 :stop stop})

(defn- add-job [jobs base fields]
  (var id base)
  (var n 1)
  (while ((jobs :ids) id) (++ n) (set id (string base "-" n)))
  (put (jobs :ids) id true)
  (def job (merge-into @{:id id :status :running :started (os/clock :monotonic)} fields))
  (array/push (jobs :jobs) job)
  job)

(defn- settle [job result]
  (put job :result result)
  (put job :settled (os/clock :monotonic))
  (put job :status :settled))

(defn omp-jobs-start
  "Starts one task job for row ({:name :agent :wake :checkout?}) under parent-cancel: (run
  job-cancel) -> its child's row, in its own fiber; job-cancel is its own cancel, registered
  in the parent's (:children) so the parent's cancel reaches it. Its id."
  [jobs row run parent-cancel &opt wave]
  (def job-cancel @{:cancelled false :sessions @{} :children @{}})
  (unless (parent-cancel :children) (put parent-cancel :children @{}))
  (put (parent-cancel :children) job-cancel true)
  (def job (add-job jobs (row :name) {:kind :task :label (row :name) :row row :wave wave :holds true :cancel job-cancel}))
  (put job :fiber
       (ev/go (fn []
                (ev/give (jobs :slots) true)
                (def result (try (run job-cancel) ([err] {:name (row :name) :status "error" :error (string err)})))
                (ev/take (jobs :slots))
                (settle job result)
                (put (parent-cancel :children) job-cancel nil))))
  (job :id))

(defn omp-jobs-start-bash
  "Starts command as a bash job of eval session session-id (native; refused unless the
  session may run commands); its id."
  [jobs session-id command]
  (def number (native/session-job session-id :start command))
  (def label (string/replace-all "\n" " " command))
  (put jobs :bash (inc (jobs :bash)))
  (def job (add-job jobs (string "bash-" (jobs :bash))
                    {:kind :bash :label (if (> (length label) 120) (string (string/slice label 0 117) "...") label)
                     :session session-id :number number}))
  (job :id))

# A running bash job settles once its process has ended (or its session, and with it the job).
(defn- refresh [job]
  (when (and (= :bash (job :kind)) (= :running (job :status)))
    (def state (native/session-job (job :session) :state (job :number)))
    (cond
      (nil? state) (settle job {:lost true :output ""})
      (not (state :running))
      (settle job {:code (state :code) :dropped (state :dropped)
                   :output (or (native/session-job (job :session) :output (job :number)) "")})))
  job)

(defn- current [jobs] (each job (jobs :jobs) (refresh job)) (jobs :jobs))

(defn omp-jobs-new-wave [jobs] (++ (jobs :waves)))

(defn omp-jobs-owed?
  "Whether a job's result is still to be delivered; holding: only jobs that hold the turn."
  [jobs &opt holding]
  (some |(and (not ($ :delivered)) (or (not holding) ($ :holds))) (current jobs)))

(defn omp-jobs-running [jobs] (filter |(= :running ($ :status)) (current jobs)))

# OMP's defaultWaveHoldMs, in seconds: a settled wave member waits this long for its siblings.
(defn- wave-hold [job] (min 60 (max 5 (/ (- (job :settled) (job :started)) 4))))

(defn omp-jobs-deliverable
  "Settled, undelivered jobs whose wave (if any) released them: every member settled, or
  the member's hold elapsed."
  [jobs]
  (def now (os/clock :monotonic))
  (filter (fn [job]
            (and (= :settled (job :status)) (not (job :delivered))
                 (or (nil? (job :wave))
                     (>= now (+ (job :settled) (wave-hold job)))
                     (all |(= :settled ($ :status)) (filter |(= (job :wave) ($ :wave)) (jobs :jobs))))))
          (current jobs)))

# OMP's WAIT_SETTLE_WINDOW_MS (tools/wait.ts), in seconds.
(def omp-wait-settle 1.5)
# OMP's WAIT_TOP_MIN_MS: a wait with nothing settled returns after this long (seconds).
(def omp-wait-window 240)

(defn omp-jobs-await
  "Waits until a job is deliverable (true), the cancel is set or the deadline passes (false);
  holding: while a job that holds the turn is owed (the :hold path), else while any is.
  With settle (seconds: the wait tool's omp-wait-settle), a job deliverable while others still
  run keeps the wait until they all settle or settle elapses (OMP's wait), so near-simultaneous
  completions share one report. Only the wait tool settles; the :hold path does not, as in OMP,
  so a model that answers without waiting can still get late results as a separate notice."
  [jobs cancel &opt deadline settle holding]
  (defn live? [] (and (not (and cancel (cancel :cancelled)))
                      (or (nil? deadline) (< (os/clock :monotonic) deadline))))
  (var ready false)
  (while (and (not ready) (live?) (omp-jobs-owed? jobs holding))
    (if (empty? (omp-jobs-deliverable jobs)) (ev/sleep 0.05) (set ready true)))
  (when (and ready settle)
    (def until (+ (os/clock :monotonic) settle))
    (while (and (live?) (< (os/clock :monotonic) until) (not (empty? (omp-jobs-running jobs))))
      (ev/sleep 0.05)))
  ready)

# A settled job's status: completed, failed or cancelled.
(defn- outcome [job]
  (def result (job :result))
  (if (= :task (job :kind))
    (case (omp-task-status result) "completed" "completed" "cancelled" "cancelled" "failed")
    (cond (or (job :cancelled) (result :lost)) "cancelled" (= 0 (result :code)) "completed" "failed")))

(defn- status-of [job] (if (= :running (job :status)) "running" (outcome job)))

# A settled bash job as its result (OMP's bash result: output, then a failed exit's code).
(defn- bash-result [job]
  (def {:code code :output output :dropped dropped :lost lost} (job :result))
  (cond
    lost "(stopped: its eval session ended)"
    (empty? output) (if (= 0 code) "(no output, exit code 0)" (string "(no output)\n\n[exit code " code "]"))
    (string (if dropped "[earlier output dropped]\n" "") (string/trimr output) (if (= 0 code) "" (string "\n\n[exit code " code "]")))))

(defn omp-jobs-take
  "Delivers the deliverable jobs: [{:id :kind :status :label :result}], a task's result its
  <task-result> block; merge-fn (fn [result-row-with-worktree]) -> merge summary, for isolated
  tasks."
  [jobs merge-fn]
  (seq [job :in (omp-jobs-deliverable jobs)]
    (put job :delivered true)
    (def result (job :result))
    {:id (job :id) :kind (job :kind) :label (job :label) :status (outcome job)
     :result (if (= :bash (job :kind))
               (bash-result job)
               (let [row (job :row)
                     summary (when (row :checkout)
                               (try (merge-fn (merge-into @{:worktree (row :checkout)} result))
                                 ([err] (string "Isolation: changes retained in worktree `" (get-in row [:checkout :name]) "` at `"
                                                (get-in row [:checkout :path]) "` (applying them failed: " err ")."))))]
                 (omp-task-block row result summary)))}))

(defn omp-jobs-reap
  "A turn's end: its running task jobs are cancelled and awaited, and the registry keeps only
  bash jobs still running or undelivered (they live with the session). Returns the worktrees
  of task jobs never delivered, for the caller to remove."
  [jobs]
  (defn tasks [] (filter |(and (= :task ($ :kind)) (= :running ($ :status))) (jobs :jobs)))
  (each job (tasks) ((jobs :stop) (job :cancel) true))
  (def deadline (+ (os/clock :monotonic) 30))
  (while (and (not (empty? (tasks))) (< (os/clock :monotonic) deadline)) (ev/sleep 0.05))
  (each job (tasks) (try (ev/cancel (job :fiber) "reaped") ([_] nil)))
  (def leftovers (seq [job :in (jobs :jobs) :when (and (= :task (job :kind)) (not (job :delivered)) (get-in job [:row :checkout]))]
                   (get-in job [:row :checkout])))
  (def kept (filter |(and (= :bash ($ :kind)) (not ($ :delivered))) (current jobs)))
  (array/clear (jobs :jobs))
  (array/concat (jobs :jobs) kept)
  leftovers)

# ---------------------------------------------------------------------------
# The cells' job operations, hosted by every eval session (agent/isolation.janet) over its
# registry: (job-start command) -> id; (job-wait id ms tail) -> the job's state once it has
# settled or ms passed (0: at once), {:job :status :running} and a bash job's :exit-code and
# :output (its last tail lines, when tail > 0); a bash job whose end a cell saw is
# delivered; (job-cancel id) -> whether it was running; (job-list) -> [{:job :kind :status
# :label}] (a cancelled bash job is delivered: the cell knows). Only a session that may run
# commands has jobs to reach; job-start is also refused natively.

(defn- find-job [jobs id]
  (or (find |(= id ($ :id)) (current jobs)) (errorf "no such job: %s" id)))

(defn- tail-lines [text n]
  (if (<= n 0)
    text
    (let [ended (string/has-suffix? "\n" text)
          lines (string/split "\n" (if ended (string/slice text 0 -2) text))]
      (string (string/join (slice lines (max 0 (- (length lines) n))) "\n") (if ended "\n" "")))))

(defn- state-of [job tail]
  (refresh job)
  (def running (= :running (job :status)))
  (def base {:job (job :id) :status (status-of job) :running running})
  (if (= :task (job :kind))
    base
    (let [{:session s :number n} job
          result (if running
                   {:output (or (native/session-job s :output n) "") :dropped (get (native/session-job s :state n) :dropped)}
                   (job :result))
          output (string (if (and (result :dropped) (<= tail 0)) "[earlier output dropped]\n" "") (result :output))]
      (unless running (put job :delivered true))
      (struct ;(kvs base) :exit-code (unless running (or (result :code) -9)) :output (tail-lines output tail)))))

(defn omp-job-handlers
  "The hosted job operations of eval session session (its :jobs registry)."
  [session]
  (def jobs (session :jobs))
  (defn hosted [f]
    (fn [args seconds]
      (unless (= :shell (get-in session [:limits :access])) (error "refused: this session may not run commands"))
      (f ;args seconds)))
  @{"job-start" (hosted (fn [command _] (omp-jobs-start-bash jobs (session :id) command)))
    "job-wait" (hosted (fn [id ms tail seconds]
                         (def job (find-job jobs id))
                         (def until (+ (os/clock :monotonic)
                                       (max 0 (min (/ (or (scan-number ms) 10000) 1000) 3600 (- seconds 0.1)))))
                         (while (and (= :running (job :status)) (not (session :cancelled)) (< (os/clock :monotonic) until))
                           (ev/sleep 0.02)
                           (refresh job))
                         (string/format "%j" (state-of job (or (scan-number tail) 0)))))
    "job-cancel" (hosted (fn [id _]
                           (def job (find-job jobs id))
                           (def running (= :running (job :status)))
                           (when running
                             (put job :cancelled true)
                             (if (= :bash (job :kind))
                               (do (native/session-job (job :session) :cancel (job :number))
                                 (put job :delivered true)) # the cell knows its outcome
                               ((jobs :stop) (job :cancel) true)))
                           (string running)))
    "job-list" (hosted (fn [_] (string/format "%j" (seq [job :in (current jobs)]
                                                       {:job (job :id) :kind (job :kind) :status (status-of job) :label (job :label)}))))})

# ---------------------------------------------------------------------------
# The model's view: OMP's async-result notice and wait tool.

(defn omp-async-notice
  "OMP's async-result <system-notice> for delivered jobs [{:id :result}]."
  [entries]
  (if (one? (length entries))
    (string "<system-notice>\nBackground job " ((first entries) :id) " has completed.\nResume your work using the result below.\n"
            ((first entries) :result) "\n</system-notice>")
    (string "<system-notice>\n" (length entries) " background jobs have completed. Resume your work using the results below.\n\n"
            (string/join (map |(string "── Job " ($ :id) " ──\n" ($ :result)) entries) "\n\n")
            "\n</system-notice>")))

(def omp-wait-nothing
  "Nothing to wait for: no background job or service you started is running, and no agent you messaged this run owes a reply. Other agents' results and messages arrive on their own.")

(defn omp-wait-report
  "The wait tool's report (job-control.ts buildJobResult): delivered entries [{:id :kind
  :status :label :result}] and the jobs still running [{:id :kind :label}]."
  [entries running]
  (def lines @[])
  (unless (empty? entries)
    (array/push lines (string "## Completed (" (length entries) ")\n"))
    (each e entries
      (array/push lines (string "### " (e :id) " [" (e :kind) "] — " (e :status)) (string "Label: " (e :label)) "```" (e :result) "```" "")))
  (unless (empty? running)
    (array/push lines (string "## Still Running (" (length running) ")\n"))
    (each j running (array/push lines (string "- `" (j :id) "` [" (j :kind) "] — " (j :label)))))
  (if (empty? lines) "No background jobs." (string/trimr (string/join lines "\n"))))

(def omp-wait-description
  "Wait only when blocked with nothing else to do.
Blocks on background jobs you started.
Nothing you started running? Returns at once.
- MUST wait only on your own jobs.
- NEVER wait for another agent's progress or for messages nobody owes you.
- Result in, other jobs still running? SHOULD act on it before waiting again.
- A wait on your own jobs returns only once one finishes.
Results auto-deliver.")
