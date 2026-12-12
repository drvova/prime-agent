# The daemon's restart owner, the keeper (pa-runtime's `daemon/keeper.rs`),
# unix only.
#
# Every session lives in the one daemon process, so a fault nothing inside
# can contain (a native crash, out of memory, a SIGKILL) ends all of them at
# once. The keeper is the process that brings the daemon back: it starts the
# daemon, waits for it, and starts it again with backoff when it ends
# abnormally. It hosts no session and opens no store; the restarted daemon's
# own boot heals (revival of unfinished tasks, the orphan reap).
#
# - A deliberate end is not restarted: the daemon exits 0 on a shutdown and
#   a signal drain. Every deliberate stop records a stop intent first
#   (`record-stop-intent`: the time in epoch ms in <dir>/daemon-stop-intent;
#   the daemon's own stop records it, and `shutdown --force` before it
#   escalates to a kill), which belongs to the lifetime it was recorded in:
#   one recorded before the daemon started is a leftover.
# - A signal to the keeper (TERM, INT, HUP) stops its daemon: the keeper
#   records the intent, passes TERM on, and after `stop-grace` seconds
#   kills a daemon that has not ended; then it exits 0, restarting nothing.
# - One keeper per agent dir: a keeper records itself as the owner when it
#   starts (<dir>/daemon-keeper.owner); one that finds another owner
#   recorded restarts nothing.
# - A crash loop ends: deaths without a stable lifetime (30 s) between them
#   back off from 0.25 s, doubling up to 30 s, and the fifth in a row gives
#   up. Every death is appended to <dir>/daemon-deaths.jsonl ({:at :pid
#   :exitCode :signal :consecutive :outcome "restarted"|"gave_up" :gaveUp};
#   the exit code of a death by signal n is 128 + n, as the process
#   reports it) and handed to the next daemon in PRIME_AGENT_DAEMON_DEATH,
#   whose welcome shows it; `status` and `doctor` read the log
#   (`last-death`). A keeper's first daemon is handed the log's last record
#   when it is a give-up: no daemon was started after that death to report
#   it.
#
# A kept launch is the daemon's command line with PRIME_AGENT_DAEMON_KEEPER
# set: that process becomes the keeper and starts the daemon without it.

(import ../locked_file :as locked-file)
(import ../std/json :as json)
(import ../kernel/processes :as processes)
(import ../agent_log :as agent-log)

(def keeper-env "Set on a daemon launch to make that process the keeper of its daemon." "PRIME_AGENT_DAEMON_KEEPER")
(def death-env "The death a daemon is started after (one JSON record)." "PRIME_AGENT_DAEMON_DEATH")
(def death-log "The keeper's log of daemon deaths, one JSON record a line." "daemon-deaths.jsonl")
(def stop-intent-file "Where a deliberate stop that escalates to a kill is recorded first." "daemon-stop-intent")
(def owner-file "The keeper that owns the agent dir's daemon." "daemon-keeper.owner")

(def policy
  "The restart pacing a crashed session's rebuild uses too."
  {:initial-backoff 0.25 :max-backoff 30 :give-up-after 5 :stable-lifetime 30})

(def stop-grace "Seconds a daemon its signalled keeper passed TERM on to has before it is killed." 10)

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

(defn record-stop-intent
  "Record that the daemon of agent dir `dir` is being stopped on purpose, so its keeper restarts nothing."
  [dir]
  (locked-file/make-dirs dir)
  (def path (string dir "/" stop-intent-file))
  (spit path "")
  (os/chmod path 8r600)
  (spit path (string (now-ms))))

(defn last-death
  "The newest record of agent dir `dir`'s death log, or nil."
  [dir]
  (when-let [text (try (slurp (string dir "/" death-log)) ([_] nil))
             line (last (filter |(not (empty? $)) (string/split "\n" text)))]
    (try (json/decode line) ([_] nil))))

(defn judge
  ```What the keeper does about a death that followed `prior` deaths in a row
  after a lifetime of `uptime` seconds: {:restart true :consecutive
  :backoff} or {:give-up true :consecutive}.```
  [pol prior uptime]
  (def consecutive (if (>= uptime (pol :stable-lifetime)) 1 (inc prior)))
  (if (>= consecutive (pol :give-up-after))
    {:give-up true :consecutive consecutive}
    {:restart true :consecutive consecutive
     :backoff (min (pol :max-backoff) (* (pol :initial-backoff) (math/pow 2 (min 16 (dec consecutive)))))}))

