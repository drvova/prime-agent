# The TUI's state and what changes it (pa-tui `interactive.rs`,
# `session_ui.rs`): keys, the stream's wire events and the daemon's replies
# come in; the app changes its state and queues effects for the run loop
# (src/tui.janet), which performs them off the paint path:
#
#   [:call method params tag]  a daemon call; its answer comes back to `reply`
#   [:prompt text kind]        send a prompt to the session (kind: its lane
#                              task, "follow-up"; absent, a prompt)
#   [:abort]                   abort the running turn (and resume the lane)
#   [:switch sid]              follow session `sid` instead: subscribe to its
#                              stream, take its snapshot, `attach` it
#   [:external-editor]         hand the terminal to $VISUAL/$EDITOR
#   [:theme name]              paint in theme `name` from now on (src/tui/theme.janet)
#   [:suspend]                 hand the terminal back to the shell, stopped (Ctrl+Z)
#   [:index-files cwd]         build the folder's `@` file index off the paint path;
#                              it comes back to `file-index`
#   [:clipboard text programs] copy through the machine's clipboard programs, tried in
#                              turn; the answer comes back to clipboard/done
#   [:after seconds f]         run (f app) on the run loop once `seconds` passed
#                              (screens/later: a debounce)
#   [:quit reason]             leave (`tui exit`'s exit_reason)
#   [:track name props]        a telemetry event, handed to the worker
#
# Nothing here touches the terminal or the network, so every behaviour is
# tested by feeding keys and events and reading the state.

(import ./keybindings :as kb)
(import ./editor :as editor)
(import ./chat :as chat)
(import ./commands :as commands)
(import ./screens :as screens)
(import ./autocomplete :as autocomplete)
(import ./mention_images :as mention-images)
(import ./width :as width)
# The pickers and settings screens: each registers its screens, slash
# commands and chat-context key actions as it loads.
(import ./model_picker)
(import ./effort_picker)
(import ./sessions_picker)
(import ./heartbeats_picker)
(import ./mcp_view)
(import ./settings_menu)
(import ./tree_selector)
(import ./bash_card :as bash-card)
# The views: each registers its screen, its command and its keys as it loads.
(import ./question :as question)
(import ./side_question :as side-question)
(import ./context_view :as context-view)
(import ./bash_view :as bash-view)
(import ./agents_view :as agents-view)
(import ./usage_view :as usage-view)
(import ./login_view)
(import ./logout_view)
(import ./info_panel)
(import ./session_list)
(import ./session_info)
(import ./profile_command)
(import ./telemetry_command)
(import ./session_file_commands)
(import ./images :as images)
(import ./attention :as attention)
(import ./mouse :as mouse)
(import ./loader :as loader)
(import ./reconnect :as reconnect)
(import ./notices :as notices)
# The chrome's screens and commands (/keys, the ? overview, /copy) register as they load.
(import ./shortcuts)
(import ./clipboard)
(import ./prompt_stash :as prompt-stash)
(import ./history_search)
(import ./new_session)
(import ./transcript_search)
(import ./changes_view)
(import ./image_paste :as image-paste)
(import ./queue_browse :as queue-browse)
(import ./autonomous_command)
(import ./traces_command)
(import ./update_command)

(defn make
  ```A fresh app for launch `info` ({:cwd :model :env :agent-dir :terminal
  :enable-skill-commands}, :terminal the terminal.* settings) with keymap `km` (default: the
  table's defaults).```
  [info &opt km]
  # The image protocol, and the cell size its pictures are scaled to: a
  # sixel terminal that reported no size draws the half-blocks until its
  # answer to the size query arrives (`key`).
  (def env (or (info :env) {}))
  (def image-protocol (when (get-in info [:terminal :showImages] true) (images/protocol env)))
  (def cell (when image-protocol (images/cell-size image-protocol env (info :cell-pixels))))
  (def c (chat/make image-protocol))
  (chat/add c @{:kind :splash :cwd (info :cwd) :model (info :model)})
  @{:info info :keymap (or km (kb/keymap)) :chat c :editor (editor/make)
    :status @{:name nil :model (info :model)} :screens @[] :complete nil
    :connected false :running false :sid nil :attach-seq 0 :switching nil :held @[] :queue nil :todos nil :question nil
    :effects @[] :counters @{} :replaying @{} :exit-armed false :pending @[]
    :image-protocol (if (and image-protocol (nil? cell)) :half-block image-protocol) :cell-pixels cell
    :cell-size-wanted (and image-protocol (nil? cell)) :image-renders @{} :focused true})

