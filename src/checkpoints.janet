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

(defn handle
  "Serve a kernel host call; :unhandled when it is not a checkpoint call."
  [agent-dir scope op payload]
  (case op
    "checkpoint.list" (list-checkpoints agent-dir scope)
    "checkpoint.restore" (restore agent-dir scope (payload :id))
    :unhandled))

(def-tool checkpoint
  ```The workspace checkpoints (one is recorded as each prompt starts):
  (checkpoint) lists them, newest first; (checkpoint :restore id) puts the
  workspace back as it was then (ask the user first) and returns the id that
  undoes it.```
  {:effect :write}
  [&named restore [:maybe :string]]
  (if restore
    ((ctx :host-call) "checkpoint.restore" {:id restore})
    ((ctx :host-call) "checkpoint.list" {})))