(defn stop-intended?
  "Whether the stop intent at `path` was recorded for the lifetime born at `born` (epoch ms) or later."
  [path born]
  (def recorded (try (scan-number (string/trim (slurp path))) ([_] nil)))
  (truthy? (and recorded (>= recorded born))))

(defn run
  ```Keep the daemon `argv` (with environment `env`) of agent dir `dir`
  running. Returns 0 after a deliberate end (the keeper signalled
  included) or when another keeper owns the dir, 1 after giving up.
  Options: :policy-override (default `policy`).```
  [dir argv env &named policy-override]
  (def pol (or policy-override policy))
  (def owner (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))
  (def owner-path (string dir "/" owner-file))
  (def intent-path (string dir "/" stop-intent-file))
  (def deaths-path (string dir "/" death-log))
  (locked-file/make-dirs dir)
  (spit owner-path owner)
  (var consecutive 0)
  # A keeper's first daemon is told of the give-up a previous keeper
  # recorded last, which no daemon was started after to report.
  (var pending (when-let [d (last-death dir)] (when (= "gave_up" (d :outcome)) d)))
  (var outcome nil)
  (var stopping false)
  (var proc nil)
  (var grace nil)
  # A signal to the keeper is a deliberate stop of the daemon it keeps.
  (defn stop-daemon []
    (unless stopping
      (set stopping true)
      (record-stop-intent dir)
      (when proc
        (def p proc)
        (processes/signal-child p :term)
        (set grace (ev/go (fn []
                            (ev/sleep stop-grace)
                            (when (= p proc) (processes/signal-child p :kill)))
                          nil (ev/chan 1))))))
  (each sig [:term :int :hup] (os/sigaction sig stop-daemon true))
  # A stop during a backoff starts nothing more.
  (while (and (nil? outcome) (not stopping))
    (def born (now-ms))
    (def started (os/clock :monotonic))
    (def child-env (put (put (merge env) keeper-env nil) death-env (when pending (json/encode-string pending))))
    (set proc (os/spawn argv :ep child-env))
    (def code (os/proc-wait proc))
    (def pid (proc :pid))
    (os/proc-close proc)
    (set proc nil)
    (when (and grace (fiber/can-resume? grace)) (ev/cancel grace "the daemon ended"))
    (cond
      (not= (try (string (slurp owner-path)) ([_] nil)) owner) (set outcome 0)
      (or stopping (zero? code) (stop-intended? intent-path born))
      (do (when (os/stat intent-path) (os/rm intent-path))
        (os/rm owner-path)
        (set outcome 0))
      (let [verdict (judge pol consecutive (- (os/clock :monotonic) started))
            rec {:at (now-ms) :pid pid :exitCode code :signal (when (> code 128) (- code 128))
                 :consecutive (verdict :consecutive) :outcome (if (verdict :give-up) "gave_up" "restarted")
                 :gaveUp (truthy? (verdict :give-up))}]
        (with [f (file/open deaths-path :a)] (file/write f (json/encode-string rec) "\n"))
        # The incident timeline's line for it (src/incident/classify.janet).
        (agent-log/append dir "error" "coding-agent.daemon-supervisor"
                          (string "Daemon pid " pid " "
                                  (if (rec :signal) (string "was killed by signal " (rec :signal)) (string "exited with code " code))
                                  (if (verdict :give-up)
                                    (string "; giving up after " (verdict :consecutive) " deaths in a row")
                                    (string "; restarting (death " (verdict :consecutive) "/" (pol :give-up-after) " in a row)"))))
        (set consecutive (verdict :consecutive))
        (set pending rec)
        (if (verdict :give-up)
          (do (os/rm owner-path) (set outcome 1))
          (ev/sleep (verdict :backoff))))))
  (each sig [:term :int :hup] (os/sigaction sig nil))
  (when (nil? outcome)
    (when (os/stat intent-path) (os/rm intent-path))
    (when (os/stat owner-path) (os/rm owner-path))
    (set outcome 0))
  outcome)