(defn- effect [app & e] (array/push (app :effects) (tuple ;e)))

(defn- count-use [app counter] (update-in app [:counters counter] |(inc (or $ 0))))

(defn take-effects
  "The queued effects, oldest first; the queue is left empty."
  [app]
  (def es (array/slice (app :effects)))
  (array/clear (app :effects))
  es)

# ------------------------------------------------------------------
# Keys

(defn- complete-live
  "Keep the slash-command list in step with the editor: shown while the
  first word of a one-line prompt is a slash word with the cursor in it."
  [app]
  (def ed (app :editor))
  (def [word start] (editor/token-at-cursor ed))
  # An `@` word is a fuzzy file search over the folder's index, built once
  # off the paint path (the run loop's :index-files).
  (def mention (string/has-prefix? "@" word))
  (when (and mention (nil? (app :file-index)) (not (app :indexing)))
    (put app :indexing true)
    (effect app :index-files (get-in app [:info :cwd])))
  (def items (cond
               mention (when-let [idx (app :file-index)] (autocomplete/mentions word idx))
               # The session's `skill:` commands complete only while
               # enableSkillCommands is on (default on).
               (and (= 1 (length (ed :lines))) (zero? start))
               (autocomplete/slash word (if (= false (get-in app [:info :enable-skill-commands]))
                                          (filter |(not= "skill" ($ :source)) (or (app :session-commands) []))
                                          (app :session-commands)))))
  (cond
    (and items (not (empty? items)))
    (put app :complete {:kind (if mention :mention :slash) :start start :items items
                        :selected (min (get-in app [:complete :selected] 0) (dec (length items)))})
    (index-of (get-in app [:complete :kind]) [:slash :mention]) (put app :complete nil)))

(defn file-index
  "The folder's file index arrived (`entries`, autocomplete/file-index): an `@` word being typed lists its matches."
  [app entries]
  (put app :file-index entries)
  (put app :indexing nil)
  (complete-live app)
  app)

(defn- path-complete [app]
  (def ed (app :editor))
  (def [word start] (editor/token-at-cursor ed))
  (def info (app :info))
  (def items (autocomplete/paths word (info :cwd) (get-in info [:env "HOME"])))
  (case (length items)
    0 nil
    1 (do (editor/replace-token ed start ((items 0) :value)) (put app :complete nil))
    (let [prefix (autocomplete/common-prefix (map |($ :value) items))]
      (when (> (length prefix) (length word)) (editor/replace-token ed start prefix))
      (put app :complete {:kind :path :start start :items items :selected 0}))))

(defn- run-text
  "Run a submitted line: a slash command, else a prompt to the session (of lane task `kind`, default a prompt)."
  [app text &opt kind]
  # A session's own command (a template or `/skill:name`) is a prompt: the
  # session expands it. A TUI command of the same name wins, as the
  # autocomplete lists it.
  (def line (string/trim text))
  (def own (when (string/has-prefix? "/" line)
             (def name (first (string/split " " (string/slice line 1))))
             (and (nil? (commands/registry name))
                  (find |(= ($ :name) name) (or (app :session-commands) [])))))
  (def c (unless own (commands/parse (string/trim text))))
  (def bang (bash-card/parse-bang text))
  (when (and c (not (c :error))) (effect app :track "agent command used" {:command_name (c :name)}))
  # An open screen with :submit (the /btw pane) takes the lines it wants.
  (def taker (find |($ :submit) (reverse (app :screens))))
  (cond
    (and taker ((taker :submit) taker app text)) nil
    (= bang :bare) (chat/notice (app :chat) "! runs a command: !<command> (!!<command> keeps it out of the context)" :warning)
    # The shortcut counts as it is sent, the run as it settles (`bash_end`).
    bang (do (count-use app :tui_bash_shortcut_count)
           (update app :bangs-sent |(inc (or $ 0)))
           (effect app :call "session.bash" {:command (bang :command) :excludeFromContext (bang :excluded)} :silent))
    (nil? c) (do (chat/add (app :chat) @{:kind :user :text text})
               # A finished todo list leaves the tray as the next turn starts.
               (when (and (app :todos) (not (find |(index-of ($ :status) ["pending" "in_progress"]) (app :todos))))
                 (put app :todos nil))
               (chat/scroll (app :chat) (- (get-in app [:chat :scroll])))
               # One typed while a turn runs waits in the session's queue.
               (when (app :running) (count-use app :tui_input_queued_count))
               (unless (and (app :running) (app :working)) (loader/start app (get app :now-ms 0)))
               (put app :running true)
               # A prompt carrying an `@` mention (its images ride it: src/tui/mention_images.janet).
               (unless (empty? (mention-images/paths text)) (screens/count-use app :tui_mention_pill_count))
               # The pasted images its `[image #N]` markers name ride it.
               (def images (image-paste/marked app text))
               (effect app :prompt text ;(cond (not (empty? images)) [kind images] kind [kind] [])))
    (c :error) (chat/notice (app :chat) (c :error) :error)
    (= (c :local) :quit) (effect app :quit "session_request")
    (c :screen) (screens/open app (c :screen) (c :arg))
    (function? (c :local)) ((c :local) app)
    (c :method) (do (when (= (c :name) "clone") (count-use app :feature_clone_initiated_count))
                  (effect app :call (c :method) (c :params) {:command (c :name)}))))

