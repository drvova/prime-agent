# Bench core: the scripted model server, process measurement, the server log, statistics
# and table formatting. Shared by both suites of bench.janet; the task sets are data in
# tasks.janet. Plain Janet (the pinned CLI, v1.43.1), JSON through omp/agent/json.janet.

(import ../agent/json :prefix "")
(import ./tasks :as tasks)

(def model "bench")

(defn now [] (os/clock :realtime))

(defn log-line [msg]
  (def d (os/date (os/time) true))
  (eprintf "[%02d:%02d:%02d] %s" (d :hours) (d :minutes) (d :seconds) msg))

# ------------------------------------------------------------ JSON measurement
# Byte lengths as Python's json.dumps writes them (", " and ": " separators, non-ASCII as
# \uXXXX), so request splits stay comparable with the earlier RESULTS tables.

(def- ascii-plain (string/from-bytes ;(filter |(not (or (= $ 34) (= $ 92))) (range 32 127))))

(defn- py-str-len [s]
  (if (string/check-set ascii-plain s)
    (+ 2 (length s))
    (do
      (var n 2)
      (var i 0)
      (def len (length s))
      (while (< i len)
        (def b (s i))
        (cond
          (or (= b 34) (= b 92) (= b 8) (= b 9) (= b 10) (= b 12) (= b 13)) (do (+= n 2) (++ i))
          (< b 32) (do (+= n 6) (++ i))
          (< b 128) (do (++ n) (++ i))
          (< b 0xE0) (do (+= n 6) (+= i 2))
          (< b 0xF0) (do (+= n 6) (+= i 3))
          (do (+= n 12) (+= i 4))))
      n)))

(defn py-json-len
  "Length of json.dumps(v) (Python defaults) for a decoded JSON value."
  [v]
  (case (type v)
    :nil 4
    :boolean (if v 4 5)
    :keyword (if (= v :null) 4 (py-str-len (string v)))
    :number (length (if (and (= v (math/floor v)) (< (math/abs v) 9007199254740992))
                      (string/format "%d" v) (string v)))
    :string (py-str-len v)
    :buffer (py-str-len (string v))
    :array (if (empty? v) 2 (+ 2 (* 2 (dec (length v))) (sum (map py-json-len v))))
    :tuple (py-json-len (array/slice v))
    (let [ks (keys v)]
      (if (empty? ks) 2
        (+ 2 (* 2 (dec (length ks)))
           (sum (map |(+ (py-str-len (string $)) 2 (py-json-len (get v $))) ks)))))))

# ------------------------------------------------------------ model server
# A deterministic OpenAI Chat Completions (SSE) endpoint on loopback. The task is named by
# the `[bench:TASK:RUN]` tag of the request's user messages; the server replays that task's
# scripted tool calls, then answers. Every request is logged as one JSON line.

(def- tag-peg
  (peg/compile
    ~(any (+ (group (* "[bench:" (<- (some (+ (range "az" "09") "-"))) ":"
                       (<- (some (if-not (+ "]" (set " \t\r\n\f\v")) 1))) "]"))
             1))))

(def- hashtag-peg
  (peg/compile
    ~(any (+ (* "[" (some (if-not (set "]\n#") 1)) "#"
                (<- (4 (+ (range "09") (range "az") (range "AZ")))) "]")
             1))))

(defn text-of [c]
  (cond
    (string? c) c
    (buffer? c) (string c)
    (indexed? c) (string/join (map |(if (dictionary? $) (or ($ :text) "") "") c))
    ""))

(defn tags-in [text] (or (peg/match tag-peg text) @[]))

(defn- find-run
  "The last non-`sub` tag in a user message (a parent's prompt, a resumed session's newest
  prompt, a compaction summary echoing it), else the last `sub` tag (a child's assignment)."
  [msgs]
  (def found @[])
  (each m msgs
    (when (= (m :role) "user") (array/concat found (tags-in (text-of (m :content))))))
  (def main (filter |(not= ($ 0) "sub") found))
  (or (last main) (last found) [nil nil]))

