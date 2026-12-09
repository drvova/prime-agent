# The daemon connection's recovery (pa-tui `interactive/reconnect.rs`,
# `daemon_reconnect.rs`, the reattach of `session_ui/lifecycle.rs`).
#
# A connection that ends without the daemon announcing a stop
# (`system/closing`) is a daemon death or hiccup, not the session's end: the
# window keeps its transcript and editor, and reconnects. The restart owner
# (src/runtime/keeper.janet) brings a dead daemon back; the window polls for
# it at its own pace: the first attempt after 1 s, then doubling to 10 s, for
# 10 minutes. When the first attempt finds no daemon, the window asks for one
# to be started, once per recovery (a daemon with no keeper, or one whose
# keeper gave up). A reattach follows the session's stream again, replays
# the session's stored fault topics after the last stored event the window
# saw, and re-reads the session (its snapshot); the window then says it
# reconnected, what the daemon's death was, and the fault the reconnect
# finds on the session (`lastCrash`, when recent).
#
# An announced stop is not recovered: the window leaves saying so
# (notices/shutdown-text).
#
# Pure: the run loop (src/tui.janet) performs the attempts.

(def window "Seconds a recovery keeps trying." 600)
(def first-delay "Seconds before the first attempt." 1)
(def max-delay "The longest wait between attempts, in seconds." 10)
(def last-crash-window
  ```A session fault older than this (seconds) is history: a reconnect does
  not report it.```
  (* 15 60))

(def lost-note "The row a lost connection shows." "the daemon connection closed — reconnecting…")
(def expiry-note
  "The row a recovery that ran out of time leaves with."
  "could not reconnect to the daemon within 10 minutes — run `prime-agent attach` to resume.")
(def expiry-reason "The exit reason of a recovery that ran out of time." "daemon_reconnect_failed")

(defn start
  "A recovery of a connection lost at `now` (monotonic seconds); `lost-at` the wall clock then."
  [now lost-at]
  @{:deadline (+ now window) :next (+ now first-delay) :delay first-delay :launch-asked false :lost-at lost-at})

(defn back-off
  "After a failed attempt at `now`: the next one waits twice as long (at most `max-delay`)."
  [r now]
  (put r :delay (min max-delay (* 2 (r :delay))))
  (put r :next (+ now (r :delay))))

(defn expired? "Whether recovery `r` is out of time at `now`." [r now] (> now (r :deadline)))

(defn launch?
  ```Whether a failed attempt asks for a daemon to be started: only the first
  failure of a recovery does (once: a daemon that dies at every start is
  not relaunched in a loop by its windows). Marks it asked.```
  [r]
  (unless (r :launch-asked)
    (put r :launch-asked true)
    true))

(defn- numeric-prefix
  "The leading numeric segments of version `v`'s release (before any `-` or `+`)."
  [v]
  (def out @[])
  (each seg (string/split "." (first (string/split "-" (first (string/split "+" v)))))
    (if (peg/match ~(* (some (range "09")) -1) seg) (array/push out (scan-number seg)) (break)))
  out)

(defn- prerelease [v]
  (def release (first (string/split "+" v)))
  (when-let [i (string/find "-" release)] (string/split "." (string/slice release (inc i)))))

(defn- compare-ids
  "Order two prerelease identifier lists as semver does: -1, 0 or 1."
  [a b]
  (var r 0)
  (for i 0 (max (length a) (length b))
    (def x (get a i))
    (def y (get b i))
    (set r (cond
             (nil? x) -1
             (nil? y) 1
             (let [nx (scan-number x) ny (scan-number y)]
               (cond
                 (and nx ny) (compare nx ny)
                 nx -1
                 ny 1
                 (compare x y)))))
    (unless (zero? r) (break)))
  r)

(defn newer?
  ```Whether daemon version `d` is newer than client version `c` (semver
  precedence: a release outranks its own prerelease; build metadata
  counts for nothing).```
  [d c]
  (def dn (numeric-prefix d))
  (def cn (numeric-prefix c))
  (var r 0)
  (for i 0 (max (length dn) (length cn))
    (set r (compare (get dn i 0) (get cn i 0)))
    (unless (zero? r) (break)))
  (if (zero? r)
    (let [dp (prerelease d) cp (prerelease c)]
      (cond
        (nil? cp) false
        (nil? dp) true
        (= 1 (compare-ids dp cp))))
    (= r 1)))

(defn banner
  ```The row a recovered window shows: [text role]. `daemon-version` is the
  restarted daemon's welcome :version (nil when it names none). A daemon
  newer than this window says to restart the window.```
  [daemon-version client-version]
  (cond
    (nil? daemon-version) ["Daemon reconnected" :text]
    (= daemon-version client-version) [(string "Daemon restarted (v" daemon-version ") - reconnected") :text]
    (newer? daemon-version client-version)
    [(string "Daemon restarted (v" daemon-version "), this window still runs v" client-version
             " - restart the window to pick up the update.") :warning]
    [(string "Daemon restarted (v" daemon-version "), this window runs v" client-version ".") :text]))

(defn crash-row
  ```The row for the fault a reconnect finds on its session (the snapshot's
  :lastCrash {:at seconds :kind :error}): only one recorded since the
  connection was lost at `lost-at` and within `last-crash-window` of `now`
  (both wall-clock seconds); nil otherwise.```
  [crash lost-at now]
  (when-let [_ crash
             at (crash :at)
             _ (and (>= at (- lost-at 1)) (<= (- now at) last-crash-window))]
    [(string "Session "
             (case (crash :kind)
               "daemon_restart" "interrupted by a daemon restart"
               "stuck" "stopped (stuck)"
               (string "crashed (" (or (crash :kind) "kernel") ")"))
             ": " (or (crash :error) (crash :message) "no reason given"))
     :warning]))

(defn fault-event
  ```The stream event a replayed stored fault topic stands for (pa-tui's
  wire2_compat mapping of `agent/<id>/crashed|recovered|failed`), or nil
  for another topic of session `sid`.```
  [sid topic data]
  (def prefix (string "agent/" sid "/"))
  (when (string/has-prefix? prefix topic)
    (case (string/slice topic (length prefix))
      "crashed" {:type "session_crashed" :kind (data :kind) :message (data :error)}
      "recovered" {:type "session_recovered" :failures (data :crashes)}
      "failed" {:type "session_failed" :failures (data :crashes)}
      nil)))
