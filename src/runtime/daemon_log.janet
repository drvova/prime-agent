# The daemon's log, <agent dir>/logs/daemon.log (pa-core's `RotatingLog`):
# one line per notice the daemon has no client to tell, such as a boot
# import's report. A line is "<ISO time> runtime daemon: <text>"; the file
# is private to the user and is moved to daemon.log.1 once a line would take
# it past 5 MiB.

(import ../schedule :as schedule)

(def max-bytes "The size past which the log is rotated." (* 5 1024 1024))

(defn path "The daemon log of agent dir `dir`." [dir] (string dir "/logs/daemon.log"))

(defn append
  "Append one line saying `text` to agent dir `dir`'s daemon log."
  [dir text]
  (def logs (string dir "/logs"))
  (unless (os/stat logs) (os/mkdir logs))
  (def p (path dir))
  (def line (string (schedule/iso (math/floor (* 1000 (os/clock :realtime)))) " runtime daemon: " text "\n"))
  (when (> (+ (get (os/stat p) :size 0) (length line)) max-bytes)
    (os/rename p (string p ".1")))
  (with [f (file/open p :a)]
    (os/chmod p 8r600)
    (file/write f line)))
