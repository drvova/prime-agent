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
#   reconnect        recovering a connection the daemon's death ended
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

(import ./tui/notices :as notices)
(import ./tui/images :as images)
(import ./tui/clipboard :as clipboard)
(import ./tui/attention :as attention)
(import ./tui/screens :as screens)
(import ./tui/reconnect :as reconnect)
(import ./tui/incident_notices :as incident-notices)
(import ./tui/update_command :as update-command)
(import ./agent_log :as agent-log)
(import ./telemetry/platform :as platform)
(import ./lease :as lease)
(import ./tui/autocomplete :as autocomplete)
(import ./tui/mention_images :as mention-images)
(import ./tui/image_paste :as image-paste)
(import ./tui/prepaint :as prepaint)
(import ./tui/login_view :as login-view)
(import ./provider_sign_in :as provider-sign-in)
(import ./settings :as settings)
(import ./tui/theme :as theme)
(import ./kernel/processes :as processes)

(defn run
  ```Run the TUI. `connect` returns a daemon client (called on a background
  fiber after first paint); `info` is {:cwd :model :session :env :script
  :agent-dir :telemetry :launch :key-overrides :initial-prompts
  :open-screen :theme :theme-paths :no-themes :initial-images}, :theme the
  `theme` setting (:theme-paths the --theme files, :no-themes no
  discovery in the agent dir's themes/), :telemetry the
  launch's telemetry client (never waited on while the TUI starts or runs;
  given a bounded last delivery at exit),
  :launch and :key-overrides what a created session is given (the CLI's
  flags), :initial-prompts the prompts sent once attached (the first with
  :initial-images, the @file images) and :open-screen
  a screen opened then (a bare --resume's sessions picker).```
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
  (def km (kb/keymap (overrides :overrides)))
  # The terminal's cell size in pixels, where its pty reports one.
  (def a (app/make (merge info {:cell-pixels (when raw? ((tty-lib "cell-pixels") 1))}) km))
  # The theme the `theme` setting names, read before the first paint.
  (theme/use! ((theme/load (info :theme) (info :agent-dir) (or (info :env) {})
                           :paths (info :theme-paths) :no-discovery (info :no-themes)) 0)
              (theme/color-mode (or (info :env) {})))
  (array/concat (a :pending) (get info :initial-prompts []))
  # The @file images ride the first prompt sent.
  (var images (unless (empty? (get info :initial-images [])) (info :initial-images)))
  (defn take-images [] (def xs images) (set images nil) xs)
  (unless (empty? (overrides :dropped))
    (chat/notice (a :chat) (string "keybindings.json: ignored " (string/join (overrides :dropped) ", ")) :warning))
  (when-let [t (kb/takeover-notice km)]
    (chat/notice (a :chat) t :warning)
    (track "tui keybinding takeovers" {:takeovers (length (km :takeovers))}))
  # The terminal modes: the alternate screen, bracketed paste, the mouse
  # (button and drag reports, SGR) while terminal.fullscreenMouse is on, and
  # focus reports while terminal.notifyOnTurnEnd asks for a signal.
  (def term (or (info :terminal) {}))
  (def mouse? (get term :fullscreenMouse true))
  (def focus? (index-of (get term :notifyOnTurnEnd "off") ["bell" "notification"]))
  (def enter-modes (string "\e[?1049h\e[?2004h" (if mouse? "\e[?1002h\e[?1006h" "")
                           (if focus? attention/enable-focus-reports "")))
  (def leave-modes (string (if focus? attention/disable-focus-reports "") (if mouse? "\e[?1002l\e[?1006l" "")
                           "\e[?2004l\e[?25h\e[?1049l"))
  # Bytes a frame carries besides its cells (a clipboard request, the
  # attention signal), and the images it shows.
  (def extra @"")
  (def image-state @{:ids @{} :next-id 0 :drawn @{}})
  (var placed @[])
  (var shown nil)
  # The frames painted before the first attach (`tui first frames`).
  (var frames 0)
  (defn paint []
    (++ frames)
    (def [cols rows] (size))
    # The wall clock a frame shows (a question's countdown).
    (put a :now-ms (math/floor (* 1000 (os/clock :realtime))))
    (def next (layout/frame a cols rows))
    (def full (nil? shown))
    (def placements (a :placements))
    (write (string (screen/diff shown next)
                   (images/draw image-state (a :image-protocol) placed placements full)
                   extra))
    (buffer/clear extra)
    (set placed placements)
    (set shown next))
  # The last attach's tray, unless this launch names its model (src/tui/prepaint.janet).
  (def cached (when-let [dir (info :agent-dir) _ (not (info :names-model))] (prepaint/load dir)))
  (def prepainted (truthy? (prepaint/apply-to (a :status) cached)))
  # First paint: before raw mode settles and before any connection.
  (when raw? ((tty-lib "raw") 0))
  (write enter-modes)
  # A sixel terminal whose pty has no pixel size is asked for its cell's.
  (when (and raw? (a :cell-size-wanted)) (write images/cell-size-query))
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
  # The daemon's announced stop (`system/closing`'s data), if any: the
  # connection's end then follows its rules (src/tui/reconnect.janet).
  (var announced nil)
  (defn follow
    "Hand connection `c`'s events to the run loop until it ends."
    [c]
    (forever
      (def e (ev/take (c :events)))
      (unless e (ev/give inbox [:closed c]) (break))
      (ev/give inbox [:event e])))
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
                                                                  :script (info :script) :launch (info :launch)
                                                                  :keyOverrides (info :key-overrides)}) :id))]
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
                   # A first run with no model signed in says how to sign in.
                   (when-let [check (info :onboarding)
                              row (check (get-in r [1 :model]))]
                     (ev/give inbox (if-let [arg (get row :onboarding)]
                                      [:later |(screens/open $ "onboarding" arg)]
                                      [:notice row])))
                   (follow c))))))
         nil tasks)
  # A connection that ended (src/tui/reconnect.janet; `kind` :lost, or
  # :shutdown or :update when announced): the daemon is polled for at the
  # recovery's pace, started once if a lost connection's first attempt finds
  # none, and the session reattached on the new connection.
  (defn recover [kind]
    (def sid (a :sid))
    (def r (reconnect/start (os/clock :monotonic) (os/time) kind))
    (ev/go (fn []
             (forever
               (ev/sleep (max 0 (- (r :next) (os/clock :monotonic))))
               (when (reconnect/expired? r (os/clock :monotonic)) (ev/give inbox [:reconnect-expired (reconnect/expiry r)]) (break))
               (def [ok c] (protect ((info :reconnect))))
               (if ok
                 (let [[ok2 snap] (protect (do ((c :call) "session.open" {:id sid :env (info :env)})
                                                ((c :call) "subscribe" {:topic (string "agent/" sid "/stream")})
                                                ((c :call) "session.snapshot" {:id sid :shape "attach"})))]
                   (cond
                     ok2 (do (ev/give inbox [:reattached c sid snap (r :lost-at)]) (follow c) (break))
                     # An update's reattach that fails detaches the window.
                     (= kind :update)
                     (do ((c :close))
                       (ev/give inbox [:reconnect-expired [(string "reattach after the update failed: " snap
                                                                   " — run `prime-agent attach` to resume")
                                                           "update_reattach_failed"]])
                       (break))
                     (do ((c :close))
                       (ev/give inbox [:notice [(string "reattach failed: " snap " — retrying…") :warning]])
                       (reconnect/back-off r (os/clock :monotonic)))))
                 (do
                   (when (and (reconnect/launch? r) (info :ensure-daemon))
                     (def [lok l] (protect ((info :ensure-daemon))))
                     (if lok (when l ((l :close))) (ev/give inbox [:notice [(string "could not start the daemon: " l) :warning]])))
                   (reconnect/back-off r (os/clock :monotonic))))))
           nil tasks))
  # Keys.
  (def input (os/open "/dev/stdin" :r))
  (ev/go (fn []
           (def d (keys/decoder))
           (forever
             (def bytes (ev/read input 4096))
             (unless bytes (ev/give inbox [:eof]) (break))
             (ev/give inbox [:keys (keys/decode d bytes)])))
         nil tasks)
  # The daemon log's incident notice (src/tui/incident_notices.janet): read
  # and classified on a thread of its own every 30 s, after the first paint.
  (when-let [dir (info :agent-dir)]
    (put a :incident (incident-notices/make-state))
    (ev/go (fn []
             (forever
               (def ch (ev/thread-chan 1))
               (def state (a :incident))
               # The thread's function closes over nothing of this one: its
               # arguments come as the thread's value (a closure would carry
               # this frame's fibers, which cannot cross threads).
               (ev/thread (fn [[ch state path]]
                            (ev/give ch (protect (incident-notices/refresh state path (math/floor (* 1000 (os/clock :realtime))))
                                                 state)))
                          [ch state (agent-log/path dir)])
               (def [ok r] (ev/take ch))
               (ev/give inbox (if ok [:incident r] [:notice [(string "incident notices stopped: " r) :warning]]))
               (unless ok (break))
               (ev/sleep incident-notices/poll-seconds)))
           nil tasks))
  # A tick while a question counts down or a run's live line shows its
  # spinner and elapsed time (src/tui/loader.janet): the frame changes with the clock.
  (ev/go (fn [] (forever (ev/sleep 0.25) (when (or (get-in a [:question :timeout]) (and (a :running) (a :working)))
                                           (ev/give inbox [:tick]))))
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
  # The prompts, sent one at a time in the order they were typed by one
  # fiber: the @file images ride the first, and the images a prompt's `@`
  # mentions are read on a thread of their own before it is sent (a prompt
  # typed after one whose images are still being read waits for it).
  (def prompts (ev/chan 256))
  (ev/go (fn []
           (forever
             (def [c sid text kind given cwd] (ev/take prompts))
             (def mentioned
               (if (empty? (mention-images/paths text))
                 []
                 (let [ch (ev/thread-chan 1)]
                   (ev/thread (fn [[ch text cwd]] (ev/give ch (protect (mention-images/read-images text cwd)))) [ch text cwd])
                   (def [ok r] (ev/take ch))
                   (if ok r (do (ev/give inbox [:notice [(string "@ mention images not attached: " r) :warning]]) [])))))
             (def all [;given ;mentioned])
             (def [ok r] (protect ((c :call) "session.prompt" {:id sid :text text :kind kind
                                                                :images (unless (empty? all) all)})))
             (ev/give inbox [:reply :silent ok r])))
         nil tasks)
  (defn perform [e]
    (match e
      [:call method params tag] (when client (call-async method params tag))
      # The images its `[image #N]` markers name ride a prompt after the @file ones.
      [:prompt text & rest] (ev/give prompts [client (a :sid) text (first rest) [;(or (take-images) []) ;(get rest 1 [])] (info :cwd)])
      # A clipboard image, or the image file a paste named (one past the
      # limit is not read), read on a thread of its own.
      [:paste-image & path]
      (let [env (or (info :env) {})
            p (first path)]
        (ev/go (fn []
                 (def ch (ev/thread-chan 1))
                 (ev/thread (fn [[ch env p]]
                              (ev/give ch (protect
                                            (cond
                                              (and p (> (os/stat p :size) image-paste/max-image-bytes))
                                              {:source "path" :outcome "too_large" :bytes (os/stat p :size)}
                                              p (image-paste/from-bytes (slurp p) "path")
                                              (if-let [b (image-paste/read-clipboard env)]
                                                (image-paste/from-bytes b "clipboard")
                                                {:source "clipboard" :outcome "no_image"})))))
                            [ch env p])
                 (def [ok r] (ev/take ch))
                 (def result (if ok r {:source (if p "path" "clipboard") :outcome "unreadable"}))
                 (ev/give inbox [:later |(image-paste/pasted $ result)]))
               nil tasks))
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
      # Ctrl+Z (pa-tui `suspend.rs`): the terminal goes back to the shell as
      # it was, the process stops itself; SIGCONT continues it here, and the
      # modes and the whole frame come back.
      [:theme name] (theme/use! ((theme/load name (info :agent-dir) (or (info :env) {})
                                             :paths (info :theme-paths) :no-discovery (info :no-themes)) 0))
      [:suspend]
      (do
        (write leave-modes)
        (when raw? ((tty-lib "restore") 0))
        (def me (lease/own-pid))
        (processes/signal-process me (processes/start-id me) "TSTP")
        (when raw? ((tty-lib "raw") 0))
        (write enter-modes)
        (set shown nil)
        (update-in a [:counters :tui_suspend_count] |(inc (or $ 0))))
      # /login and the first run (src/tui/login_view.janet): the providers
      # list, an API key's save and an OAuth sign-in run on fibers of their
      # own; what they show comes back through the inbox.
      [:sign-in :providers]
      (ev/go (fn []
               (def [ok r] (protect (provider-sign-in/providers (info :agent-dir) (or (info :env) {}))))
               (ev/give inbox [:later |(login-view/providers-loaded $ ok r)]))
             nil tasks)
      [:sign-in :api-key provider key]
      (ev/go (fn []
               (def [ok r] (protect (provider-sign-in/save-api-key (info :agent-dir) provider key)))
               (ev/give inbox [:later |(login-view/finished $ provider "api_key" (if ok :ok [:failed (string r)]))]))
             nil tasks)
      [:sign-in :oauth provider paste cancel]
      (ev/go (fn []
               (def env (or (info :env) {}))
               (defn note [text] (ev/give inbox [:later |(login-view/sign-in-note $ text)]))
               (def [ok r] (protect
                             (provider-sign-in/sign-in
                               (info :agent-dir) provider
                               {:show-url (fn [url message]
                                             (note message) (note url)
                                             (ev/give inbox [:later |(login-view/sign-in-url $ url)])
                                             (provider-sign-in/open-in-browser url env))
                                :show-device-code (fn [url code] (note (string "Open " url " on any device and enter the code: " code)))
                                :progress note
                                :manual paste
                                :prompt (fn [message] (note message) (ev/take paste))
                                :cancelled? (fn [] (cancel :cancelled))}
                               :env env :cwd (info :cwd))))
               (def result (cond (cancel :cancelled) :cancelled ok (r :result) [:failed (string r)]))
               (ev/give inbox [:later |(login-view/finished $ provider "oauth" result)]))
             nil tasks)
      [:sign-in :onboarded]
      (ev/go (fn []
               (def [ok r] (protect (settings/set-global (settings/open (info :agent-dir)) "onboardingShown" true)))
               (unless ok (ev/give inbox [:notice [(string "the welcome could not be recorded: " r) :warning]])))
             nil tasks)
      # The folder's `@` file index, walked on a thread of its own.
      [:index-files cwd]
      (ev/go (fn []
               (def ch (ev/thread-chan 1))
               (ev/thread (fn [] (ev/give ch (autocomplete/file-index cwd))))
               (ev/give inbox [:file-index (ev/take ch)]))
             nil tasks)
      # /update's run (src/tui/update_command.janet), off the paint path.
      [:self-update]
      (if-let [command (info :update-command)]
        (ev/go (fn [] (ev/give inbox [:update-done (protect (update-command/run command (or (info :env) {})))]))
               nil tasks)
        (do (put a :update-running nil)
          (chat/notice (a :chat) "/update is not available in this client yet" :warning)))
      [:terminal bytes] (buffer/push extra bytes)
      # A screen's or command's own work off the paint path (a file it reads
      # or writes, a program it waits for): (f info) on a fiber of its own,
      # then (then app [ok result]) on this loop (screens/work).
      [:work f then]
      (ev/go (fn [] (def r (protect (f info))) (ev/give inbox [:later |(then $ r)])) nil tasks)
      # A screen's timer (screens/later): its function runs on this loop when due.
      [:after seconds f] (ev/go (fn [] (ev/sleep seconds) (ev/give inbox [:later f])) nil tasks)
      # A copy through the machine's clipboard programs (src/tui/clipboard.janet), tried in turn.
      [:clipboard text programs]
      (ev/go (fn [] (ev/give inbox [:clipboard-done text (some |(when (clipboard/pipe-to $ text) ($ 0)) programs)]))
             nil tasks)
      [:quit reason] (set quit reason)
      [:track name props] (track name props)))
  # An image's decode for the frame's half-blocks or sixel, on a thread of
  # its own; the thread's function closes over nothing of this one.
  (defn decode-image [key]
    (def [img cols rows] key)
    (put (a :image-renders) key {:pending true})
    (def args [(img :data) cols rows (a :image-protocol) (a :cell-pixels) (theme/color-mode (or (info :env) {}))])
    (ev/go (fn []
             (def ch (ev/thread-chan 1))
             (ev/thread (fn [[ch [data cols rows proto cell mode]]]
                          (ev/give ch (protect (images/render data cols rows proto cell mode theme/rgb->256))))
                        [ch args])
             (def [ok r] (ev/take ch))
             (ev/give inbox [:image-rendered key (if ok r {:error r})]))
           nil tasks))
  (defn show [[text role]] (chat/notice (a :chat) text role))
  (defn handle [msg]
    # The wall clock what the message changes is stamped with (a run's live line).
    (put a :now-ms (math/floor (* 1000 (os/clock :realtime))))
    (match msg
      [:keys ks] (each k ks (app/key a k))
      [:event e] (do (when (= (e :event) "system/closing")
                       (set announced (or (e :data) {}))
                       # An update says so as it is announced.
                       (when (= "update" (announced :reason))
                         (show (first (reconnect/update-notes (announced :payload))))))
                   (app/stream-event a e))
      [:reply tag ok r] (app/reply a tag ok r)
      [:aborted] (put a :running false)
      [:connected c sid snap]
      (do
        # A window opening says so when its daemon was restarted after a
        # recent death (the keeper's record rides the welcome).
        (when-let [_ (nil? client)
                   rec (get-in c [:welcome :lastDeath])
                   row (notices/daemon-death-row rec (math/floor (* 1000 (os/clock :realtime))))]
          (show row)
          (track "tui crash notice" {:kind "daemon_death"}))
        (def first-attach (nil? client))
        (set client c)
        (app/attach a sid snap)
        (put (a :status) :predicted nil)
        # The attach confirmed the tray: the next launch's prepaint, written on a thread.
        (when-let [dir (info :agent-dir)]
          (ev/thread (fn [[dir chrome cached]] (prepaint/record dir chrome cached))
                     [dir (prepaint/of-status (a :status)) cached] :n))
        (when first-attach (track "tui first frames" {:frames frames :prepainted prepainted}))
        (when-let [_ first-attach name (info :open-screen)] (screens/open a name)))
      [:notice row] (show row)
      [:connect-failed err] (do (set failure err) (set quit "daemon_closed"))
      [:task-failed err] (do (set failure err) (set quit "daemon_closed"))
      [:closed c]
      (when (= c client)
        (if (or (nil? (info :reconnect)) (nil? (a :sid)))
          (do (set failure notices/shutdown-text) (set quit "daemon_closed"))
          (let [kind (cond (nil? announced) :lost (= "update" (announced :reason)) :update :shutdown)]
            ((c :close))
            (set client nil)
            (app/lose-connection a (case kind
                                     :update (last (reconnect/update-notes (announced :payload)))
                                     :shutdown [reconnect/shutdown-note :warning]
                                     [reconnect/lost-note :warning]))
            (set announced nil)
            (recover kind))))
      [:reattached c sid snap lost-at]
      (do (set client c)
        (app/reattach a sid snap (c :welcome) platform/version lost-at (os/time)))
      [:reconnect-expired [note reason]] (do (set failure note) (set quit reason))
      [:eof] (set quit "daemon_closed")
      [:resize] (set shown nil)
      [:tick] nil
      [:later f] (f a)
      [:file-index entries] (app/file-index a entries)
      [:image-rendered key r] (put (a :image-renders) key r)
      [:clipboard-done text tool] (clipboard/done a text tool)
      [:update-done [ok r]] (do (put a :update-running nil)
                              (show (if ok (update-command/outcome r) [(string "could not start the update: " r) :error])))
      # A refreshed notice state: the dismissals made meanwhile hold.
      [:incident state]
      (let [horizons (get-in a [:incident :horizons])]
        (put state :horizons horizons)
        (when (and (state :notice) (incident-notices/dismissed? (state :notice) horizons))
          (put state :notice nil))
        (put a :incident state)))
    (each e (app/take-effects a) (perform e)))
  (defer (do (write leave-modes) (when raw? ((tty-lib "restore") 0)))
    (while (not quit)
      (handle (ev/take inbox))
      # Everything already waiting is handled before the next frame.
      (while (and (not quit) (pos? (ev/count inbox))) (handle (ev/take inbox)))
      (paint)
      (each key (or (a :image-wanted) []) (decode-image key))))
  (when client ((client :close)))
  (when failure (eprint "error: " failure))
  # The counters of what this run used ride its exit event.
  (track "tui exit" (table/to-struct (merge (a :counters) {:exit_reason quit :turn_active (a :running)})))
  (def proto (a :image-protocol))
  # A half-block image decoded at several widths (a resize) is one image.
  (def drawn (if (= proto :half-block)
               (length (distinct (seq [[[img] r] :pairs (a :image-renders) :when (r :lines)] img)))
               (length (image-state :drawn))))
  (when (pos? drawn)
    (track "tui inline images rendered" {:protocol (if (= proto :half-block) "half_block" (string proto))
                                         :kitty_count (if (= proto :kitty) drawn 0)
                                         :iterm2_count (if (= proto :iterm2) drawn 0)
                                         :sixel_count (if (= proto :sixel) drawn 0)
                                         :half_block_count (if (= proto :half-block) drawn 0)}))
  # The todo tray and the question panel's counts (src/tui/question.janet).
  (when-let [c (a :question-counts)]
    (track "tui todos and questions"
           (table/to-struct (merge (tabseq [k :in [:todo_tray_toggle_count :question_answer_count :question_digit_answer_count
                                                  :question_other_answer_count :question_decline_count :question_click_count]]
                                     k 0)
                                   c))))
  # The tray's pickers and the tree's rewinds, each its own event (`tui
  # exit` is at the backend's key cap); only when the run used them.
  (when-let [c (a :toolbar-counts)]
    (track "tui toolbar pickers used"
           (table/to-struct (merge {:model_picker_open_count 0 :effort_picker_open_count 0 :unlisted_effort_count 0} c))))
  (when-let [c (a :rewind-counts)]
    (track "tui rewinds used"
           (table/to-struct (merge {:code_and_conversation_count 0 :conversation_only_count 0 :code_only_count 0
                                    :files_restored_count 0 :no_checkpoint_count 0 :failed_count 0} c))))
  (when (or (a :card-toggles) (a :diff-toggles))
    (track "tui blocks toggled" {:card_toggle_count (get a :card-toggles 0) :thinking_toggle_count 0
                                 :diff_toggle_count (get a :diff-toggles 0)}))
  # The screen is already left: the last delivery is bounded, never a hang.
  (when telemetry (tm/shutdown telemetry 1))
  (if (a :connected) 0 1))
