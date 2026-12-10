# The daemon's structured diagnostic log, `<agent dir>/logs/agent.jsonl`
# (the old supervisor's log and pa-core's `RequestTimingLog`): one JSON
# record a line, {"ts","level","component","msg","pid",...fields}, the
# reserved keys winning over a field of the same name. Past 20 MiB the file
# moves to agent.jsonl.old (any earlier one removed first) and a new one
# starts; it is created private (0600). `prime-agent incident` and the
# window's incident notices read it (src/incident/).

(import ./std/json :as json)
(import ./lease :as lease)
(import ./incident/entries :as entries)

(def max-bytes "The size past which the log rotates." (* 20 1024 1024))

(defn path "The log of agent dir `dir`." [dir] (string dir "/logs/agent.jsonl"))

(defn append
  ```Append one record to agent dir `dir`'s log: `level` ("info", "warn",
  "error"), `component` (e.g. "coding-agent.daemon-supervisor"), `msg`, and
  `fields` (a dictionary). Best effort, as the Rust writer's: a log that
  cannot be written (a full disk, a read-only dir) must never fail the
  daemon work it describes, so the failure is returned, not raised.```
  [dir level component msg &opt fields]
  (def file (path dir))
  (try
    (do
      (def line (json/encode-string
                  (merge (or fields {})
                         {:ts (entries/iso-time (* 1000 (os/clock :realtime))) :level level
                          :component component :msg msg :pid (lease/own-pid)})))
      (unless (os/stat (string dir "/logs")) (os/mkdir (string dir "/logs")))
      (when (> (or (os/stat file :size) 0) max-bytes)
        (def old (string file ".old"))
        (when (os/stat old) (os/rm old))
        (os/rename file old))
      (def fresh (nil? (os/stat file)))
      (with [f (file/open file :a)]
        (when fresh (os/chmod file 8r600))
        (file/write f line "\n"))
      nil)
    ([err] err)))