(defn- fill-tag [v msgs]
  (cond
    (dictionary? v) (tabseq [[k x] :pairs v] k (fill-tag x msgs))
    (indexed? v) (map |(fill-tag $ msgs) v)
    (and (string? v) (string/find "{TAG}" v))
    (do
      (var tag nil)
      (loop [m :in (reverse msgs) :until tag :when (= (m :role) "tool")]
        (def hits (peg/match hashtag-peg (text-of (m :content))))
        (when (and hits (not (empty? hits))) (set tag (last hits))))
      (string/replace-all "{TAG}" (or tag "NONE") v))
    v))

(defn- dialect-of [tools]
  (var d "unknown")
  (each t tools
    (def f (or (t :function) t))
    (when (= (f :name) "eval")
      (def text (string (or (f :description) "") (json-encode (or (f :parameters) @{}))))
      (cond (string/find "Scheme" text) (set d "scheme")
            (string/find "Janet" text) (set d "janet"))))
  d)

(defn- sse [&named delta finish usage]
  (def c @{:id "bench" :object "chat.completion.chunk" :model model
           :choices (if usage @[] @[@{:index 0 :delta (or delta @{}) :finish_reason (or finish :null)}])})
  (when usage (put c :usage usage))
  (string "data: " (json-encode c) "\n\n"))

(defn- aux-request? [tools last-text]
  (or (empty? tools)
      (and (not= last-text "") (empty? (tags-in last-text))
           (let [l (string/ascii-lower last-text)]
             (truthy? (or (string/find "handoff document" l) (string/find "summarize the conversation" l)
                          (string/find "summarise the conversation" l)))))))

# The reply to one POST body, and a function of t_done giving its log record.
(defn- respond [issued raw headers latency]
  (def t-recv (headers :t-recv))
  (def body (json-decode raw))
  (def msgs (or (body :messages) @[]))
  (def tools (or (body :tools) @[]))
  (def [name run] (find-run msgs))
  (def results (seq [m :in msgs :when (= (m :role) "tool")] (text-of (m :content))))
  (def task (get tasks/all name))
  (def lst (or (last msgs) @{}))
  (def last-text (if (= (lst :role) "user") (text-of (lst :content)) ""))
  (def aux (aux-request? tools last-text))
  (def dialect (dialect-of tools))
  (var step nil)
  (var delta nil)
  (var finish "stop")
  (cond
    (nil? task) (set delta @{:content "unknown task"})
    aux (set delta @{:content (string "Summary of [bench:" name ":" run "]: the benchmark task is in progress; "
                                      "files were read as scripted.")})
    (do
      (def steps (tasks/steps-of task run))
      (set step (if (task :step-by-results)
                  (length results)
                  (let [s (get issued run 0)] (put issued run (+ s 1)) s)))
      (if (< step (length steps))
        (let [st (steps step)
              args (if (st :dialects)
                     (if-let [code (get (st :dialects) (keyword dialect))] @{:code code})
                     (fill-tag (st :args) msgs))]
          (if args
            (do (set delta @{:tool_calls @[@{:index 0 :id (string "call_" step) :type "function"
                                              :function @{:name (st :tool) :arguments (json-encode args)}}]})
                (set finish "tool_calls"))
            (set delta @{:content "unknown task or dialect"})))
        (set delta @{:content (task :answer)}))))
  (def usage @{:prompt_tokens (math/ceil (/ (length raw) 4))
               :completion_tokens (math/ceil (/ (py-json-len delta) 4))})
  (put usage :total_tokens (+ (usage :prompt_tokens) (usage :completion_tokens)))
  (when (> latency 0) (ev/sleep latency))
  (def out (string (sse :delta @{:role "assistant" :content ""}) (sse :delta delta)
                   (sse :finish finish) (sse :usage usage) "data: [DONE]\n\n"))
  (def system (sum (seq [m :in msgs :when (index-of (m :role) ["system" "developer"])]
                     (length (text-of (m :content))))))
  (def tool-name |(get (or ($ :function) $) :name))
  [out
   (fn [t-done]
     @{:t_recv t-recv :t_done t-done :task name :run run :step (or step :null) :aux aux :dialect dialect
       :model (or (body :model) :null) :auth (or (get-in headers [:fields "authorization"]) :null)
       :headers (tabseq [[k v] :pairs (headers :fields) :unless (index-of k ["content-length" "content-type"])] k v)
       :body_bytes (length raw) :system_bytes system :tools_bytes (py-json-len tools)
       :messages_bytes (- (py-json-len msgs) system)
       :tool_names (map tool-name tools)
       :tool_sizes (tabseq [t :in tools] (tool-name t) (py-json-len t))
       :messages (length msgs) :roles (map |(or ($ :role) :null) msgs) :finish finish :usage usage
       :sent delta :last_result (if-let [r (last results)] (string/slice r 0 (min 20000 (length r))) :null)
       :n_results (length results)
       :tags (seq [m :in msgs :when (= (m :role) "user") t :in (tags-in (text-of (m :content)))] (t 1))
       :user_text (let [u (seq [m :in msgs :when (= (m :role) "user")]
                            (let [t (text-of (m :content))] (string/slice t 0 (min 300 (length t)))))]
                    (array/slice u (max 0 (- (length u) 3))))})])

