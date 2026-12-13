# The kernel's built-in tools: shell, files, turn control and session info.
# Each is a `def-tool`: its contract, docs and JSON Schema come from the one
# declaration, and every call asks the session's call policy first.

(use ./dsl)
(import ./types :as types)
(import ./kernel/commands :as commands)
(import ./kernel/command_cache :as command-cache)
(import ./edit :as edit)
(import ./seen :as seen)
(import ./kernel/scheduler :as scheduler)
(import ./symbol_index :as symbols)
(import ./kernel/edit_checks :as edit-checks)

(def max-read-lines "Lines fs-read returns by default." 2000)
(def max-walk "Files fs-find and fs-grep visit at most." 20000)

(defn- resolve [ctx path] (types/scope-path (ctx :scope) path))

(defn- notify
  "Tell the session's host what a file tool did (worker's :notice), when it listens."
  [ctx name path]
  (when-let [n (ctx :notice)] (n name {:path path})))

(defn- ensure-parent [path]
  (def parts (string/split "/" path))
  (var dir "")
  (each p (slice parts 1 -2)
    (set dir (string dir "/" p))
    (unless (os/stat dir) (os/mkdir dir))))

# ------------------------------------------------------------------
# Shell

(def-tool bash
  ```Run a shell command in the session's directory; returns {:exit :stdout
  :stderr :timed-out :truncated :cached}. A read-only command (git
  status/log/diff, ls, cat, rg, grep) whose inputs are unchanged answers from
  its last result (:cached true). A test run (cargo test, pytest, unittest,
  go test, jest, vitest) adds :tests, its counts and failures, also printed.
  The long output of git status/log/diff --stat/push/pull, an install or a
  cargo build comes back condensed, :condensed naming the command and :handle
  the whole output for output-read. :persistent true starts a shell that
  outlives the kernel and returns {:id :pid}: read it with shell-list and
  shell-tail, end it with shell-kill.```
  {:effect :exec}
  [command :string &named timeout [:maybe :number] stdin [:maybe :string] persistent [:boolean false]]
  (scheduler/record-bash command)
  (commands/run ctx command :timeout timeout :stdin stdin :persistent persistent))

# ------------------------------------------------------------------
# Files

(defn- seen-of [ctx]
  (def K (ctx :kernel))
  (or (K :seen) (put K :seen @{}))
  (K :seen))

(def-tool fs-read
  ```Read a text file's lines from :start (1-based, default 1), at most :limit
  of them (default 2000). With :outline true it returns the file's
  structure instead: {:path :total-lines :outline :text}, each definition
  {:name :kind :start :end} with the lines it spans, read by fs-symbol's
  patterns; then read one definition by its lines.```
  {:effect :read}
  [path :string &named start [:maybe :integer] limit [:maybe :integer] outline [:boolean false]]
  (def full (resolve ctx path))
  (when (and outline (not (symbols/language-of full)))
    (errorf "fs-read: no outline for %s (outlines read Rust, Python, JavaScript/TypeScript, Go, C/C++ and Janet)" path))
  (when (and outline (or start limit)) (error "fs-read: :outline takes no :start or :limit"))
  (def text (or (try (slurp full) ([_] nil)) (errorf "fs-read: cannot read %s" path)))
  (notify ctx "fs.read" full)
  (when outline
    (def defs (symbols/outline full text))
    (break {:path path :total-lines (length (string/split "\n" (string/trimr text "\n")))
            :outline defs
            :text (string/join (map |(string ($ :start) "-" ($ :end) " " ($ :kind) " " ($ :name)) defs) "\n")}))
  (def lines (string/split "\n" text))
  (def from (max 0 (dec (or start 1))))
  (def to (min (length lines) (+ from (or limit max-read-lines))))
  (seen/read (seen-of ctx) full (inc from) to)
  (string/join (slice lines (min from (length lines)) to) "\n"))

