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
  status is the signal that ended it. timeout is in milliseconds (default 120000)."
  [command &named timeout]
  (def reply (request "bash" command timeout))
  (def newline (string/find "\n" reply))
  {:exit (scan-number (string/slice reply 0 newline)) :output (string/slice reply (+ newline 1))})
