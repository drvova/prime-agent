# Functions a cell calls to reach the system, loaded only into eval session workers.
# Each one is a request the host performs under the session's native policy; a
# refusal or failure is the cell's error. Paths are relative to the session root.

(defn- request [& fields] (cap/call ;(map |(if (nil? $) "" (string $)) fields)))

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
      (def [status] (string/split " " (string/slice reply 0 newline)))
      {:exit (scan-number status) :output (string/slice reply (+ newline 1))})))

# OMP's coding tools (agent/omp-tools.janet) on this session's capabilities: the same
# functions back the model's read/write/edit/grep/glob/bash tools.
(def- shown-tags @{})
# Hashline named registers (`CUT … @name`), kept for the session like OMP's edit store.
(def- registers @{})

(defn- snapshot [path start count]
  (def reply (request "lines" path start count))
  (def newline (string/find "\n" reply))
  (def [kind total tag terminated] (string/split " " (string/slice reply 0 newline)))
  (def body (string/slice reply (+ newline 1)))
  (if (= kind "dir")
    {:dir true}
    (let [file @{:total (scan-number total) :tag tag :terminated (= terminated "1")}]
      (if (nil? count)
        (put file :text body)
        (let [lines (string/split "\n" body)]
          (when (= "" (last lines)) (array/pop lines))
          (put file :lines lines))))))

(defn- walk [path globs excludes flags depth limit]
  (def [header & rows] (string/split "\n" (request "walk" path globs excludes flags depth limit)))
  (def [total now] (string/split " " header))
  (def result @{:total (scan-number total) :now (scan-number now) :entries @[]})
  (each row rows
    (cond
      (string/has-prefix? "?" row) (put result :stopped (string/slice row 1))
      (not (empty? row))
      (let [[kind size mtime] (string/split " " row 0 4)
            path (string/slice row (+ 3 (length kind) (length size) (length mtime)))]
        (array/push (result :entries) {:dir (= kind "d") :size (scan-number size) :mtime (scan-number mtime) :path path}))))
  result)

(defn- search [regex path globs excludes flags keep]
  (def result @{:files @[]})
  (each row (string/split "\n" (request "search" regex path globs excludes flags keep))
    (cond
      (= row "!") (put result :capped true)
      (string/has-prefix? "?" row) (put result :stopped (string/slice row 1))
      (string/has-prefix? "#" row)
      (let [[count tag] (string/split " " (string/slice row 1) 0 3)]
        (array/push (result :files) @{:count (scan-number count) :tag tag :rows @[]
                                      :path (string/slice row (+ 3 (length count) (length tag)))}))
      (not (empty? row))
      (let [colon (string/find ":" row)]
        (array/push ((last (result :files)) :rows) [(scan-number (string/slice row 0 colon)) (string/slice row (+ 1 colon))]))))
  result)

# The documented file API (the eval guide, CELLS.md), over the same capabilities as the
# coding tools: lines, walk, search, write. A glob without "/" matches a file's name at
# any depth; one with "/" its path under :path.
(def- fs-output 262144)

(defn- fs-globs [glob]
  (cond (or (nil? glob) (empty? glob)) ""
        (string/find "/" glob) glob
        (string "**/" glob)))

(defn fs-read
  "Text of a file, optionally lines start..end (1-based, inclusive)."
  [path &named start end]
  (def from (max 1 (or start 1)))
  (def count (if end (max 0 (+ 1 (- end from))) (math/exp2 40)))
  (def file (snapshot path from count))
  (when (file :dir) (error "not a regular file"))
  (def out @"")
  (def shown (file :lines))
  (var cut nil)
  (loop [[i line] :pairs shown :until cut]
    (def line (if (string/has-suffix? "\r" line) (string/slice line 0 -2) line))
    (if (> (+ (length out) (length line) 1) fs-output)
      (set cut (+ from i))
      (buffer/push out line "\n")))
  # The capability stops short of a range over its own limit; that line was not shown.
  (when (and (nil? cut) (< (length shown) (min count (- (file :total) from -1))))
    (set cut (+ from (length shown))))
  (when cut (buffer/push out "[truncated; read from line " (string cut) "]\n"))
  (string out))

(defn fs-write "Replaces or creates a file; returns its path." [path text]
  (request "write" path text))

(defn fs-edit "Replaces the single occurrence of old with new; returns the path." [path old new]
  (when (empty? old) (error "the text to replace is empty"))
  (def file (snapshot path 1 nil))
  (when (file :dir) (error "path is a directory"))
  (def text (file :text))
  (def at (string/find old text))
  (unless at (error "the text to replace was not found"))
  (when (string/find old text (+ at (length old))) (error "the text to replace must occur exactly once"))
  (request "write" path (string (string/slice text 0 at) new (string/slice text (+ at (length old))))))

(defn- stop-note [result more]
  (cond more (string "[more " more "; narrow the search]")
        (result :stopped) (string "[stopped: " (result :stopped) "]")))

(defn fs-find "Files under path (default the root) whose name or path matches glob." [&named path glob]
  (def found (walk path (fs-globs glob) "" "h" 0 100000))
  (def paths (sort-by |(tuple ;(string/split "/" $)) (map |($ :path) (found :entries))))
  (def more (> (length paths) 2000))
  (def shown (if more (array/slice paths 0 2000) paths))
  (if-let [note (stop-note found (when more "results"))] (array/push shown note) shown))