(defn- read-request
  "One request from the connection: [method path fields body] or nil at EOF."
  [stream buf]
  (var head-end nil)
  (while (not (set head-end (string/find "\r\n\r\n" buf)))
    (unless (ev/read stream 65536 buf) (break)))
  (when head-end
    (def t-recv (now))
    (def lines (string/split "\r\n" (buffer/slice buf 0 head-end)))
    (def [method path] (string/split " " (first lines)))
    (def fields @{})
    (each l (slice lines 1)
      (when-let [i (string/find ":" l)]
        (put fields (string/ascii-lower (string/slice l 0 i)) (string/trim (string/slice l (+ i 1))))))
    (def need (+ head-end 4 (scan-number (get fields "content-length" "0"))))
    (while (< (length buf) need)
      (unless (ev/read stream 65536 buf) (break)))
    (def body (string (buffer/slice buf (+ head-end 4) (min need (length buf)))))
    (def rest (buffer/slice buf (min need (length buf))))
    (buffer/clear buf)
    (buffer/push buf rest)
    [method path @{:fields fields :t-recv t-recv} body]))

(defn serve
  "The model server: listens on 127.0.0.1:PORT and appends one JSON line per request to
  LOG. latency-ms delays each completion (simulated model time)."
  [port log-path &opt latency-ms]
  (def latency (/ (or latency-ms 0) 1000))
  (def log (file/open log-path :a))
  (def issued @{})
  (var inflight 0) # POSTs received and not yet logged
  (defn write-rec [rec] (file/write log (json-encode rec) "\n") (file/flush log))
  (defn reply [stream code body]
    (ev/write stream (string "HTTP/1.1 " code (if (= code 200) " OK" " Not Found")
                             "\r\nContent-Type: application/json\r\nContent-Length: " (length body) "\r\n\r\n" body)))
  (defn handler [stream]
    (def buf @"")
    (defer (:close stream)
      (forever
        (def req (try (read-request stream buf) ([_] nil)))
        (unless req (break))
        (def [method path headers body] req)
        (cond
          # The runner's barrier before it reads the log: every request received is logged.
          (= path "/bench/sync")
          (do (while (> inflight 0) (ev/sleep 0.001))
            (reply stream 200 "{}")
            (break))
          (= method "GET")
          (do # OMP probes custom endpoints (/models, /version, ...)
            (if (string/has-suffix? "/models" (string/trimr path "/"))
              (reply stream 200 (json-encode @{:object "list" :data (map |@{:id $ :object "model"} [model tasks/small-model])}))
              (reply stream 404 `{"error":"not found"}`))
            (write-rec @{:get path :t_recv (headers :t-recv)}))
          (do
            (++ inflight)
            (try
              (let [[out rec] (respond issued body headers latency)]
                (ev/write stream (string "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" out))
                (def t-done (now))
                # The body ends at EOF: close before building and logging the record.
                (:close stream)
                (write-rec (rec t-done)))
              ([err f] (debug/stacktrace f err "")))
            (-- inflight)
            (break))))))
  (net/server "127.0.0.1" port handler)
  (forever (ev/sleep 3600)))

(defn free-port []
  (def s (net/listen "127.0.0.1" 0))
  (def port ((net/localname s) 1))
  (:close s)
  port)

# ------------------------------------------------------------ server process and its log

