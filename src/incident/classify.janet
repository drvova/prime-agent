# The incident classifier (pa_types::incident `classify.rs`, `patterns.rs`,
# `mod.rs`): each log entry (src/incident/entries.janet) becomes an incident
# event, or nothing when it is noise. An event is
#   {:time-ms :severity (:critical :error :warn :info)
#    :category (:supervisor :anomaly :recovery)
#    :event-class "worker-crash" "timeout" ... :subject :summary :tokens}
# :subject keys the anomaly scans (a daemon's socket path, "worker <id>",
# "session <id>"), :tokens are the ids and names a --session filter matches.
#
# The messages are the old supervisor's and its workers' (kept 1:1 with the
# TypeScript patterns the Rust port carried), plus the Janet daemon's own
# lines for what it does in one process (src/agent_log.janet writes them):
#   Session <id> crashed: <reason>            a session's kernel died (critical)
#   Recovered session <id>                    rebuilt from its transcript
#   Session <id> failed after <n> crashes in a row
#   Daemon pid <pid> <how>                    the keeper saw the daemon die (critical)
#   Daemon stopping (<reason>); closing <n> active session(s)

(def severity-rank "The severity order (TS SEVERITY_RANK)." {:critical 3 :error 2 :warn 1 :info 0})

(def summary-truncation "The longest summary, in characters." 120)
(def recovery-breakdown-limit "Operation kinds a recovery's breakdown names." 4)
(def lifecycle-classes
  "Classes the daemon wrote to both its log and the worker's stderr forward."
  {"worker-start" true "worker-stop" true "worker-crash" true "worker-passivation" true})

(defn sort-stable
  "`xs` ordered by `(f x)` (numbers or tuples), equal keys kept in their order (Janet's own sort is not stable)."
  [f xs]
  (def keyed (seq [i :range [0 (length xs)]] [(f (xs i)) i]))
  (sort keyed (fn [a b] (or (< (a 0) (b 0)) (and (= (a 0) (b 0)) (< (a 1) (b 1))))))
  (map |(xs ($ 1)) keyed))

(defn first-line
  "The first line of `text`, trimmed."
  [text]
  (string/trim (first (string/split "\n" text))))

(defn- char-starts
  "The byte offsets where `text`'s UTF-8 characters start."
  [text]
  (seq [i :range [0 (length text)] :when (not= 0x80 (band (text i) 0xC0))] i))

(defn truncate-text
  "`text` trimmed, cut to `max` characters with \"...\" when longer."
  [text max]
  (def t (string/trim text))
  (def starts (char-starts t))
  (if (<= (length starts) max) t (string (string/slice t 0 (starts max)) "...")))

(defn error-message
  "`message` without a leading `Error:` and the space after it."
  [message]
  (if (string/has-prefix? "Error:" message) (string/triml (string/slice message 6)) message))

# ------------------------------------------------------------------
# The message patterns. `:S` is a non-space character; `(token ": ")` a run
# of them that stops before ": " (the regex's backtracking \S+).