(defn fs-grep "Lines matching a regular expression, as \"path:line:text\"." [pattern &named path glob]
  (def found (search pattern path (fs-globs glob) "" "" 1000))
  (def rows @[])
  (var size 0)
  (var more (found :capped))
  (each file (found :files)
    (when (> (file :count) (length (file :rows))) (set more true))
    (each [line text] (file :rows)
      (when (or (= (length rows) 1000) (> size fs-output)) (set more true) (break))
      (def row (string (file :path) ":" line ":" (string/slice text 0 (min 500 (length text)))))
      (+= size (+ 1 (length row)))
      (array/push rows row)))
  (if-let [note (stop-note found (when more "matches"))] (array/push rows note) rows))

(defn- run-command [command timeout-ms]
  (try
    (let [reply (request "bash" command timeout-ms)
          newline (string/find "\n" reply)
          [status elapsed] (string/split " " (string/slice reply 0 newline))]
      {:exit (scan-number status) :elapsed (scan-number elapsed) :output (string/slice reply (+ newline 1))})
    ([err]
      (def text (string err))
      (cond
        (string/has-prefix? "command timed out:\n" text) {:timed-out true :output (string/slice text 19)}
        (string/has-prefix? "command cancelled:\n" text) {:cancelled true :output (string/slice text 19)}
        (error err)))))

# :fetch is added below, where fetch is defined.
(def- tool-io @{:lines snapshot :walk walk :search search :write (fn [path text] (request "write" path text))
                :bash run-command :tags shown-tags :registers registers
                :syntax (fn [path text query] (request "syntax" path text query))
                :image (fn [path] (request "image" path))
                :ast (fn [& fields] (json-decode (request "ast" ;fields)))})

# The tool declared by spec on args: (tool/read "a.txt:1-5") names the first field; the
# rest are :field value pairs, checked against its contract.
(defn- tool-call [spec args]
  (def fields (spec :params))
  (def pairs (if (or (empty? args) (keyword? (first args))) args [((first fields) 0) ;args]))
  ((spec :run) (contract-decode fields (struct ;pairs)) tool-io))

(defn tool/read
  "OMP's read: (tool/read \"src/a.janet:10-20\") -> text; selectors :N :N- :N-M :N+K :-N :raw."
  [& args] (tool-call (omp-tool-spec "read") args))
(defn tool/write "OMP's write: (tool/write path :content text)." [& args] (tool-call (omp-tool-spec "write") args))
(defn tool/edit
  "OMP's edit: (tool/edit path :old_string a :new_string b :replace_all bool); in hashline
  mode (with-dyns [:omp-edit-mode :hashline] ...) (tool/edit :input patch)."
  [& args] (tool-call (omp-tool-spec "edit") args))
(defn tool/grep "OMP's grep: (tool/grep regex :path p :case b :gitignore b :skip n)." [& args] (tool-call (omp-tool-spec "grep") args))
(defn tool/glob "OMP's glob: (tool/glob :path \"src/**/*.janet\" :limit n)." [& args] (tool-call (omp-tool-spec "glob") args))
(defn tool/bash "OMP's bash: (tool/bash command :timeout seconds) -> text; a failure raises." [& args] (tool-call (omp-tool-spec "bash") args))
(defn tool/ast_grep
  "OMP's ast_grep: (tool/ast_grep \"foo($A)\" :path \"src\" :lang \"typescript\" :skip n) -> text."
  [& args] (tool-call (omp-ast-tool-specs "ast_grep") args))
(defn tool/ast_edit
  "OMP's ast_edit: (tool/ast_edit :ops [{:pat \"foo($A)\" :out \"bar($A)\"}] :paths [\"src\"]) -> text;
  the rewrite is applied at once."
  [& args] (tool-call (omp-ast-tool-specs "ast_edit") args))
(defn tool/lsp
  "OMP's lsp: (tool/lsp \"definition\" :file f :line n :symbol s), actions diagnostics
  definition references hover symbols rename type_definition implementation code_actions
  status capabilities reload request; :query :new_name :apply :timeout :payload. The
  language servers are the host's (sessions with shell access); edits are written here."
  [& args]
  (def pairs (if (odd? (length args)) [:action ;args] args))
  (omp-lsp (contract-decode lsp-params (struct ;pairs))
           (merge tool-io {:lsp (fn [payload] (json-decode (request "lsp" (json-encode payload))))})))
(defn tool/debug
  "OMP's debug: (tool/debug \"launch\" :program p :args [..]), then set_breakpoint (:file :line
  or :function), continue, step_over, step_in, step_out, pause, threads, stack_trace, scopes,
  variables (:scope_id/:variable_ref), evaluate (:expression), output, terminate, sessions.
  The debug adapters are the host's (sessions with shell access)."
  [& args]
  (def pairs (if (odd? (length args)) [:action ;args] args))
  (omp-debug (contract-decode dap-params (struct ;pairs))
             (fn [payload] (json-decode (request "dap" (json-encode payload))))))

(defn- job-id [handle] (if (dictionary? handle) (handle :job) handle))

# A worktree handle: the row worktree-create returned (anything with :name and :path),
# or its name with :kind "worktree" (Rust's job verbs take worktrees the same way).
(defn- worktree? [handle kind]
  (or (= kind "worktree") (and (dictionary? handle) (handle :path) (handle :name) (nil? (handle :job)))))
(defn- worktree-name [handle]
  (def name (if (dictionary? handle) (handle :name) handle))
  (unless (string? name) (error "a worktree is the row worktree-create returned, or its name"))
  (string/trim name))

(defn- job-state [id reply]
  (def newline (string/find "\n" reply))
  (def state (string/slice reply 0 newline))
  (def running (= state "running"))
  {:job id :running running
   :exit-code (unless running (scan-number (string/slice state (length "exited "))))
   :output (string/slice reply (+ newline 1))})

