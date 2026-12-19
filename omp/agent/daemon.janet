# The daemon: keeps named agents (their context and their eval session) alive between
# prompts and serves turns to clients over a Unix socket that only the user can reach.
# Turns of different sessions run concurrently (model streams, cells and their native work
# all wait on the event loop); one session's turns and close take turns. Each model delta
# is written to the client as it arrives. A connection keeps being read while its requests
# run, so a client can answer questions and cancel. Protocol, one JSON object per line:
#   -> {"type":"prompt","session":s,"text":t,"cwd":dir,"provider":p,"model":m,
#       "access":"read|write|shell"?,"web":bool?,"restore-checkpoints":bool?,"untrusted":source?,
#       "steps":n?,"context-budget":tokens?}
#      "untrusted" names the outside source of the text (e.g. a relayed webhook): the turn runs
#      untrusted (agent/assembly.janet; Rust's trust gate). A client can only lower trust.
#      cwd, provider, model, access, web and restore-checkpoints apply when the prompt
#      creates the session; steps and context-budget apply to this turn (else 24 / 100000).
#      "thinking" (a level), "pin-model" (true: an explicit model wins over the one a reopened
#      OMP session recorded) also apply on creation; "interactive": true asks commands for
#      pickers instead of text lists. A text naming a registered command (/help, /model, ...;
#      the one registry: the core cell below and the cells' commands) runs it instead of a
#      model turn: its report is text, then <- {"type":"command","name":s,"actions":[...]}
#      when it asks the client for something.
#      Every prompt ends with <- {"type":"state",...} (session-state) before its "done".
#   <- {"type":"text","delta":s} {"type":"thinking","delta":s} {"type":"tool","name":s}
#      {"type":"tool-result","name":s,"text":s,"error":bool}
#      {"type":"question","id":q,"kind":"confirm"|"ask","text":s,"choices":[s]?,
#       "items":[{"key"?,"text","kind":"text"|"single"|"multi"|"yes_no"|"deck","choices"?:
#       [{"value","label"?,"description"?}],"cards"?,"default"?}]?,"context":s?}
#      (an ask: its questions; text and choices repeat the first one's)
#      {"type":"question-closed","id":q,"status":"answered"|"timed_out"|"no_user"|"cancelled"}
#      {"type":"done","status":s,"usage":{...},"error":s?}
#   -> {"type":"answer","id":q,"answer":s}  (on the prompt's connection; null declines an ask)
#      an ask's answer is the first question's value(s) (a string or a list), "more" the
#      others' in order and "notes" [{"item","choice","note"}]; checked against the question
#      (agent/question.janet), a reply that does not fit it is refused and the question
#      stays open
#                                   <- {"type":"answered","id":q} | {"type":"answer-refused",...}
#   -> {"type":"cancel","session":s} <- {"type":"cancel","session":s,"cancelled":bool}
#   -> {"type":"history","session":s} <- {"type":"history","session":s,"total":n,
#      "entries":[{"kind":"user"|"text"|"tool","text":s,"name":s?,"error":bool?}]}: a bounded,
#      sanitized summary of that session's transcript (open, or its OMP session file)
#   -> {"type":"sessions"}          <- {"type":"sessions","sessions":[{name,cwd,model}]}
#   -> {"type":"commands","session":s?,"cwd":dir?} <- {"type":"commands","commands":[{name,aliases,
#      args,description}],"inputs":[{name,description,kind}]}: the command registry and the
#      file commands, templates and skills a client completes
#   -> {"type":"state","session":s} <- {"type":"state",...}: the open session's state
#   -> {"type":"close","session":s} <- {"type":"closed"}
# Session names, access and the working directory are validated here; the eval
# session's reach is enforced natively as everywhere else.
#
# Questions: in `serve` the native side yields a cell's question to host Janet instead of
# asking a terminal (store.odin questions_to_host). It is sent only to the connection
# whose prompt is running, under an unguessable id, and only an answer from that
# connection settles it; a confirmation is approved only by "yes", decided natively.
# Unanswered within the question timeout it settles as timed_out (a confirmation
# declines); a closed connection gives no_user and a cancel cancelled. Each session's
# turn asks its own client; a cancel reaches only the named session's turn (its eval
# sessions, subagents included, and its model streams; agent/assembly.janet).

