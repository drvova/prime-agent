# How a command reports to the person: an error line (and its hint) on
# stderr with exit code 1, and JSON output.

(import ../locked_file :as locked)

(defn fail
  "Print `Error: <message>` (and `hint`) on stderr; returns the exit code 1."
  [message &opt hint]
  (eprint "Error: " message)
  (when hint (eprint hint))
  1)

(defn print-json
  "Print a value as indented JSON."
  [v]
  (prin (locked/pretty-json v))
  (flush))