(defn job-status
  "Where a background job stands; :tail limits output to its last lines. For a worktree,
  its row, or with :diff true its changes since it was made (the carried changes
  excluded) as a patch."
  [handle &named tail kind diff]
  (cond
    (worktree? handle kind)
    (if diff
      (json-decode (request "worktree-diff" (worktree-name handle)))
      (let [name (worktree-name handle)]
        (or (find |(= name ($ :name)) (json-decode (request "worktree-list")))
            (errorf "no worktree named '%s' in this session" name))))
    diff (error "job-status: diff: is for a worktree")
    (job-state (job-id handle) (request "job-status" (job-id handle) (or tail 0)))))

(defn job-wait "Waits up to seconds (default 10) for a job to end, then its status."
  [handle &opt seconds]
  (job-state (job-id handle) (request "job-wait" (job-id handle) (math/round (* 1000 (or seconds 10))))))

(defn job-cancel
  "Kills a job's process group; whether it was still running. A worktree is removed
  (true); unmerged changes refuse that unless :force true."
  [handle &named kind force]
  (if (worktree? handle kind)
    (json-decode (request "worktree-remove" (worktree-name handle) (if force "true" "false")))
    (= "true" (request "job-cancel" (job-id handle)))))

(defn job-list "This session's background jobs; with :kind \"worktree\" its worktrees." [&named kind]
  (case kind
    "worktree" (json-decode (request "worktree-list"))
    nil (seq [line :in (string/split "\n" (request "job-list")) :when (not (empty? line))]
          (def [id state] (string/split " " line 0 3))
          {:job (scan-number id) :status state
           :command (string/slice line (+ (length id) (length state) 2))})
    (errorf "job-list: kind %j is not \"worktree\"" kind)))

(defn worktree-create
  "A new git checkout of :base (a commit, default \"HEAD\") of the session's repository,
  named name (1 to 64 letters, digits, \".\", \"_\" or \"-\"), kept outside the project:
  {:name :path :repo :base :exists}. Unless :carry-changes false, your uncommitted changes
  (staged, unstaged, untracked) are copied into it. Give a subagent its own checkout with
  it; bring its changes home with worktree-merge; remove it with (job-cancel wt)."
  [name &named base carry-changes]
  (json-decode (request "worktree-create" name (or base "HEAD") (if (= false carry-changes) "false" "true"))))

(defn worktree-merge
  "Brings a worktree's changes home: {:status :files :conflicts :branch :ok}. :strategy
  \"patch\" (default) applies them to your checkout only when a `git apply` check passes,
  as is or three-way; on a conflict nothing is applied and :conflicts lists the paths.
  \"branch\" commits them to omp/worktree/<name> instead (a worktree already merged to a
  Prime-era prime-agent/worktree/<name> keeps that branch). :dry-run true only checks.
  status is \"applied\", \"clean\" (a dry run that would apply), \"conflicts\", \"empty\" or
  \"branch\"; :branch is false unless the changes went to one."
  [target &named strategy dry-run]
  (json-decode (request "worktree-merge" (worktree-name target) (or strategy "patch") (if dry-run "true" "false"))))

(defn- fetch [url max-bytes]
  (def reply (request "fetch" url max-bytes))
  (def [status content-type final-url cut] (string/split "\n" reply 0 5))
  {:status (scan-number status) :content-type content-type :final-url final-url :whole (= cut "whole")
   :body (string/slice reply (+ 4 (length status) (length content-type) (length final-url) (length cut)))})

(put tool-io :fetch fetch)

(defn- readable
  "A fetched page as web-read shows it, its text cut at limit characters."
  [url page limit]
  (def type (string/ascii-lower (page :content-type)))
  (def readable
    (cond
      (or (string/find "html" type) (and (empty? type) (string/find "<html" (page :body))))
      (html->text (page :body))
      (or (string/has-prefix? "text/" type) (string/find "json" type) (string/find "xml" type) (empty? type))
      {:text (page :body) :links []}
      {:text (string "[" type " content, " (length (page :body)) " bytes, not shown]") :links []}))
  (def text (readable :text))
  {:url url :final-url (page :final-url) :status (page :status) :content-type (page :content-type)
   :title (readable :title)
   :links (map |{:text ($ :text) :url (resolve-url (page :final-url) ($ :url))} (readable :links))
   :truncated (or (not (page :whole)) (> (length text) limit))
   :text (string/slice text 0 (min limit (length text)))})

(defn web-read
  "Reads a URL as readable text: {:url :final-url :status :title :content-type :text
  :links :truncated}. HTML is made readable; other text is returned as sent."
  [source &named max-chars]
  (def url (if (dictionary? source) (source :url) source))
  (readable url (fetch url (* 4 (or max-chars 20000))) (or max-chars 20000)))

# web-crawl (Rust: pa-core web_crawl/mod.rs, the kernel's web-crawl over HTTP).
(def- crawl-limits {:max-pages [20 200] :max-depth [3 25] :max-chars [8000 200000] :timeout [20 600]})
(def- crawl-total-chars 400000)
(def- crawl-page-bytes 2000000)

(defn- crawl-option [name value]
  (def [default most] (crawl-limits name))
  (cond
    (nil? value) default
    (and (number? value) (>= value 1) (or (= name :timeout) (int? value))) (min value most)
    (errorf "web-crawl: %s must be a positive %s" name (if (= name :timeout) "number" "integer"))))

