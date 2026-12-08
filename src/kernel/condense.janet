# Condensed outputs of the commands whose output is mostly progress and
# decoration: `git status`, `git log`, `git diff --stat`, `git push` and
# `git pull`; `npm`, `pnpm` and `yarn` installs; and `cargo build`, `check`
# and `clippy` (a test run gets its typed summary instead, ./test_runs).
#
# Ported from pa-core's `bash_condense.rs`. A waited command whose whole
# script is one of those, in the form people read (not `--porcelain`,
# `--format` or `-p`), and whose output runs past `min-lines` lines, returns
# the condensed text under a header naming the whole output's `out:<id>`
# handle, with :condensed naming the command. The whole output is kept in the
# session's spill store first: a session without one keeps the output as it
# was. Each condenser keeps every error line; what it drops is progress,
# hints and repetition.

(def min-lines "Outputs shorter than this are returned as they are." 12)
(def shown-entries "Entries a condensed list shows before it counts the rest." 30)
(def shown-warnings "Warning blocks a condensed build shows before it counts the rest." 5)

(def- space '(set " \t\r\n\f\v"))
(def- word-char '(+ (range "az" "AZ" "09") "_"))
# A word boundary after a matched word: no word character follows.
(def- boundary ~(! ,word-char))

(def- ansi (peg/compile ~(% (any (+ (/ (* "\e[" (any (+ (range "09") (set ";?"))) (any (range " /")) (range "@~")) "")
                                     (<- 1))))))
(def- cd-prefix (peg/compile ~(* (any ,space) "cd" (some ,space) (some (if-not ,space 1)) (any ,space) "&&" (any ,space) ($))))

(defn- blank? [line] (empty? (string/trim line)))

(defn- matches? [pattern line] (truthy? (peg/match pattern line)))

(defn- ci
  "A PEG matching `s` in any letter case."
  [s]
  ~(* ,;(map (fn [b] (def c (string/from-bytes b))
               (if (= (string/ascii-lower c) (string/ascii-upper c)) c ~(set ,(string (string/ascii-lower c) (string/ascii-upper c)))))
             s)))

(defn- listed
  "`entries` as one line under `label`, the ones past `shown-entries` counted."
  [label entries]
  (def more (- (length entries) shown-entries))
  (string label " (" (length entries) "): " (string/join (take shown-entries entries) ", ")
          (if (pos? more) (string " (+" more " more)") "")))

# ------------------------------------------------------------------
# git

(def- status-codes
  [["new file:" "A"] ["modified:" "M"] ["deleted:" "D"] ["renamed:" "R"] ["copied:" "C"]
   ["typechange:" "T"] ["both modified:" "UU"] ["both added:" "AA"] ["both deleted:" "DD"]
   ["added by us:" "AU"] ["added by them:" "UA"] ["deleted by them:" "UD"]])

(def- section-names
  {"Changes to be committed:" "staged" "Changes not staged for commit:" "unstaged"
   "Untracked files:" "untracked" "Unmerged paths:" "unmerged"})

(defn- git-status [lines]
  (def head @[])
  (def sections @[])
  (each line lines
    (cond
      (section-names line) (array/push sections [(section-names line) @[]])
      (string/has-prefix? "\t" line)
      (let [entry (string/trim (string/slice line 1))
            coded (some (fn [[state code]]
                          (when (string/has-prefix? state entry)
                            (string code " " (string/trim (string/slice entry (length state))))))
                        status-codes)]
        (if-let [[_ entries] (last sections)]
          (array/push entries (or coded entry))
          (array/push head entry)))
      (not (or (blank? line) (string/has-prefix? "(use " (string/triml line))))
      (array/push head line)))
  (unless (empty? sections)
    (string/join [;head ;(map (fn [[label entries]] (listed label entries)) sections)] "\n")))

(def- commit-line (peg/compile ~(* "commit " (<- (at-least 7 (+ (range "09") (range "af")))))))

(defn- git-log [lines]
  (def commits @[])
  (each line lines
    (if-let [[sha] (peg/match commit-line line)]
      (array/push commits @{:sha (string/slice sha 0 (min 9 (length sha))) :author "" :date ""})
      (when-let [c (last commits)]
        (cond
          (string/has-prefix? "Author:" line)
          (let [author (string/trim (string/slice line 7))
                at (string/find " <" author)]
            (put c :author (if at (string/slice author 0 at) author)))
          (string/has-prefix? "Date:" line)
          (let [parts (filter |(not (empty? $)) (string/split " " (string/replace-all "\t" " " (string/slice line 5))))]
            # `Mon Dec 7 10:00:00 2026 +0000` reads as `Dec 7 2026`.
            (put c :date (if (>= (length parts) 5)
                           (string (parts 1) " " (parts 2) " " (parts 4))
                           (string/join parts " "))))
          (and (nil? (c :subject)) (string/has-prefix? "    " line) (not (blank? line)))
          (put c :subject (string/trim line))))))
  (unless (empty? commits)
    (string/join (map |(string ($ :sha) " " ($ :date) " " ($ :author) ": " (get $ :subject "")) commits) "\n")))

(defn- stat-line
  "The path and count of one `path | count +-` line of a diffstat, or nil."
  [line]
  (def bar (string/find " | " line))
  (unless (nil? bar)
    (def path (string/trim (string/slice line 0 bar)))
    (def rest (string/trim (string/slice line (+ bar 3))))
    (def count (peg/match ~(* (<- (+ (some (range "09")) (* "Bin" (any (if-not (set "+-") 1)))))
                              (any ,space) (any (set "+-")) (any ,space) -1)
                          rest))
    (when (and count (not (empty? path)))
      [path (string/trim (first count))])))

(def- stat-total (peg/compile ~(* (any ,space) (some (range "09")) " file" (? "s") " changed")))

(defn- git-diff-stat [lines]
  (def files (keep stat-line lines))
  (unless (empty? files)
    (string/join [(listed "files" (map (fn [[path count]] (string path " " count)) files))
                  ;(seq [l :in lines :when (matches? stat-total l)] (string/trim l))]
                 "\n")))

(def- transfer-progress
  (peg/compile ~(* (? "remote: ")
                   (+ "Enumerating" "Counting" "Compressing" "Writing" "Receiving" "Resolving" "Total"
                      "Delta compression" "Unpacking" "Updating files" "Checking connectivity")
                   ,boundary)))

(defn- git-transfer [lines]
  (def kept @[])
  (def stat @[])
  (var dropped 0)
  (each line lines
    (def s (stat-line line))
    (cond
      (or (matches? transfer-progress line) (blank? line)) (++ dropped)
      s (array/push stat (first s))
      (array/push kept line)))
  (unless (and (zero? dropped) (empty? stat))
    (unless (empty? stat) (array/push kept (listed "files" stat)))
    (string/join kept "\n")))

# ------------------------------------------------------------------
# Installs

(defn- word-at?
  "Whether `w` occurs in `text` at `at` with no word character on either side."
  [text w at]
  (and (or (zero? at) (not (peg/match word-char text (dec at))))
       (not (peg/match word-char text (+ at (length w))))))

(defn- error-line?
  "A line that reports an error, whatever the tool (letter case aside)."
  [line]
  (def l (string/ascii-lower line))
  (truthy?
    (or (some |(string/has-prefix? $ l) ["npm err!" "npm error" "err_pnpm"])
        (and (string/has-prefix? "error" l) (word-at? l "error" 0))
        (string/has-prefix? "err!" (string/triml l))
        (some |(word-at? l "error" $) (string/find-all "error:" l))
        (some |(word-at? l "eresolve" $) (string/find-all "eresolve" l)))))

(def- warning-line
  (peg/compile ~(+ (* ,(ci "npm ") (+ "WARN" "warn")) (* (any ,space) ,(ci "WARN") ,boundary) (* ,(ci "warning") ,boundary))))

(def- install-summary
  (peg/compile
    ~(* (any ,space)
        (+ ,(ci "added") ,(ci "removed") ,(ci "changed") ,(ci "updated") ,(ci "up to date") ,(ci "audited")
           (* ,(ci "found ") (some (range "09")))
           (* (some (range "09")) " " (+ ,(ci "package") ,(ci "vulnerabilit")))
           ,(ci "packages:") ,(ci "done in") ,(ci "dependencies:") ,(ci "devDependencies:")
           (* (set "+-") " " (some (if-not ,space 1)) " " (some (if-not ,space 1)) -1)
           ,(ci "run `npm") (* ,(ci "success") ,boundary) ,(ci "lockfile")))))

(defn- install [lines]
  (def kept @[])
  (def warnings @[])
  (each line lines
    (cond
      (or (error-line? line) (matches? install-summary line)) (array/push kept line)
      (matches? warning-line line) (array/push warnings (string/trim line))))
  (unless (empty? warnings)
    (array/push kept (string "[" (length warnings) " warning lines]"))
    (each w (take 3 (distinct warnings)) (array/push kept (string "  " w))))
  (unless (empty? kept) (string/join kept "\n")))

# ------------------------------------------------------------------
# cargo build

(def- cargo-progress
  (peg/compile ~(* (any ,space)
                   (+ "Compiling" "Checking" "Downloaded" "Downloading" "Fresh" "Blocking" "Updating" "Locking"
                      "Adding" "Documenting" "Running" "Building" "Packaging" "Unpacking")
                   ,boundary)))

(def- diagnostic (peg/compile ~(* (<- (+ "error" "warning")) (? (* "[" (some ,word-char) "]")) ":")))

(defn- cargo-build [lines]
  (def kept @[])
  (var progress 0)
  (var warnings 0)
  (var at 0)
  (while (< at (length lines))
    (def line (lines at))
    (def diag (peg/match diagnostic line))
    (cond
      (matches? cargo-progress line) (do (++ progress) (++ at))
      (nil? diag) (do (unless (blank? line) (array/push kept line)) (++ at))
      # A diagnostic runs to the blank line after it; a one-line warning is a summary.
      (let [end (+ at (or (find-index blank? (slice lines at)) (- (length lines) at)))
            block (slice lines at end)]
        (if (and (= (first diag) "warning") (> (length block) 1))
          (do (++ warnings) (when (<= warnings shown-warnings) (array/concat kept block)))
          (array/concat kept block))
        (set at (inc end)))))
  (unless (and (zero? progress) (<= warnings shown-warnings))
    (string/join [(string "[" progress " progress lines]")
                  ;(if (> warnings shown-warnings)
                     [(string "[" (- warnings shown-warnings) " more warnings in the whole output]")]
                     [])
                  ;kept]
                 "\n")))

# ------------------------------------------------------------------
# Choosing a condenser

(defn- git [words]
  (var at 0)
  (while (and (< at (length words)) (string/has-prefix? "-" (words at)))
    (+= at (if (index-of (words at) ["-C" "-c"]) 2 1)))
  (when (< at (length words))
    (def sub (words at))
    (def args (slice words (inc at)))
    (defn has [prefixes] (some (fn [a] (some |(string/has-prefix? $ a) prefixes)) args))
    (case sub
      "status" (unless (or (has ["--porcelain" "--short" "-z"])
                           (some |(and (not (string/has-prefix? "--" $)) (string/has-prefix? "-" $) (string/find "s" $)) args))
                 ["git status" git-status])
      "log" (unless (has ["--format" "--pretty" "--oneline" "-p" "--patch" "--stat" "--name-" "--graph" "-L"])
              ["git log" git-log])
      "diff" (when (and (has ["--stat"]) (not (has ["-p" "--patch"]))) ["git diff --stat" git-diff-stat])
      "push" ["git push" git-transfer]
      "pull" ["git pull" git-transfer]
      nil)))

(defn- condenser
  "The name and condenser `command` takes; nil for another command, a compound script, or a machine-read form."
  [command]
  (def plain (if-let [[at] (peg/match cd-prefix command)] (string/slice command at) command))
  (unless (peg/match ~(* (any (if-not (+ (set "|;<>`\n") "&&" "$(") 1)) (+ (set "|;<>`\n") "&&" "$(")) plain)
    (def words (filter |(not (empty? $)) (peg/match ~(any (+ (some ,space) (<- (some (if-not ,space 1))))) plain)))
    (when-let [program (first words)]
      (def rest (slice words 1))
      (case program
        "git" (git rest)
        "cargo" (when-let [sub (find |(not (string/has-prefix? "+" $)) rest)]
                  (when (index-of sub ["build" "b" "check" "c" "clippy"]) ["cargo build" cargo-build]))
        (when (index-of program ["npm" "pnpm" "yarn"])
          (when (if-let [sub (first rest)] (index-of sub ["install" "i" "ci" "add"]) (= program "yarn"))
            ["install" install]))))))

(defn condense
  ```The condensed form of `command`'s `output` as {:kind :text}, when the
  command is one this module condenses, its output is long enough to be
  worth it, and the condensed text is shorter; else nil.```
  [command output]
  (when-let [[kind f] (condenser command)]
    (def plain (first (peg/match ansi output)))
    (def lines (map |(string/trimr $ "\r") (string/split "\n" plain)))
    (when (= (last lines) "") (array/pop lines))
    (when (>= (length lines) min-lines)
      (when-let [text (f lines)]
        (when (< (length text) (length plain)) {:kind kind :text text})))))
