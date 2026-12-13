# The TypeScript daemon's wire, as an installer or an update meets it
# (install-rust.sh's daemon probe, pa-cli `update_flow/legacy_restart.rs`):
# newline-delimited JSON on a unix socket, a `daemon_hello` greeting every
# connection, and protocol-7 command envelopes answered by a `response`
# with the envelope's id. The Janet build serves no such socket: this module
# only finds, prepares and stops a daemon an earlier product left running.
#
# A daemon is classified by identity first, then by schema: a hello whose
# runtime build id is the Rust build's (`pa-daemon-rs-<version>`), or whose
# schema is the Rust build's own, is a Rust daemon; any other id of the
# protocol-7 schema family is the TypeScript daemon of any version; anything
# else is unrecognized and never commanded. Every command opens its own
# connection and re-checks the classification there, so a daemon that took
# the socket in between is never commanded blind. Nothing here signals a
# process: a daemon is stopped by its own shutdown request.

(import ../std/json :as json)
(import ../std/deadline :as deadline)
(import ../std/natives :as natives)

(def ts-schema-family "The protocol-7 schema family both earlier products' daemons answer." "protocol-7-schema-")
(def rust-schema-id "The Rust build's own daemon schema." "protocol-7-schema-30-8e4b17c2a9f5")
(def rust-build-prefix "The Rust build's runtime build id prefix." "pa-daemon-rs-")

(def- hello-timeout 1.5)
(def- reply-timeout 5)
(def- stop-confirm 5)
(def- drain-minimum 5)
(def- drain-per-session 2)
(def- drain-unknown 30)
(def- drain-cap 120)

(defn- open
  "A connection to the daemon on socket `path`, or nil when nothing listens there."
  [path]
  (when-let [stream (try (natives/connect :unix path) ([_] nil))]
    @{:stream stream :buf @""}))

(defn- close [conn] (:close (conn :stream)))

(defn- next-message
  ```The next JSON line on `conn` within `secs`, decoded; nil at its end or
  timeout. A line that is not JSON is skipped.```
  [conn secs]
  (def r (deadline/within secs
           (fn []
             (var msg nil)
             (var done false)
             (while (not done)
               (if-let [i (string/find "\n" (conn :buf))]
                 (let [line (string/slice (conn :buf) 0 i)
                       rest (buffer/slice (conn :buf) (inc i))]
                   (buffer/clear (conn :buf))
                   (buffer/push (conn :buf) rest)
                   (def [ok v] (protect (json/decode line :string)))
                   (when (and ok (dictionary? v)) (set msg v) (set done true)))
                 (if-let [chunk (ev/read (conn :stream) 4096)]
                   (buffer/push (conn :buf) chunk)
                   (set done true))))
             msg)))
  (unless (= r :timed-out) r))

(defn- wait-hello
  "The `daemon_hello` that greets `conn`, or nil."
  [conn]
  (def until (+ (os/clock :monotonic) hello-timeout))
  (var hello nil)
  (while (and (nil? hello) (< (os/clock :monotonic) until))
    (def m (next-message conn (max 0.01 (- until (os/clock :monotonic)))))
    (cond
      (nil? m) (break)
      (= (m "type") "daemon_hello") (set hello m)))
  hello)

(defn classify
  "Whose daemon `hello` is: \"rust\", \"ts\", or nil (unrecognized)."
  [hello]
  (def build (get-in hello ["runtime" "buildId"]))
  (def schema (hello "schemaId"))
  (cond
    (and (string? build) (string/has-prefix? rust-build-prefix build)) "rust"
    (= schema rust-schema-id) "rust"
    (and (string? schema) (string/has-prefix? ts-schema-family schema)) "ts"))

(defn identity
  ```The process identity `hello` names: its supervisor's pid, start id and
  generation (an update's handoff checks a daemon it meets again against it).```
  [hello]
  {:pid (hello "supervisorPid") :start (hello "supervisorProcessStartId")
   :generation (hello "supervisorGeneration")})