(defn- url-parts
  "[scheme authority path] of an absolute http(s) URL, or nil; the fragment is dropped."
  [url]
  (when-let [[scheme authority path]
             (peg/match ~(* (/ (<- (* (set "hH") (set "tT") (set "tT") (set "pP") (? (set "sS")))) ,string/ascii-lower)
                            "://" (<- (some (if-not (set "/?#") 1))) (<- (any (if-not "#" 1))))
                        url)]
    [scheme authority (if (empty? path) "/" path)]))

# The host a same-site check compares (Rust's on_site): lowercase, no user, port or "www.".
(defn- site-host [authority]
  (def host (string/ascii-lower (last (string/split "@" authority))))
  (def host (if (string/has-prefix? "[" host) (first (string/split "]" host)) (first (string/split ":" host))))
  (if (string/has-prefix? "www." host) (string/slice host 4) host))

# robots.txt rules for every agent ("*"): longest matching prefix wins, Allow on a tie.
(defn- robots-rules [text]
  (def rules @[])
  (var applies false)
  (var in-agents false)
  (each line (string/split "\n" text)
    (def line (string/trim (first (string/split "#" line))))
    (when-let [colon (string/find ":" line)]
      (def key (string/ascii-lower (string/trim (string/slice line 0 colon))))
      (def value (string/trim (string/slice line (+ colon 1))))
      (case key
        "user-agent" (do (unless in-agents (set applies false))
                       (set in-agents true)
                       (when (= value "*") (set applies true)))
        "allow" (do (set in-agents false) (when (and applies (not (empty? value))) (array/push rules [value true])))
        "disallow" (do (set in-agents false) (when (and applies (not (empty? value))) (array/push rules [value false])))
        (set in-agents false))))
  rules)

(defn- robots-allow? [rules path]
  (var best nil)
  (each [prefix allow] rules
    (when (and (string/has-prefix? prefix path)
               (or (nil? best) (> (length prefix) (length (best 0)))
                   (and (= (length prefix) (length (best 0))) allow)))
      (set best [prefix allow])))
  (if best (best 1) true))

(defn web-crawl
  "Crawls a site from a URL (or {:url}): {:url :pages :failed :truncated :notes :text}.
  Each page has web-read's shape; :text is the index. Same host only (:subdomains true
  adds its subdomains), robots.txt honoured, at most :max-pages (default 20, at most
  200) pages :max-depth (default 3) links deep. :include / :exclude are PEG patterns
  (a plain string matches as a substring) a followed URL must / must not contain;
  :max-chars cuts each page (default 8000); :timeout is the whole crawl's deadline in
  seconds (default 20, at most 600) and must fit in the cell's own timeout."
  [source &named max-pages max-depth max-chars subdomains include exclude timeout]
  (def raw (string/trim (cond (string? source) source
                              (and (dictionary? source) (string? (source :url))) (source :url)
                              (error "web-crawl: the source must be a URL or carry one under :url"))))
  (def start (if (string/find "://" raw) raw (string "https://" raw)))
  (def parts (url-parts start))
  (unless parts (errorf "web-crawl crawls http(s) URLs; got %j" raw))
  (def [scheme authority _] parts)
  (def max-pages (crawl-option :max-pages max-pages))
  (def max-depth (crawl-option :max-depth max-depth))
  (def max-chars (crawl-option :max-chars max-chars))
  (def deadline (+ (os/time) (crawl-option :timeout timeout)))
  (def include (when include (if (indexed? include) include [include])))
  (def exclude (when exclude (if (indexed? exclude) exclude [exclude])))
  (def host (site-host authority))
  (defn on-site? [url]
    (when-let [[_ a _] (url-parts url)]
      (def h (site-host a))
      (or (= h host) (and subdomains (string/has-suffix? (string "." host) h)))))
  # Errors that end the crawl rather than one page: a refused session, cancellation.
  (defn get-page [url]
    (try (fetch url crawl-page-bytes)
      ([err] (if (or (string/has-prefix? "refused: this session" err) (= err "cancelled")) (error err) err))))
  (def robots (let [page (get-page (string scheme "://" authority "/robots.txt"))]
                (if (and (dictionary? page) (= 200 (page :status))) (robots-rules (page :body)) [])))
  (def pages @[])
  (def failed @[])
  (def notes @[])
  (def queue @[[(string scheme "://" authority (parts 2)) 0]])
  (def seen @{((queue 0) 0) true})
  (var chars 0)
  (var deadline-hit false)
  (while (and (not (empty? queue)) (< (length pages) max-pages))
    (when (>= (os/time) deadline) (set deadline-hit true) (break))
    (def [url depth] (first queue))
    (array/remove queue 0)
    (when (robots-allow? robots ((url-parts url) 2))
      (def page (get-page url))
      (cond
        (= page "the cell's time ran out") (do (set deadline-hit true) (break))
        (string? page) (array/push notes (string url ": " page))
        (not (<= 200 (page :status) 299)) (array/push failed {:url url :status (page :status)})
        (not (on-site? (page :final-url)))
        (array/push notes (string url " redirected off the site to " (page :final-url) "; not kept"))
        (let [read (readable url page max-chars)
              size (length (read :text))]
          (if (<= (+ chars size) crawl-total-chars)
            (do (+= chars size) (array/push pages read))
            (let [note (string "past the crawl's " crawl-total-chars "-char output budget: read it with web-read")]
              (array/push pages (merge read {:text note :truncated true}))))
          (when (< depth max-depth)
            (each link (read :links)
              (def target (when-let [[s a p] (url-parts (or (link :url) ""))] (string s "://" a p)))
              (when (and target (not (seen target)) (on-site? target)
                         (or (nil? include) (some |(peg/find $ target) include))
                         (not (and exclude (some |(peg/find $ target) exclude))))
                (put seen target true)
                (array/push queue [target (+ depth 1)]))))))))
  (when deadline-hit
    (array/push notes (string "stopped at the deadline; pass a longer :timeout or a narrower :include")))
  (def reached-limit (and (>= (length pages) max-pages) (not (empty? queue))))
  (when reached-limit
    (array/push notes (string "stopped at max-pages: " max-pages "; pass a larger one (at most 200) for more")))
  (when (and (empty? pages) (empty? failed) (not deadline-hit))
    (errorf "web-crawl read no page of %s: the site refused or robots.txt disallows it%s" start
            (if (empty? notes) "" (string " (" (string/join notes "; ") ")"))))
  (def truncated (or deadline-hit reached-limit))
  {:url start :pages pages :failed failed :truncated truncated :notes notes
   :text (string/join
           [(string "Crawled " (length pages) " page" (if (= 1 (length pages)) "" "s") " from " start
                    " (http)" (if truncated ", truncated" ""))
            ;(seq [[i p] :pairs pages]
               (string (+ i 1) ". " (or (p :title) "(untitled)") " - " (p :final-url) " (" (length (p :text)) " chars)"))
            ;(map |(string "Failed: " ($ :url) " (HTTP " ($ :status) ")") failed)
            ;(map |(string "Note: " $) notes)]
           "\n")})

