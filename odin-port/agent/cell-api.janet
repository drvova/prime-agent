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

(defn- fetch [url max-bytes]
  (def reply (request "fetch" url max-bytes))
  (def [status content-type final-url cut] (string/split "\n" reply 0 5))
  {:status (scan-number status) :content-type content-type :final-url final-url :whole (= cut "whole")
   :body (string/slice reply (+ 4 (length status) (length content-type) (length final-url) (length cut)))})

(defn web-read
  "Reads a URL as readable text: {:url :final-url :status :title :content-type :text
  :links :truncated}. HTML is made readable; other text is returned as sent."
  [source &named max-chars]
  (def url (if (dictionary? source) (source :url) source))
  (def page (fetch url (* 4 (or max-chars 20000))))
  (def type (string/ascii-lower (page :content-type)))
  (def readable
    (cond
      (or (string/find "html" type) (and (empty? type) (string/find "<html" (page :body))))
      (html->text (page :body))
      (or (string/has-prefix? "text/" type) (string/find "json" type) (string/find "xml" type) (empty? type))
      {:text (page :body) :links []}
      {:text (string "[" type " content, " (length (page :body)) " bytes, not shown]") :links []}))
  (def text (readable :text))
  (def limit (or max-chars 20000))
  {:url url :final-url (page :final-url) :status (page :status) :content-type (page :content-type)
   :title (readable :title)
   :links (map |{:text ($ :text) :url (resolve-url (page :final-url) ($ :url))} (readable :links))
   :truncated (or (not (page :whole)) (> (length text) limit))
   :text (string/slice text 0 (min limit (length text)))})

(defn web-search
  "Searches the web: {:provider :sources [{:title :url :snippet}] :text}."
  [query &named num-results]
  (def page (fetch (string "https://html.duckduckgo.com/html/?q=" (url-encode query)) 2000000))
  (def sources (take (or num-results 10) (duckduckgo-results (page :body))))
  {:provider "duckduckgo" :sources sources
   :text (string/join (seq [[i s] :pairs sources]
                        (string (+ i 1) ". " (s :title) "\n   " (s :url) "\n   " (s :snippet))) "\n")})

(defn rlm-query
  "One stateless question to this session's model; returns its answer. The model sees
  only prompt and :context, never the conversation."
  [prompt &named context max-tokens model]
  (request "rlm-query" prompt context max-tokens model))

(defn rlm-spawn
  "Runs subagents one level deeper, each on its own context with this session's reach,
  until they finish or this cell's time runs out. A prompt (with :name) returns one row;
  a list of up to 6 {:name :prompt :model?} tasks returns a row per task. A row is
  {:name :status \"done\"|\"error\"|\"cancelled\"|\"timeout\"|\"budget\"|\"refused\" :answer :error}."
  [prompt-or-tasks &named name model]
  (def single (string? prompt-or-tasks))
  (def tasks (if single
               [{:name (or name (error "rlm-spawn: :name is required")) :prompt prompt-or-tasks :model model}]
               prompt-or-tasks))
  (def rows (json-decode (request "rlm-spawn" (json-encode tasks))))
  (if single (first rows) rows))

(defn mcp-list
  "What MCP servers offer. Without a server: the configured server names
  (:kind \"connections\"). With one: its tools, or one tool's schema with :tool."
  [&opt server &named kind tool]
  (json-decode (request "mcp-list" server (or kind (if server "tools" "connections")) tool)))

(defn mcp-call
  "Calls an MCP tool with arguments (a struct/table); returns its structured content,
  text or content blocks. A result the server flags as an error raises."
  [server tool &opt arguments]
  (json-decode (request "mcp-call" server tool (json-encode (or arguments {})))))
