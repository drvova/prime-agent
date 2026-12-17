# Functions a cell calls to reach the system, loaded only into eval session workers.
# Each one is a request the host performs under the session's native policy; a
# refusal or failure is the cell's error. Paths are relative to the session root.

(defn- request [& fields] (cap/call ;(map |(if (nil? $) "" (string $)) fields)))

(defn fs-read
  "Text of a file, optionally lines start..end (1-based, inclusive)."
  [path &named start end]
  (request "read" path start end))

(defn fs-write "Replaces or creates a file; returns its path." [path text]
  (request "write" path text))

(defn fs-edit "Replaces the single occurrence of old with new; returns the path." [path old new]
  (request "edit" path old new))

(defn- lines [text] (filter |(not (empty? $)) (string/split "\n" text)))

(defn fs-find "Files under path (default the root) whose name or path matches glob." [&named path glob]
  (lines (request "find" path glob)))

(defn fs-grep "Lines matching a regular expression, as \"path:line:text\"." [pattern &named path glob]
  (lines (request "grep" pattern path glob)))

(defn bash
  "Runs a shell command in the session root: {:exit status :output text}. A negative
  status is the signal that ended it. timeout is in milliseconds (default 120000).
  With :background true it returns {:job id} at once; see job-status."
  [command &named timeout background]
  (if background
    {:job (scan-number (request "job-start" command))}
    (do
      (def reply (request "bash" command timeout))
      (def newline (string/find "\n" reply))
      {:exit (scan-number (string/slice reply 0 newline)) :output (string/slice reply (+ newline 1))})))

(defn- job-id [handle] (if (dictionary? handle) (handle :job) handle))

(defn- job-state [id reply]
  (def newline (string/find "\n" reply))
  (def state (string/slice reply 0 newline))
  (def running (= state "running"))
  {:job id :running running
   :exit-code (unless running (scan-number (string/slice state (length "exited "))))
   :output (string/slice reply (+ newline 1))})

(defn job-status "Where a background job stands; :tail limits output to its last lines."
  [handle &named tail]
  (job-state (job-id handle) (request "job-status" (job-id handle) (or tail 0))))

(defn job-wait "Waits up to seconds (default 10) for a job to end, then its status."
  [handle &opt seconds]
  (job-state (job-id handle) (request "job-wait" (job-id handle) (math/round (* 1000 (or seconds 10))))))

(defn job-cancel "Kills a job's process group; whether it was still running." [handle]
  (= "true" (request "job-cancel" (job-id handle))))

(defn job-list "This session's background jobs." []
  (seq [line :in (string/split "\n" (request "job-list")) :when (not (empty? line))]
    (def [id state] (string/split " " line 0 3))
    {:job (scan-number id) :status state
     :command (string/slice line (+ (length id) (length state) 2))}))
