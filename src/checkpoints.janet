# Workspace checkpoints: a shadow git repository per workspace under
# `<agent dir>/checkpoints/<hash>`, whose work tree is the workspace. The
# user's git configuration is shut out (and the shadow repository's own
# commit identity is its own), so nothing the user configured changes what
# is recorded. Each prompt's turn is recorded before it runs; restoring a
# checkpoint first records the current state, so a restore can be undone.

(use ./dsl)
(import ./types :as types)
(import ./shell :as shell)
(import ./std/sha256 :as sha256)
(import ./std/json :as json)

(defn- dir-hash [s]
  (string/format "%08x" (% (+ (hash s) 4294967296) 4294967296)))

(defn store-dir "Where `cwd`'s shadow repository lives." [agent-dir cwd]
  (string agent-dir "/checkpoints/" (dir-hash cwd)))

(var git-timeout
  "Seconds a checkpoint's git command may take (pa-core's GIT_TIMEOUT): past it the workspace is too large to checkpoint."
  20)

(defn- git [agent-dir scope & args]
  (def gd (store-dir agent-dir (scope :cwd)))
  (def r (shell/run scope (string/join (map shell/sh-quote ["git" "-c" "user.name=prime-agent"
                                                           "-c" "user.email=checkpoints@prime-agent.invalid"
                                                           "-c" "core.autocrlf=false" ;args]) " ")
                    :env {"GIT_DIR" gd "GIT_WORK_TREE" (scope :cwd) "GIT_CONFIG_GLOBAL" "/dev/null"
                          "GIT_CONFIG_NOSYSTEM" "1" "HOME" gd "GIT_TERMINAL_PROMPT" "0"
                          "PATH" (types/scope-getenv scope "PATH" "/usr/local/bin:/usr/bin:/bin")}
                    :timeout git-timeout))
  (when (r :timed-out) (error "workspace is too large to checkpoint"))
  (unless (zero? (r :exit)) (errorf "checkpoint: git %s: %s" (first args) (string/trim (r :stderr))))
  (string/trim (r :stdout)))

(defn- ensure [agent-dir scope]
  # Never one workspace (pa-core CheckpointStore::open): the root, a
  # top-level directory (`/tmp`, `/home`, ...), the temp directory, the home
  # directory or its parent; recording one would copy all of it.
  (def real |(when $ (try (os/realpath $) ([_] nil))))
  (def workspace (or (real (scope :cwd)) (scope :cwd)))
  (def home (real (types/scope-getenv scope "HOME")))
  (when (or (<= (length (filter |(not (empty? $)) (string/split "/" workspace))) 1)
            (= workspace (real (os/getenv "TMPDIR" "/tmp")))
            (and home (or (= workspace home) (= workspace (real (string home "/.."))))))
    (errorf "checkpoint: %s is not a project workspace" workspace))
  (def gd (store-dir agent-dir (scope :cwd)))
  (unless (os/stat (string gd "/HEAD"))
    (os/mkdir (string agent-dir "/checkpoints"))
    (os/mkdir gd)
    (git agent-dir scope "init" "-q")
    # Never record the workspace's own repository or the agent's state.
    (spit (string gd "/info/exclude") ".git\n.prime-agent/\n")))

(defn record
  "Record the workspace now; returns the checkpoint id (a commit)."
  [agent-dir scope label]
  (ensure agent-dir scope)
  (git agent-dir scope "add" "-A")
  (git agent-dir scope "commit" "-q" "--allow-empty" "--no-verify" "-m" label)
  (git agent-dir scope "rev-parse" "HEAD"))

(defn list-checkpoints
  "Recorded checkpoints, newest first: [{:id :label :at} ...]."
  [agent-dir scope]
  (if-not (os/stat (string (store-dir agent-dir (scope :cwd)) "/HEAD"))
    []
    (let [out (try (git agent-dir scope "log" "--format=%H%x09%ct%x09%s") ([_] ""))]
      (tuple/slice
        (seq [line :in (string/split "\n" out) :when (not= line "")]
          (def [id at label] (string/split "\t" line 0 3))
          {:id id :at (scan-number at) :label label})))))