(defn submit
  ```Send what the editor holds. Before the daemon answers, a submitted line
  waits and runs, in order, once the session is attached. `kind` is the
  lane task a prompt queues as ("follow-up" for the follow-up key); a
  stashed draft comes back into the emptied editor.```
  [app &opt kind]
  (def ed (app :editor))
  (def text (editor/submit-text ed))
  (cond
    # A browsed queued message: the text replaces it (empty deletes it).
    (queue-browse/selected app)
    (queue-browse/apply-edit app text (if (= kind "follow-up") "followUp" "steering"))
    (not (empty? (string/trim text)))
    (do
      (editor/history-add ed (editor/text ed))
      (editor/clear ed)
      (put app :complete nil)
      (if (app :connected)
        (run-text app text kind)
        (array/push (app :pending) text))
      (prompt-stash/restore app))))

# ------------------------------------------------------------------
# The daemon side

(defn- fold-context
  "Show the `contextUsage` that wire payload `d` (a stream event, an attach snapshot) carries in status `st`."
  [st d]
  (when-let [u (d :contextUsage)]
    (put st :context {:tokens (u :tokens) :window (u :contextWindow) :estimated (truthy? (u :estimated))})))

(defn event
  "Fold one stream event's wire payload into the app."
  [app d]
  # The /btw pane's commands (transient) are the pane's, never the chat's.
  (if (d :transient) (side-question/fold-bash app d) (chat/apply-event (app :chat) d))
  # The live line under the chat, and the run's summary row (src/tui/loader.janet).
  (unless (d :transient) (loader/fold app d))
  (attention/on-event app d)
  (def st (app :status))
  # The context reading rides a reply's updates (an estimate) and every
  # conversation row's end (its settled reading).
  (fold-context st d)
  (case (d :type)
    "agent_end" (do (put app :running false) (effect app :call "session.usage" {} :usage))
    "model_changed" (do (put st :model (d :model)) (put st :effort (d :thinkingLevel)))
    "queue_update" (do (put app :queue (d :queue)) (queue-browse/refresh app))
    "todo_update" (put app :todos (d :items))
    # A settled cell its card titles as bash reports its bash share.
    "tool_execution_end" (when-let [e (find |(and (= ($ :kind) :call) (= ($ :id) (d :toolCallId))) (reverse (get-in app [:chat :entries])))
                                    b (chat/bash-outline (string/trimr (or (e :code) "")))]
                           (effect app :track "tui ipython bash rendered" {:bash_lines (b :lines) :cell_lines (b :cell-lines) :count (b :count)}))
    "bash_start" (put app :bash-running true)
    "bash_end" (do (put app :bash-running false)
                 (when (pos? (get app :bangs-sent 0))
                   (update app :bangs-sent dec)
                   (count-use app :tui_bash_bang_count)))
    "question_open"
    (if-let [open (find |(= (get-in $ [:question :questionId]) (d :questionId)) (get app :screens []))]
      # The open question again: a draft restarted its countdown.
      (put (open :question) :expiresAt (d :expiresAt))
      (do (put app :question d) (screens/open app "question" (merge d))))
    "question_closed" (do (put app :question nil)
                        (screens/close-named app "question" |(= (get-in $ [:question :questionId]) (d :questionId))))
    "session_crashed" (effect app :track "tui crash notice" {:kind "session_crashed"})
    "session_recovered" (effect app :track "tui crash notice" {:kind "session_recovered"})
    "session_failed" (effect app :track "tui crash notice" {:kind "session_failed"})
    nil)
  app)