(def- lockfiles ["Cargo.lock" "package-lock.json" "yarn.lock" "pnpm-lock.yaml" "poetry.lock" "uv.lock" "go.sum"])
(def- generated-markers ["@generated" "DO NOT EDIT"])

(defn- generated-refusal
  ```The refusal for writing a generated file by hand (a lockfile, or a header
  marker in its first 5 lines), or nil when the file is not generated.```
  [tool full shown]
  (def name (last (string/split "/" full)))
  (def header (when (os/stat full)
                (with [f (file/open full :rb)] (string (or (file/read f 4096) "")))))
  (def marker (when header (some (fn [line] (find |(string/find $ line) generated-markers))
                                 (take 5 (string/split "\n" header)))))
  (def [what how]
    (cond
      (index-of name lockfiles) [(string "is a lockfile (" name ")")
                                 "change its manifest and let the package manager regenerate it"]
      marker [(string/format "is a generated file (its header says %j)" marker)
              "change what it is generated from and run its generator"]
      [nil nil]))
  (when what
    (string shown " " what ", so a hand edit is lost the next time it is generated: " how
            ", or pass :force true to " tool " to change it anyway; nothing was written")))

(defn- write-atomically
  "Replace a file whole: a reader, or a daemon that dies mid-write, sees the old text or the new."
  [full content]
  (def tmp (string full ".pa-tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
  (spit tmp content)
  (os/rename tmp full))

(def-tool fs-write
  ```Write `content` to a file (creating directories), replacing it whole;
  returns the bytes written. A generated file (a lockfile, or one whose
  header says it is generated) is refused unless :force true. A Python,
  Rust, TypeScript or Go file under the session's directory is checked
  after the write (ruff or py_compile, cargo check, tsc, go vet: the
  cheapest that applies), and what the check says is printed.```
  {:effect :write}
  [path :string content :string &named force [:boolean false]]
  (def full (resolve ctx path))
  (unless force (when-let [why (generated-refusal "fs-write" full path)] (error why)))
  (ensure-parent full)
  (command-cache/invalidate (commands/command-cache ctx))
  (def before (or (try (slurp full) ([_] nil)) ""))
  (write-atomically full content)
  (scheduler/record-diff full (string before) content 1)
  (seen/written (seen-of ctx) full (length (string/split "\n" content)))
  (notify ctx "fs.write" full)
  (when-let [check (edit-checks/after-edit ctx full)] (print check))
  (length content))

(def-tool fs-edit
  ```Replace the one place `old` means in a file with `new`. `old` is found
  exactly, else with line endings, trailing whitespace, indentation, curly
  punctuation or literal escapes read alike (the reply says how; check the
  result then). More than one match is refused, naming the lines. :all true
  replaces every exact occurrence instead and returns the count. The file
  is then checked as fs-write's is: the check's line ends the reply's
  :text and is its :check (printed after an :all edit).```
  {:effect :write}
  [path :string old :string new :string &named all [:boolean false] force [:boolean false]]
  (when (= old "") (error "fs-edit: old text is empty"))
  (def full (resolve ctx path))
  (unless (os/stat full) (errorf "fs-edit: %s not found" path))
  (unless force (when-let [why (generated-refusal "fs-edit" full path)] (error why)))
  (def text (string (or (try (slurp full) ([_] nil)) (errorf "fs-edit: cannot read %s" path))))
  (command-cache/invalidate (commands/command-cache ctx))
  (if all
    (let [n (length (string/find-all old text))]
      (when (zero? n) (errorf "fs-edit: old text not found in %s" path))
      (def after (string/replace-all old new text))
      (write-atomically full after)
      (scheduler/record-diff full text after 1)
      (when-let [check (edit-checks/after-edit ctx full)] (print check))
      n)
    (let [r (try (edit/replace-once path text old new) ([err] (error (string "fs-edit: " err))))
          before (seen/stamp full)]
      (write-atomically full (r :content))
      (scheduler/record-diff full text (string (r :content)) 1)
      (def nlines |(length (string/split "\n" $)))
      (def first-line (r :start-line))
      (def added (nlines (r :new)))
      (def unread (seen/edited (seen-of ctx) full before first-line (nlines (r :old)) added))
      (def text (if (= (r :matched-by) "exact")
                  (string "Edited " full)
                  (string "Edited " full " (old-str matched " (r :how) " at line " first-line "; check the result)")))
      (def text (if unread
                  (string text "\n" (seen/note unread path first-line (+ first-line (max 0 (dec added)))))
                  text))
      (def check (edit-checks/after-edit ctx full))
      {:path full :start-line first-line :matched-by (r :matched-by) :check check
       :text (if check (string text "\n" check) text)})))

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

(def-tool output-read
  ```Read a cell output that was too long for the conversation, by the
  handle its preview shows ("out:..."): lines from :start (default 1, at most
  :limit, default 200), or with :grep the lines containing the text.```
  {:effect :read}
  [handle :string &named start [:maybe :integer] limit [:maybe :integer] grep [:maybe :string]]
  ((ctx :host-call) "output.read" {:handle handle :start start :limit limit :grep grep}))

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

(def-tool session-info
  ```This session's id, directory, trust and kernel depth. A section by name
  reads one view: "step-budget" is {:limit :used}, the steps (loop
  iterations and function calls) one cell may take (:none for no limit) and
  those the running cell took; `(session-info "step-budget" n)` sets it for
  the running cell and this session's later cells (0 for none). Raising or
  removing it is refused in a turn the user did not start. "usage" is
  {:session :quotas}: this session's tokens and cost in USD so far (its
  sub-agents' spend under :subagents, both in :totalCost), and the
  quota windows of each signed-in subscription provider (cards cached for a
  few minutes; `(session-info "usage" true)` reads them again). Check it
  before expensive work and back off before a quota runs out. Neither holds
  a credential. "reload" re-reads the skills, prompt templates and AGENTS.md
  files as the user's /reload does and returns what changed
  {:skills-added :skills-removed :skills :prompt-templates :context-files
  :system-prompt-changed :diagnostics}; the Janet source of new or changed
  skills loads when this cell ends (callable from the next cell), and the
  system prompt's skill list follows from the next model call.```
  {:effect :read}
  [& args]
  (def [section value] args)
  (when (> (length args) 2) (error "session-info: expected at most a section and a value"))
  (when (and (not (index-of section ["step-budget" "usage"])) (> (length args) 1))
    (error "session-info: only the step-budget and usage sections take a value"))
  (case section
    nil {:session-id ((ctx :scope) :session-id) :cwd ((ctx :scope) :cwd)
         :trust ((ctx :scope) :trust) :depth (get ctx :depth 0)}
    "step-budget"
    (scheduler/step-budget (ctx :kernel) value
                           |((ctx :policy) {:tool "session-info step-budget" :effect :state :args args
                                            :call (string/format "(session-info \"step-budget\" %q)" value)}))
    "usage"
    (do
      (unless (index-of value [nil true false])
        (error "session-info: the usage section's value is true (read the quota cards again) or false"))
      (def verdict ((ctx :policy) {:tool "session-info usage" :effect :read :args args
                                   :call (string/format "(session-info \"usage\"%s)" (if (nil? value) "" (string " " value)))}))
      (unless (= verdict true) (error verdict))
      {:session ((ctx :host-call) "usage.session" {})
       :quotas ((ctx :host-call) "usage.quotas" {:refresh (= value true)})})
    "reload"
    (do
      (def verdict ((ctx :policy) {:tool "session-info reload" :effect :state :args args
                                   :call "(session-info \"reload\")"}))
      (unless (= verdict true) (error verdict))
      ((ctx :host-call) "session.reload" {}))
    (errorf "session-info: unknown section %j (sections: step-budget, usage, reload)" section)))