(defn start-server
  "The model server in a child Janet process (`bench.janet --serve`); returns a handle whose
  log is read incrementally."
  [out entry &opt latency-ms name]
  (def port (free-port))
  (def log (string out "/" (or name "server") ".jsonl"))
  (when (os/stat log) (os/rm log)) # a fresh log: records are looked up by run id
  (def err (file/open (string log ".err") :w))
  (def proc (os/spawn [(dyn :executable) entry "--serve" (string port) log (string (or latency-ms 0))]
                      :p {:err err}))
  (var up false)
  (for _ 0 200
    (when (try (do (:close (net/connect "127.0.0.1" port)) true) ([_] false))
      (set up true) (break))
    (ev/sleep 0.05))
  (unless up (error "model server did not start"))
  @{:port port :log log :proc proc :err err :offset 0 :by-run @{} :pending @""})

(defn- server-sync
  "Waits until the server has logged every request it received."
  [server]
  (def conn (net/connect "127.0.0.1" (server :port)))
  (defer (:close conn)
    (ev/write conn "GET /bench/sync HTTP/1.1\r\nHost: bench\r\nConnection: close\r\n\r\n")
    (def buf @"")
    (while (ev/read conn 4096 buf))))

(defn- sync-log [server]
  (server-sync server)
  (with [f (file/open (server :log) :r)]
    (file/seek f :set (server :offset))
    (def data (file/read f :all))
    (when (and data (> (length data) 0))
      (put server :offset (+ (server :offset) (length data)))
      (def pending (server :pending))
      (buffer/push pending data)
      (def nl (string/find-all "\n" pending))
      (var start 0)
      (each i nl
        (def r (json-decode (buffer/slice pending start i)))
        (set start (+ i 1))
        (when-let [run (r :run)]
          (unless (= run :null)
            (def by (server :by-run))
            (unless (by run) (put by run @[]))
            (array/push (by run) r))))
      (def rest (buffer/slice pending start))
      (buffer/clear pending)
      (buffer/push pending rest))))

(defn records
  "The logged requests of a run (with prefix, also of runs named RUN.*), by receive time."
  [server run-id &opt prefix]
  (sync-log server)
  (def out @[])
  (eachp [run rs] (server :by-run)
    (when (or (= run run-id) (and prefix (string/has-prefix? (string run-id ".") run)))
      (array/concat out rs)))
  (sort-by |($ :t_recv) out))

(defn stop-server [server]
  (os/proc-kill (server :proc) true :term)
  (:close (server :err)))

# ------------------------------------------------------------ processes

(defn read-file [path]
  (try (slurp path) ([_] nil)))

(var- page-kb 4)
(defn init-page-size []
  (def p (os/spawn ["getconf" "PAGESIZE"] :p {:out :pipe}))
  (def out (try (:read (p :out) :all) ([_] nil)))
  (os/proc-wait p)
  (when-let [n (and out (scan-number (string/trim out)))] (set page-kb (div n 1024))))

(defn- children-of [pid]
  (def out @[])
  (each tid (or (try (os/dir (string "/proc/" pid "/task")) ([_] nil)) [])
    (when-let [c (read-file (string "/proc/" pid "/task/" tid "/children"))]
      (each x (string/split " " (string/trim c)) (when-let [n (scan-number x)] (array/push out n)))))
  out)

(defn tree-pids [root]
  (def out @[])
  (def stack @[root])
  (while (not (empty? stack))
    (def pid (array/pop stack))
    (array/push out pid)
    (array/concat stack (children-of pid)))
  out)

(defn- statm-kb [pid]
  (when-let [s (read-file (string "/proc/" pid "/statm"))]
    (when-let [n (scan-number ((string/split " " s) 1))] (* n page-kb))))

(defn tree-rss-kb
  "Sum of VmRSS over root and its descendants (without root itself when skip-root)."
  [root &opt skip-root]
  (var total 0)
  (each pid (tree-pids root)
    (unless (and skip-root (= pid root))
      (+= total (or (statm-kb pid) 0))))
  total)