# OMP's web_search (agent/omp-web-search.janet) on this session's web grant: provider
# requests carry only the search keys the host binds to their origins (web_search.odin).
(defn- web-api [req]
  (def headers (string/join (seq [[k v] :pairs (or (req :headers) {})] (string k ": " v)) "\n"))
  (def reply (request "web-api" (req :method) (req :url) headers (or (req :body) "")
                      (or (req :credential) "") (or (req :prefix) "") 4000000))
  (def [status content-type final-url cut] (string/split "\n" reply 0 5))
  {:status (scan-number status) :content-type content-type :whole (= cut "whole")
   :body (string/slice reply (+ 4 (length status) (length content-type) (length final-url) (length cut)))})

# Hosted search runs on the session's model path in the host (agent/assembly.janet
# web-hosted-handler): "resolve" a chain entry to models, "search" through one.
# A session whose host offers none (no model path) resolves no hosted models.
(defn- web-hosted [op arg]
  (def reply (try (request "web-hosted" op (if (string? arg) arg (json-encode arg)))
               ([err] (if (and (= op "resolve") (= err "unknown capability request")) "[]" (error err)))))
  (json-decode reply))

(def- search-io {:http web-api :key? (fn [name] (= "yes" (request "web-key" name))) :hosted web-hosted})

(defn tool/web_search
  "OMP's web_search: (tool/web_search query :recency \"week\" :limit n) -> OMP's text: the
  answer and `## Sources`, from the first engine of the user's chain that answers."
  [& args]
  (def options (or (dyn :omp-web-search) {}))
  (def fields (omp-web-search-params options))
  (def pairs (if (or (empty? args) (keyword? (first args))) args [:query ;args]))
  (omp-web-search (contract-decode fields (struct ;pairs)) search-io options))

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

# One worktree per task that asks for one (:worktree), one after another (a worktree is a
# write of the repository); a task named as an earlier one gets none (the host refuses it).
# [checkouts failures], each by task index.
(defn- task-checkouts [tasks]
  (def checkouts @{})
  (def failures @{})
  (def seen @{})
  (eachp [i task] tasks
    (def n (task :name))
    (when (and (task :worktree) (string? n) (not (seen n)))
      (put seen n true)
      (try (put checkouts i (json-decode (request "worktree-create" n "HEAD" "true")))
        ([err] (put failures i (string "worktree: " err))))))
  [checkouts failures])

