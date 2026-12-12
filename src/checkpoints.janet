# Workspace checkpoints: a shadow git repository per workspace under
# `<agent dir>/checkpoints/<hash>`, whose work tree is the workspace. The
# user's git configuration is shut out (and the shadow repository's own
# commit identity is its own), so nothing the user configured changes what
# is recorded. Each prompt's turn is recorded before it runs; restoring a
# checkpoint first records the current state, so a restore can be undone.

(use ./dsl)
(import ./types :as types)
(import ./shell :as shell)

(defn- dir-hash [s]
  (string/format "%08x" (% (+ (hash s) 4294967296) 4294967296)))

(defn store-dir "Where `cwd`'s shadow repository lives." [agent-dir cwd]
  (string agent-dir "/checkpoints/" (dir-hash cwd)))

(defn- git [agent-dir scope & args]
  (def gd (store-dir agent-dir (scope :cwd)))
  (def r (shell/run scope (string/join (map shell/sh-quote ["git" "-c" "user.name=prime-agent"
                                                           "-c" "user.email=checkpoints@prime-agent.invalid"
                                                           "-c" "core.autocrlf=false" ;args]) " ")
                    :env {"GIT_DIR" gd "GIT_WORK_TREE" (scope :cwd) "GIT_CONFIG_GLOBAL" "/dev/null"
                          "GIT_CONFIG_NOSYSTEM" "1" "HOME" gd "GIT_TERMINAL_PROMPT" "0"
                          "PATH" (types/scope-getenv scope "PATH" "/usr/local/bin:/usr/bin:/bin")}
                    :timeout 120))
  (unless (zero? (r :exit)) (errorf "checkpoint: git %s: %s" (first args) (string/trim (r :stderr))))
  (string/trim (r :stdout)))

(defn- ensure [agent-dir scope]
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
