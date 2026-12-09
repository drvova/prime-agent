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
#   a signal drain. A stop that escalates to a kill leaves a stop intent
#   first (`record-stop-intent`), which belongs to the lifetime it was
#   recorded in: one recorded before the daemon started is a leftover.
# - One keeper per agent dir: a keeper records itself as the owner when it
#   starts (<dir>/daemon-keeper.owner); one that finds another owner
#   recorded restarts nothing.
# - A crash loop ends: deaths without a stable lifetime (30 s) between them
#   back off from 0.25 s, doubling up to 30 s, and the fifth in a row gives
#   up. Every death is appended to <dir>/daemon-deaths.jsonl and handed to
#   the next daemon in PRIME_AGENT_DAEMON_DEATH, whose welcome shows it.
#
# A kept launch is the daemon's command line with PRIME_AGENT_DAEMON_KEEPER
# set: that process becomes the keeper and starts the daemon without it.
# Not ported: a signal to the keeper stopping the daemon it keeps (stop the
# daemon itself, with `--mode shutdown`).

(import ../std/json :as json)

(def keeper-env "Set on a daemon launch to make that process the keeper of its daemon." "PRIME_AGENT_DAEMON_KEEPER")
(def death-env "The death a daemon is started after (one JSON record)." "PRIME_AGENT_DAEMON_DEATH")
(def death-log "The keeper's log of daemon deaths, one JSON record a line." "daemon-deaths.jsonl")
(def stop-intent-file "Where a deliberate stop that escalates to a kill is recorded first." "daemon-stop-intent")
(def owner-file "The keeper that owns the agent dir's daemon." "daemon-keeper.owner")

(def policy
  "The restart pacing a crashed session's rebuild uses too."
  {:initial-backoff 0.25 :max-backoff 30 :give-up-after 5 :stable-lifetime 30})

(defn- now-ms [] (math/floor (* 1000 (os/clock :realtime))))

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

(defn record-stop-intent
  "Record that the daemon of agent dir `dir` is being stopped on purpose (before a kill)."
  [dir]
  (spit (string dir "/" stop-intent-file) (string (now-ms))))

(defn stop-intended?
  "Whether the stop intent at `path` was recorded for the lifetime born at `born` (epoch ms) or later."
  [path born]
  (def recorded (try (scan-number (string/trim (slurp path))) ([_] nil)))
  (truthy? (and recorded (>= recorded born))))

(defn run
  ```Keep the daemon `argv` (with environment `env`) of agent dir `dir`
  running. Returns 0 after a deliberate end or when another keeper owns the
  dir, 1 after giving up. Options: :policy (default `policy`).```
  [dir argv env &named policy-override]
  (def pol (or policy-override policy))
  (def owner (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))
  (def owner-path (string dir "/" owner-file))
  (def intent-path (string dir "/" stop-intent-file))
  (def deaths-path (string dir "/" death-log))
  (unless (os/stat dir) (os/mkdir dir))
  (spit owner-path owner)
  (var consecutive 0)
  (var pending nil)
  (var outcome nil)
  (while (nil? outcome)
    (def born (now-ms))
    (def started (os/clock :monotonic))
    (def child-env (put (put (merge env) keeper-env nil) death-env (when pending (json/encode-string pending))))
    (def proc (os/spawn argv :ep child-env))
    (def code (os/proc-wait proc))
    (os/proc-close proc)
    (cond
      (not= (try (string (slurp owner-path)) ([_] nil)) owner) (set outcome 0)
      (or (zero? code) (stop-intended? intent-path born))
      (do (when (os/stat intent-path) (os/rm intent-path))
        (os/rm owner-path)
        (set outcome 0))
      (let [verdict (judge pol consecutive (- (os/clock :monotonic) started))
            rec {:at (now-ms) :pid (proc :pid) :exitCode code :consecutive (verdict :consecutive)
                 :gaveUp (truthy? (verdict :give-up))}]
        (with [f (file/open deaths-path :a)] (file/write f (json/encode-string rec) "\n"))
        (set consecutive (verdict :consecutive))
        (set pending rec)
        (if (verdict :give-up)
          (do (os/rm owner-path) (set outcome 1))
          (ev/sleep (verdict :backoff))))))
  outcome)
