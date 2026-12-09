# The chrome's notices (pa-tui `crash_notice.rs`, the first-run row of
# `onboarding.rs`, the shutdown row of `session_ui/apply.rs`): what the chat tells the
# user about a session that crashed, recovered or was given up on, the death
# of the daemon itself (the keeper's record, src/runtime/keeper.janet), and a
# first run with no model signed in. Every text renders from wire data alone;
# each returns [text role] for `chat/notice`, or nil when nothing is said.

(def recent-death-ms
  ```A daemon death older than this is history: a window opened later does
  not lead with it.```
  (* 24 60 60 1000))

(defn iso-time
  "Epoch milliseconds `ms` as an ISO-8601 UTC time with milliseconds."
  [ms]
  (def d (os/date (math/floor (/ ms 1000))))
  (string/format "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ" (d :year) (inc (d :month)) (inc (d :month-day))
                 (d :hours) (d :minutes) (d :seconds) (mod (math/floor ms) 1000)))

(defn crash-reason
  ```One line saying what a session went down with: the fault's kind and its
  own message (the stream's `session_crashed` payload, or a snapshot's
  `lastCrash` record).```
  [crash]
  (def what (case (crash :kind)
              "daemon_restart" "interrupted by a daemon restart"
              "stuck" "stopped (stuck)"
              (string "crashed (" (or (crash :kind) "kernel") ")")))
  (string "Session " what ": " (or (crash :message) (crash :error) "no reason given")))

(defn fault-row
  ```The chat row for one session fault event on the stream (`session_crashed`,
  `session_recovered`, `session_failed`): [text role], nil for another event.```
  [d]
  (case (d :type)
    "session_crashed" [(string (crash-reason d) " — the session is being rebuilt from its transcript.") :error]
    "session_recovered" ["Session recovered — it was rebuilt from its transcript and is ready; the kernel's definitions are gone." :success]
    "session_failed" [(string "Session failed — it went down " (or (d :failures) "several") " times in a row and was not "
                              "started again. The transcript is saved; reopen the session with prime-agent --session.")
                      :error]
    nil))

(defn- signal-name [n]
  (case n 6 " (SIGABRT)" 7 " (SIGBUS)" 9 " (SIGKILL)" 11 " (SIGSEGV)" 15 " (SIGTERM)" ""))

(defn daemon-death-row
  ```The row for the death the connected daemon was started after (the
  keeper's record {:at ms :exitCode :consecutive :gaveUp}). `now-ms` is the
  wall clock when only a recent death is reported (a window opening); nil
  reports it whatever its age.```
  [rec now-ms]
  (def at (rec :at))
  (unless (and now-ms (or (not (number? at)) (> (- now-ms at) recent-death-ms)))
    (def code (rec :exitCode))
    # The keeper's status is the process's: 128 + n for a death by signal n.
    (def how (cond
               (and (number? code) (> code 128)) (string "was killed by signal " (- code 128) (signal-name (- code 128)))
               (number? code) (string "exited with status " code)
               "ended without a status"))
    (def after (if (rec :gaveUp)
                 (string "That was " (rec :consecutive) " deaths in a row, so automatic restarts stopped until this daemon was started.")
                 "It was restarted automatically; a turn that was running is reported in its session."))
    [(string "The Prime Agent daemon " how (if (number? at) (string " at " (iso-time at)) "") ". " after) :warning]))

(defn onboarding-row
  ```The first-run row for a session whose model's provider has no
  credential: how to sign in, and the variables that would serve instead
  (`vars`, possibly empty).```
  [model provider vars]
  [(string "Welcome to Prime Agent. " model " needs a " provider " sign-in: run prime-agent login " provider
           (if (empty? vars) "" (string " or set " (string/join vars " or ")))
           ", then send your prompt.")
   :warning])

(def shutdown-text
  "What a window says when the daemon it was attached to went away."
  "The Prime Agent daemon shut down while this window was attached. The session transcript remains saved; restart Prime Agent and reopen it with --session.")