(def- session-name-peg '(* (some (+ (range "az" "09") "-")) -1))

# A projection of turn events onto protocol messages (shared with the line client).
(defn event-message [event]
  (case (event :type)
    :text {:type "text" :delta (event :delta)}
    :thinking (when (event :delta) {:type "thinking" :delta (event :delta)})
    :tool-call (when (event :name) {:type "tool" :name (event :name)})
    :tool-result {:type "tool-result" :name (event :name) :error (truthy? (get-in event [:result :error]))
                  :text (text-of (get-in event [:result :content]))}
    nil))

(defn- session-name [request]
  (def name (request :session))
  (assert (and (string? name) (peg/match session-name-peg name)) "session names use lowercase letters, digits and dashes")
  name)

# One client connection: write sends a message to it; questions are the ids it may answer.
(defn daemon-connection [write]
  @{:write write :questions @{} :open true})

(defn- send [conn message]
  (when (conn :open)
    (try ((conn :write) message) ([_] (put conn :open false)))))

(defn- one-at-a-time [daemon name f]
  (unless (get-in daemon [:turns name]) (put (daemon :turns) name (ev/chan 1)))
  (def turn (get-in daemon [:turns name]))
  (ev/give turn true)
  (defer (ev/take turn) (f)))

# A cell chooses its question's timeout, but never below min-question-timeout (or the
# daemon's own question timeout, when that is shorter), and one turn asks at most
# max-turn-questions: a cell cannot flood its client with questions.
(def min-question-timeout 5)
(def max-turn-questions 32)

# Asks the human at conn (the connection of the turn that asked) and waits. For :confirm
# (a native confirmation) text is the summary and the result the answer text the native
# side decides on (only "yes" approves); for :ask text is the cell's question as
# agent/question.janet normalized it and the result a settlement {status, answer?, more?,
# notes?}, which is checked again against the question the cell asked (question-settle).
# asker is the turn's state: :answers is its open question.
(defn- ask-client [daemon asker conn kind text]
  (def q (when (= kind :ask) text))
  (def outcome
    (cond
      (>= (or (asker :asked) 0) max-turn-questions) [:refused "too many questions this turn"]
      (not (conn :open)) [:no-user]
      (let [id (string "q" (string/join (map |(string/format "%02x" $) (os/cryptorand 12))))
            answers (ev/chan 4)
            limit (daemon :question-timeout)
            wait (min limit (max (min min-question-timeout limit) (or (and q (q :timeout)) math/inf)))]
        (put asker :asked (+ 1 (or (asker :asked) 0)))
        (put (conn :questions) id {:answers answers :kind kind :question text})
        (put asker :answers answers)
        (send conn (if q
                     (let [items (q :items) first-item (first items)]
                       {:type "question" :id id :kind "ask" :text (first-item :text)
                        :choices (when (one? (length items)) (when-let [cs (first-item :choices)] (map |($ :value) cs)))
                        :items items :context (q :context)})
                     {:type "question" :id id :kind "confirm" :text text}))
        (def got (try (ev/with-deadline wait (ev/take answers)) ([_] [:timed-out])))
        (put (conn :questions) id nil)
        (put asker :answers nil)
        (send conn {:type "question-closed" :id id
                    :status (case (got 0) :answer "answered" :timed-out "timed_out" :no-user "no_user" "cancelled")})
        got)))
  (def [how answer] outcome)
  (if (= kind :confirm)
    (case how :answer answer :timed-out "timed_out" :no-user "no_user" "cancelled")
    (case how
      :refused {:status "refused" :error answer}
      :answer (if (nil? (answer :answer)) {:status "declined"} (merge {:status "answered"} answer))
      {:status (case how :timed-out "timed_out" :no-user "no_user" "cancelled")})))

# A client's answer to an open question: for a confirmation a string (or null), for an
# ask {answer, more?, notes?} checked against the question (question-check-reply), so an
# answer that does not fit is refused and the question stays open. null declines.
(defn- answer-fits [open request]
  (def answer (request :answer))
  (cond
    (= :confirm (open :kind)) (if (or (nil? answer) (string? answer)) nil "an answer is a string")
    (nil? answer) nil
    (question-check-reply (open :question) request)))

(def- model-name-peg (peg/compile ~(* (<- (to "/")) "/" (<- (some 1)))))

# The session's own settings (agent/contracts.janet settings-section).
(def- session-settings
  (settings-section :session "edit"
    [["edit.mode" :string nil "The edit tool's input: replace (default) or hashline"]]))

# Session settings overrides ({"a.b" value}) as the nested settings they stand for.
(defn- settings-tree [overrides]
  (def tree @{})
  (eachp [key value] (or overrides {})
    (def parts (string/split "." key))
    (var at tree)
    (each p (slice parts 0 -2)
      (unless (table? (at p)) (put at p @{}))
      (set at (at p)))
    (put at (last parts) value))
  tree)

# The OMP session of dirs' working directory whose id is exactly name (a daemon session
# named otherwise is new), or nil.
(defn- exact-session-file [dirs name]
  (get (find |(= name ($ :id)) (omp-list-sessions dirs)) :path))

# The session's agent, opened on first use. An OMP session reopened continues with the
# model and thinking level its branch recorded (unless the request pins them, as an explicit
# --model does); /model and /effort choices of this daemon session win over both.
(defn- agent-for [daemon request]
  (def name (session-name request))
  (or (get-in daemon [:agents name])
      (let [access (keyword (or (request :access) "shell"))
            cwd (request :cwd)
            config (daemon :config)
            registry (config :registry)
            # The running turn's question hook (set per turn: the asking connection).
            asker @{}]
        (assert (index-of access [:none :read :write :shell]) "access must be none, read, write or shell")
        (assert (and (string? cwd) (= :directory (os/stat cwd :mode))) "cwd must be an existing directory")
        (assert (and (string? (request :provider)) (string? (request :model))) "provider and model are required")
        # The session's durable history is its OMP file under the cwd's session directory
        # (agent/omp-session.janet): the one whose id is the name, else a new one; with
        # config :no-session it lives in memory.
        (def dirs (omp-dirs :cwd cwd))
        (def override (get-in daemon [:overrides name] {}))
        # /settings KEY VALUE of this daemon session sit over the files' settings.
        (def settings (omp-settings dirs (settings-tree (override :settings))))
        (def ctx (unless (config :no-session)
                   (open-omp-context (exact-session-file dirs name) :dirs dirs
                                     :model {:provider (request :provider) :model (request :model)})))
        (def pinned (= true (request :pin-model)))
        (def recorded (unless pinned
                        (when-let [m (get-in ctx [:omp :models "default"])] (peg/match model-name-peg m))))
        (def [provider model]
          (cond (override :model) (override :model)
                (and recorded (get-in registry [:providers (keyword (recorded 0))])) [(keyword (recorded 0)) (recorded 1)]
                [(keyword (request :provider)) (request :model)]))
        (def level (cond (override :thinking) (if (= :none (override :thinking)) nil (override :thinking))
                         (and (not pinned) (get-in ctx [:omp :thinking-level])) (keyword (get-in ctx [:omp :thinking-level]))
                         (request :thinking) (keyword (request :thinking))))
        (def info (provider-model registry provider model))
        (def level (if (and level info) (clamp-thinking info level) level))
        (def agent (open-agent (merge config
                                      {:provider provider :model model
                                       :root cwd :access access :web (not= false (request :web))
                                       :reasoning level
                                       :settings settings
                                       :edit-mode (when (= "hashline" ((settings-read session-settings settings) :mode)) :hashline)
                                       :context ctx
                                       :checkpoints (when (config :checkpoints-dir) (string (config :checkpoints-dir) "/" name))
                                       :worktree-session name
                                       :restore-checkpoints (= true (request :restore-checkpoints))
                                       :ask (unless (= false (config :can-ask)) # nobody answers a print-mode turn
                                              (fn [kind text] (when-let [f (asker :ask)] (f kind text))))})))
        (put agent :cwd cwd)
        (put agent :asker asker)
        (put agent :dirs dirs)
        (put agent :request request)
        (put (daemon :agents) name agent)
        # OMP's session_start for cells; a failing hook is recorded, the session opens.
        (when-let [runtime (config :runtime)]
          (try (run-hook runtime :session-start (fn [_] nil)
                         {:session name :cwd cwd :provider (string provider) :model model})
            ([err] (cell-error runtime (string "session-start: " err)))))
        agent)))

(def- default-steps 24)
(def- default-context-budget 100000)

(defn- turn-limit [request key default]
  (def value (get request key default))
  (assert (and (int? value) (pos? value)) (string key " must be a positive integer"))
  value)

# The transcript summary of the session the client names (context.janet history-summary):
# the open session's history, else its OMP session file read without opening it; nothing of any
# other session. Every text is sanitized for the terminal here.
(defn- session-history [daemon name &opt cwd]
  (def ctx (if-let [agent (get-in daemon [:agents name])]
             (agent :context)
             (let [dirs (omp-dirs :cwd (or cwd (os/cwd)))]
               (when-let [path (exact-session-file dirs name)]
                 (try (open-omp-context path :dirs dirs) ([_] nil))))))
  (def summary (if ctx (history-summary ctx) {:rows [] :total 0}))
  {:session name :total (summary :total)
   :entries (map (fn [row] (merge row {:text (tui-sanitize (row :text))
                                       :name (when (row :name) (tui-sanitize (row :name)))}))
                 (summary :rows))})

# --- Session commands: one registry ---------------------------------------------------
#
# OMP's built-in slash commands, declared once: name, aliases, argument hint and
# description. Dispatch (a prompt whose first word names one), `/help`, and the clients'
# completion menus (the "commands" request) all derive from this list, so `omp -p "/cmd"`
# and the TUI run the same code. Any other /name is a file command, template or skill
# (expand-input) or goes to the model as typed, as OMP does.
#
# An entry may list :subcommands (its first argument words; a client completes them and
# the TUI knows `/session info` from `/session NAME`).
# A command runs with cmd = @{:daemon :name :agent :request :arg :interactive :local :out
# :actions} (:local: the client is in this process, so its human is at this terminal):
# it writes its report to :out (sent as text) and may ask the client for :actions:
#   {"action":"exit"}                      leave (/exit, /quit)
#   {"action":"switch","session":name}     continue on another daemon session (/new, /resume, /fork, /delete)
#   {"action":"reload"}                    the session's transcript changed (/tree, /branch, /clear)
#   {"action":"copy","text":t}             put t on the clipboard (/copy, /dump)
#   {"action":"theme","name":n?}           use the TUI theme n, or let the human pick one (/theme)
#   {"action":"hotkeys"}                   show the client's keyboard shortcuts (/hotkeys)
#   {"action":"clear"}                     clear the screen (/clear)
#   {"action":"editor","text":t}           put t in the input line (/tree onto a user message)
#   {"action":"picker","kind":k,"title":t,"command":"/model","items":[{value,label,detail?,current?}]}
#     an interactive client lets the human pick; the pick is sent as `command value`.
# A prompt with "interactive": true gets pickers; otherwise the same data is listed as text.
# After every prompt the daemon sends {"type":"state",...} (session-state): model, thinking
# level and its ladder, context use, cost, title, so a client's status line follows.

# What /model and /effort chose for a daemon session, kept when its agent is reopened.
(defn- override-of [daemon name]
  (or (get-in daemon [:overrides name]) (let [o @{}] (put (daemon :overrides) name o) o)))

(defn- out [cmd & parts] (buffer/push (cmd :out) (string ;parts)))
(defn- action [cmd a] (array/push (cmd :actions) a))

(defn- omp-ctx [cmd] (get-in cmd [:agent :context :omp]))
(defn- writer-of [cmd] (get-in (omp-ctx cmd) [:writer]))
(defn- need-saved-session [cmd]
  (assert (omp-ctx cmd) "this command needs a saved session (not --no-session)"))

# The session file as written so far (nil before anything was written).
(defn- session-file [cmd]
  (when-let [w (writer-of cmd)] (when (and (nil? (w :pending)) (os/stat (w :path))) (omp-read-session (w :path)))))

(defn- first-line [text width]
  (def line (or (first (filter |(not (empty? (string/trim $))) (string/split "\n" (or text "")))) ""))
  (def line (string/trim line))
  (if (> (length line) width) (string (string/slice line 0 (- width 1)) "…") line))

(defn- thinking-ladder [info]
  (cond
    (nil? (get info :thinking)) (if (and info (not (get info :reasoning)) (get info :name)) [] [:off ;effort-levels])
    (get info :reasoning) [:off ;(model-efforts info)]
    []))

(defn- model-info [daemon provider model] (provider-model (get-in daemon [:config :registry]) provider model))

(defn- record [cmd type fields]
  (when-let [w (writer-of cmd)] (omp-append w type fields)))

(defn- set-thinking [cmd level &opt configured]
  (def agent (cmd :agent))
  (def before (get-in agent [:agent :reasoning]))
  (put (agent :agent) :reasoning level)
  (put (override-of (cmd :daemon) (cmd :name)) :thinking (or level :none))
  (unless (= before level)
    (record cmd "thinking_level_change" {:thinkingLevel (if level (string level) :null)
                                         :configured (string (or configured level "off"))})))

(defn- model-name [agent] (string (agent :provider) "/" (get-in agent [:agent :model])))

(defn- cmd-model [cmd]
  (def daemon (cmd :daemon))
  (def registry (get-in daemon [:config :registry]))
  (def agent (cmd :agent))
  (def current (model-name agent))
  (if (empty? (cmd :arg))
    (let [all (list-models registry)
          rows [;(filter |($ :available) all) ;(filter |(not ($ :available)) all)]]
      (if (cmd :interactive)
        (action cmd {:action "picker" :kind "models" :title "Select model" :command "/model"
                     :items (seq [r :in rows :let [name (string (r :provider) "/" (r :model))]]
                              {:value name :label name
                               :detail (string/join (filter truthy? [(r :name) (when (r :context) (string (math/round (/ (r :context) 1000)) "K"))
                                                                     (unless (r :available) "no key")]) " · ")
                               :current (= name current)})})
        (out cmd "Current model: " current "\n" (format-models rows))))
    (let [selector (cmd :arg)
          picked (or (resolve-model registry selector)
                     (when-let [[p id] (peg/match ~(* (<- (to "/")) "/" (<- (some 1))) selector)]
                       (when (get-in registry [:providers (keyword p)]) {:provider (keyword p) :model id :info nil}))
                     (errorf "no model matches %s (/model lists them)" selector))
          provider (picked :provider)
          model (picked :model)
          info (or (picked :info) (model-info daemon provider model))
          previous (get-in agent [:agent :reasoning])
          level (if (empty? (thinking-ladder info)) nil
                  (thinking-for info (or (picked :thinking) (if (= :off previous) :off previous))))
          name (string provider "/" model)]
      ((agent :set-model) provider model (get-in agent [:agent :reasoning]))
      (put (override-of daemon (cmd :name)) :model [provider model])
      (unless (= name current)
        (record cmd "model_change" {:model name})
        (when-let [m (get-in agent [:context :backend :model])] (put m :current name)))
      (set-thinking cmd level (picked :thinking))
      (out cmd "Model: " name (if level (string " (thinking " level ")") "")))))

(defn- cmd-effort [cmd]
  (def agent (cmd :agent))
  (def info (model-info (cmd :daemon) (agent :provider) (get-in agent [:agent :model])))
  (def ladder (thinking-ladder info))
  (def current (get-in agent [:agent :reasoning]))
  (cond
    (empty? ladder) (out cmd "Thinking: " (model-name agent) " does not think.")
    (empty? (cmd :arg))
    (if (cmd :interactive)
      (action cmd {:action "picker" :kind "thinking" :title "Thinking level" :command "/effort"
                   :items (seq [l :in ladder] {:value (string l) :label (string l) :current (= l current)})})
      (out cmd "Thinking: " (or current "off") " (levels: " (string/join (map string ladder) " ") ")"))
    (let [requested (keyword (string/ascii-lower (cmd :arg)))]
      (assert (has-value? thinking-levels requested)
              (string "thinking levels: " (string/join (map string thinking-levels) " ")))
      (def level (thinking-for info requested))
      (set-thinking cmd level requested)
      (out cmd "Thinking: " (or level "off")))))

# /compact [mode] [focus] (agent/compaction.janet parse-compact-args); /handoff [focus] is
# /compact handoff [focus], as in OMP.
(defn- cmd-compact [cmd &opt mode]
  (def r ((get-in cmd [:agent :compact]) (string/join (filter |(not (empty? $)) [(or mode "") (cmd :arg)]) " ")))
  (out cmd (if (nil? r) "Nothing to compact."
             (string "Compacted (" (r :method) "): " (r :tokens-before) " → " (r :tokens-after) " tokens."))))

(defn- fresh-name [] (string "new-" (os/time) "-" (string/join (map |(string/format "%02x" $) (os/cryptorand 3)))))

(defn- cmd-new [cmd]
  (def name (fresh-name))
  (out cmd "New session.")
  (action cmd {:action "switch" :session name :fresh true}))

# The daemon session already open on the OMP session id, else the id itself.
(defn- session-name-for [daemon id]
  (or (find |(= id (get-in daemon [:agents $ :context :omp :session-id])) (keys (daemon :agents))) id))

(defn- cmd-resume [cmd]
  (need-saved-session cmd)
  (def dirs (get-in cmd [:agent :dirs]))
  (def current (get (omp-ctx cmd) :session-id))
  (if (empty? (cmd :arg))
    (let [rows (omp-list-sessions dirs)]
      (if (cmd :interactive)
        (action cmd {:action "picker" :kind "sessions" :title "Resume session" :command "/resume"
                     :items (seq [r :in rows]
                              {:value (r :id) :label (or (r :title) (string/slice (r :id) 0 8))
                               :detail (r :timestamp) :current (= current (r :id))})})
        (out cmd (if (empty? rows) "No sessions in this directory."
                   (string/join (seq [r :in rows] (string (r :id) "  " (r :timestamp) "  " (or (r :title) ""))) "\n")))))
    (let [path (or (omp-session-file dirs (cmd :arg)) (errorf "no session %s in %s" (cmd :arg) (dirs :cwd)))
          id (get-in (omp-read-session path) [:header :id])]
      (out cmd "Resumed " id ".")
      (action cmd {:action "switch" :session (session-name-for (cmd :daemon) id)}))))

(defn- cmd-fork [cmd]
  (need-saved-session cmd)
  (def session (or (session-file cmd) (error "nothing to fork yet")))
  (def path (session :path))
  (def w (omp-fork-session session (get (writer-of cmd) :leaf)
                           (string/slice path 0 (last (string/find-all "/" path)))
                           (or (get-in session [:header :cwd]) (get-in cmd [:agent :cwd]))))
  (out cmd "Forked to " (w :path))
  (action cmd {:action "switch" :session (get-in w [:header :id])}))

# Closes the session's agent and opens it again from its file: its context is the file's
# active branch again (after a leaf move or a reset boundary). The eval session restarts.
(defn- reopen [cmd]
  (def daemon (cmd :daemon))
  (def old (cmd :agent))
  # The live model and thinking level stay, as OMP keeps them across a tree move.
  (def o (override-of daemon (cmd :name)))
  (put o :model [(old :provider) (get-in old [:agent :model])])
  (put o :thinking (or (get-in old [:agent :reasoning]) :none))
  ((old :close))
  (put (daemon :agents) (cmd :name) nil)
  (put cmd :agent (agent-for daemon (old :request))))

# Moves the leaf to an entry of the session tree (OMP's navigateTree): onto a user message
# the leaf goes before it and its text returns to the editor; onto any other entry the
# leaf is that entry. The next message branches from there; the old path stays.
(defn- move-to [cmd session id]
  (def entry (or (get-in session [:by-id id]) (errorf "no entry %s in this session" id)))
  (def m (entry :message))
  (def user (when (and (= "message" (entry :type)) (= "user" (get m :role)))
              (find |(= id ($ :id)) (omp-user-messages session))))
  (omp-move-leaf (writer-of cmd) (if user (entry :parentId) id))
  (reopen cmd)
  (out cmd "Moved to " (if user (string "before \"" (first-line (user :text) 60) "\"") id)
       "; the next message branches from there.")
  (action cmd {:action "reload"})
  (when user (action cmd {:action "editor" :text (user :text)})))

# /branch: the user messages of the whole tree (OMP's user message selector).
(defn- cmd-branch [cmd]
  (need-saved-session cmd)
  (def session (session-file cmd))
  (def rows (if session (omp-user-messages session) []))
  (cond
    (not (empty? (cmd :arg))) (move-to cmd session (cmd :arg))
    (cmd :interactive)
    (action cmd {:action "picker" :kind "tree" :title "Branch from a message (the old path stays as a branch)"
                 :command "/branch"
                 :items (seq [r :in rows] {:value (r :id) :label (first-line (r :text) 200)
                                           :detail (if (r :on-branch) "on branch" "") :current (r :on-branch)})})
    (out cmd (if (empty? rows) "No user messages yet."
               (string/join (seq [r :in rows] (string (r :id) (if (r :on-branch) " * " "   ") (first-line (r :text) 100))) "\n")))))

# /tree: the whole session tree (omp-tree-rows, OMP's tree selector in its default filter);
# a fork's branches are indented, the active path marked and the leaf named.
(defn- cmd-tree [cmd]
  (need-saved-session cmd)
  (def session (session-file cmd))
  (def rows (if session (omp-tree-rows session) []))
  (defn row-label [r] (string (string/repeat "  " (r :depth)) (first-line (r :text) 200)))
  (cond
    (not (empty? (cmd :arg))) (move-to cmd session (cmd :arg))
    (cmd :interactive)
    (action cmd {:action "picker" :kind "tree" :title "Session tree (Enter switches there; the old path stays)"
                 :command "/tree"
                 :items (seq [r :in rows] {:value (r :id) :label (row-label r)
                                           :detail (cond (r :leaf) "← leaf" (r :on-branch) "on branch" "")
                                           :current (r :leaf)})})
    (out cmd (if (empty? rows) "No entries yet."
               (string/join (seq [r :in rows] (string (r :id) (cond (r :leaf) " @ " (r :on-branch) " * " "   ") (row-label r))) "\n")))))

(defn- cmd-rename [cmd]
  (need-saved-session cmd)
  (def title (string/trim (cmd :arg)))
  (assert (not (empty? title)) "usage: /rename <title>")
  (def w (writer-of cmd))
  (def previous (get-in w [:header :title]))
  (omp-set-title w title previous)
  (put (w :header) :title title)
  (out cmd "Session renamed: " title))

(defn- cmd-clear [cmd]
  (need-saved-session cmd)
  (record cmd "reset_boundary" {})
  (reopen cmd)
  (out cmd "Context cleared (the history stays in the session file).")
  (action cmd {:action "clear"}))

# Token and cost totals of assistant turns, overall and per provider/model.
(defn- usage-totals [cmd]
  (def totals @{:input 0 :output 0 :cache-read 0 :cache-write 0 :cost 0 :turns 0})
  (def by-model @{})
  (def counts @{})
  (defn add [model u]
    (def row (or (by-model model) (let [r @{:input 0 :output 0 :cache-read 0 :cache-write 0 :cost 0 :turns 0}] (put by-model model r) r)))
    (each t [totals row]
      (each k [:input :output :cache-read :cache-write] (put t k (+ (t k) (or (get u k) 0))))
      (put t :cost (+ (t :cost) (or (get-in u [:cost :total]) 0)))
      (put t :turns (+ 1 (t :turns)))))
  (if-let [session (session-file cmd)]
    (each e (do (put counts :entries (length (session :entries))) (session :entries))
      (put counts (e :type) (+ 1 (get counts (e :type) 0)))
      (def m (e :message))
      (when (and (= "message" (e :type)) m)
        (put counts (m :role) (+ 1 (get counts (m :role) 0)))
        (when (and (= "assistant" (m :role)) (dictionary? (m :usage)))
          (def u (m :usage))
          (add (string (m :provider) "/" (m :model))
               {:input (u :input) :output (u :output) :cache-read (u :cacheRead) :cache-write (u :cacheWrite)
                :cost {:total (get-in u [:cost :total])}}))))
    (each e (do (put counts :entries (length (get-in cmd [:agent :context :history])))
              (get-in cmd [:agent :context :history]))
      (def role (get-in e [:message :role]))
      (put counts (string role) (+ 1 (get counts (string role) 0)))
      (when-let [u (get-in e [:meta :usage])] (when (= :assistant role) (add (string (or (get-in e [:meta :model]) "?")) u)))))
  {:totals totals :by-model by-model :counts counts})

(defn- money [x] (string/format "$%.4f" (or x 0)))

(defn- session-info [cmd]
  (def agent (cmd :agent))
  (def info (omp-ctx cmd))
  (def w (writer-of cmd))
  (def {:totals t :counts c} (usage-totals cmd))
  (out cmd "Session " (cmd :name) "\n")
  (when info
    (out cmd "  id:     " (info :session-id) "\n"
         "  file:   " (if (and w (nil? (w :pending))) (w :path) "(nothing written yet)") "\n")
    (when-let [title (get-in w [:header :title])] (out cmd "  title:  " title "\n")))
  (out cmd "  cwd:    " (agent :cwd) "\n"
       "  model:  " (model-name agent) (if-let [r (get-in agent [:agent :reasoning])] (string " (thinking " r ")") "") "\n"
       "  messages: " (get c "user" 0) " user, " (get c "assistant" 0) " assistant, " (get c "toolResult" (get c "tool-result" 0))
       " tool results; " (get c :entries 0) " entries\n"
       "  tokens: in " (t :input) " out " (t :output) " cache " (t :cache-read) "/" (t :cache-write) "\n"
       "  cost:   " (money (t :cost))))

(defn- cmd-usage [cmd]
  (def {:totals t :by-model rows} (usage-totals cmd))
  (out cmd "Usage of this session (" (t :turns) " model turns):\n")
  (eachp [model r] rows
    (out cmd "  " model ": in " (r :input) " out " (r :output) " cache " (r :cache-read) "/" (r :cache-write)
         " · " (money (r :cost)) "\n"))
  (out cmd "  total: in " (t :input) " out " (t :output) " cache " (t :cache-read) "/" (t :cache-write)
       " · " (money (t :cost))))

(defn- cmd-todo [cmd]
  (def phases (omp-todo-phases (get-in cmd [:agent :context :todos])))
  (if (empty? phases)
    (out cmd "No todos.")
    (each p phases
      (out cmd (p :name) "\n")
      (each t (p :tasks)
        (out cmd "  " (case (t :status) "completed" "[x]" "in_progress" "[>]" "abandoned" "[-]" "[ ]") " " (t :content) "\n")))))

(defn- cmd-context [cmd]
  (def agent (cmd :agent))
  (def inner (agent :agent))
  (def ctx (agent :context))
  (def window ((agent :window)))
  (def system (math/ceil (/ (length (or (inner :system) "")) 4)))
  (def tools (math/ceil (/ (length (json-encode (tool-specs (or (inner :tools) {})))) 4)))
  (def by-role @{})
  (each m (visible-messages ctx)
    (put by-role (m :role) (+ (get by-role (m :role) 0) (estimate-tokens [m]))))
  (def messages (sum (values by-role)))
  (def total ((context-tokens ctx) :tokens))
  (def all (+ system tools total))
  (out cmd "Context: " all " tokens" (if window (string/format " of %d (%.1f%%)" window (* 100 (/ all window))) "") "\n"
       "  system prompt: " system "\n  tools: " tools "\n"
       "  messages: " messages " estimated (" total " counted)\n")
  (each [role label] [[:user "user"] [:assistant "assistant"] [:tool-result "tool results"]]
    (when (by-role role) (out cmd "    " label ": " (by-role role) "\n")))
  (out cmd "  hidden entries: " (length (keys (or (ctx :hidden) {})))))

(defn- cmd-exit [cmd] (action cmd {:action "exit"}))

(defn- runtime-of [cmd] (get-in cmd [:daemon :config :runtime]))

# /delete (and /session delete): the session file goes and a new session starts (OMP's
# drop): the agent is closed first, so nothing appends to the file again.
(defn- cmd-delete [cmd]
  (need-saved-session cmd)
  (def w (writer-of cmd))
  (def path (when (and w (nil? (w :pending))) (w :path)))
  (assert (and path (os/stat path)) "nothing to delete yet (the session has no file)")
  (def daemon (cmd :daemon))
  ((get-in cmd [:agent :close]))
  (put (daemon :agents) (cmd :name) nil)
  (put (daemon :overrides) (cmd :name) nil)
  (os/rm path)
  (out cmd "Session deleted: " path)
  (action cmd {:action "switch" :session (fresh-name) :fresh true}))

(defn- cmd-session [cmd]
  (case (cmd :arg)
    "delete" (cmd-delete cmd)
    "" (session-info cmd)
    "info" (session-info cmd)
    (error "usage: /session [info|delete]")))

# /export [path]: the active branch as one HTML page (omp-session-html), by default
# omp-session-<file name>.html in the session's directory, as OMP names it.
(defn- cmd-export [cmd]
  (need-saved-session cmd)
  (def session (or (session-file cmd) (error "nothing to export yet")))
  (def cwd (get-in cmd [:agent :cwd]))
  (def base (last (string/split "/" (session :path))))
  (def name (if (empty? (cmd :arg))
              (string "omp-session-" (string/slice base 0 (- (length base) (length ".jsonl"))) ".html")
              (cmd :arg)))
  (def path (if (string/has-prefix? "/" name) name (string cwd "/" name)))
  (spit path (omp-session-html session))
  (out cmd "Session exported to: " path))

(defn- message-text [m] (let [c (m :content)] (if (bytes? c) (string c) (text-of (or c [])))))

# The session as plain text (OMP's formatSessionAsText for /dump): system prompt,
# configuration, tool inventory and the model's view of the conversation with markdown
# role headings.
(defn- dump-text [cmd]
  (def agent (cmd :agent))
  (def inner (agent :agent))
  (def lines @[])
  (when-let [system (inner :system)]
    (unless (empty? system) (array/push lines "## System Prompt\n" system "\n")))
  (array/push lines "## Configuration\n" (string "Model: " (model-name agent))
              (string "Thinking Level: " (or (inner :reasoning) "")) "\n")
  (def tools (agent-tools inner))
  (unless (empty? tools)
    (array/push lines "## Available Tools\n")
    (each name (sort (keys tools)) (array/push lines (string "- " name ": " (first-line (get-in tools [name :description]) 200))))
    (array/push lines "\n"))
  (each m (visible-messages (agent :context))
    (case (m :role)
      :user (array/push lines "## User\n" (message-text m) "\n")
      :assistant
      (do
        (array/push lines "## Assistant\n")
        (each b (if (indexed? (m :content)) (m :content) [])
          (case (b :type)
            :text (array/push lines (b :text))
            :thinking (unless (empty? (or (b :text) "")) (array/push lines (string "<thinking>\n" (b :text) "\n</thinking>\n")))
            :tool-call (array/push lines (string "### Tool Call: " (b :name)) "```json"
                                   (json-encode (or (b :arguments) {})) "```\n")
            nil))
        (array/push lines ""))
      :tool-result (array/push lines (string "### Tool Result: " (m :name)) ;(if (m :error) ["(error)"] [])
                               "```" (message-text m) "```" "")
      nil))
  (string/trim (string/join lines "\n")))

# A client that shows a clipboard gets the text there with a status; otherwise the text.
(defn- give-text [cmd text status]
  (if (cmd :interactive)
    (do (action cmd {:action "copy" :text text}) (out cmd status))
    (out cmd text)))

(defn- cmd-dump [cmd]
  (def text (dump-text cmd))
  (give-text cmd text (string "Copied the session transcript to the clipboard (" (length text) " bytes).")))

(def- url-peg (peg/compile ~(any (+ (<- (* "http" (? "s") "://" (some (if-not (set " \t\r\n<>()[]{}\"'`") 1)))) 1))))

# What /copy takes from the conversation (OMP's copyTarget): the last assistant text, its
# last fenced code block, the last bash command or eval code, or the last link.
(defn- copy-target [cmd what]
  (def messages (reverse (visible-messages (get-in cmd [:agent :context]))))
  (def texts (seq [m :in messages :when (= :assistant (m :role))
                   :let [t (string/trim (message-text m))] :when (not (empty? t))] t))
  (defn blocks [text]
    (def found @[])
    (var open nil)
    (each line (string/split "\n" text)
      (if (string/has-prefix? "```" (string/trim line))
        (if open (do (array/push found (string/join open "\n")) (set open nil)) (set open @[]))
        (when open (array/push open line))))
    found)
  (case what
    "" (when-let [t (first texts)] [t "Copied the last assistant message to the clipboard."])
    "code" (when-let [b (some |(last (blocks $)) texts)] [b "Copied the code block to the clipboard."])
    "cmd" (some (fn [m]
                  (some (fn [b] (def args (or (b :arguments) {}))
                          (when (= :tool-call (b :type))
                            (case (string (b :name))
                              "bash" (when-let [c (get args :command)] [c "Copied the bash command to the clipboard."])
                              "eval" (when-let [c (get args :code)] [c "Copied the eval code to the clipboard."]))))
                        (reverse (if (indexed? (m :content)) (m :content) []))))
                (filter |(= :assistant ($ :role)) messages))
    "link" (when-let [u (some |(last (peg/match url-peg $)) texts)]
             (def u (string/trimr u ".,;:!?"))
             [u "Copied the link to the clipboard."])
    (error "usage: /copy [code|cmd|link]")))

(defn- cmd-copy [cmd]
  (def what (case (cmd :arg) "command" "cmd" "url" "link" (cmd :arg)))
  (if-let [[text status] (copy-target cmd what)]
    (give-text cmd text status)
    (out cmd (case what "" "No assistant message to copy." "code" "No code block to copy."
                        "cmd" "No command to copy." "No link to copy."))))

(defn- cmd-tools [cmd]
  (def tools (agent-tools (get-in cmd [:agent :agent])))
  (out cmd (if (empty? tools) "No tools are available."
             (string/join (map |(string "* " $) (sort (keys tools))) "\n"))))

(defn- cmd-mcp [cmd]
  (unless (index-of (cmd :arg) ["" "list"])
    (error "only /mcp list is available here; MCP servers are configured in mcp.json"))
  (def servers (get-in cmd [:daemon :config :mcp :servers] {}))
  (out cmd (if (empty? servers) "No MCP servers configured."
             (string/join (seq [name :in (sort (keys servers)) :let [c (servers name)]]
                            (if (c :invalid)
                              (string name "  invalid: " (c :invalid))
                              (string name "  " (c :kind) "  " (or (c :url) (c :command))
                                      (if (c :enabled) "" "  (disabled)"))))
                          "\n"))))

# Settings as dotted keys and their values.
(defn- flat-settings [value &opt prefix out]
  (def out (or out @{}))
  (if (and (dictionary? value) (not (empty? value)))
    (eachp [k v] value (flat-settings v (if prefix (string prefix "." k) (string k)) out))
    (when prefix (put out prefix value)))
  out)

# /settings: the effective settings (files, then this session's overrides) and every
# declared setting not set, with its default; /settings KEY one, with its doc when
# declared; /settings KEY VALUE (JSON, else text) overrides it for this session, which
# reopens so every part reads it (the eval session restarts). Nothing is written to the
# files. A value its declaration refuses is marked: its default applies.
(defn- cmd-settings [cmd]
  (def [key raw] (let [parts (string/split " " (cmd :arg) 0 2)] [(parts 0) (get parts 1)]))
  (def overrides (or ((override-of (cmd :daemon) (cmd :name)) :settings) {}))
  (def settings (omp-settings (get-in cmd [:agent :dirs]) (settings-tree overrides)))
  (defn show [k v]
    (def row (settings-declared k))
    (string k " = " (json-encode v) (if (has-key? overrides k) "  (this session)" "")
            (if (and row (not (settings-valid? row v))) (string "  (invalid; the default " (json-encode (row 2)) " applies)") "")))
  (defn unset [row] (string (row 0) " = " (json-encode (row 2)) "  (default)"))
  (cond
    (empty? key)
    (let [set-values (flat-settings (settings :merged))
          rows (merge-into (tabseq [[k v] :pairs set-values] k (show k v))
                           (tabseq [section :in settings-sections row :in (section :rows)
                                    :when (nil? (setting settings (row 0)))]
                             (row 0) (unset row)))]
      (out cmd (string/join (map rows (sort (keys rows))) "\n")
           "\nFrom: " (string/join (or (settings :sources) []) ", ")))
    (nil? raw) (let [v (setting settings key)
                     row (settings-declared key)]
                 (out cmd (cond (not (nil? v)) (show key v)
                                row (string key " is not set (default " (json-encode (row 2)) "): " (row 3))
                                (string key " is not set"))))
    (let [value (try (json-decode raw) ([_] raw))
          o (override-of (cmd :daemon) (cmd :name))]
      (put o :settings (merge (or (o :settings) {}) {key value}))
      (reopen cmd)
      (out cmd key " = " (json-encode value) " for this session (not saved; the eval session restarted)."))))

(defn- cmd-theme [cmd]
  (if (cmd :interactive)
    (action cmd {:action "theme" :name (unless (empty? (cmd :arg)) (cmd :arg))})
    (out cmd "Themes apply to the TUI (settings theme.dark and theme.light choose them at start).")))

(defn- cmd-hotkeys [cmd]
  (if (cmd :interactive)
    (action cmd {:action "hotkeys"})
    (out cmd "Keyboard shortcuts belong to the TUI.")))

# --- /generations: versioned behaviour (agent/generations.janet) on the session ----------
# list, show, diff and evaluate read and validate; propose asks the model to stage one
# (its propose-improvement tool, validated in isolation); approve asks the human on this
# process's terminal (native/confirm mints the token only for a typed "yes"; a client on
# the daemon socket cannot approve); activate and rollback switch the live cells, each
# checked natively against the approved hash and capabilities.

(def- generations-usage
  "usage: /generations [list] | show ID | diff ID | evaluate ID | propose REQUEST | approve ID | activate ID | rollback CELL | prune")

# /generations's verbs, in order. :cells marks those that run a generation's cell among the
# loaded cells; the others read or write only the store, so `omp generations` loads the
# cells for a :cells verb only (agent/cli.janet).
(def generation-verbs
  [{:name "list"} {:name "show"} {:name "diff"} {:name "evaluate"} {:name "propose"} {:name "approve"}
   {:name "activate" :cells true} {:name "rollback" :cells true} {:name "prune"}])

(defn generation-verb-runs-cells? [verb]
  (truthy? (get (find |(= verb ($ :name)) generation-verbs) :cells)))

(defn- evidence-text [m]
  (def results (get-in m [:evidence :results] []))
  (string (m :id) ": " (m :status) " (" (length (filter |($ :ok) results)) "/" (length results) " passed)"
          ;(seq [r :in results] (string "\n  " (if (r :ok) "ok   " "FAIL ") (r :name) (if (r :ok) "" (string ": " (r :error)))))))

(defn- cmd-generations [cmd]
  (def store (assert (get-in cmd [:daemon :config :store]) "this daemon has no generations store"))
  (def [verb target] (let [parts (string/split " " (cmd :arg) 0 2)] [(parts 0) (string/trim (get parts 1 ""))]))
  (defn need-target [] (assert (not (empty? target)) generations-usage) target)
  (case verb
    "" (if (cmd :interactive)
         (action cmd {:action "picker" :kind "generations" :title "Generations (Enter shows one)" :command "/generations show"
                      :items (seq [m :in (reverse (list-generations store))]
                               {:value (m :id) :label (string (m :id) "  " (m :status)) :detail (first-line (m :rationale) 80)
                                :current (= (m :id) (active-generation store (m :cell)))})})
         (cmd-generations (put cmd :arg "list")))
    "list" (let [all (list-generations store)
                 waiting (count |(= :validated ($ :status)) all)]
             (out cmd (if (empty? all) "No generations."
                        (string/join (seq [m :in all] (string (m :id) "  " (m :status) "  " (m :cell) "  " (first-line (m :rationale) 80))) "\n")))
             (eachp [cell stack] (active-history store) (out cmd "\nactive " cell ": " (or (last stack) "none")))
             (when (pos? waiting) (out cmd "\n" waiting " validated, awaiting approval (/generations approve ID).")))
    "show" (let [m (read-generation store (need-target))]
             (out cmd (approval-summary store target) "\n" (evidence-text m)))
    "diff" (out cmd (generation-diff store (need-target)))
    "evaluate" (let [m (read-generation store (need-target))]
                 (out cmd (evidence-text (if (= :staged (m :status)) (validate-generation store target) m))))
    "propose" (do
                (assert (get (agent-tools (get-in cmd [:agent :agent])) "propose-improvement")
                        "this session has no propose-improvement tool")
                (assert (not (empty? target)) "usage: /generations propose REQUEST")
                (put cmd :prompt (string "Propose an improvement to a behaviour cell with the propose-improvement tool "
                                         "(it is staged and validated in isolation; I review and approve it myself). "
                                         "Request: " target)))
    "approve" (do
                (assert (cmd :local) "approval is asked on the terminal running omp: approve there (/generations approve, or omp generations approve ID)")
                (def m (approve-generation store (need-target) :by (or (os/getenv "USER") "operator")))
                (out cmd (if (= :approved (m :status))
                           (string "Approved " target "; /generations activate " target " runs it.")
                           (string "Declined " target "."))))
    "activate" (do
                 (activate-generation store (runtime-of cmd) (need-target))
                 (out cmd "Active: " target " (/generations rollback " ((read-generation store target) :cell) " restores the previous one)."))
    "rollback" (out cmd "Rolled back " (need-target) " to " (rollback-generation store (runtime-of cmd) (keyword target)) ".")
    "prune" (let [removed (prune-generations store)]
              (out cmd (if (empty? removed) "Nothing to prune." (string "Removed " (string/join removed ", ")))))
    (error generations-usage)))


# Cells (agent/user-cells.janet): /extensions lists them or shows one's contract; /reload
# loads them again, unwinding the old registrations.
(defn- cmd-extensions [cmd]
  (def runtime (runtime-of cmd))
  (out cmd (if (empty? (cmd :arg)) (cells-report runtime) (cell-help runtime (keyword (cmd :arg))))))

(defn- cmd-reload [cmd]
  (reload-cells (runtime-of cmd))
  (out cmd "Reloaded. " (cells-report (runtime-of cmd))))

# The registry (lifecycle commands-of) as clients read it: help and completion menus.
(defn command-list [runtime]
  (seq [c :in (commands-of runtime)]
    {:name (c :name) :aliases (c :aliases) :args (c :args) :subcommands (c :subcommands) :description (c :description)
     :cell (unless (= :core (c :cell)) (string (c :cell)))}))

(defn- cmd-help [cmd]
  (out cmd "Commands:\n")
  (each c (command-list (runtime-of cmd))
    (out cmd (string/format "  %-22s %s%s%s\n" (string "/" (c :name) (if (c :args) (string " " (c :args)) ""))
                            (c :description)
                            (if (empty? (c :aliases)) "" (string " (also /" (string/join (c :aliases) ", /") ")"))
                            (if (c :cell) (string " [cell " (c :cell) "]") ""))))
  (when-let [inputs (get-in cmd [:agent :prompt :inputs])]
    (unless (empty? (inputs :commands))
      (out cmd "File commands:\n")
      (each c (inputs :commands) (out cmd "  /" (c :name) (if (c :description) (string "  " (c :description)) "") "\n")))
    (unless (empty? (inputs :skills))
      (out cmd "Skills:\n")
      (each s (inputs :skills) (out cmd "  /skill:" (s :name) "  " (or (s :description) "") "\n"))))
  (out cmd "Other /names go to the model as typed."))

# The daemon's own commands: the core cell, declared by the host (so no loaded cell can
# declare or replace :core) and registered like any cell's commands (lifecycle
# contribute-command), so a cell cannot take their names, and help,
# completion and dispatch read one registry. Each implementation above takes the command
# context (its daemon, session, agent and argument; it writes its report, client actions
# and :prompt there); the core cell runs it in the registry's one signature.
(defn- core-cell [daemon]
  (defn host [f]
    (fn [arg info]
      (def cmd @{:daemon daemon :name (info :session) :agent (get-in daemon [:agents (info :session)]) :arg arg
                 :local (info :local) :interactive (info :interactive) :out @"" :actions @[]})
      (f cmd)
      {:text (string (cmd :out)) :actions (cmd :actions) :prompt (cmd :prompt)}))
  {:id :core :description "the daemon's own commands"
   :commands
   (seq [c :in
         [{:name "help" :description "Show the commands" :run cmd-help}
          {:name "model" :aliases ["models"] :args "[selector]" :description "Switch model for this session" :run cmd-model}
          {:name "effort" :aliases ["thinking"] :args "[level]" :description "Set the thinking level (Shift+Tab cycles)" :run cmd-effort}
          {:name "compact" :args "[mode] [focus]" :description "Compact the session context (modes: soft, handoff)" :run cmd-compact}
          {:name "handoff" :args "[focus]" :description "Compact into a handoff document" :run |(cmd-compact $ "handoff")}
          {:name "new" :description "Start a new session" :run cmd-new}
          {:name "resume" :args "[session id]" :description "Resume a different session" :run cmd-resume}
          {:name "fork" :description "Fork this session into a new session file" :run cmd-fork}
          {:name "tree" :args "[entry id]" :description "Navigate the session tree (switch branches)" :run cmd-tree}
          {:name "branch" :aliases ["rewind"] :args "[entry id]" :description "Rewind to a previous message, keeping the old path as a branch" :run cmd-branch}
          {:name "rename" :args "<title>" :description "Rename the current session" :run cmd-rename}
          {:name "session" :args "[info|delete]" :subcommands ["info" "delete"] :description "Show session info and stats, or delete the session" :run cmd-session}
          {:name "delete" :description "Delete the current session and start a new one" :run cmd-delete}
          {:name "export" :args "[path]" :description "Export the session to an HTML file" :run cmd-export}
          {:name "dump" :description "Copy the session transcript to the clipboard (as text without a TUI)" :run cmd-dump}
          {:name "copy" :args "[code|cmd|link]" :subcommands ["code" "cmd" "link"] :description "Copy the last reply, code block, command or link" :run cmd-copy}
          {:name "tools" :description "Show tools currently visible to the agent" :run cmd-tools}
          {:name "mcp" :args "[list]" :subcommands ["list"] :description "List the configured MCP servers" :run cmd-mcp}
          {:name "settings" :args "[key [value]]" :description "Show settings, or set one for this session" :run cmd-settings}
          {:name "theme" :args "[name]" :description "Switch the TUI theme (a picker without a name)" :run cmd-theme}
          {:name "hotkeys" :description "Show all keyboard shortcuts" :run cmd-hotkeys}
          {:name "generations" :aliases ["gen"] :args (string "[" (string/join (map |($ :name) generation-verbs) "|") "] ...")
           :subcommands (map |($ :name) generation-verbs)
           :description "Versioned behaviour cells: review, evaluate, approve, activate, roll back" :run cmd-generations}
          {:name "usage" :description "Show token usage and cost of this session" :run cmd-usage}
          {:name "todo" :description "Show the agent's todo list" :run cmd-todo}
          {:name "context" :description "Show context usage" :run cmd-context}
          {:name "clear" :description "Clear the conversation context, keeping the session" :run cmd-clear}
          {:name "extensions" :aliases ["cells"] :args "[cell]" :description "List extension cells, or show one cell's contract" :run cmd-extensions}
          {:name "reload" :description "Reload extension cells from disk" :run cmd-reload}
          {:name "exit" :description "Exit the application" :run cmd-exit}
          {:name "quit" :aliases ["q"] :description "Quit the application" :run cmd-exit}]]
     (merge c {:run (host (c :run))}))})

# config: {:registry :store :runtime? :mcp :checkpoints-dir :worktrees? :question-timeout? :no-session?}
# shared by every session. :turns holds one token channel per session name while a turn
# or close of it runs. The runtime (a new one without :runtime) gets the core cell: one
# daemon per runtime; cells load into it after (agent/user-cells.janet load-cells).
(defn new-daemon [config]
  (def config (if (config :runtime) config (merge config {:runtime (new-runtime (config :registry))})))
  (def daemon @{:config config :agents @{} :turns @{} :overrides @{} :question-timeout (or (config :question-timeout) 300)})
  (def runtime (config :runtime))
  (assert (nil? (get-in runtime [:cells :core])) "this runtime already serves a daemon")
  (declare-cell runtime (core-cell daemon) :host true)
  (def started (start-cell runtime :core))
  (assert (nil? (started :error)) (started :error))
  daemon)

# The registered command a prompt names, with its argument text: [command arg] or nil.
(defn find-command [text runtime]
  (when-let [[name arg] (peg/match ~(* "/" (<- (some (+ (range "az" "AZ" "09") (set "-_:")))) (+ -1 (* (some (set " \t\n")) (<- (any 1))))) text)]
    (when-let [c (command-named runtime name)]
      [c (string/trim (or arg ""))])))

# Runs a command of the registry (find-command) for info {:session :cwd :provider :model
# :interactive :local}: a :worker command in the session's sandboxed worker, else its :run.
# Its report goes to send as text and its actions as one "command" message; the result is
# a turn result, with :prompt when the reply asks the model.
(defn- run-command [daemon command arg info send]
  (def [ok value]
    (protect (if (command :worker)
               (let [agent (assert (get-in daemon [:agents (info :session)]) "this command runs in a session")]
                 ((session-evaluator (agent :session)) (worker-program (command :worker) "arg" arg)))
               ((command :run) arg info))))
  (def reply (cond (or (not ok) (nil? value)) {} (bytes? value) {:text value} (dictionary? value) value
                   {:text (string/format "%q" value)}))
  (unless (empty? (or (reply :text) "")) (send {:type "text" :delta (string (reply :text))}))
  (unless (empty? (or (reply :actions) [])) (send {:type "command" :name (command :name) :actions (reply :actions)}))
  {:status (if ok :complete :error) :usage (usage) :failure (unless ok {:message (string value)})
   :prompt (when (and ok (string? (reply :prompt))) (reply :prompt))})

# A command typed outside any session (`omp generations ...`, agent/cli.janet), on this
# terminal: the turn result; its messages go to on-message.
(defn daemon-command [daemon text on-message]
  (def [command arg] (or (find-command text (get-in daemon [:config :runtime])) (errorf "no command %s" text)))
  (run-command daemon command arg {:local true :interactive false} on-message))

# The session's state for status lines: model, thinking level and its ladder, context use
# (tokens of the window), cost so far, title.
(defn session-state [daemon name agent]
  (def inner (agent :agent))
  (def info (model-info daemon (agent :provider) (inner :model)))
  (def ctx (agent :context))
  (var cost 0)
  (each e (ctx :history) (+= cost (or (get-in e [:meta :usage :cost :total]) 0)))
  (def omp (ctx :omp))
  {:type "state" :session name :provider (string (agent :provider)) :model (inner :model)
   :thinking (when (inner :reasoning) (string (inner :reasoning)))
   :levels (map string (thinking-ladder info))
   :context-tokens ((context-tokens ctx) :tokens) :context-window (get info :context)
   :cost cost :session-id (get omp :session-id) :title (get-in omp [:writer :header :title])})

# A prompt as the model gets it: OMP's file commands, prompt templates and /skill:<name>
# expanded (agent/discovery.janet); an untrusted prompt is never expanded.
(defn- expand-input [agent text untrusted]
  (if-let [inputs (and (not untrusted) (get-in agent [:prompt :inputs]))]
    (expand-command inputs text)
    text))

# File commands, templates and skills a client may complete (the open agent's, else
# discovered for cwd): [{:name :description :kind}].
(defn- prompt-inputs [daemon request]
  (def inputs (or (get-in daemon [:agents (request :session) :prompt :inputs])
                  (when (and (string? (request :cwd)) (= :directory (os/stat (request :cwd) :mode)))
                    (try (discover-prompt-inputs (request :cwd)) ([_] nil)))))
  (if inputs
    [;(seq [c :in (or (inputs :commands) [])] {:name (c :name) :description (c :description) :kind "command"})
     ;(seq [t :in (or (inputs :templates) [])] {:name (last (string/split "/" (t :name))) :description (t :description) :kind "template"})
     ;(seq [s :in (or (inputs :skills) [])] {:name (string "skill:" (s :name)) :description (s :description) :kind "skill"})]
    []))

# Handles one request from conn (daemon-connection); replies go to conn.
(defn daemon-handle [daemon request conn]
  (case (request :type)
    "prompt"
    (one-at-a-time daemon (session-name request)
      (fn []
        (def steps (turn-limit request :steps default-steps))
        (def context-budget (turn-limit request :context-budget default-context-budget))
        (def agent (agent-for daemon request))
        (def text (assert (request :text) "text is required"))
        (def untrusted (request :untrusted))
        (assert (or (nil? untrusted) (and (string? untrusted) (<= 1 (length untrusted) 200)))
                "untrusted names the outside source, 1 to 200 characters")
        (def asker (agent :asker))
        (put (agent :agent) :budget steps)
        (put (agent :agent) :context-budget context-budget)
        (put asker :running true)
        (put asker :asked 0)
        (put asker :ask (fn [kind question] (ask-client daemon asker conn kind question)))
        (def on-event |(when-let [m (event-message $)] (send conn m)))
        (def runtime (get-in daemon [:config :runtime]))
        # A command, else a model turn; a command's :prompt continues as a turn.
        (defn dispatch [text]
          (def command (when (not untrusted) (find-command text runtime)))
          (def result (if command
                        (run-command daemon (command 0) (command 1)
                                     {:session (session-name request) :cwd (agent :cwd) :provider (string (agent :provider))
                                       :model (get-in agent [:agent :model]) :local (conn :local)
                                       :interactive (= true (request :interactive))}
                                     |(send conn $))
                        ((agent :run) (expand-input agent text untrusted) on-event untrusted)))
          (if-let [prompt (get result :prompt)]
            ((agent :run) (expand-input agent prompt false) on-event)
            result))
        # The owner's input passes the cells' :input hooks (OMP's input event); a hook that
        # handles the input answers text instead of calling next.
        (defn handled [r]
          (cond
            (bytes? r) (do (send conn {:type "text" :delta (string r)}) {:status :complete :usage (usage)})
            (and (dictionary? r) (r :status)) r
            (error "an :input hook answers next's result, or text when it handled the input")))
        (def result (defer (do (put asker :running false) (put asker :ask nil))
                      (if (not untrusted)
                        (handled (run-hook runtime :input dispatch text))
                        (dispatch text))))
        (when-let [now (get-in daemon [:agents (session-name request)])]
          (try (send conn (session-state daemon (session-name request) now)) ([_] nil)))
        (send conn {:type "done" :status (string (result :status)) :usage (result :usage)
                    :error (get-in result [:failure :message])})))
    "answer"
    (let [id (request :id)
          open (when (string? id) (get-in conn [:questions id]))
          refusal (if open (answer-fits open request) "no open question with this id on this connection")]
      (if refusal
        (send conn {:type "answer-refused" :id id :error refusal})
        (do (put (conn :questions) id nil)
          (ev/give (open :answers) [:answer (if (= :confirm (open :kind))
                                              (request :answer)
                                              {:answer (request :answer) :more (request :more) :notes (request :notes)})])
          (send conn {:type "answered" :id id}))))
    "cancel"
    (let [agent (get-in daemon [:agents (request :session)])
          asker (when agent (agent :asker))
          hit (truthy? (and asker (asker :running)))]
      (when hit
        ((agent :cancel))
        (when-let [answers (asker :answers)] (ev/give answers [:cancelled])))
      (send conn {:type "cancel" :session (request :session) :cancelled hit}))
    "history"
    (send conn (merge {:type "history"} (session-history daemon (session-name request) (request :cwd))))
    "commands"
    (send conn {:type "commands" :commands (command-list (get-in daemon [:config :runtime])) :inputs (prompt-inputs daemon request)})
    "state"
    (let [name (session-name request)]
      (send conn (if-let [agent (get-in daemon [:agents name])]
                   (session-state daemon name agent)
                   {:type "state" :session name})))
    "sessions"
    (send conn {:type "sessions"
                :sessions (seq [[name agent] :pairs (daemon :agents)]
                            {:name name :cwd (agent :cwd) :model (get-in agent [:agent :model])})})
    "close"
    (one-at-a-time daemon (session-name request)
      (fn []
        (when-let [agent (get-in daemon [:agents (request :session)])]
          ((agent :close))
          (put (daemon :agents) (request :session) nil))
        (send conn {:type "closed"})))
    (error (string "unknown request type " (request :type)))))

# One request handled in this process (the in-process TUI): messages go to on-message;
# a question carries :send, which sends a request (an answer) on the same connection.
(defn daemon-local [daemon request on-message]
  (def conn (daemon-connection nil))
  # In this process: the human at this terminal is the client (native/confirm asks here).
  (put conn :local true)
  (put conn :write (fn [m] (on-message (if (= "question" (m :type))
                                         (merge m {:send |(daemon-handle daemon $ conn)})
                                         m))))
  (try (daemon-handle daemon request conn)
    ([err] (on-message {:type "error" :error (string err)}))))

# Closes every session and stops the core cell (the runtime may serve a daemon again).
(defn daemon-close [daemon]
  (each agent (values (daemon :agents)) ((agent :close)))
  (table/clear (daemon :agents))
  (def runtime (get-in daemon [:config :runtime]))
  (unless ((stop-cell runtime :core) :error)
    (put (runtime :cells) :core nil)
    (put (runtime :host) :core nil)))

(def- max-request (* 1024 1024))

# Each request runs in its own fiber, so the connection is read (answers, cancels) while
# a turn runs; writes are serialized. When the client goes, its open questions get no_user.
(defn- serve-connection [daemon stream]
  (def lock (ev/lock))
  (def conn (daemon-connection
              (fn [message] (ev/with-lock lock (:write stream (string (json-encode message) "\n"))))))
  (defer (do (put conn :open false)
           (each open (values (conn :questions)) (ev/give (open :answers) [:no-user]))
           (:close stream))
    (def pending @"")
    (forever
      (def newline (string/find "\n" pending))
      (if newline
        (let [line (string/slice pending 0 newline)]
          (buffer/blit pending pending 0 (+ newline 1))
          (buffer/popn pending (+ newline 1))
          (ev/go (fn []
                   (try (daemon-handle daemon (json-decode line) conn)
                     ([err] (send conn {:type "error" :error (string err)}))))))
        (do
          (when (> (length pending) max-request)
            (send conn {:type "error" :error "request too large"})
            (break))
          (unless (:read stream 65536 pending) (break)))))))

# Listens on path until the process ends. The socket is made natively (daemon_socket.odin:
# user-only before it listens, a stale one of this user replaced); the event loop accepts
# on it, and a connection whose peer is not this user is closed unserved.
(defn daemon-serve [daemon path]
  (def server (native/daemon-listen path))
  (:accept-loop server |(if (native/daemon-peer-ok? $) (serve-connection daemon $) (:close $))))