(defn- proc-usage
  "[VmHWM kB, CPU s including reaped children] of a live process (fallback without GNU time)."
  [pid]
  (def status (read-file (string "/proc/" pid "/status")))
  (def stat (read-file (string "/proc/" pid "/stat")))
  (def hwm (when status (when-let [i (string/find "VmHWM:" status)]
                          (scan-number (first (string/split " " (string/trim (string/slice status (+ i 6) (string/find "\n" status i)))))))))
  (def cpu (when stat
             (def f (string/split " " (string/slice stat (+ 2 (last (string/find-all ")" stat))))))
             (/ (sum (map |(scan-number (f $)) [11 12 13 14])) 100)))
  [hwm cpu])

(defn- time-format-ok?
  "Whether a time program writes `-f \"%M %U %S\" -o FILE` as three numbers (GNU time, BusyBox)."
  [prog]
  (def tmp (string "/tmp/bench-time-probe-" (os/getpid)))
  (def ok (try (and (= 0 (os/execute [prog "-f" "%M %U %S" "-o" tmp "true"] :x))
                    (let [f (string/split " " (string/trim (slurp tmp)))]
                      (and (= 3 (length f)) (all scan-number f))))
            ([_] false)))
  (when (os/stat tmp) (os/rm tmp))
  ok)

(defn find-gnu-time
  "A time program for peak RSS and CPU: the given path, else /usr/bin/time or a `time` on
  PATH that writes the `%M %U %S` format; nil if none."
  [given]
  (if given
    (if (time-format-ok? given) given (error (string given " does not write -f %M %U %S")))
    (find |(and (= :file (os/stat $ :mode)) (time-format-ok? $))
          ["/usr/bin/time" ;(map |(string $ "/time") (string/split ":" (or (os/getenv "PATH") "")))])))

(def- dev-null (file/open "/dev/null" :w))
(defn kill-pids [pids sig]
  (unless (empty? pids)
    (try (os/execute ["kill" (string "-" sig) ;(map string pids)] :p {:err dev-null}) ([_] nil))))

(defn spawn-measured
  "Starts cmd (under GNU time when time-bin is given) with stdin /dev/null and stdout/stderr
  in out-dir; samples the process tree's RSS every 5 ms."
  [cmd cwd env out-dir &named time-bin sample]
  (os/mkdir out-dir)
  (def tv (string out-dir "/time.txt"))
  (def full (if time-bin [time-bin "-f" "%M %U %S" "-o" tv ;cmd] cmd))
  (def io {:in (file/open "/dev/null" :r) :out (file/open (string out-dir "/stdout") :w)
           :err (file/open (string out-dir "/stderr") :w)})
  (def t0 (now))
  (def proc (os/spawn full :e (merge env io {:cd cwd})))
  (def h @{:proc proc :pid (proc :pid) :t0 t0 :tv tv :time-bin time-bin :io io :peak 0 :hwm nil :cpu nil
           :done false})
  (when (not= sample false)
    (put h :sampler
         (ev/spawn
           (while (not (h :done))
             (def pid (h :pid))
             (put h :peak (max (h :peak) (tree-rss-kb pid time-bin)))
             (unless time-bin
               (def [hwm cpu] (proc-usage pid))
               (when hwm (put h :hwm hwm))
               (when cpu (put h :cpu cpu)))
             (ev/sleep 0.005)))))
  h)

(defn wait-measured
  "Waits for a spawned run (killing its tree after timeout s); its measurement."
  [h timeout]
  (def deadline (+ (now) timeout))
  (ev/spawn (while (not (h :done))
              (when (> (now) deadline) (kill-pids (reverse (tree-pids (h :pid))) "KILL") (break))
              (ev/sleep 0.05)))
  (def code (os/proc-wait (h :proc)))
  (def t1 (now))
  (put h :done true)
  (each f (values (h :io)) (file/close f))
  (var rss (h :hwm))
  (var cpu (h :cpu))
  (when (h :time-bin)
    (when-let [t (read-file (h :tv))
               fields (string/split " " (string/trim (last (string/split "\n" (string/trim t)))))]
      (when (= 3 (length fields))
        (set rss (scan-number (fields 0)))
        (set cpu (+ (scan-number (fields 1)) (scan-number (fields 2)))))))
  @{:wall_s (- t1 (h :t0)) :t0 (h :t0) :t1 t1 :exit code :rss_kb rss
    :tree_rss_kb (if (> (h :peak) 0) (h :peak)) :cpu_s cpu})