(defn- stream-of [sid] (string "agent/" sid "/stream"))

(def- fault-topics ["crashed" "recovered" "failed"])
(def- fault-subs (map |(string "faults/" $) fault-topics))

(defn stream-event
  ```One event from the daemon's connection ({:event topic :data payload}):
  the attached session's stream events past what its snapshot holds are
  folded in (an event the session does not number, the interaction hub's
  question, always is); those of a session being switched to are held until its
  snapshot; anything else (another session's, the subscription's backfilled
  marker) is dropped.```
  [app e]
  (def d (e :data))
  # The newest stored event this window saw: a reattach replays after it.
  (when (pos? (get e :seq 0)) (put app :last-seq (max (get app :last-seq 0) (e :seq))))
  (cond
    # The session's stored fault topics: the stream carries a fault live, so
    # only a reattach's replay (what a subscription sends before its
    # backfilled marker) is folded.
    (index-of (e :sub) fault-subs)
    (if (= (e :event) "backfilled")
      (do (put (app :replaying) (e :sub) nil)
        (put app :last-seq (max (get app :last-seq 0) (get e :through_seq 0))))
      (when-let [_ (get-in app [:replaying (e :sub)])
                 f (reconnect/fault-event (app :sid) (e :event) d)]
        (event app f)))
    (nil? d) nil
    (= (e :event) (string "agent/" (app :sid) "/side_question")) (side-question/fold-event app d)
    (index-of (e :event) ["runtime/roster" "runtime/traffic"]) (agents-view/fold-feed app (e :event) d)
    (and (app :switching) (= (e :event) (stream-of (app :switching)))) (array/push (app :held) d)
    (and (= (e :event) (stream-of (app :sid))) (> (get d :sequence math/inf) (app :attach-seq))) (event app d))
  app)

(defn attach
  ```The session is connected: `snap` is its attach snapshot (the rows so
  far, its model, effort, usage, whether a turn is running and the last
  stream event it holds). Attaching the session a switch (a fork) named
  starts its chat over from the snapshot, then folds the events held
  meanwhile that the snapshot does not hold (a switch to the same session,
  after a tree move, re-reads it the same way).```
  [app sid snap]
  (def switched (= sid (app :switching)))
  (def moved (not= sid (app :sid)))
  (when switched
    (put app :chat (chat/make (app :image-protocol)))
    (chat/add (app :chat) @{:kind :splash :cwd (get-in app [:info :cwd]) :model (get-in app [:info :model])}))
  (put app :connected true)
  (put app :sid sid)
  (put app :attach-seq (get snap :lastEventSequence 0))
  (def st (app :status))
  (put st :name (or (get snap :name) (get-in app [:info :name])))
  (when (snap :model) (put st :model (snap :model)))
  (when (snap :thinkingLevel) (put st :effort (snap :thinkingLevel)))
  # The settled reading of the session's context (pa-tui snapshot's
  # `state.contextUsage`), so the tray shows it before the next row ends.
  (fold-context st snap)
  (put app :running (truthy? (snap :isStreaming)))
  # A run the snapshot says is working shows its live line from now.
  (if (app :running) (unless (app :working) (loader/start app (get app :now-ms 0))) (put app :working nil))
  (put app :queue (snap :queue))
  (put app :todos (snap :todos))
  (when-let [rows (snap :messages)] (chat/load-messages (app :chat) rows))
  # Older rows than the snapshot's page exist: the chat holds part of the
  # session (pa-tui `LoadedHistory::Partial`), which the changes panel says.
  (put app :history-partial (truthy? (snap :hasMore)))
  (when switched
    (when moved (chat/notice (app :chat) (string "now in " sid) :text))
    # What the move that asked for the switch has to tell (a tree move's files).
    (each [text kind] (or (app :switch-notices) []) (chat/notice (app :chat) text kind))
    (put app :switch-notices nil)
    (put app :switching nil)
    (each d (app :held) (stream-event app {:event (stream-of sid) :data d}))
    (array/clear (app :held)))
  (effect app :call "session.usage" {} :usage)
  (effect app :call "session.commands" {} :commands)
  # The views' feeds, and the kernel's questions: this client answers them.
  (each topic [(string "agent/" sid "/side_question") "runtime/roster" "runtime/traffic"]
    (effect app :call "subscribe" {:topic topic} :silent))
  # The stored fault topics, from now, or after the last stored event seen
  # when a reattach replays what the window missed.
  (def from (app :replay-from))
  (put app :replay-from nil)
  (each t fault-topics
    (def sub (string "faults/" t))
    (when from (put (app :replaying) sub true))
    (effect app :call "subscribe" {:topic (string "agent/" sid "/" t) :sub sub :since (if from {:after from} "now")} :silent))
  # A question opened before this attach (or while the window was away) is
  # in the answer: the panel shows it.
  (effect app :call "session.attach" {:userQuestions true}
          {:on-reply (fn [app ok r]
                       (when-let [_ ok q (get r :question) _ (nil? (app :question))]
                         (event app (merge q {:type "question_open"}))))})
  (each text (app :pending) (run-text app text))
  (array/clear (app :pending))
  app)

