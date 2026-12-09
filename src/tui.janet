# The terminal UI (pa-tui): a daemon client that renders a session from its
# stream's wire events. It never links the session engine; it speaks the
# daemon's wire (src/runtime/wire.janet, rpc.janet), attaches with
# `session.snapshot` (src/runtime/snapshot.janet) and follows
# `agent/<id>/stream`.
#
# Modules (src/tui/), each owning one concern:
#   width            column widths, clusters, clean-up, truncation, wrapping
#   theme            role names -> SGR parameters (everything paints a role)
#   screen           the screen model and its diff against the terminal
#   keys             terminal bytes -> keys, pastes and mouse reports
#   keybindings      THE keybinding table: action id -> default keys
#   editor           the multi-line prompt editor
#   autocomplete     slash-command and path suggestions
#   external_editor  the $VISUAL/$EDITOR handoff
#   highlight        the plain code highlighter
#   markdown         markdown -> styled lines
#   chat             the chat's rows from wire events, and its window
#   status           the top bar and the tray (model, effort, context, spend)
#   commands         THE slash-command table
#   screens          THE screen registry (overlays and pickers), the picker
#   model_picker     /model: the catalog, scope, sort, effort, favorites
#   effort_picker    /effort: the thinking level
#   sessions_picker  /resume: resume, fork, rename, delete saved sessions
#   heartbeats_picker /heartbeats: pause, resume, stop a heartbeat
#   settings_menu    /settings: the daemon's setting switches
#   tree_selector    /tree (navigate the session tree), /fork (fork selector)
#   app              the state and what keys, events and replies do to it
#   layout           where everything goes on a frame
#   todo_panel       the todo tray docked above the editor
#   bash_card        the user's `!` commands and their cards in the chat
#   question         the kernel's `ask` panel
#   side_question    `/btw` side questions
#   context_view     the context window (`/context`)
#   bash_view        the kernel's jobs and the persistent shells (`/bash`)
#   agents_view      the session's family, its traffic and controls (`/agents`)
#
# Extension points:
#   - A screen (overlay or picker): `(screens/register "name" (fn [app arg]
#     screen))` in src/tui/screens.janet or a module of its own imported
#     by it; open it from a command (`{:screen "name"}`) or a key
#     (`screens/open`). `screens/picker` builds a filtered list. A screen
#     module is imported by src/tui/app.janet (it cannot import app); it
#     reaches the daemon with `screens/call` (the answer comes back to its
#     own function) and the run loop with `screens/effect`.
#   - A chat-context key a screen module owns: `kb/define` its action and
#     put its handler in `screens/actions` (app/key consults it).
#   - A key: add the action to `keybindings/definitions` (or call
#     `keybindings/define`) and handle its id in `app/handle-action` (chat
#     context) or in the screen's :key; never match a raw key, so the
#     user's keybindings.json rebinds it everywhere.
#   - A slash command: `commands/define`; its :to returns a daemon call, a
#     local action or a screen to open, its :render formats the answer.
#   - A stream event: fold it in `chat/apply-event` (rows) and `app/event`
#     (state).
#
# Paint latency: the first frame is drawn before the daemon is connected
# (on its own fiber), and nothing a frame waits on touches the network, the
# disk or telemetry: daemon calls run on fibers of their own and come back
# as messages.

(import ./telemetry :as tm)
(import ./tui/keys :as keys)
(import ./tui/keybindings :as kb)
(import ./tui/screen :as screen)
(import ./tui/layout :as layout)
(import ./tui/app :as app)
(import ./tui/chat :as chat)
(import ./tui/editor :as editor)
(import ./tui/external_editor :as external-editor)

(def- enter-modes "\e[?1049h\e[?2004h\e[?1000h\e[?1006h")
(def- leave-modes "\e[?1000l\e[?1006l\e[?2004l\e[?25h\e[?1049l")