(defn measure [cmd cwd env out-dir timeout &named time-bin sample]
  (wait-measured (spawn-measured cmd cwd env out-dir :time-bin time-bin :sample sample) timeout))

(defn- alive? [pid]
  (when-let [s (read-file (string "/proc/" pid "/stat"))]
    (def i (last (string/find-all ") " s)))
    (and i (not= (s (+ i 2)) (chr "Z")))))

(defn reap-detached
  "Processes a run left behind (OMP's bash tool starts a detached `omp daemon` that outlives
  the run): their summed RSS in KB; then SIGTERM (so the daemon removes its socket and
  claim), SIGKILL after 3 s, so every run starts alike."
  [home]
  (var rss 0)
  (def needle (string "HOME=" home "\0"))
  (def pids @[])
  (def self (string (os/getpid)))
  (each d (os/dir "/proc")
    (when (and (peg/match ~(* (some (range "09")) -1) d) (not= d self))
      (when-let [env (read-file (string "/proc/" d "/environ"))]
        (when (string/find needle env)
          (when-let [kb (statm-kb d)]
            (+= rss kb)
            (array/push pids d))))))
  (kill-pids pids "TERM")
  (def deadline (+ (now) 3))
  (var live pids)
  (while (and (not (empty? live)) (< (now) deadline))
    (set live (filter alive? live))
    (ev/sleep 0.02))
  (kill-pids live "KILL")
  (if (> rss 0) rss))

# ------------------------------------------------------------ files

(defn mkdirs [path]
  (var acc (if (string/has-prefix? "/" path) "" "."))
  (each part (string/split "/" path)
    (unless (= part "")
      (set acc (string acc "/" part))
      (os/mkdir acc))))

(defn rmrf [path]
  (when (os/lstat path)
    (os/execute ["rm" "-rf" path] :p)))

(defn write-files [root files]
  (eachp [rel text] files
    (def full (string root "/" rel))
    (mkdirs (string/slice full 0 (last (string/find-all "/" full))))
    (spit full text)))

(defn spit-json [path v] (spit path (string (json-encode v) "\n")))

# ------------------------------------------------------------ statistics and formatting

(defn pct [xs p]
  (def v (sorted (filter number? xs)))
  (when (not (empty? v))
    (def k (* (- (length v) 1) p))
    (def lo (math/floor k))
    (def hi (math/ceil k))
    (+ (v lo) (* (- (v hi) (v lo)) (- k lo)))))

(defn median [xs] (pct xs 0.5))

(defn ms [x] (if (nil? x) "-" (string/format "%.0f" (* x 1000))))
(defn mb [x] (if (nil? x) "-" (string/format "%.0f" (/ x 1024))))
(defn num [x] (if (nil? x) "-" (string/format "%.0f" x)))
(defn fmt [x &opt nd]
  (cond (nil? x) "-"
        (and (number? x) (= x (math/floor x)) (nil? nd)) (string/format "%d" x)
        (number? x) (string/format (string "%." (or nd 2) "f") x)
        (string x)))

(defn row [& cells] (string "| " (string/join (map string cells) " | ") " |"))

(defn groups-of
  "Rows grouped by (scenario, agent), in first-seen order: [[key rows] ...]."
  [rows &opt pred]
  (def order @[])
  (def by @{})
  (each r rows
    (when (or (nil? pred) (pred r))
      (def k [(r :scenario) (r :agent)])
      (unless (by k) (array/push order k) (put by k @[]))
      (array/push (by k) r)))
  (map |[$ (by $)] order))

(defn col [rs k] (map |(get $ k) rs))

(defn count-true [rs k] (length (filter |(get $ k) rs)))

# ------------------------------------------------------------ network isolation

(defn isolate-network
  "Re-executes the harness inside `unshare -rn` (only loopback, so no agent reaches the
  internet) unless already there."
  [script argv]
  (unless (os/getenv "OMP_BENCH_NETNS")
    (os/setenv "OMP_BENCH_NETNS" "1")
    (os/posix-exec ["unshare" "-rn" "sh" "-c" "ip link set lo up && exec \"$@\"" "sh"
                    (dyn :executable) script ;argv] :p)))