(defn hello
  "The hello of the daemon on socket `path`: :stale when nothing listens, :no-hello when it does not greet."
  [path]
  (if-let [conn (open path)]
    (defer (close conn) (or (wait-hello conn) :no-hello))
    :stale))

(defn listening?
  "Whether something accepts connections on socket `path`."
  [path]
  (when-let [conn (open path)] (close conn) true))

(defn request
  ```Send command `body` (a table with "type") as envelope `request-id` from
  `client-id` on a fresh connection to `path`, and return the daemon's
  `response`, or nil when none came within `secs`. With `owner`, a daemon
  whose hello classifies otherwise is not sent the command: :replaced; so is
  one whose `identity` is not `predecessor`.```
  [path body request-id &named client-id owner predecessor secs]
  (def conn (open path))
  (if (nil? conn)
    nil
    (defer (close conn)
      (def h (wait-hello conn))
      (cond
        (nil? h) nil
        (and owner (not= owner (classify h))) :replaced
        (and predecessor (not= predecessor (identity h))) :replaced
        (do
          (ev/write (conn :stream)
                    (string (json/encode {:type "command" :id request-id
                                          :protocol {:name "prime-agent.daemon" :version 7}
                                          :clientId (or client-id "prime-agent-install")
                                          :command (merge body {"id" request-id})})
                            "\n"))
          (def until (+ (os/clock :monotonic) (or secs reply-timeout)))
          (var reply nil)
          (while (and (nil? reply) (< (os/clock :monotonic) until))
            (def m (next-message conn (max 0.01 (- until (os/clock :monotonic)))))
            (cond
              (nil? m) (break)
              (and (= (m "type") "response") (= (m "id") request-id)) (set reply m)))
          reply)))))

(defn stopped-within?
  "Whether socket `path` stops answering within `secs` (polled every 50 ms)."
  [path secs]
  (def until (+ (os/clock :monotonic) secs))
  (var down (not (listening? path)))
  (while (and (not down) (< (os/clock :monotonic) until))
    (ev/sleep 0.05)
    (set down (not (listening? path))))
  down)

(defn stop
  ```Stop the daemon on socket `path` with its own shutdown requests, the
  installer's escalating ladder: a graceful shutdown, a 5 s confirm, then a
  forced shutdown and a confirm scaled to its drain (2 s per session over a
  5 s floor, 30 s when the count is unknown, at most 120 s). `kind` "ours"
  stops whatever answers (the pinned socket is ours by construction); "ts"
  classifies the hello first. Returns the verdict word the installer
  reports: "stale", "no-hello", "unrecognized:<schema>", or
  "<owner>:<stopped|stopped-forced|still-running|replaced>:<sessions|?>".```
  [path kind]
  (def h (hello path))
  (def owner (cond
               (keyword? h) h
               (= kind "ours") "rust"
               (classify h)))
  (cond
    (= owner :stale) "stale"
    (= owner :no-hello) "no-hello"
    (nil? owner) (string "unrecognized:" (or (h "schemaId") "none"))
    (do
      (def listed (request path @{"type" "list"} "installer-list" :owner (when (= kind "ts") owner)))
      (def sessions (when (and (dictionary? listed) (listed "success")) (get-in listed ["data" "sessions"])))
      (def count (when (indexed? sessions) (length sessions)))
      (def label (if count (string count) "?"))
      (defn verdict [word] (string owner ":" word ":" label))
      (defn ask [force]
        (request path @{"type" "shutdown" "force" force}
                 (string "installer-shutdown" (if force "-force" "")) :owner (when (= kind "ts") owner)))
      (cond
        (= listed :replaced) (verdict "replaced")
        (= (ask false) :replaced) (verdict "replaced")
        (stopped-within? path stop-confirm) (verdict "stopped")
        (= (ask true) :replaced) (verdict "replaced")
        (stopped-within? path (if count (min drain-cap (+ drain-minimum (* drain-per-session count))) drain-unknown))
        (verdict "stopped-forced")
        (verdict "still-running")))))