(defn- token [&opt stop] (if stop ~(some (if-not ,stop :S)) '(some :S)))
(def- rest-of-line '(<- (some 1)))
(def- hex '(range "09" "af"))

(def- patterns
  (tabseq [[name grammar] :pairs
           {:worker-socket ~(* (? "prime-agent-") "worker-" (some ,hex) "-" (<- (repeat 12 ,hex)) (? ".sock") -1)
            :stderr-forward ~(* "Session worker " (<- (repeat 12 ,hex)) " stderr:" (? " ") (<- (any 1)) -1)
            :supervisor-listening ~(* "Prime Agent daemon supervisor " ,(token) " listening on " ,(token) -1)
            :worker-listening ~(* "Prime Agent daemon listening on " ,(token) -1)
            :crash-line ~(* (+ "uncaught exception" "unhandled rejection") ": " ,rest-of-line -1)
            :shutdown-exit ~(* "shutting down (exit " (<- (some :d)) "); closing " (<- (some :d)) " active session(s)" -1)
            :signal-shutdown ~(* "received " (<- ,(token "; shutting down")) "; shutting down" -1)
            :stop-requested ~(* "shutdown command received over socket; " (<- (some :d)) " active session(s) will be closed" -1)
            :passivated ~(* "Passivated idle child sessionId=" (<- ,(token)) " name="
                            (+ (* (<- (* "\"" (any (if-not "\"" 1)) "\"")) " idleMinutes=" (<- (some :d)) -1)
                               (* (<- ,(token)) " idleMinutes=" (<- (some :d)) -1)))
            :startup-failed ~(* "Daemon supervisor startup failed: " ,rest-of-line -1)
            :supervisor-command ~(* "Supervisor command " (<- ,(token)) " failed: " ,rest-of-line -1)
            :daemon-command ~(* "daemon command \"" (<- (some (if-not "\"" 1))) "\" failed: " ,rest-of-line -1)
            :catch-up ~(* (+ "Failed" "could not") (? " to") " catch up " (? "snapshot ") "client " ,(token ": ")
                          (+ (* " for " (<- ,(token ": "))) (constant nil)) ": " ,rest-of-line -1)
            :heartbeats-list ~(* "Could not list heartbeats from a worker: " ,rest-of-line -1)
            :recovered ~(* "Recovered worker " (<- ,(token)) " without replaying uncertain operations: " ,rest-of-line -1)
            :recovered-plain ~(* "Recovered worker " (<- ,(token)) -1)
            :adopt-failed ~(* "Could not adopt worker " (<- ,(token ": ")) ": " ,rest-of-line -1)
            :recover-failed ~(* "Could not recover worker " (<- ,(token ": ")) ": " ,rest-of-line -1)
            :failed-after-retries ~(* "Worker " (<- ,(token)) " failed after three recovery attempts" -1)
            :unresponsive ~(* "Worker " (<- ,(token)) " is unresponsive; parked failed after " (some :d) " probe rounds" -1)
            :reclaimed ~(* "Reclaimed stale registration for stopped worker " (<- ,(token)) -1)
            :migrated ~(* "Migrated " (<- (some :d)) " scheduled jobs into session artifacts" -1)
            :replacement ~(* "launched replacement supervisor on " ,(token) -1)
            :woke ~(* "Woke session worker for a due scheduled job: " ,(token) -1)
            :evicted-idle ~(* "Evicted idle worker " (<- ,(token)) " root=" (any :S) " idleMinutes=" (<- (some :d))
                              " sessions=" (<- (some :d)) -1)
            :evicted-empty ~(* "Evicted empty session worker " (<- ,(token)) " root=" ,(token) " on last client detach" -1)
            :unknown-session ~(* (thru "Unknown active session: ") (<- ,(token)))
            :stack-frame ~(* (any :s) "at" :s)
            # The Janet daemon's own lines.
            :session-crashed ~(* "Session " (<- ,(token ": ")) " crashed: " ,rest-of-line -1)
            :session-recovered ~(* "Recovered session " (<- ,(token)) -1)
            :session-failed ~(* "Session " (<- ,(token)) " failed after " (<- (some :d)) " crashes in a row" -1)
            :daemon-death ~(* "Daemon pid " (<- (some :d)) " " ,rest-of-line -1)
            :daemon-stopping ~(* "Daemon stopping (" (<- (some (if-not ")" 1))) "); closing " (<- (some :d))
                                 " active session(s)" -1)}]
    name (peg/compile grammar)))

(defn- match-of [name text] (peg/match (patterns name) text))

(defn worker-id-of-socket
  ```The worker id a socket path names (its last path segment, `/` or `\`
  separated, so a Windows named pipe reads too), or nil.```
  [socket-path]
  (when socket-path
    (get (match-of :worker-socket (last (string/split "/" (last (string/split "\\" socket-path))))) 0)))

(defn worker-pid-map
  ```pid -> the worker id sightings [{:time-ms :worker-id}] (time order) of the
  entries whose socket path names a worker: a pid can be reused, so a
  failure is attributed to the owner at its time.```
  [entries]
  (def m @{})
  (each e entries
    (when-let [id (worker-id-of-socket (e :socket-path)) pid (e :pid)]
      (unless (m pid) (put m pid @[]))
      (array/push (m pid) {:time-ms (e :time-ms) :worker-id id})))
  (tabseq [[pid sightings] :pairs m] pid (sort-stable |($ :time-ms) sightings)))

(defn- worker-for-pid
  "The worker that owned `pid` at `time-ms`: the latest sighting at or before it."
  [pids pid time-ms]
  (var owner nil)
  (when pid
    (each s (get pids pid [])
      (if (<= (s :time-ms) time-ms) (set owner (s :worker-id)) (break))))
  owner)

(defn- event [entry severity category class subject summary &opt tokens]
  {:time-ms (entry :time-ms) :severity severity :category category :event-class class
   :subject subject :summary summary :tokens (or tokens [])})

(defn- daemon-subject
  ```An entry's daemon: its socket path, so anomalies never mix the entries of
  daemons sharing one log; "daemon" without one.```
  [entry]
  (or (entry :socket-path) "daemon"))

(def- worker-timeout "Timed out waiting for daemon worker response")

(defn- command-failure
  "A failed command's error body classified: {:severity :class :summary :tokens}."
  [command error]
  (def err (first-line error))
  (defn r [severity class what &opt tokens]
    {:severity severity :class class :summary (string "command " command " failed: " what) :tokens (or tokens [])})
  (or
    (when (string/find worker-timeout err) (r :error "timeout" "timed out waiting for worker response"))
    (when (string/find "authentication failed" (string/ascii-lower err)) (r :error "auth" "worker authentication failed"))
    (when (string/find "Session worker is starting" err) (r :warn "command-failure" "session worker is starting"))
    (when (string/find "preparing an update" err) (r :info "command-failure" "update restart in preparation"))
    (when (string/find "Session worker is recovering" err) (r :warn "command-failure" "session worker is recovering"))
    (when-let [[id] (match-of :unknown-session err)]
      (r :warn "command-failure" (string "unknown active session " id) [id]))
    # Quoted strings can carry session names (Agent name "Faerie").
    (r :warn "command-failure" (truncate-text (error-message (first-line err)) 100)
       (tuple/slice (keep (fn [i]
                            (when-let [end (string/find "\"" err (inc i))
                                       name (string/slice err (inc i) end)]
                              (unless (empty? name) name)))
                          (string/find-all "\"" err))))))

(defn- stderr-body
  ```A worker's stderr line (forwarded, or the worker's own log line)
  classified: {:severity :class :subject :summary :tokens}, or nil for a
  stack frame, a blank line, or (without `generic`) a line no pattern
  names.```
  [worker body generic]
  (def tokens [worker])
  (def subject (string "worker " worker))
  (unless (or (empty? (string/trim body)) (match-of :stack-frame body))
    (def line (first-line body))
    (defn r [severity class summary &opt toks]
      {:severity severity :class class :subject subject :summary summary :tokens (or toks tokens)})
    (or
      (when (match-of :worker-listening line) (r :info "worker-start" (string subject " started")))
      (when (match-of :crash-line line) (r :critical "worker-crash" (string subject " crashed: " (truncate-text line 100))))
      (when-let [[code sessions] (match-of :shutdown-exit line)]
        (r :info "worker-stop" (string subject " stopped (exit " code ", " sessions " session(s) closed)")))
      (when-let [[sig] (match-of :signal-shutdown line)]
        (r :info "worker-stop" (string subject " received " sig "; shutting down")))
      (when-let [[n] (match-of :stop-requested line)]
        (r :info "worker-stop" (string subject " stop requested (" n " active session(s))")))
      (when-let [[sid name idle] (match-of :passivated line)]
        # A session without a name logs `name=""`: no empty filter token.
        (def bare (string/trim name "\""))
        {:severity :info :class "worker-passivation" :subject (string "session " sid)
         :summary (string "passivated idle child session " sid " (idle " idle "m)")
         :tokens (if (empty? bare) [worker sid] [worker sid bare])})
      (when generic (r :warn "worker-stderr" (string subject " stderr: " (truncate-text line 100)))))))

(defn- recovery-breakdown
  "A recovery's uncertain operations as [count \"kind xN, ...\"]: most frequent first, the first four named."
  [operations]
  (def list (filter |(not (empty? $)) (map string/trim (string/split "," operations))))
  (if (empty? list)
    [0 "none listed"]
    (let [counts @{}
          order @[]]
      (each op list
        (unless (counts op) (array/push order op))
        (put counts op (inc (get counts op 0))))
      (sort order (fn [a b] (if (= (counts a) (counts b)) (< a b) (> (counts a) (counts b)))))
      (def top (take recovery-breakdown-limit order))
      (def shown (sum (map counts top)))
      [(length list)
       (string (string/join (map |(string $ " x" (counts $)) top) ", ")
               (if (> (length order) recovery-breakdown-limit) (string ", +" (- (length list) shown) " more") ""))])))

(defn- provider-failure
  "A provider failure entry as an anomaly event, attributed to the worker its pid named then."
  [entry pids]
  (def worker (worker-for-pid pids (entry :pid) (entry :time-ms)))
  (def subject (cond worker (string "worker " worker) (entry :pid) (string "pid " (entry :pid)) "provider"))
  (if (not= (entry :msg) "provider stream failure")
    (event entry :error :anomaly "provider" subject (truncate-text (first-line (entry :msg)) summary-truncation))
    (let [f (entry :fields)
          kind (let [k (get f :kind)] (if (string? k) k "unknown"))
          status (let [s (get f :status)] (if (and (number? s) (= s (math/floor s))) (string " " s) ""))]
      (event entry :error :anomaly "provider" subject
             (string "provider stream failure (" kind status ") for " subject)
             (if worker [worker] [])))))

(defn classify
  ```One entry as an incident event, or nil when it is noise. `pids` is the
  worker pid map of the entries it came with (`worker-pid-map`).```
  [entry pids]
  (def msg (first-line (entry :msg)))
  (def worker (worker-id-of-socket (entry :socket-path)))
  (def component (entry :component))
  (defn supervisor [severity class summary &opt subject tokens]
    (event entry severity :supervisor class (or subject (daemon-subject entry)) summary tokens))
  (defn recovery [severity class summary &opt subject tokens]
    (event entry severity :recovery class (or subject (daemon-subject entry)) summary tokens))
  (defn failure-text [err] (truncate-text (error-message (first-line err)) 100))
  (def found
    (or
      (when (= component "ai.provider") (provider-failure entry pids))

      # A forwarded stderr line that classifies as nothing (a stack frame) is noise.
      (when-let [[w body] (match-of :stderr-forward (entry :msg))]
        (if-let [b (stderr-body w body true)]
          (event entry (b :severity) :supervisor (b :class) (b :subject) (b :summary) (b :tokens))
          :noise))

      (when (match-of :supervisor-listening msg) (supervisor :info "supervisor-start" "daemon supervisor listening"))
      (when-let [[err] (match-of :startup-failed msg)]
        (if (string/find "lock file is already being held" (string/ascii-lower err))
          (supervisor :warn "supervisor-start" "supervisor startup blocked: another daemon holds the lock")
          (supervisor :error "supervisor-start" (string "supervisor startup failed: " (failure-text err)))))
      (when-let [[command err] (match-of :supervisor-command msg)]
        (def c (command-failure command err))
        (supervisor (c :severity) (c :class) (c :summary) nil (c :tokens)))
      (when-let [[command err] (match-of :daemon-command msg)]
        (def c (command-failure command err))
        (supervisor (c :severity) (c :class) (c :summary) (if worker (string "worker " worker) "worker")
                    # The session ids and names out of the error stay too.
                    (if worker [worker ;(c :tokens)] (c :tokens))))
      (when-let [[sid err] (match-of :catch-up msg)]
        (def timed-out (string/find worker-timeout err))
        (supervisor (if timed-out :error :warn) (if timed-out "timeout" "command-failure")
                    (string "client catch-up failed" (if sid (string " for session " sid) "") ": " (failure-text err))
                    (when sid (string "session " sid)) (if sid [sid] [])))
      (when-let [[err] (match-of :heartbeats-list msg)]
        (def timed-out (string/find worker-timeout err))
        (supervisor (if timed-out :error :warn) (if timed-out "timeout" "command-failure")
                    (string "worker heartbeat list failed: " (failure-text err))))

      (when-let [[w ops] (match-of :recovered msg)]
        (def [n breakdown] (recovery-breakdown ops))
        (recovery :warn "recovery-replay"
                  (string "worker " w " recovered; " n " uncertain operation" (if (= n 1) "" "s") " not replayed (" breakdown ")")
                  (string "worker " w) [w]))
      (when-let [[w] (match-of :recovered-plain msg)]
        (recovery :info "recovery-replay" (string "worker " w " recovered") (string "worker " w) [w]))
      (when-let [[w err] (match-of :adopt-failed msg)]
        (recovery :warn "recovery-failure" (string "could not adopt worker " w ": " (failure-text err)) (string "worker " w) [w]))
      (when-let [[w err] (match-of :recover-failed msg)]
        (recovery :error "recovery-failure" (string "could not recover worker " w ": " (failure-text err)) (string "worker " w) [w]))
      (when-let [[w] (match-of :failed-after-retries msg)]
        (recovery :error "recovery-failure" (string "worker " w " failed after three recovery attempts") (string "worker " w) [w]))
      (when-let [[w] (match-of :unresponsive msg)]
        (recovery :error "recovery-failure" msg (string "worker " w) [w]))
      (when-let [[w] (match-of :reclaimed msg)]
        (recovery :info "recovery-action" (string "reclaimed stale registration for stopped worker " w) (string "worker " w) [w]))
      (when-let [[jobs] (match-of :migrated msg)]
        (recovery :info "recovery-action" (string "migrated " jobs " scheduled jobs into session artifacts")))
      (when (match-of :replacement msg) (recovery :info "recovery-action" msg))
      # A scheduled wake is a lifecycle action, not crash recovery.
      (when (match-of :woke msg) (supervisor :info "supervisor-action" msg))

      (when-let [[w idle sessions] (match-of :evicted-idle msg)]
        (supervisor :info "worker-stop" (string "evicted idle worker " w " (idle " idle "m, " sessions " session(s))")
                    (string "worker " w) [w]))
      (when-let [[w] (match-of :evicted-empty msg)]
        (supervisor :info "worker-stop" (string "evicted empty session worker " w " on last detach") (string "worker " w) [w]))

      (when-let [[sid reason] (match-of :session-crashed msg)]
        (supervisor :critical "worker-crash" (string "session " sid " crashed: " (truncate-text reason 100))
                    (string "session " sid) [sid]))
      (when-let [[sid] (match-of :session-recovered msg)]
        (recovery :info "recovery-replay" (string "session " sid " recovered (rebuilt from its transcript)")
                  (string "session " sid) [sid]))
      (when-let [[sid n] (match-of :session-failed msg)]
        (recovery :error "recovery-failure" (string "session " sid " failed after " n " crashes in a row; not started again")
                  (string "session " sid) [sid]))
      (when-let [[pid how] (match-of :daemon-death msg)]
        (supervisor :critical "worker-crash" (string "daemon pid " pid " " (truncate-text how 100)) "daemon"))
      (when-let [[reason n] (match-of :daemon-stopping msg)]
        (supervisor :info "supervisor-stop" (string "daemon stopping (" reason "); " n " active session(s) closed")))

      # The worker's own lifecycle lines read as the supervisor's forward of
      # them, so the duplicated pair collapses.
      (when-let [_ (= component "coding-agent.daemon") w worker b (stderr-body w msg false)]
        (event entry (b :severity) :supervisor (b :class) (b :subject) (b :summary) (b :tokens)))
      (when (and (= component "coding-agent.daemon") (nil? worker)
                 (peg/match ~(* (+ "uncaught exception" "unhandled rejection") ": ") msg))
        (supervisor :critical "worker-crash" (string "worker crashed: " (truncate-text msg 100)) "worker"))

      # Unknown diagnostics still matter during an incident.
      (when (index-of component ["coding-agent.daemon-supervisor" "coding-agent.daemon"])
        (supervisor (if (= (entry :level) "error") :error :warn) "diagnostic" (truncate-text msg summary-truncation)
                    (if worker (string "worker " worker) (daemon-subject entry))))))
  (when (dictionary? found) found))

(defn collect
  ```Every entry's event, in entry order, without the second copy of a
  lifecycle event the daemon wrote both to its log and through the worker's
  stderr forward (another component's, within 2 s); a repeat from the same
  component is a real transition.```
  [entries pids]
  (def out @[])
  (def last-seen @{})
  (each entry entries
    (when-let [e (classify entry pids)]
      (def dup
        (when (lifecycle-classes (e :event-class))
          (def k (string (e :category) "|" (e :summary)))
          (def prev (last-seen k))
          (def d (and prev (not= (prev 1) (entry :component)) (<= (math/abs (- (e :time-ms) (prev 0))) 2000)))
          (unless d (put last-seen k [(e :time-ms) (entry :component)]))
          d))
      (unless dup (array/push out e))))
  out)