(defn rlm-spawn
  "Runs subagents one level deeper, each on its own context with this session's reach,
  until they finish or this cell's time runs out. A prompt (with :name) returns one row;
  :cwd runs that child in a directory inside the session's or in one of its worktrees
  (Rust's cwd:, e.g. (rlm-spawn task :name \"lane-a\" :cwd ((worktree-create \"lane-a\") :path))).
  A list of up to 6 {:name :prompt :model? :worktree?} tasks returns a row per task; with
  :worktree true (for the list, or a task's own) each child starts in a worktree of its own
  named after its task (a checkout of HEAD with this session's uncommitted changes; needs
  :shell), and its row carries :worktree
  and :diff (its changes) to bring home with (worktree-merge (row :worktree)). A row is
  {:name :status \"done\"|\"error\"|\"cancelled\"|\"timeout\"|\"budget\"|\"refused\" :answer :error}."
  [prompt-or-tasks &named name model cwd worktree]
  (def single (string? prompt-or-tasks))
  (when (and single worktree) (error "rlm-spawn: :worktree goes with a task list"))
  (when (and (not single) (or name model cwd))
    (error "rlm-spawn: a task list names each task's child and model itself, so it takes only :worktree"))
  # A task's :agent (an OMP agent definition, agent/omp-task.janet) with its :context,
  # :isolated and :solution-space reach the host as they are.
  (def tasks (if single
               [{:name (or name (error "rlm-spawn: :name is required")) :prompt prompt-or-tasks :model model :cwd cwd}]
               (map |(do
                       (unless (dictionary? $) (error "rlm-spawn: each task is {:name :prompt :model?}"))
                       {:name ($ :name) :prompt ($ :prompt) :model ($ :model) :agent ($ :agent)
                        :context ($ :context) :isolated ($ :isolated) :solution-space ($ :solution-space)
                        :worktree (or worktree ($ :worktree))})
                    prompt-or-tasks)))
  (def [checkouts failures] (task-checkouts tasks))
  (def sent (seq [[i task] :pairs tasks :when (not (failures i))]
              (if-let [wt (checkouts i)] (merge task {:cwd (wt :path)}) task)))
  (def rows (if (empty? sent) @[] (json-decode (request "rlm-spawn" (json-encode sent)))))
  (var at 0)
  (def by-task
    (seq [[i task] :pairs tasks]
      (if-let [why (failures i)]
        {:name (task :name) :status "refused" :error why}
        (let [row (rows at)
              wt (checkouts i)]
          (++ at)
          (cond
            (nil? wt) row
            # Its spawn was refused: its worktree goes.
            (= "refused" (row :status))
            (do (try (request "worktree-remove" (wt :name) "true") ([_] nil)) row)
            (merge row {:worktree wt
                        :diff (try (json-decode (request "worktree-diff" (wt :name)))
                                ([err] (string "diff failed: " err)))}))))))
  (if single (first by-task) by-task))

# MCP (Rust's kernel mcp-list / mcp-call / mcp-reload and server namespaces). Each sends
# one JSON payload to the host's MCP client; failures start with the function's name.
(defn- mcp-request [who op payload]
  (try (json-decode (request op (json-encode payload)))
    ([err] (error (if (string/has-prefix? (string who ": ") err) err (string who ": " err))))))

# [positional options]: an optional leading value, then keyword options.
(defn- leading-and-options [who args]
  (def [lead pairs] (if (odd? (length args)) [(first args) (slice args 1)] [nil args]))
  (def options @{})
  (each [k v] (partition 2 pairs)
    (unless (keyword? k) (errorf "%s: expected keyword options, got %j" who k))
    (put options k v))
  [lead options])

(def- mcp-list-takes
  {"tools" [:tool :search :limit] "resources" [:uri] "templates" [] "prompts" [:name :arguments]
   "connections" [:timeout-ms]})

(defn mcp-list
  "What an MCP server (or the MCP setup) offers: (mcp-list [server] :kind k ...).
  :kind \"tools\" (default): the server's tools [{:name :description :inputSchema}]; :tool
  name gives one tool (read its schema before calling); :search query matches live tool
  names and descriptions instead ({:tools [{:connectionId :name :description}] :searched
  :unavailable :truncated}, in server or up to 8 open connections; :limit default 20).
  \"resources\": the server's resources; :uri u reads one ({:contents}). \"templates\": its
  resource templates. \"prompts\": its prompts; :name n renders one with :arguments
  {strings} ({:description :messages}). \"connections\": the configured servers
  [{:connectionId :transport :status}]; with server (a name or a list) opens and lists
  each within :timeout-ms (default 10000): [{:server :tools :error}]."
  [& args]
  (def [server options] (leading-and-options "mcp-list" args))
  (def kind (string (or (options :kind) "tools")))
  (def takes (or (mcp-list-takes kind)
                 (error "mcp-list: :kind is \"tools\", \"resources\", \"templates\", \"prompts\" or \"connections\"")))
  (eachk option options
    (unless (or (= option :kind) (index-of option takes))
      (errorf "mcp-list: %j does not apply to :kind %j%s" option kind
              (if (empty? takes) ", which takes no options" (string ", which takes " (string/join (map |(string $) takes) " "))))))
  (when (and (nil? server) (index-of kind ["resources" "templates" "prompts"]))
    (errorf "mcp-list: :kind %j needs a server" kind))
  (def {:tool tool :search search :limit limit :uri uri :name name :arguments arguments :timeout-ms timeout-ms} options)
  (defn ask [op & fields] (mcp-request "mcp-list" "mcp-list" (struct :op op ;fields)))
  (case kind
    "tools" (cond
              (and tool search) (error "mcp-list: pass :tool or :search, not both")
              (and limit (not search)) (error "mcp-list: :limit bounds a :search")
              search (ask "search_tools" :query search :connection_id server :limit (or limit 20))
              (nil? server) (error "mcp-list: name a server, or pass :search")
              tool (ask "describe_tool" :server server :tool tool)
              (ask "list_tools" :server server))
    "resources" (if uri (ask "read_resource" :server server :uri uri) (ask "list_resources" :server server))
    "templates" (ask "list_resource_templates" :server server)
    "prompts" (cond
                (and arguments (not name)) (error "mcp-list: :arguments render the prompt :name names")
                name (ask "get_prompt" :server server :name name :arguments (or arguments {}))
                (ask "list_prompts" :server server))
    "connections" (cond
                    server (ask "status" :servers (if (indexed? server) server [server]) :timeout_ms (or timeout-ms 10000))
                    timeout-ms (error "mcp-list: :timeout-ms bounds opening the servers named")
                    (ask "list_connections"))))

(defn mcp-call
  "Calls an MCP tool with arguments (a struct/table): its structured content when it has
  any, else its text, else its content blocks. A result the server flags as an error
  raises; so does an argument a closed schema does not declare."
  [server tool &opt arguments]
  (mcp-request "mcp-call" "mcp-call" {:server server :tool tool :arguments (or arguments {})}))

(defn mcp-reload
  "Closes the connection to server, or every connection; the next call opens it again."
  [&opt server]
  (mcp-request "mcp-reload" "mcp-reload" {:server server}))

# What a namespace function (server/tool) does: (server/tool [arguments] :option value ...),
# each option one of the tool's schema properties, winning over the same key in arguments.
(defn mcp-namespace-call [who server tool options args]
  (def [given pairs] (leading-and-options who args))
  (unless (or (nil? given) (dictionary? given))
    (errorf "%s: the optional argument is a struct or table of the tool's arguments" who))
  (def arguments @{})
  (eachp [k v] (or given {}) (put arguments (string k) v))
  (eachp [k v] pairs
    (unless (index-of (string k) options)
      (errorf "%s: %j is not an option of this tool; it takes %s" who k
              (if (empty? options) "none (pass a struct of arguments)" (string/join (map |(string ":" $) options) " "))))
    (put arguments (string k) v))
  (mcp-request who "mcp-call" {:server server :tool tool :arguments arguments :via "namespace"}))

(defmacro mcp-mount
  "Defines one MCP namespace function (the host mounts a server's tools between cells).
  A name already bound to anything else is left alone."
  [sym server tool options doc]
  (def binding (dyn sym))
  (when (or (nil? binding) (get binding :mcp-tool))
    ~(def ,sym :mcp-tool ,doc (fn ,sym [& args] (,mcp-namespace-call ,(string sym) ,server ,tool ,options args)))))

(defmacro mcp-mounted
  "The names among syms bound to MCP namespace functions, as one string."
  [syms]
  (string/join (map string (filter |(get (dyn $) :mcp-tool) syms)) " "))

(defmacro mcp-retire
  "Makes a namespace function whose tool is gone raise that it is gone."
  [sym]
  (def binding (dyn sym))
  (when (and binding (get binding :mcp-tool))
    ~(def ,sym :mcp-tool (fn ,sym [& _] (error ,(string sym ": the MCP tool is no longer offered; see (mcp-list server)"))))))

(defn tool/todo
  "OMP's todo (agent/todo.janet): (tool/todo \"init\" :list [{:phase p :items [..]}]),
  (tool/todo \"done\" :task \"exact text\"), start, drop, rm, append :items [..] :phase p,
  view; with no arguments, view. Returns OMP's summary of the list; a failed call raises
  it and changes nothing."
  [& args]
  (def fields (struct ;(if (or (empty? args) (keyword? (first args))) args [:op ;args])))
  (request "todo" "apply" (json-encode (if (empty? fields) {:op "view"} fields))))

(def todo "The session todo list: the same function as tool/todo." tool/todo)

(defn todo-phases
  "The session todo list as data: [{:name :tasks [{:content :status}]}], status one of
  \"pending\" \"in_progress\" \"completed\" \"abandoned\"."
  []
  (get (json-decode (request "todo" "get")) :phases))

(defn checkpoint
  "Snapshots the session root now: {:id :label :created_at}. With :list true (no label),
  this session's checkpoints, oldest first. With :restore id (no label or list), puts
  the files back to that checkpoint after the user confirms: {:status \"restored\"|
  \"declined\"|\"no_user\" :restored n}; it raises while restoring is not allowed."
  [& args]
  (def label (when (odd? (length args)) (first args)))
  (def {:list list :restore restore} (struct ;(if label (slice args 1) args)))
  (cond
    (and restore (or list label)) (error "checkpoint: restore: takes no label or list:")
    (and list label) (error "checkpoint: list: takes no label")
    restore (json-decode (request "checkpoint-restore" restore))
    list (json-decode (request "checkpoint-list"))
    (json-decode (request "checkpoint-create" (or label "")))))

(defn choice
  "One option of a form's question (Rust's `choice`): the value its answer carries, the
  label the user reads (the value when absent) and a line of :description under it."
  [value &opt label &named description]
  (unless (string? value) (error "choice: a choice's value is a string"))
  {:value value :label label :description description})

(def- question-kinds {:text "text" :single "single" :multi "multi" :yes-no "yes_no" :deck "deck"})

(defn question
  "One question of a form `ask` takes (Rust's `question`): the key its answer is named by,
  the text, and its :kind: :text (typed), :single or :multi (one or any of :choices, strings
  or `choice`s), :yes-no, or :deck (yes, no or :skip for each of :cards). The kind is
  :single with choices and :text without. :recommended is preselected, and is the answer on
  a timeout or when nobody can answer."
  [key text &named choices kind recommended cards]
  (def kind (or kind (if choices :single :text)))
  (unless (question-kinds kind) (error "question: :kind is :text, :single, :multi, :yes-no or :deck"))
  (unless (or (keyword? key) (string? key)) (error "question: a question's key is a keyword or a string"))
  (unless (string? text) (error "question: a question's text is a string"))
  # false is a recommendation too (a yes/no question's no).
  {:key key :text text :kind kind :choices choices :cards cards
   :recommended (if (and (= kind :yes-no) (= false recommended)) :no recommended)})

# A question's answer as the host takes it: a list of strings.
(defn- ask-wire [kind value]
  (cond
    (= kind :yes-no) (if (nil? value) nil [(if (and value (not= value :no)) "yes" "no")])
    (or (nil? value) (and (indexed? value) (empty? value))) nil
    (= kind :deck) (map |(cond (= $ :skip) "skip" $ "yes" "no") value)
    (indexed? value) value
    [value]))

# A question's answer as the cell reads it, from the host's strings.
(defn- ask-read [kind answer]
  (case kind
    :multi answer
    :yes-no (= "yes" (first answer))
    :deck (map |(case $ "yes" true "no" false :skip) answer)
    (first answer)))

(defn ask
  "Asks the user and waits (Rust's kernel `ask`). With a question's text: {:status :answer}.
  :choices (at least two strings or `choice`s) makes it a choice question, else the user
  types; :multi true lets them pick any number (the answer is then a list); the user may
  always type their own answer beside the choices. :default is the answer on a timeout or
  when nobody can answer. With a list of `question`s it asks them as one form:
  {:status :answers :notes}, :answers a table from each answered question's key to its
  answer (yes/no a boolean, a deck true/false/:skip per card, multi a list) and :notes the
  user's notes on options [{:question key :choice value :note text}]. :context is text
  shown above the questions; :timeout is in seconds. status is \"answered\", \"declined\",
  \"timed_out\", \"no_user\" (nobody to ask: no daemon or TUI client and no terminal under
  run/chat), \"interrupted\" or \"cancelled\". Waiting for the user does not use up the
  cell's time."
  [question &named choices multi default timeout context]
  (when (and timeout (not (and (number? timeout) (pos? timeout)))) (error "ask: :timeout is a positive number of seconds"))
  (defn send [items]
    (def reply (json-decode (request "ask" (json-encode {:items items :context context
                                                         :timeout (when timeout (max 1 (math/round timeout)))}))))
    (when (= "refused" (reply :status)) (error (string "ask: " (reply :error))))
    reply)
  (defn listed [v] (if (indexed? v) v []))
  (if (string? question)
    (do
      (when (and multi (not choices)) (error "ask: :multi needs :choices"))
      (def reply (send [{:text question :kind (cond (not choices) "text" multi "multi" "single")
                         :choices choices
                         :default (when default (if (indexed? default) default [default]))}]))
      (def answer (listed (reply :answer)))
      {:status (reply :status)
       :answer (cond
                 (empty? answer) (when (and multi (= "answered" (reply :status))) @[])
                 multi answer
                 (first answer))})
    (do
      (when (or choices multi default)
        (error "ask: a form of questions takes no :choices, :multi or :default of its own; give each question its own"))
      (def questions (if (and (dictionary? question) (question :key)) [question] question))
      (unless (and (indexed? questions) (all |(and (dictionary? $) ($ :key) ($ :text) (question-kinds ($ :kind))) questions))
        (error "ask: each question of a form is made with `question`"))
      (def reply (send (map (fn [q] {:key (string (q :key)) :text (q :text) :kind (question-kinds (q :kind))
                                     :choices (q :choices) :cards (q :cards)
                                     :default (ask-wire (q :kind) (q :recommended))})
                            questions)))
      (def given [(listed (reply :answer)) ;(map listed (listed (reply :more)))])
      (def answers @{})
      (eachp [i q] questions
        (def answer (get given i []))
        (unless (empty? answer) (put answers (q :key) (ask-read (q :kind) answer))))
      {:status (reply :status) :answers answers
       :notes (seq [n :in (listed (reply :notes))]
                {:question ((get questions (n :item) {}) :key) :choice (n :choice) :note (n :note)})})))

# OMP's ask and task tools (agent/omp-ask.janet, agent/omp-task.janet) on the native forms
# above: the same functions back the model's ask and task tools.
(defn tool/ask
  "OMP's ask: (tool/ask :html \"<form>...</form>\") asks the user the form (radio groups,
  checkboxes, selects, text inputs, <booldeck> cards) and returns OMP's result text, `User
  answers:` and the form data as JSON. The pre-HTML (tool/ask :questions [{:id :question
  :options [{:label}] :multi :recommended}]) is asked as the form OMP rebuilds from it."
  [& args]
  (omp-ask-form (if (= 1 (length args)) (first args) (struct ;args))
                (fn [questions context] (ask questions :context context))
                question choice))

(defn tool/task-spawn
  "OMP's task as the model's tool runs it: the agents of (tool/task ...)'s arguments start
  in the background (the host's jobs) and this returns OMP's spawn feedback at once; their
  <task-result> blocks reach the conversation later (async-result notices, wait)."
  [& args]
  (omp-task-spawn
    (struct ;args)
    {:spawn (fn [rows]
              (def [checkouts failures] (task-checkouts rows))
              (def sent (seq [[i row] :pairs rows :when (not (failures i))]
                          (if-let [wt (checkouts i)] (merge row {:cwd (wt :path) :checkout wt}) row)))
              (def replies (if (empty? sent) @[] (json-decode (request "task-spawn" (json-encode sent)))))
              (var at 0)
              (seq [[i row] :pairs rows]
                (if-let [why (failures i)]
                  {:name (row :name) :status "refused" :error why}
                  (let [reply (replies at) wt (checkouts i)]
                    (++ at)
                    (when (and wt (nil? (reply :job))) (try (request "worktree-remove" (wt :name) "true") ([_] nil)))
                    reply))))}))

(defn tool/task-merge
  "A finished background task's worktree brought home (OMP's task.isolation.apply): row is
  the child's result row as JSON with :worktree; returns the merge summary."
  [row-json]
  (omp-task-merge-summary {:merge worktree-merge :remove job-cancel} (json-decode row-json)))

(defn tool/task
  "OMP's task: (tool/task :context c :tasks [{:name n :agent \"scout\" :task t
  :solutionSpace s :isolated b}]) runs the agents (definitions in agent/agents, the user's
  and the project's) as subagents and returns their <task-result> blocks."
  [& args]
  (omp-task-run (struct ;args)
                {:spawn (fn [rows] (rlm-spawn rows))
                 :merge (fn [wt] (worktree-merge wt))
                 :remove (fn [wt] (job-cancel wt))}))

