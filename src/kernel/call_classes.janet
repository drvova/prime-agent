# What each kernel function reaches, for the trust gate (pa-runtime's
# `trust/classes.rs`): every kernel function a session binds, with exactly
# one class. A function the table does not list (an MCP server's, or one a
# module gained since) is :privileged unless it declares itself :pure, which
# reaches nothing outside its cell. `test/test-trust.janet` fails while a
# default tool module binds a function this table does not list, or the
# table lists one no module binds.
#
#   :workspace-read   reads files: admitted for an untrusted turn and a local
#                     or worktree worker when every path it names resolves
#                     under the session's directory
#   :workspace-write  writes files: admitted only for a worktree worker,
#                     under its worktree
#   :own-session      the session's own paged-out output, todo list, turn
#                     end and identity: admitted for an untrusted turn and a
#                     local or worktree worker
#   :web              reads the web: admitted only for a web worker, on its
#                     domains (a URL could carry out what an untrusted turn
#                     or a local worker read)
#   :kernel           the cell's own computation and background jobs, which
#                     reach only through the functions above: admitted
#   :privileged       acts for the user or reaches past the session: runs
#                     commands, spawns or messages agents, schedules, edits
#                     the harness, observes other sessions, attaches files
#                     to a model request; refused for every limited gate

(def classes
  "Kernel function name -> class."
  {"fs-read" :workspace-read "fs-find" :workspace-read "fs-grep" :workspace-read "fs-symbol" :workspace-read
   "fs-write" :workspace-write "fs-edit" :workspace-write
   "output-read" :own-session "todo" :own-session "end-turn" :own-session "session-info" :own-session
   "web-search" :web "web-read" :web "web-crawl" :web
   # A capture writes a file, and an automation spends the user's model tokens.
   "web-read save" :privileged "web-automate" :privileged
   "par" :kernel "par-map" :kernel "job-spawn" :kernel "job-status" :kernel "job-wait" :kernel
   "job-cancel" :kernel "job-list" :kernel
   # Raising or removing the cells' step budget (session-info's "step-budget" section).
   "session-info step-budget" :privileged
   # Reading the session's spend and the plan quota cards (`usage.session`,
   # `usage.quotas`), which fetch with the user's sign-ins.
   "session-info usage" :privileged
   # Re-reading the skills runs their Janet source in the kernel.
   "session-info reload" :privileged
   # An untrusted turn reads its own context but never changes what an
   # owner's later turns re-read.
   "context-edit" :privileged "compact" :privileged "goal" :privileged "refine" :privileged
   # `better` makes model requests and arms checks that run commands.
   "better" :privileged
   "bash" :privileged "shell-list" :privileged "shell-tail" :privileged "shell-kill" :privileged
   "agent-list" :privileged "agent-wait" :privileged "agent-cancel" :privileged "agent-send" :privileged
   "agent-receive" :privileged "rlm-spawn" :privileged
   "harness-put" :privileged "harness-get" :privileged "harness-delete" :privileged "harness-query" :privileged
   "history-read" :privileged "checkpoint" :privileged "attach-image" :privileged
   "event-define" :privileged "event-list" :privileged "event-publish" :privileged
   "mcp-list" :privileged "mcp-call" :privileged "mcp-reload" :privileged
   "rz-open" :privileged "rz-cmd" :privileged "rz-list" :privileged "rz-close" :privileged
   "worktree-create" :privileged "worktree-diff" :privileged "worktree-merge" :privileged
   "worktree-remove" :privileged "ask" :privileged
   # A form's parts: plain data for `ask`.
   "question" :kernel "choice" :kernel})

(defn class-of
  "The class of a call to kernel function `tool` declaring `effect`."
  [tool effect]
  (or (classes tool) (if (= effect :pure) :kernel :privileged)))

(defn- named [args k dflt]
  (var v dflt)
  (var i 0)
  (while (< i (length args))
    (if (= (args i) k) (do (set v (get args (inc i))) (+= i 2)) (++ i)))
  v)

(defn paths
  ```The paths a call of a :workspace-read or :workspace-write function
  names, each resolved against the session's directory by the gate; nil
  when it names one that is not a string (refused).```
  [tool args]
  (def ps (case tool
            "fs-read" [(first args)]
            "fs-write" [(first args)]
            "fs-edit" [(first args)]
            "fs-find" [(named args :dir ".")]
            "fs-grep" [(named args :dir ".")]
            # fs-symbol indexes the session's directory itself.
            "fs-symbol" ["."]
            [nil]))
  (when (all string? ps) ps))

(defn pattern-stays?
  "Whether a call's glob pattern stays under its root: relative, never climbing with \"..\"."
  [tool args]
  (or (not= tool "fs-find")
      (let [g (first args)]
        (and (string? g) (not (string/has-prefix? "/" g)) (not (string/find ".." g))))))