(defn restore
  ```Put the workspace back as checkpoint `id` recorded it: changed files
  restored, files created since removed. Returns {:undo id :restored n
  :removed [...]}, where :undo is the checkpoint of the state it replaced.```
  [agent-dir scope id]
  (def target (git agent-dir scope "rev-parse" "--verify" (string id "^{commit}")))
  (def undo (record agent-dir scope (string "before restoring " (string/slice target 0 12))))
  (def added (filter |(not= $ "")
                     (string/split "\n" (git agent-dir scope "diff" "--name-only" "--diff-filter=A" target undo))))
  (each f added (os/rm (types/scope-path scope f)))
  (def changed (filter |(not= $ "") (string/split "\n" (git agent-dir scope "diff" "--name-only" undo target))))
  (git agent-dir scope "checkout" target "--" ".")
  {:undo undo :restored (length changed) :removed (tuple/slice added)})

# Each transcript's index: lines `<entry id> <commit>`, appended as its turns
# are recorded (a turn's first entry gets the workspace before it, its new
# leaf the workspace it settled to) and as a rewind puts the files back; a
# later line for an entry wins, and the last line is the session's own
# latest state of the workspace.

(defn- index-path [agent-dir scope session-id]
  (string (store-dir agent-dir (scope :cwd)) "/index-" session-id))

(defn note-entry
  "Keep that entry `entry-id` of session `session-id` stands for checkpoint `commit`."
  [agent-dir scope session-id entry-id commit]
  (with [f (file/open (index-path agent-dir scope session-id) :a)]
    (file/write f entry-id " " commit "\n")))

(defn rewind
  ```Put the workspace back as session `session-id` recorded it at the
  newest entry of `path` (entry ids, newest first) that has a checkpoint.
  The state it replaces is recorded first (:undo, which a restore of that
  commit brings back), and paths changed since the session's own last
  record (by anyone but the session) are left alone and named in :kept.
  Returns {:checkpoint :undo :restored n :removed [...] :kept [...]}, or nil
  when no entry of the path was recorded.```
  [agent-dir scope session-id path]
  (def lines (if-let [text (try (slurp (index-path agent-dir scope session-id)) ([_] nil))]
               (filter |(not= $ "") (string/split "\n" text))
               []))
  (def index @{})
  (var latest nil)
  (each line lines
    (def [entry commit] (string/split " " line 0 2))
    (put index entry commit)
    (set latest commit))
  (when-let [target (some index path)]
    (def undo (record agent-dir scope (string "before rewinding to " (string/slice target 0 12))))
    (def outside (tabseq [p :in (string/split "\n" (git agent-dir scope "diff" "--no-renames" "--name-only" latest undo))
                          :when (not= p "")]
                   p true))
    (def restored @[])
    (def removed @[])
    (each line (string/split "\n" (git agent-dir scope "diff" "--no-renames" "--name-status" undo target))
      (def [status file] (string/split "\t" line 0 2))
      (when (and file (not (outside file)))
        (if (= status "D") (array/push removed file) (array/push restored file))))
    (each f removed (os/rm (types/scope-path scope f)))
    (var i 0)
    (while (< i (length restored))
      (git agent-dir scope "checkout" target "--" ;(array/slice restored i (min (length restored) (+ i 100))))
      (+= i 100))
    # The session's files are now the target's: what differs from it next is
    # someone else's change. ("-" is no entry's id.)
    (note-entry agent-dir scope session-id "-" target)
    {:checkpoint target :undo undo :restored (length restored) :removed (tuple/slice removed)
     :kept (tuple/slice (sort (keys outside)))}))

# A Rust build's checkpoints (pa-core `session/checkpoints.rs`) are its own
# shadow store per workspace, checkpoints/<the first 32 hex digits of the
# SHA-256 of the workspace's canonical path>/: a git dir (`git/`) holding
# the recorded trees, unreferenced, and a record log per session
# (`sessions/<id>.jsonl`, `[key, tree]` rows, the newest winning) whose
# keys are `before:<entry>` (the workspace before the turn that entry
# opened) and `at:<entry>` (as the turn settled there). `import-rust`
# carries one session's records over: the Janet shadow repository of the
# workspace reads the Rust git dir's objects as its alternates (the Rust
# store is only read), and each record becomes an index line of its entry,
# ahead of any the Janet session wrote, so a rewind onto a turn the Rust
# build ran puts its files back.

(defn rust-store-dir
  "Where a Rust build keeps the shadow store of workspace `cwd`."
  [agent-dir cwd]
  (string agent-dir "/checkpoints/" (string/slice (sha256/digest (try (os/realpath cwd) ([_] cwd))) 0 32)))

