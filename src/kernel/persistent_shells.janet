# Persistent shells: `(bash command :persistent true)` starts a shell that
# outlives its kernel, its session's crash and the daemon's restart; only its
# own exit or an explicit kill ends it.
#
# Ported from pa-core's `bash_persistent.rs` and `persistent_shells.rs`. Every
# session's shells live in one home, `<agent dir>/persistent-shells/`: per
# shell a `<id>.json` record assigned to the session that started it, its
# output in `<id>.out` and its exit status in `<id>.rc`. It is not in the
# orphan journal. A shell runs nothing until its record is written (a gate
# line on its stdin), and writes its status atomically when its command ends,
# whatever the command did. A shell is only ever signalled while its leader's
# start identity proves the pid still names it: a recycled pid, or a group
# whose leader was not seen to end, is left alone. POSIX only.

(use ../dsl)
(import ../std/json :as json)
(import ./processes :as processes)

(def term-grace "Seconds a shell may exit on its own after TERM before its group gets KILL." 2)
(def tail-bytes "The output read serves its lines from at most this many trailing bytes." (* 64 1024))
(def command-cap "Bytes of a shell's command a row shows." 512)

(def- wrapper
  (string "read -r _prime_agent_gate || exit 127\n"
          "exec 0</dev/null\n"
          "/bin/sh -c \"$1\"\n"
          "__prime_status=$?\n"
          "printf '%s\\n' \"$__prime_status\" > \"$2.tmp\" && mv -f \"$2.tmp\" \"$2\"\n"))

(defn- file-of [home id kind] (string home "/" id "." kind))

(defn- records [home]
  (sort-by |($ :startedAt)
           (seq [name :in (or (try (os/dir home) ([_] nil)) [])
                 :when (string/has-suffix? ".json" name)
                 :let [r (try (json/decode (slurp (string home "/" name))) ([_] nil))]
                 :when (dictionary? r)]
             r)))

(defn- find-record [home id] (find |(= ($ :id) id) (records home)))

(defn- runs-as-registered?
  "Whether the shell's leader still runs under its recorded start identity."
  [home r]
  (and (not (os/stat (file-of home (r :id) "rc")))
       (processes/running? (r :pid))
       (= (r :startId) (processes/start-id (r :pid)))))

(defn- status-of [home r]
  (cond
    (runs-as-registered? home r) "running"
    (and (not (os/stat (file-of home (r :id) "rc"))) (processes/group-alive? (r :pid))) "unverified"
    "finished"))

(defn start
  ```Start `command` as a persistent shell of `session-id` in `cwd` with
  environment `env`, recorded under `home`; returns its row.```
  [home session-id cwd env command]
  (unless (os/stat home) (os/mkdir home))
  (def id (string "shell-" (string/join (map |(string/format "%02x" $) (os/cryptorand 8)))))
  (def out (file/open (file-of home id "out") :w))
  (def setsid (if (os/stat "/usr/bin/setsid") ["/usr/bin/setsid"] []))
  # $0 the directory, $1 the command, $2 the status file, $3 the wrapper.
  (def proc (os/spawn [;setsid "/bin/sh" "-c" "cd -- \"$0\" && exec /bin/sh -c \"$3\" persistent \"$1\" \"$2\""
                       cwd command (file-of home id "rc") wrapper]
                      :e (merge env {:in :pipe :out out :err out})))
  (file/close out)
  (def r {:id id :pid (proc :pid) :startId (or (processes/start-id (proc :pid)) "")
          :command command :startedAt (os/strftime "%Y-%m-%dT%H:%M:%SZ" (os/time)) :sessionId session-id})
  (spit (file-of home id "json") (json/encode r))
  # The record is written: let the command run.
  (ev/write (proc :in) "go\n")
  (ev/close (proc :in))
  # Reap the leader when it ends, so it never lingers as a zombie of this process.
  (ev/go (fn [] (os/proc-wait proc) (os/proc-close proc)) nil (ev/chan 1))
  {:id id :pid (r :pid) :command command :persistent true :running true})

(defn rows
  ```Every registered shell (only `session-id`'s when given) as a row:
  {:id :pid :command :startedAt :sessionId :status :exit}, `:status` running
  while its leader runs as registered, unverified when a group remains
  without that proof, else finished with its exit code.```
  [home &opt session-id]
  (seq [r :in (records home) :when (or (nil? session-id) (= session-id (r :sessionId)))]
    (def status (status-of home r))
    (def rc (try (scan-number (string/trim (slurp (file-of home (r :id) "rc")))) ([_] nil)))
    {:id (r :id) :pid (r :pid) :command (string/slice (r :command) 0 (min command-cap (length (r :command))))
     :startedAt (r :startedAt) :sessionId (r :sessionId) :status status :exit (when (= status "finished") rc)}))

(defn tail
  "The newest `lines` lines of shell `id`'s output; an unknown shell is an error."
  [home id lines]
  (unless (find-record home id) (errorf "unknown persistent shell %s" id))
  (def text (with [f (file/open (file-of home id "out") :rb)]
              (file/seek f :end (- (min tail-bytes (or (get (os/stat (file-of home id "out")) :size) 0))))
              (string (or (file/read f :all) ""))))
  (def all (string/split "\n" (string/trimr text "\n")))
  (string/join (slice all (max 0 (- (length all) lines))) "\n"))

(defn kill
  ```End shell `id`: TERM to its group, then KILL after the grace, only while
  its leader runs as registered. Returns true once it is ended (or had
  ended); an unknown shell, or a group whose ownership cannot be verified,
  is an error and nothing is signalled.```
  [home id]
  (def r (or (find-record home id) (errorf "unknown persistent shell %s" id)))
  (case (status-of home r)
    "unverified" (error "cannot verify persistent shell group ownership; no signal sent")
    "finished" true
    (do
      (processes/signal-group (r :pid) "TERM")
      # The grace belongs to the whole group: its members get their own TERM handling.
      (def deadline (+ (os/clock :monotonic) term-grace))
      (while (and (processes/group-alive? (r :pid)) (< (os/clock :monotonic) deadline)) (ev/sleep 0.05))
      (when (processes/group-alive? (r :pid)) (processes/signal-group (r :pid) "KILL"))
      true)))

(defn forget
  "Remove a finished shell's files (the record last, so a crash midway leaves it findable)."
  [home id]
  (each kind ["rc" "out" "json"]
    (def path (file-of home id kind))
    (when (os/stat path) (os/rm path))))

# ------------------------------------------------------------------
# The kernel functions

(defn- home-of [ctx]
  (or (ctx :persistent-home) (error "this session keeps no persistent shells")))

(def-tool shell-list
  ```This session's persistent shells (started with (bash command :persistent
  true)): [{:id :pid :command :startedAt :status :exit} ...], :status running,
  finished (with :exit) or unverified.```
  {:effect :read}
  []
  (rows (home-of ctx) ((ctx :scope) :session-id)))

(def-tool shell-tail
  "The newest :lines (default 50) lines of a persistent shell's output."
  {:effect :read}
  [id :string &named lines [:integer 50]]
  (tail (home-of ctx) id lines))

(def-tool shell-kill
  ```End a persistent shell (TERM, then KILL after 2 s) and remove its files;
  returns its last row.```
  {:effect :exec}
  [id :string]
  (def home (home-of ctx))
  (kill home id)
  (def row (find |(= ($ :id) id) (rows home)))
  (forget home id)
  row)
