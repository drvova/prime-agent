# The TUI's state and what changes it (pa-tui `interactive.rs`,
# `session_ui.rs`): keys, the stream's wire events and the daemon's replies
# come in; the app changes its state and queues effects for the run loop
# (src/tui.janet), which performs them off the paint path:
#
#   [:call method params tag]  a daemon call; its answer comes back to `reply`
#   [:prompt text]             send a prompt to the session
#   [:abort]                   abort the running turn (and resume the lane)
#   [:switch sid]              follow session `sid` instead: subscribe to its
#                              stream, take its snapshot, `attach` it
#   [:external-editor]         hand the terminal to $VISUAL/$EDITOR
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
(import ./width :as width)
(import ./images :as images)
(import ./attention :as attention)
(import ./mouse :as mouse)
# The chrome's screens and commands (/keys, the ? overview, /copy) register as they load.
(import ./shortcuts)
(import ./clipboard)

(defn make
  ```A fresh app for launch `info` ({:cwd :model :env :agent-dir :terminal},
  :terminal the terminal.* settings) with keymap `km` (default: the
  table's defaults).```
  [info &opt km]
  (def image-protocol (when (get-in info [:terminal :showImages] true) (images/protocol (or (info :env) {}))))
  (def c (chat/make image-protocol))
  (chat/add c @{:kind :splash :cwd (info :cwd) :model (info :model)})
  @{:info info :keymap (or km (kb/keymap)) :chat c :editor (editor/make)
    :status @{:name nil :model (info :model)} :screens @[] :complete nil
    :connected false :running false :sid nil :attach-seq 0 :switching nil :held @[] :queue nil :todos nil :question nil
    :effects @[] :counters @{} :exit-armed false :pending @[] :image-protocol image-protocol :focused true})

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
  (def items (when (and (= 1 (length (ed :lines))) (zero? start)) (autocomplete/slash word)))
  (cond
    items (put app :complete {:kind :slash :start 0 :items items
                              :selected (min (get-in app [:complete :selected] 0) (dec (length items)))})
    (= :slash (get-in app [:complete :kind])) (put app :complete nil)))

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
  "Run a submitted line: a slash command, else a prompt to the session."
  [app text]
  (def c (commands/parse (string/trim text)))
  (when (and c (not (c :error))) (effect app :track "agent command used" {:command_name (c :name)}))
  (cond
    (nil? c) (do (chat/add (app :chat) @{:kind :user :text text})
               (chat/scroll (app :chat) (- (get-in app [:chat :scroll])))
               (put app :running true)
               (effect app :prompt text))
    (c :error) (chat/notice (app :chat) (c :error) :error)
    (= (c :local) :quit) (effect app :quit "session_request")
    (c :screen) (screens/open app (c :screen) (c :arg))
    (function? (c :local)) ((c :local) app)
    (c :method) (effect app :call (c :method) (c :params) {:command (c :name)})))

(defn submit
  ```Send what the editor holds. Before the daemon answers, a submitted line
  waits and runs, in order, once the session is attached.```
  [app]
  (def ed (app :editor))
  (def text (editor/submit-text ed))
  (unless (empty? (string/trim text))
    (editor/history-add ed (editor/text ed))
    (editor/clear ed)
    (put app :complete nil)
    (if (app :connected)
      (run-text app text)
      (array/push (app :pending) text))))

# ------------------------------------------------------------------
# The daemon side

(defn event
  "Fold one stream event's wire payload into the app."
  [app d]
  (chat/apply-event (app :chat) d)
  (attention/on-event app d)
  (def st (app :status))
  (case (d :type)
    "text" (when-let [u (d :contextUsage)]
             (put st :context {:tokens (u :tokens) :window (u :contextWindow) :estimated true}))
    "turn_end" (do (put app :running false) (effect app :call "session.usage" {} :usage))
    "model_changed" (do (put st :model (d :model)) (put st :effort (d :thinkingLevel)))
    "queue_update" (put app :queue (d :queue))
    "todo_update" (put app :todos (d :items))
    "question_open" (put app :question d)
    "question_closed" (put app :question nil)
    "session_crashed" (effect app :track "tui crash notice" {:kind "session_crashed"})
    "session_recovered" (effect app :track "tui crash notice" {:kind "session_recovered"})
    "session_failed" (effect app :track "tui crash notice" {:kind "session_failed"})
    nil)
  app)

(defn- stream-of [sid] (string "agent/" sid "/stream"))

