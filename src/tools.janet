# The kernel's built-in tools: shell, files, turn control and session info.
# Each is a `def-tool`: its contract, docs and JSON Schema come from the one
# declaration, and every call asks the session's call policy first.

(use ./dsl)
(import ./types :as types)
(import ./shell :as shell)
(import ./edit :as edit)

(def max-read-lines "Lines fs-read returns by default." 2000)
(def max-walk "Files fs-find and fs-grep visit at most." 20000)

(defn- resolve [ctx path] (types/scope-path (ctx :scope) path))

(defn- ensure-parent [path]
  (def parts (string/split "/" path))
  (var dir "")
  (each p (slice parts 1 -2)
    (set dir (string dir "/" p))
    (unless (os/stat dir) (os/mkdir dir))))

# ------------------------------------------------------------------
# Shell

(def-tool bash
  "Run a shell command in the session's directory; returns {:exit :stdout :stderr :timed-out}."
  {:effect :exec}
  [command :string &named timeout [:maybe :number] stdin [:maybe :string]]
  (shell/run (ctx :scope) command :timeout timeout :stdin stdin))

# ------------------------------------------------------------------
# Files

(def-tool fs-read
  "Read a text file's lines from :start (1-based), at most :limit of them."
  {:effect :read}
  [path :string &named start [:integer 1] limit [:integer 2000]]
  (def full (resolve ctx path))
  (def text (or (try (slurp full) ([_] nil)) (errorf "fs-read: cannot read %s" path)))
  (def lines (string/split "\n" text))
  (def from (max 0 (dec start)))
  (string/join (slice lines (min from (length lines)) (min (length lines) (+ from limit))) "\n"))

(def-tool fs-write
  "Write `content` to a file (creating directories); returns the bytes written."
  {:effect :write}
  [path :string content :string]
  (def full (resolve ctx path))
  (ensure-parent full)
  (spit full content)
  (length content))

(defn- write-atomically
  "Replace a file whole: a reader, or a daemon that dies mid-write, sees the old text or the new."
  [full content]
  (def tmp (string full ".pa-tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
  (spit tmp content)
  (os/rename tmp full))

(def-tool fs-edit
  ```Replace the one place `old` means in a file with `new`. `old` is found
  exactly, else with line endings, trailing whitespace, indentation, curly
  punctuation or literal escapes read alike (the reply says how; check the
  result then). More than one match is refused, naming the lines. :all true
  replaces every exact occurrence instead and returns the count.```
  {:effect :write}
  [path :string old :string new :string &named all [:boolean false]]
  (when (= old "") (error "fs-edit: old text is empty"))
  (def full (resolve ctx path))
  (unless (os/stat full) (errorf "fs-edit: %s not found" path))
  (def text (string (or (try (slurp full) ([_] nil)) (errorf "fs-edit: cannot read %s" path))))
  (if all
    (let [n (length (string/find-all old text))]
      (when (zero? n) (errorf "fs-edit: old text not found in %s" path))
      (write-atomically full (string/replace-all old new text))
      n)
    (let [r (try (edit/replace-once path text old new) ([err] (error (string "fs-edit: " err))))]
      (write-atomically full (r :content))
      {:path full :start-line (r :start-line) :matched-by (r :matched-by)
       :text (if (= (r :matched-by) "exact")
               (string "Edited " full)
               (string "Edited " full " (old-str matched " (r :how) " at line " (r :start-line) "; check the result)"))})))

(defn- walk [root visit]
  (def stack @[root])
  (var seen 0)
  (while (and (not (empty? stack)) (< seen max-walk))
    (def dir (array/pop stack))
    (each name (sort (or (try (os/dir dir) ([_] nil)) []))
      (unless (index-of name [".git" "node_modules" "target"])
        (def path (string dir "/" name))
        (def st (os/lstat path))
        (when st
          (++ seen)
          (case (st :mode)
            :directory (array/push stack path)
            :file (visit path)
            nil))))))

(defn- glob-match? [glob rel]
  # Backtracking glob match without a PEG for `**`: segment-wise recursion.
  (defn m [g gi s si]
    (cond
      (= gi (length g)) (= si (length s))
      (and (= (g gi) 42) (= (get g (inc gi)) 42))
      (let [gi2 (+ gi 2 (if (= (get g (+ gi 2)) 47) 1 0))]
        (var ok false)
        (var k si)
        (while (and (not ok) (<= k (length s)))
          (when (m g gi2 s k) (set ok true))
          (++ k))
        ok)
      (= (g gi) 42)
      (do
        (var ok false)
        (var k si)
        (while (and (not ok) (<= k (length s)))
          (when (m g (inc gi) s k) (set ok true))
          (if (and (< k (length s)) (= (s k) 47)) (set k (inc (length s))) (++ k)))
        ok)
      (= si (length s)) false
      (= (g gi) 63) (and (not= (s si) 47) (m g (inc gi) s (inc si)))
      (and (= (g gi) (s si)) (m g (inc gi) s (inc si)))))
  (m glob 0 rel 0))

(def-tool fs-find
  "Paths under :dir (default the session's directory) matching a glob like \"src/**/*.janet\"."
  {:effect :read}
  [glob :string &named dir [:string "."] limit [:integer 1000]]
  (def root (resolve ctx dir))
  (def out @[])
  (walk root (fn [path]
               (def rel (string/slice path (inc (length root))))
               (when (and (< (length out) limit) (glob-match? glob rel))
                 (array/push out rel))))
  out)

(def-tool fs-grep
  ```Lines containing `text` (or matching the PEG source given as :peg) in files
  under :dir whose path matches :glob. Returns [{:path :line :text} ...].```
  {:effect :read}
  [text [:maybe :string] &named peg [:maybe :string] dir [:string "."] glob [:string "**"]
   limit [:integer 500]]
  (unless (or text peg) (error "fs-grep: give text or :peg"))
  (def matcher
    (if peg
      (let [p (peg/compile (parse peg))] (fn [line] (peg/find p line)))
      (fn [line] (string/find text line))))
  (def root (resolve ctx dir))
  (def out @[])
  (walk root
        (fn [path]
          (def rel (string/slice path (inc (length root))))
          (when (and (< (length out) limit) (glob-match? glob rel))
            (def content (try (slurp path) ([_] nil)))
            (when (and content (not (string/find "\0" content)))
              (eachp [i line] (string/split "\n" content)
                (when (and (< (length out) limit) (matcher line))
                  (array/push out {:path rel :line (inc i) :text line})))))))
  out)

# ------------------------------------------------------------------
# Turn control and session state

(def-tool end-turn
  "End the turn now, with an optional final message to the user."
  [&named message [:maybe :string]]
  (put (ctx :kernel) :end-turn (or message ""))
  :turn-ended)

(def-tool compact
  ```Summarize the older part of the conversation once this cell ends, keeping
  the recent part. :focus says what the summary should keep.```
  [&named focus [:maybe :string]]
  (put (ctx :kernel) :compact (or focus true))
  :compaction-requested)

(def-tool todo
  "Read the todo list, or replace it with :set [\"item\" ...]."
  {:effect :state}
  [&named set [:maybe [:array :string]]]
  (when set (put (ctx :kernel) :todo (tuple/slice set)))
  (get (ctx :kernel) :todo []))

(def-tool session-info
  "This session's id, directory, trust and kernel depth."
  {:effect :read}
  []
  {:session-id ((ctx :scope) :session-id) :cwd ((ctx :scope) :cwd)
   :trust ((ctx :scope) :trust) :depth (get ctx :depth 0)})
