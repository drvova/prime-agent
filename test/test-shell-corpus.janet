# pa-shell's corpus (crates/pa-shell/src/tests/corpus.txt), replayed on the
# built-in shell: each case's script in an empty directory with no programs
# on PATH, its exit code and its output (stdout and stderr together, as one
# pipe) exactly what GNU bash 5.2 and the GNU tools printed for it.
#
# `pending` names the cases whose features the built-in shell does not have
# yet (docs/janet-port-plan.md, W4b); each must still differ, so a case that
# starts passing leaves the list in the same change.

(use ./harness)
(import ../src/shell/interp :as interp)
(import ../src/shell/streams :as streams)

(def corpus-file (string (string/slice (dyn :current-file) 0 -24) "/fixtures/shell/corpus.txt"))

(def pending
  "Cases the built-in shell does not pass yet, by name."
  @{
    "variables and parameter expansion" true
    "arithmetic" true
    "loops" true
    "arrays" true
    "tests and pattern matching" true
    "quoting and printf" true
    "command substitution and subshells" true
    "read and word splitting" true
    "shell options" true
    "cd and directory state" true
    "traps" true
    "file descriptors" true
    "getopts" true
    "an unknown command" true
    "cat joins files and reports a missing one" true
    "head prints headers for several files" true
    "head on a missing file" true
    "head stops reading an endless producer" true
    "wc counts" true
    "wc counts across a read buffer" true
    "touch creates and keeps" true
    "mkdir and rmdir" true
    "rm removes files and trees" true
    "cp copies files and trees" true
    "mv renames and moves into directories" true
    "realpath resolves" true
    "ls lists names" true
    "ls recurses" true
    "ls long format" true
    "ls sorts by size and time" true
    "grep pattern syntaxes" true
    "grep output forms" true
    "grep context" true
    "grep recursive" true
    "grep reads input and pattern files" true
    "grep binary files" true
    "sort orders" true
    "sort keys" true
    "cut" true
    "tr" true
    "seq" true
    "tac and yes" true
    "sed substitutes" true
    "sed addresses and deletes" true
    "sed text commands" true
    "sed hold space and multi-line" true
    "sed edits in place" true
    "sed reads input and script files" true
    "find lists and filters" true
    "find from the working directory" true
    "find deletes" true
    "xargs runs commands" true
    "sleep, env, printenv, which, whoami, uname" true
    "date formats" true
    "pipelines of utilities" true
    "redirections and here-documents" true
    "process substitution and command substitution" true
    "chmod sets and changes modes" true
    "device paths belong to the command, not to the process" true
    "jq prints a value pretty, compact, raw and joined" true
    "jq -n, -s, -e, -S, --tab and --indent" true
    "jq binds --arg, --argjson, --slurpfile, --rawfile, --args and --jsonargs" true
    "jq reads standard input, files in turn, and raw lines" true
    "jq selects, maps and reshapes" true
    "jq works on strings" true
    "jq computes numbers and prints them as jq does" true
    "jq dates, types, paths and assignments" true
    "jq exit codes for errors, missing files and halts" true
    "jq edits objects as jq does" true
    "a pipeline stage ends only its own shell, and a builtin whose reader has gone ends its shell" true})

(defn- cases []
  (seq [c :in (string/split "\n### " (slurp corpus-file))]
    (def c (if (string/has-prefix? "### " c) (string/slice c 4) c))
    (def nl (string/find "\n" c))
    (def name (string/slice c 0 nl))
    (def rest (string/slice c (inc nl)))
    (def cut (string/find "\n--- " rest))
    (def script (string/slice rest 0 cut))
    (def expected (string/slice rest (+ cut 5)))
    (def enl (string/find "\n" expected))
    (def code (scan-number (string/trim (if enl (string/slice expected 0 enl) expected))))
    (def output (if enl (string/slice expected (inc enl)) ""))
    (def trimmed (string/trimr output "\n"))
    (def want (cond
                (string/has-suffix? "\\" trimmed) (string/slice trimmed 0 -2)
                (= output "") ""
                (string trimmed "\n")))
    {:name name :script script :code code :output want}))

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-shell-corpus-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (os/chmod p 8r755)
    (each n (os/dir p) (remove-tree (string p "/" n))))
  (os/rm p))

(defn run-case
  "Run one case in a fresh directory: [exit output]."
  [k c]
  (def dir (string tmp "/case-" k))
  (os/mkdir dir)
  (def out (streams/buffer-output (* 4 1024 1024)))
  (def sh (interp/new-shell dir @{"PATH" "/nonexistent-bin" "LC_ALL" "C" "TZ" "UTC" "HOME" dir}))
  (def code (defer (interp/stop sh)
              (ev/with-deadline 20
                (def code (interp/run-script sh (c :script) {0 (streams/no-input) 1 out 2 out}))
                (interp/wait-all sh)
                code)))
  [code (string (out :buf))])

(deftest every-corpus-script-prints-what-bash-and-the-gnu-tools-print
  (def differing @[])
  (def passing-pending @[])
  (def only (os/getenv "SHELL_CORPUS_ONLY"))
  (eachp [k c] (filter |(or (nil? only) (string/find only ($ :name))) (cases))
    (def [code printed] (try (run-case k c) ([e] [:raised (string e)])))
    (def same (and (= code (c :code)) (= printed (c :output))))
    (cond
      (and same (pending (c :name))) (array/push passing-pending (c :name))
      (and (not same) (not (pending (c :name))))
      (array/push differing (string/format "%s: exit %v and %q, expected exit %v and %q"
                                           (c :name) code printed (c :code) (c :output))))
    (when (os/getenv "SHELL_CORPUS_VERBOSE")
      (eprint (if same "PASS " "DIFF ") (c :name))
      (unless same (eprint (last differing) "\n"))))
  (is= @[] passing-pending)
  (is= @[] differing))

(remove-tree tmp)
(report)