(defn lose-connection
  ```The daemon's connection ended (unannounced, or announced by a stop or
  an update's restart): the window keeps its chat and editor and waits for
  a reattach; what is submitted meanwhile runs once reattached. `row` is
  the [text role] the chat shows for it (the lost connection's by
  default).```
  [app &opt row]
  (put app :connected false)
  (put app :reconnecting true)
  (put app :running false)
  (put app :bash-running false)
  # A question still open is shown again by the reattach's answer.
  (put app :question nil)
  (screens/close-named app "question")
  (chat/notice (app :chat) ;(or row [reconnect/lost-note :warning]))
  app)

(defn reattach
  ```A lost connection is back: `snap` is the session's attach snapshot on the
  new connection, `welcome` the daemon's, `client-version` this window's,
  `lost-at` and `now` wall-clock seconds. The chat starts over from the
  snapshot (the faults the window missed are replayed into it after,
  src/tui/reconnect.janet), then says it reconnected, how the daemon died,
  and the fault found on the session; the prompts submitted meanwhile run
  after.```
  [app sid snap welcome client-version lost-at now]
  (def waiting (array/slice (app :pending)))
  (array/clear (app :pending))
  (put app :reconnecting nil)
  (put app :switching sid)
  (put app :replay-from (get app :last-seq 0))
  (attach app sid snap)
  (def c (app :chat))
  (chat/notice c ;(reconnect/banner (welcome :version) client-version))
  (when-let [rec (welcome :lastDeath)
             row (notices/daemon-death-row rec nil)]
    (chat/notice c ;row)
    (effect app :track "tui crash notice" {:kind "daemon_death"}))
  (when-let [row (reconnect/crash-row (snap :lastCrash) lost-at now)]
    (chat/notice c ;row)
    (effect app :track "tui crash notice" {:kind "session_last_crash"}))
  (each text waiting (run-text app text))
  app)

(defn reply
  ```A daemon call's answer: `tag` is the call's, `ok` whether it answered
  or raised, `r` the answer or the error. A tag with :on-reply (a screen's
  call, screens/call) hands all three to that function instead.```
  [app tag ok r]
  (def c (app :chat))
  (def st (app :status))
  (cond
    (and (dictionary? tag) (tag :on-reply)) ((tag :on-reply) app ok r)
    # A screen's call answers that screen (gone: nothing to show).
    (and (dictionary? tag) (tag :screen))
    (when-let [s (screens/named app (tag :screen))] ((s :reply) s app tag ok r))
    (not ok) (do (when (and (dictionary? tag) (= (tag :command) "clone")) (count-use app :feature_clone_failed_count))
               (chat/notice c (string "error: " r) :error))
    (= tag :usage) (put st :cost (get r :cost))
    (= tag :commands) (put app :session-commands (r :commands))
    (= tag :effort) (when r (put st :effort (r :level)))
    (= tag :silent) nil
    (dictionary? tag)
    (let [name (tag :command)]
      (case name
        "clone" (do
                 # The session left behind no longer asks this client: it
                 # detaches (its questions settle as no_user) and its panel goes.
                 (effect app :call "session.detach" {} :silent)
                 (put app :question nil)
                 (screens/close-named app "question")
                 (count-use app :feature_clone_completed_count)
                 (screens/switch-to app (r :id)))
        "abort" (do (put app :running false) (effect app :call "session.resume" {} :silent))
        nil)
      (when-let [f (get-in commands/registry [name :on-reply])] (f app r))
      (chat/notice c (commands/render-answer name r) :text)))
  app)