(defn rust-session-file
  "A session's record log in the Rust store `rust-dir`: its id with every character but letters, digits and - as _."
  [rust-dir session-id]
  (string rust-dir "/sessions/" (peg/replace-all '(if-not (+ (range "az" "AZ" "09") "-") 1) "_" session-id) ".jsonl"))

(defn import-rust
  ```Carry the Rust build's checkpoint records of session `session-id`
  (whose working directory is `scope`'s) into its Janet index. Returns how
  many entries were carried, or nil when the Rust store has none for it.```
  [agent-dir scope session-id]
  (def rust (rust-store-dir agent-dir (scope :cwd)))
  (def records (rust-session-file rust session-id))
  (when (and (os/stat (string rust "/git/HEAD")) (os/stat records))
    (ensure agent-dir scope)
    (def alternates (string (store-dir agent-dir (scope :cwd)) "/objects/info/alternates"))
    (def objects (string rust "/git/objects"))
    (def listed (string/split "\n" (or (try (string (slurp alternates)) ([_] nil)) "")))
    (unless (index-of objects listed)
      (with [f (file/open alternates :a)] (file/write f objects "\n")))
    # A torn last line (a crash mid-append) is no record, as Rust reads it.
    (def lines (seq [line :in (string/split "\n" (string (slurp records)))
                     :let [row (try (json/decode line) ([_] nil))]
                     :when (and (indexed? row) (string? (get row 0)) (string? (get row 1)))
                     :let [[key tree] row
                           colon (string/find ":" key)]
                     :when colon]
                 (string (string/slice key (inc colon)) " " tree "\n")))
    (def index (index-path agent-dir scope session-id))
    (def janet-lines (or (try (string (slurp index)) ([_] nil)) ""))
    (spit index (string (string/join lines) janet-lines))
    (length lines)))

(def changes-diff-limit "The most bytes of one file's diff `changes` answers; the rest is cut." (* 512 1024))

(defn changes
  ```What session `session-id` changed in the workspace (pa-tui's session
  changes panel): since its latest turn began (`scope` "turn") or since its
  first recorded state ("session"), up to the workspace as it is now. Returns
  {:scope :files [{:path :added :removed}] :start commit}, :added and
  :removed nil for a binary file; with `path`, that file's :diff too (at
  most `changes-diff-limit` bytes, :truncated when cut). Nothing recorded
  yet: no :start and no files.```
  [agent-dir scope session-id which &opt path]
  (def lines (if-let [text (try (slurp (index-path agent-dir scope session-id)) ([_] nil))]
               (filter |(not= $ "") (string/split "\n" text))
               []))
  (def commits (map |(get (string/split " " $ 0 2) 1) lines))
  (def start (case which
               "session" (first commits)
               "turn" (find |(string/has-prefix? "before: " (git agent-dir scope "log" "-1" "--format=%s" $))
                            (reverse commits))
               (errorf "changes: unknown scope %v" which)))
  (if (nil? start)
    {:scope which :files []}
    (do
      # The index takes the workspace as it is now (a record adds it all
      # anyway); the diff from the start to it is what changed.
      (git agent-dir scope "add" "-A")
      (def files (seq [line :in (string/split "\n" (git agent-dir scope "diff" "--cached" "--no-renames" "--numstat" start))
                       :when (not= line "")
                       :let [[a r f] (string/split "\t" line 0 3)]]
                   {:path f :added (scan-number a) :removed (scan-number r)}))
      (def answer @{:scope which :start start :files (tuple/slice files)})
      (when path
        (def d (git agent-dir scope "diff" "--cached" "--no-renames" start "--" path))
        (put answer :diff (if (> (length d) changes-diff-limit) (string/slice d 0 changes-diff-limit) d))
        (when (> (length d) changes-diff-limit) (put answer :truncated true)))
      (table/to-struct answer))))

(defn handle
  "Serve a kernel host call; :unhandled when it is not a checkpoint call."
  [agent-dir scope op payload]
  (case op
    "checkpoint.list" (list-checkpoints agent-dir scope)
    :unhandled))

(def-tool checkpoint
  ```The workspace checkpoints, newest first (one is recorded as each prompt
  starts). Restoring one is the user's decision: (checkpoint :restore id)
  never restores, it answers with the command the user runs to do it.```
  {:effect :read}
  [&named restore [:maybe :string]]
  (if restore
    (errorf "checkpoint: restoring changes the user's files, so only the user does it; ask them to run /restore %s" restore)
    ((ctx :host-call) "checkpoint.list" {})))