(defn stream-event
  ```One event from the daemon's connection ({:event topic :data payload}):
  the attached session's stream events past what its snapshot holds are
  folded in (an event the session does not number, the interaction hub's
  question, always is); those of a session being switched to are held until its
  snapshot; anything else (another session's, the subscription's backfilled
  marker) is dropped.```
  [app e]
  (def d (e :data))
  (cond
    (nil? d) nil
    (and (app :switching) (= (e :event) (stream-of (app :switching)))) (array/push (app :held) d)
    (and (= (e :event) (stream-of (app :sid))) (> (get d :sequence math/inf) (app :attach-seq))) (event app d))
  app)

(defn attach
  ```The session is connected: `snap` is its attach snapshot (the rows so
  far, its model, effort, usage, whether a turn is running and the last
  stream event it holds). Attaching the session a switch (a fork) named
  starts its chat over from the snapshot, then folds the events held
  meanwhile that the snapshot does not hold.```
  [app sid snap]
  (def switched (= sid (app :switching)))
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
  (put app :running (truthy? (snap :isStreaming)))
  (put app :queue (snap :queue))
  (put app :todos (snap :todos))
  (when-let [rows (snap :messages)] (chat/load-messages (app :chat) rows))
  (when switched
    (chat/notice (app :chat) (string "now in " sid) :text)
    (put app :switching nil)
    (each d (app :held) (stream-event app {:event (stream-of sid) :data d}))
    (array/clear (app :held)))
  (effect app :call "session.usage" {} :usage)
  (each text (app :pending) (run-text app text))
  (array/clear (app :pending))
  app)

(defn reply
  ```A daemon call's answer: `tag` is the call's, `ok` whether it answered
  or raised, `r` the answer or the error.```
  [app tag ok r]
  (def c (app :chat))
  (def st (app :status))
  (cond
    (not ok) (chat/notice c (string "error: " r) :error)
    (= tag :usage) (put st :cost (get r :cost))
    (= tag :effort) (when r (put st :effort (r :level)))
    (= tag :silent) nil
    (dictionary? tag)
    (let [name (tag :command)]
      (case name
        "fork" (do (put app :switching (r :id)) (effect app :switch (r :id)))
        "abort" (do (put app :running false) (effect app :call "session.resume" {} :silent))
        "model" (put st :model r)
        nil)
      (chat/notice c (commands/render-answer name r) :text)))
  app)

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
    # A mouse or focus report reaches the chrome even under a screen.
    (and (screens/top app) (not (and (dictionary? k) (or (k :mouse) (has-key? k :focus))))) (screens/key app k)
    (and (dictionary? k) (k :paste)) (do (editor/paste (app :editor) (k :paste)) (complete-live app))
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
      (count-use app :tui_slash_accept_count)
      (put app :complete nil)
      # A directory completes to itself and lists what is inside it next.
      (when (and (= (complete :kind) :path) (string/has-suffix? "/" (item :value))) (path-complete app)))
    (do
      # The keybinding actions bound to `k`, in the chat (no screen open);
      # the first that applies here takes the key.
      (def ed (app :editor))
      (def page (max 1 (- (get app :rows 24) 8)))
      (var done false)
      (each id (get-in km [:by-key k] [])
        (when (case id
            "tui.input.submit" (do (submit app) true)
            "tui.input.tab" (do (path-complete app) true)
            "app.clear" (do (cond
                              (app :running) (effect app :abort)
                              (not (editor/empty-text? ed)) (editor/clear ed)
                              (app :was-armed) (effect app :quit "ctrl_c_twice")
                              (put app :exit-armed true))
                          true)
            "app.input.clear" (do (if (app :running) (effect app :abort) (editor/clear ed)) true)
            "app.exit" (if (editor/empty-text? ed) (do (effect app :quit "ctrl_d") true) false)
            "app.editor.external" (do (effect app :external-editor) true)
            "app.shortcuts.open" (if (editor/empty-text? ed) (do (screens/open app "shortcuts") true) false)
            "app.thinking.cycle" (do (when (app :connected) (effect app :call "session.cycle_effort" {} :effort)) true)
            "app.tools.expand" (do (update (app :chat) :expanded not) true)
            "tui.viewport.pageUp" (do (scroll-by app page) true)
            "tui.viewport.pageDown" (do (scroll-by app (- page)) true)
            "tui.viewport.top" (do (scroll-by app 1000000) true)
            "tui.viewport.follow" (do (chat/scroll (app :chat) (- (get-in app [:chat :scroll]))) true)
            (if (or (string/has-prefix? "tui.editor." id) (= id "tui.input.newLine"))
              (editor/act ed id)
              false))
          (set done true) (break)))
      # A typed character no action took goes into the editor.
      (when (and (not done) (string? k) (= 1 (length (width/graphemes k))))
        (editor/insert (app :editor) k))
      (complete-live app)))
  app)