(defn- navigated
  "Send `tui transcript navigation` for `action` the first time it happens in the run."
  [app action]
  (unless (get-in app [:navigation-reported action])
    (put-in app [:navigation-reported action] true)
    (effect app :track "tui transcript navigation" {:action action})))

(defn- scroll-by [app n]
  (chat/scroll (app :chat) n)
  (count-use app :tui_scroll_count))

(defn key
  "Handle one decoded key (src/tui/keys.janet)."
  [app k]
  # Any key but a second Ctrl+C disarms the exit.
  (put app :was-armed (app :exit-armed))
  (put app :exit-armed false)
  (def km (app :keymap))
  (def complete (app :complete))
  (cond
    # A mouse or focus report reaches the chrome even under a screen; a key
    # the screen passes on (:pass) goes on to the chat's handling.
    (and (screens/top app) (not (and (dictionary? k) (or (k :mouse) (has-key? k :focus) (k :cell-pixels))))
         (screens/key app k)) nil
    # The terminal's cell size: a sixel terminal draws its pictures from now on.
    (and (dictionary? k) (k :cell-pixels))
    (when (app :cell-size-wanted)
      (put app :cell-size-wanted nil)
      (put app :cell-pixels (k :cell-pixels))
      (put app :image-protocol :sixel)
      (put app :image-renders @{}))
    # A pasted (dragged-in) image file's path attaches the image (src/tui/image_paste.janet).
    (and (dictionary? k) (k :paste))
    (if-let [p (image-paste/path-of (k :paste) (get-in app [:info :env "HOME"]))]
      (effect app :paste-image p)
      (do (editor/paste (app :editor) (k :paste)) (complete-live app)))
    (and (dictionary? k) (k :mouse))
    (case (k :mouse) :wheel-up (scroll-by app 3) :wheel-down (scroll-by app -3) (mouse/click app k))
    (and (dictionary? k) (has-key? k :focus)) (put app :focused (k :focus))
    (and complete (kb/bound? km "tui.select.up" k))
    (put complete :selected (max 0 (dec (complete :selected))))
    (and complete (kb/bound? km "tui.select.down" k))
    (put complete :selected (min (dec (length (complete :items))) (inc (complete :selected))))
    (and complete (= k "escape")) (put app :complete nil)
    (and complete (or (kb/bound? km "tui.input.tab" k)
                      (and (kb/bound? km "tui.select.confirm" k)
                           # Enter on a command typed out in full runs it.
                           (not= ((get (complete :items) (complete :selected)) :value)
                                 (string (first (editor/token-at-cursor (app :editor))) " ")))))
    (let [{:start start :items items :selected sel} complete
          item (items sel)]
      (editor/replace-token (app :editor) start (item :value))
      (count-use app (if (= (complete :kind) :mention) :tui_mention_pill_count :tui_slash_accept_count))
      (put app :complete nil)
      # A directory completes to itself and lists what is inside it next.
      (when (string/has-suffix? "/" (item :value))
        (case (complete :kind) :path (path-complete app) :mention (complete-live app))))
    # The character after a jump key (Ctrl+] or Ctrl+Alt+]) is where to jump.
    (and (get-in app [:editor :jump]) (string? k) (= 1 (length (width/graphemes k))))
    (let [ed (app :editor) dir (ed :jump)]
      (put ed :jump nil)
      (editor/jump ed dir k))
    (do
      # The keybinding actions bound to `k`, in the chat (no screen open);
      # the first that applies here takes the key.
      (def ed (app :editor))
      (put ed :jump nil)
      (put ed :terminal-rows (get app :rows 24))
      (def page (max 1 (- (get app :rows 24) 8)))
      (var done false)
      (each id (get-in km [:by-key k] [])
        (when (case id
            "tui.input.submit" (do (submit app) true)
            # Alt+Enter queues the draft behind the running turn as a follow-up.
            "app.message.followUp" (do (submit app (when (or (app :running) (queue-browse/selected app)) "follow-up")) true)
            "tui.input.tab" (do (path-complete app) true)
            # A selection is copied, not cut, by the copy keys; the cut key
            # takes it out of the editor too.
            "tui.editor.copySelection" (if-let [t (editor/selected-text ed)]
                                         (do (clipboard/copy app t) (count-use app :tui_selection_count) true)
                                         false)
            "tui.editor.cutSelection" (if-let [t (editor/cut-selection ed)]
                                        (do (clipboard/copy app t) (count-use app :tui_selection_count) true)
                                        false)
            # Ctrl+C with text selected copies it; otherwise it is app.clear's.
            "tui.input.copy" (if (editor/selection ed)
                               (do (clipboard/copy app (editor/selected-text ed))
                                 (put ed :anchor nil)
                                 (count-use app :tui_selection_count)
                                 true)
                               false)
            # app.clear's ladder without its draft clear and exit (pa-tui).
            "app.interrupt" (do (cond (app :running) (effect app :abort)
                                      (app :bash-running) (effect app :call "session.abort_bash" {} :silent))
                              true)
            "app.clear" (do (cond
                              (app :running) (effect app :abort)
                              # A running `!` command stops before the editor clears.
                              (app :bash-running) (effect app :call "session.abort_bash" {} :silent)
                              (not (editor/empty-text? ed)) (editor/clear ed)
                              (app :was-armed) (effect app :quit "ctrl_c_twice")
                              (put app :exit-armed true))
                          true)
            # Esc while a tree move summarizes the branch it leaves aborts the summary.
            "app.input.clear" (do (cond (app :summarizing) (effect app :call "session.abort_branch_summary" {} :silent)
                                        (app :running) (do
                                                         # Aborting dispatches the parked messages at once (the strip says so).
                                                         (unless (empty? [;(get-in app [:queue :steering] []) ;(get-in app [:queue :followUp] [])])
                                                           (count-use app :tui_queue_dispatch_count))
                                                         (effect app :abort))
                                        (editor/clear ed))
                                true)
            "app.exit" (if (editor/empty-text? ed) (do (effect app :quit "ctrl_d") true) false)
            "app.editor.external" (do (effect app :external-editor) true)
            "app.suspend" (do (effect app :suspend) true)
            "app.shortcuts.open" (if (editor/empty-text? ed) (do (screens/open app "shortcuts") true) false)
            "app.thinking.cycle" (do (when (app :connected) (effect app :call "session.cycle_effort" {} :effort)) true)
            "app.tools.expand" (do (update (app :chat) :expanded not) (chat/reset-blocks (app :chat)) true)
            "app.todos.toggle" (if (app :todos)
                                 (do (update app :todos-expanded not)
                                   (update-in app [:question-counts :todo_tray_toggle_count] |(inc (or $ 0)))
                                   true)
                                 false)
            "app.context.open" (if (app :connected) (do (screens/open app "context") true) false)
            "app.subagents.focus" (if (app :connected)
                                    (do (count-use app :tui_subagents_open_count) (screens/open app "agents") true)
                                    false)
            "tui.viewport.pageUp" (do (scroll-by app page) true)
            "tui.viewport.pageDown" (do (scroll-by app (- page)) true)
            "tui.viewport.top" (do (scroll-by app 1000000) true)
            "tui.viewport.follow" (do (when (and (pos? (get-in app [:chat :scroll])) (pos? (get-in app [:chat :unseen] 0)))
                                        (navigated app "follow_new_output"))
                                    (chat/scroll (app :chat) (- (get-in app [:chat :scroll]))) true)
            "tui.viewport.previousPrompt" (do (chat/jump-prompt (app :chat) :previous) (navigated app "previous_prompt") true)
            "tui.viewport.nextPrompt" (do (chat/jump-prompt (app :chat) :next) (navigated app "next_prompt") true)
            (if-let [f (screens/actions id)]
              (f app)
              (if (or (string/has-prefix? "tui.editor." id) (= id "tui.input.newLine"))
                # Stepping into the prompt history recalls an earlier draft.
                (let [browsing (ed :hindex)
                      took (editor/act ed id)]
                  (when (and (nil? browsing) (ed :hindex)) (count-use app :tui_draft_recall_count))
                  took)
                false)))
          (set done true) (break)))
      # A typed character no action took goes into the editor.
      (when (and (not done) (string? k) (= 1 (length (width/graphemes k))))
        (editor/insert (app :editor) k))
      (complete-live app)))
  app)