(defn run
  ```Run the TUI. `connect` returns a daemon client (called on a background
  fiber after first paint); `info` is {:cwd :model :session :env :script
  :agent-dir :telemetry}, :telemetry the launch's telemetry client (never
  waited on while the TUI starts or runs; given a bounded last delivery at
  exit).```
  [connect info &named tty-lib]
  (def started (os/clock :monotonic))
  (def telemetry (info :telemetry))
  (defn track [name props] (when telemetry (tm/track telemetry name props)))
  (defn ms-since [t] (math/round (* 1000 (- (os/clock :monotonic) t))))
  (def out stdout)
  (defn write [s] (unless (empty? s) (file/write out s) (file/flush out)))
  (def raw? (and tty-lib ((tty-lib "isatty") 0)))
  (defn size [] (or (and tty-lib ((tty-lib "isatty") 1) ((tty-lib "size") 1)) [80 24]))
  (def overrides (if (info :agent-dir) (kb/load-user (info :agent-dir)) {:overrides {} :dropped []}))
  (def a (app/make info (kb/keymap (overrides :overrides))))
  (unless (empty? (overrides :dropped))
    (chat/notice (a :chat) (string "keybindings.json: ignored " (string/join (overrides :dropped) ", ")) :warning))
  (var shown nil)
  (defn paint []
    (def [cols rows] (size))
    (def next (layout/frame a cols rows))
    (write (screen/diff shown next))
    (set shown next))
  # First paint: before raw mode settles and before any connection.
  (when raw? ((tty-lib "raw") 0))
  (write enter-modes)
  (paint)
  (def inbox (ev/chan 256))
  # Every fiber the TUI starts reports its end here: an error in one ends the
  # TUI with that error instead of leaving it waiting for what never comes.
  (def tasks (ev/chan 64))
  (ev/go (fn []
           (forever
             (def [status f] (ev/take tasks))
             (when (= status :error) (ev/give inbox [:task-failed (fiber/last-value f)]))))
         nil (ev/chan 1))
  (var client nil)
  # The daemon: connect, open or create the session, follow its stream, attach.
  (ev/go (fn []
           (def [ok c] (protect (connect)))
           (if (not ok)
             (ev/give inbox [:connect-failed c])
             (let [call (c :call)
                   attach-started (os/clock :monotonic)
                   [ok2 r] (protect
                             (let [sid (if (info :session)
                                         ((call "session.open" {:id (info :session) :env (info :env)}) :id)
                                         ((call "session.create" {:cwd (info :cwd) :model (info :model) :env (info :env)
                                                                  :script (info :script)}) :id))]
                               (call "subscribe" {:topic (string "agent/" sid "/stream")})
                               [sid (call "session.snapshot" {:id sid :shape "attach"})]))]
               (if (not ok2)
                 (ev/give inbox [:connect-failed r])
                 (do
                   # The launch's startup events, handed to the worker: nothing here waits on delivery.
                   (def kind (if (info :session) "resumed" "cold"))
                   (track "agent startup stage" {:stage "session_attach" :outcome "completed" :startup_kind kind
                                                 :duration_ms (ms-since attach-started) :timing_scope "system_work"})
                   (track "startup" {:duration_ms (ms-since started) :phase_timings {:daemon_ready (ms-since started)}
                                     :execution_mode "interactive"})
                   (track "agent startup stage" {:stage "ui_ready" :outcome "completed" :startup_kind kind
                                                 :duration_ms (ms-since started) :timing_scope "system_work"})
                   (when telemetry (tm/flush-now telemetry))
                   (ev/give inbox [:connected c (r 0) (r 1)])
                   (forever
                     (def e (ev/take (c :events)))
                     (unless e (ev/give inbox [:closed]) (break))
                     (ev/give inbox [:event e])))))))
         nil tasks)
  # Keys.
  (def input (os/open "/dev/stdin" :r))
  (ev/go (fn []
           (def d (keys/decoder))
           (forever
             (def bytes (ev/read input 4096))
             (unless bytes (ev/give inbox [:eof]) (break))
             (ev/give inbox [:keys (keys/decode d bytes)])))
         nil tasks)
  # Resizes.
  (when (and tty-lib raw?)
    (def [rd wr] (os/pipe))
    ((tty-lib "on-resize") wr)
    (ev/go (fn [] (while (ev/read rd 64) (ev/give inbox [:resize]))) nil tasks))
  (var quit nil)
  (var failure nil)
  (defn call-async [method params tag]
    (def c client)
    (def sid (a :sid))
    (ev/go (fn []
             # A call that names a session (the sessions picker's) keeps it.
             (def [ok r] (protect ((c :call) method (merge {:id sid} params))))
             (ev/give inbox [:reply tag ok r]))
           nil tasks))
  (defn perform [e]
    (match e
      [:call method params tag] (when client (call-async method params tag))
      [:prompt text] (call-async "session.prompt" {:text text} :silent)
      [:abort] (when client
                 (def c client)
                 (def sid (a :sid))
                 (ev/go (fn []
                          (def [ok r] (protect (do ((c :call) "session.abort" {:id sid})
                                                 ((c :call) "session.resume" {:id sid}))))
                          (ev/give inbox [:reply :silent ok r])
                          (ev/give inbox [:aborted]))
                        nil tasks))
      [:switch sid] (let [c client
                          old (a :sid)]
                      (ev/go (fn []
                               # A saved session (one the sessions picker resumes) is opened first.
                               (def [ok r] (protect (do ((c :call) "session.open" {:id sid :env (info :env)})
                                                      ((c :call) "unsubscribe" {:topic (string "agent/" old "/stream")})
                                                      ((c :call) "subscribe" {:topic (string "agent/" sid "/stream")})
                                                      ((c :call) "session.snapshot" {:id sid :shape "attach"}))))
                               (ev/give inbox (if ok [:connected c sid r] [:reply :silent ok r])))
                             nil tasks))
      [:external-editor]
      (if-let [cmd (external-editor/command (or (info :env) {}))]
        (do
          (write leave-modes)
          (when raw? ((tty-lib "restore") 0))
          (def [ok r] (protect (external-editor/edit cmd (editor/text (a :editor)) :env (info :env))))
          (when raw? ((tty-lib "raw") 0))
          (write enter-modes)
          (set shown nil)
          (update-in a [:counters :tui_external_editor_count] |(inc (or $ 0)))
          (cond (not ok) (chat/notice (a :chat) (string "external editor: " r) :error)
                (string? r) (editor/set-text (a :editor) r)))
        (chat/notice (a :chat) "no external editor: set $VISUAL or $EDITOR" :warning))
      [:quit reason] (set quit reason)
      [:track name props] (track name props)))
  (defn handle [msg]
    (match msg
      [:keys ks] (each k ks (app/key a k))
      [:event e] (app/stream-event a e)
      [:reply tag ok r] (app/reply a tag ok r)
      [:aborted] (put a :running false)
      [:connected c sid snap] (do (set client c) (app/attach a sid snap))
      [:connect-failed err] (do (set failure err) (set quit "daemon_closed"))
      [:task-failed err] (do (set failure err) (set quit "daemon_closed"))
      [:closed] (set quit "daemon_closed")
      [:eof] (set quit "daemon_closed")
      [:resize] (set shown nil))
    (each e (app/take-effects a) (perform e)))
  (defer (do (write leave-modes) (when raw? ((tty-lib "restore") 0)))
    (while (not quit)
      (handle (ev/take inbox))
      # Everything already waiting is handled before the next frame.
      (while (and (not quit) (pos? (ev/count inbox))) (handle (ev/take inbox)))
      (paint)))
  (when client ((client :close)))
  (when failure (eprint "error: " failure))
  # The counters of what this run used ride its exit event.
  (track "tui exit" (table/to-struct (merge (a :counters) {:exit_reason quit :turn_active (a :running)})))
  # The screen is already left: the last delivery is bounded, never a hang.
  (when telemetry (tm/shutdown telemetry 1))
  (if (a :connected) 0 1))
