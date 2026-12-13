# The TUI's chrome, pure: crash, death and first-run notices, keybinding
# takeovers and the key references, the clipboard request, the attention
# signal, mouse clicks, and inline images.
(use ./harness)
(import ./wire_frames :as frames)
(import ../src/tui/keys :as keys)
(import ../src/tui/keybindings :as kb)
(import ../src/tui/notices :as notices)
(import ../src/tui/shortcuts :as shortcuts)
(import ../src/tui/clipboard :as clipboard)
(import ../src/tui/attention :as attention)
(import ../src/tui/images :as images)
(import ../src/tui/screens :as screens)
(import ../src/tui/screen :as screen)
(import ../src/tui/editor :as editor)
(import ../src/tui/chat :as chat)
(import ../src/tui/app :as app)
(import ../src/tui/layout :as layout)
(import ../src/engine/wire :as engine-wire)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-chrome-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- texts [lines] (map |(string/join (map first $)) lines))
(defn- attached [&opt info]
  (def a (app/make (merge {:cwd tmp :model "faux" :env {}} (or info {}))))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/take-effects a)
  a)

(deftest an-attach-shows-the-snapshots-context-reading
  # pa-tui snapshot: the tray reads `state.contextUsage` as it attaches,
  # before the session's next row ends.
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages [] :contextUsage {:tokens 3100 :contextWindow 100000 :percent 3.1}})
  (is= {:tokens 3100 :window 100000 :estimated false} (get-in a [:status :context])))

(deftest each-session-fault-event-is-its-row
  (is= @[["Session crashed (kernel): boom — the session is being rebuilt from its transcript." :error]
         ["Session recovered — it was rebuilt from its transcript and is ready; the kernel's definitions are gone." :success]
         [(string "Session failed — it went down 6 times in a row and was not started again. The transcript is saved; "
                  "reopen the session with prime-agent --session.") :error]
         nil]
       (map notices/fault-row [{:type "session_crashed" :kind "kernel" :message "boom"}
                               {:type "session_recovered" :failures 1}
                               {:type "session_failed" :failures 6}
                               {:type "text"}]))
  # The stream's crash shows its row in the chat and is reported by kind alone.
  (def a (attached))
  (app/stream-event a {:event "agent/s1/stream" :data {:type "session_crashed" :kind "kernel" :message "boom" :sequence 1}})
  (is= [:error "Session crashed (kernel): boom — the session is being rebuilt from its transcript."]
       [((last (get-in a [:chat :entries])) :role) ((last (get-in a [:chat :entries])) :text)])
  (is= @[[:track "tui crash notice" {:kind "session_crashed"}]]
       (filter |(not= :terminal (first $)) (app/take-effects a))))

(deftest a-daemon-death-is-reported-with-its-cause-and-only-while-recent-for-a-new-window
  (def at 1767312000000)
  (def rec {:at at :exitCode 137 :consecutive 1 :gaveUp false})
  (is= [(string "The Prime Agent daemon was killed by signal 9 (SIGKILL) at 2026-01-02T00:00:00.000Z. "
                "It was restarted automatically; a turn that was running is reported in its session.") :warning]
       (notices/daemon-death-row rec (+ at 1000)))
  (is= [(string "The Prime Agent daemon exited with status 3 at 2026-01-02T00:00:00.000Z. That was 5 deaths in a row, "
                "so automatic restarts stopped until this daemon was started.") :warning]
       (notices/daemon-death-row {:at at :exitCode 3 :consecutive 5 :gaveUp true} nil))
  (is= nil (notices/daemon-death-row rec (+ at notices/recent-death-ms 1))))

(deftest the-first-run-row-names-the-sign-in-and-its-variables
  (is= [(string "Welcome to Prime Agent. claude-sonnet-5-5 needs a anthropic sign-in: run prime-agent login anthropic "
                "or set ANTHROPIC_API_KEY, then send your prompt.") :warning]
       (notices/onboarding-row "claude-sonnet-5-5" "anthropic" ["ANTHROPIC_API_KEY"])))

(deftest keys-decode-focus-reports-and-mouse-modifiers-and-drags
  (is= @[{:focus true} {:focus false}
         {:mouse :press :x 4 :y 9 :button 0 :ctrl true}
         {:mouse :drag :x 5 :y 9 :button 0}
         {:mouse :release :x 5 :y 9 :button 0 :shift true}
         {:mouse :move :x 1 :y 1 :button 3}]
       (keys/decode (keys/decoder) "\e[I\e[O\e[<16;5;10M\e[<32;6;10M\e[<4;6;10m\e[<35;2;2M")))

(deftest a-user-binding-takes-a-default-key-only-on-its-own-surface
  (def km (kb/keymap {"app.editor.external" ["ctrl+e" "ctrl+p"]}))
  # Ctrl+P is the list's up key there: a chat action's binding leaves it alone.
  (is (kb/bound? km "tui.select.up" "ctrl+p"))
  (is= @[["Ctrl+E" "Ctrl+E → Open external editor (yours); Move to line end keeps End/Super+Right"]]
       (kb/takeover-lines km))
  (is= "Your keybindings.json takes a default key: Ctrl+E → Open external editor (yours); Move to line end keeps End/Super+Right"
       (kb/takeover-notice km))
  (def km2 (kb/keymap {"app.editor.external" ["ctrl+e" "ctrl+a"]}))
  (is= "Your keybindings.json takes 2 default keys (Ctrl+A, Ctrl+E); /keys lists what each replaced"
       (kb/takeover-notice km2))
  (is= nil (kb/takeover-notice (kb/keymap))))

(deftest the-overview-names-the-effective-keys
  (def km (kb/keymap {"app.thinking.cycle" ["f3"] "app.exit" []}))
  (def sheet (shortcuts/sheet km false))
  (is= @[["Composer" @[["Enter" "send"] ["Alt+Enter" "queue a follow-up"] ["/" "commands"] ["Tab" "complete a path"]
                       ["Ctrl+G" "edit in $EDITOR"] ["Ctrl+R" "search past prompts"] ["Ctrl+S" "stash the draft"]]]
        ["Transcript" @[["PageUp/PageDown" "scroll a page"] ["Ctrl+Shift+Down" "follow new output"]
                        ["Ctrl+O" "more or less detail"]]]
        ["Panels" @[["Ctrl+L" "pick a model"] ["F3" "cycle the effort"] ["Alt+X" "context window"]
                    ["Alt+A" "focus the activity dock"] ["Alt+T" "expand the todo list"]]]
        ["Session" @[["Esc" "stop the turn"] ["Ctrl+C" "clear; twice: exit"] ["Ctrl+Z" "suspend"]]]]
       (map tuple/slice sheet))
  (is= @[["wheel" "scroll"] ["click" "open a cell, place the caret"]]
       (array/slice (get-in (shortcuts/sheet km true) [1 1]) 3))
  # Two columns on a wide pane: the first and third groups on the left.
  (def wide (texts (shortcuts/overview-lines sheet 90)))
  (is= " Type to start a message · /keys lists every key" (wide 0))
  (is (string/has-prefix? " Composer" (wide 2)) (wide 2))
  (is (string/find "Transcript" (wide 2)) (wide 2))
  (is= 1 (length (filter |(string/find "Composer" $) (texts (shortcuts/overview-lines sheet 40)))))
  # A typed character closes the overview and starts the message.
  (def a (attached))
  (press a "?")
  (is= "shortcuts" ((screens/top a) :name))
  (is= [:track "tui shortcut overlay opened" {}] (last (app/take-effects a)))
  (press a "h")
  (is= nil (screens/top a))
  (is= "h" (editor/text (a :editor))))

(deftest slash-keys-lists-every-action-and-what-was-taken
  (def a (app/make {:cwd tmp :model "faux" :env {}} (kb/keymap {"app.editor.external" ["ctrl+e"] "tui.editor.yank" []})))
  (app/attach a "s1" {:model "faux" :messages []})
  (press a "/" "k" "e" "y" "s" "enter")
  (def s (screens/top a))
  (is= "keys" (s :name))
  (def shown (texts ((s :render) s a 120 90)))
  (is (string/find "taken: Ctrl+E → Open external editor (yours)" (shown 1)) (shown 1))
  (is (find |(and (string/find "(unbound)" $) (string/find "tui.editor.yank" $)) shown))
  (is (find |(and (string/has-prefix? "  Ctrl+E " $) (string/find "app.editor.external" $)) shown) shown))

(deftest copy-requests-the-last-reply-over-osc52
  (is= "\e]52;c;aGVsbG8=\a" (clipboard/osc52 "hello"))
  (is= "\e]52;c;\a" (clipboard/osc52 ""))
  (is= @["YQ==" "YWI=" "YWJj"] (map clipboard/base64 ["a" "ab" "abc"]))
  # 75,000 bytes encode to exactly the 100,000-character cap.
  (is (clipboard/osc52 (string/repeat "a" 75000)))
  (is= nil (clipboard/osc52 (string/repeat "a" 75001)))
  (def a (attached))
  (press a "/" "c" "o" "p" "y" " " "enter")
  (is= "No agent messages to copy yet." ((last (get-in a [:chat :entries])) :text))
  (app/event a (frames/text "the answer"))
  (press a "/" "c" "o" "p" "y" " " "enter")
  (is= [:terminal "\e]52;c;dGhlIGFuc3dlcg==\a"] (find |(= :terminal (first $)) (app/take-effects a)))
  (is= clipboard/requested-text ((last (get-in a [:chat :entries])) :text)))

(deftest a-copy-goes-to-the-machines-clipboard-program-first
  (def xs [["xclip" "-selection" "clipboard"] ["xsel" "--clipboard" "--input"]])
  (is= [[] [["pbcopy"]] [["wl-copy"] ;xs] [["termux-clipboard-set"]] xs [] xs]
       (freeze (map |(clipboard/helpers ;$)
            [["t" {} :linux] ["t" {} :macos] ["t" {"WAYLAND_DISPLAY" "w" "DISPLAY" ":0"} :linux]
             ["t" {"TERMUX_VERSION" "1"} :linux] ["t" {"DISPLAY" ":0"} :linux]
             # A remote session's machine is not the user's: OSC 52 carries what fits.
             ["t" {"DISPLAY" ":0" "SSH_CONNECTION" "x"} :linux]
             [(string/repeat "a" 75001) {"DISPLAY" ":0" "SSH_CONNECTION" "x"} :linux]])))
  # A program that takes the text confirms the copy; one that fails, or cannot start, does not.
  (def out (string tmp "/copied"))
  (def ok-prog (string tmp "/take.sh"))
  (spit ok-prog (string "#!/bin/sh\ncat > " out "\n"))
  (os/chmod ok-prog 8r755)
  (is= [true false false] [(clipboard/pipe-to [ok-prog] "copied text") (clipboard/pipe-to ["false"] "x")
                           (clipboard/pipe-to [(string tmp "/missing")] "x")])
  (is= "copied text" (string (slurp out)))
  # One that hangs is killed at its deadline and reaped: the copy goes on (it raised).
  (is= false (clipboard/pipe-to ["/bin/sh" "-c" "exec /bin/sleep 30"] "x" :timeout 0.2))
  (def a (attached {:env {"DISPLAY" ":0"}}))
  (app/event a (frames/text "the answer"))
  (press a "/" "c" "o" "p" "y" " " "enter")
  (is= [:clipboard "the answer" xs] (find |(= :clipboard (first $)) (app/take-effects a)))
  (clipboard/done a "the answer" "xclip")
  (is= "Copied to clipboard via xclip" ((last (get-in a [:chat :entries])) :text))
  # No program took it: the OSC 52 request.
  (clipboard/done a "the answer" nil)
  (is= [:terminal "\e]52;c;dGhlIGFuc3dlcg==\a"] (find |(= :terminal (first $)) (app/take-effects a))))

(deftest the-agent-stopping-signals-an-unfocused-terminal-per-the-setting
  (is= @[nil nil nil nil
         "\a" "\a" nil nil
         "\e]9;Prime Agent finished its turn\a" "\e]9;Prime Agent is waiting for your answer\a" nil nil
         nil nil nil nil]
       (seq [setting :in ["off" "bell" "notification" "unknown"]
             [reason focused] :in [[:turn-end false] [:question false] [:turn-end true] [:question true]]]
         (attention/waiting-signal reason setting focused)))
  (is= "\e]9;build ]0;xdone\a" (attention/ping-signal "build \e]0;x\adone" true))
  (is= "\a" (attention/ping-signal "done" false))
  # Focus reports arrive as keys; the run's end then rings the bell.
  (def a (attached {:terminal {:notifyOnTurnEnd "bell"}}))
  (app/stream-event a {:event "agent/s1/stream" :data {:type "agent_end" :stop "answered" :sequence 1}})
  (is= nil (find |(= :terminal (first $)) (app/take-effects a)))
  (press a {:focus false})
  (app/stream-event a {:event "agent/s1/stream" :data {:type "agent_end" :stop "answered" :sequence 2}})
  (def effects (app/take-effects a))
  (is= [:terminal "\a"] (find |(= :terminal (first $)) effects))
  (is= [:track "tui unfocused signal" {:reason "turn_end" :mode "bell"}] (find |(= :track (first $)) effects))
  # Only the user ping (agent-send to: "user") rings; the engine's other
  # notices (a budget warning, a model-prompt error) are rows only.
  (def build ((engine-wire/make-builder |@[] |nil) :event))
  (app/stream-event a {:event "agent/s1/stream" :data (merge (first (build {:type :notify :text "Spending passed 80%"}))
                                                             {:sequence 3})})
  (is= nil (find |(= :terminal (first $)) (app/take-effects a)))
  (app/stream-event a {:event "agent/s1/stream" :data (merge (first (build {:type :notify :text "all done" :ping true}))
                                                             {:sequence 4})})
  (is= [:terminal "\a"] (find |(= :terminal (first $)) (app/take-effects a))))

(deftest a-click-opens-a-cell-places-the-caret-and-leaves-a-screen
  (def a (attached))
  (app/event a (frames/call "c1" "(range 30)"))
  (app/event a (frames/result "c1" {:status "ok" :output (string/join (map string (range 30)) "\n")}))
  (defn frame [] (layout/frame a 60 40))
  (defn row-of [scr text] (find-index |(string/find text (screen/row-text scr $)) (range 40)))
  (def scr (frame))
  (is (row-of scr "more lines"))
  (def card (row-of scr "▸ eval"))
  (press a {:mouse :press :x 3 :y card :button 0} {:mouse :release :x 3 :y card :button 0})
  (is= nil (row-of (frame) "more lines"))
  # A drag between the press and the release fires nothing.
  (def card (row-of (frame) "▸ eval"))
  (press a {:mouse :press :x 3 :y card :button 0} {:mouse :drag :x 5 :y card :button 0}
         {:mouse :release :x 5 :y card :button 0})
  (is= nil (row-of (frame) "more lines"))
  # A modified press fires nothing either.
  (press a {:mouse :press :x 3 :y card :button 0 :shift true} {:mouse :release :x 3 :y card :button 0})
  (is= nil (row-of (frame) "more lines"))
  (is= 1 (a :card-toggles))
  # The editor: the caret goes under the click.
  (press a "h" "e" "l" "l" "o")
  (def scr (frame))
  (def ed-row (row-of scr "> hello"))
  (press a {:mouse :press :x 4 :y ed-row :button 0} {:mouse :release :x 4 :y ed-row :button 0})
  (is= 2 ((a :editor) :col))
  # A click outside an open screen closes it.
  (screens/open a "keys")
  (frame)
  (press a {:mouse :press :x 3 :y 2 :button 0} {:mouse :release :x 3 :y 2 :button 0})
  (is= nil (screens/top a))
  (is= 3 (get-in a [:counters :tui_click_count])))

(defn- be32 [n] (string/from-bytes (band 0xFF (brshift n 24)) (band 0xFF (brshift n 16)) (band 0xFF (brshift n 8)) (band 0xFF n)))
(def png (clipboard/base64 (string "\x89PNG\r\n\x1a\n" (be32 13) "IHDR" (be32 160) (be32 64) "\x08\x06\0\0\0" "rest")))

(deftest images-draw-with-the-terminals-protocol-or-as-a-placeholder
  (is= @[:kitty :kitty :iterm2 :half-block :half-block :iterm2 :sixel :sixel :half-block :kitty :half-block]
       (map images/protocol [{"KITTY_WINDOW_ID" "1"} {"TERM" "xterm-ghostty"} {"LC_TERMINAL" "iTerm2"}
                             {"KITTY_WINDOW_ID" "1" "TMUX" "/tmp/t,1,0"} {}
                             {"TMUX" "x" "PRIME_AGENT_IMAGE_PROTOCOL" "iterm2"}
                             {"TERM" "foot"} {"WT_SESSION" "1"} {"PRIME_AGENT_IMAGE_PROTOCOL" "none"}
                             {"TERM_PROGRAM" "WarpTerminal"} {"TERM_PROGRAM" "WarpTerminal" "WSL_DISTRO_NAME" "u"}]))
  (is= [160 64] (images/dimensions png))
  (is= [3 5] (images/dimensions (clipboard/base64 "GIF89a\x03\0\x05\0rest")))
  (is= [640 480] (images/dimensions (clipboard/base64 (string "\xFF\xD8\xFF\xE0\0\x04ab\xFF\xC0\0\x11\x08"
                                                              "\x01\xE0\x02\x80\x03rest"))))
  (is= [20 4] (images/cells 160 64 80))
  (is= [10 2] (images/cells 160 64 10))
  (is= [3 16] (images/cells 100 1000 40))
  (def img @{:mimeType "image/png" :data png})
  (is= [@[["[image image/png 160×64]" :dim]]] (images/lines img 80 nil))
  (is= [@[["[image image/gif 3×5]" :dim]]]
       (images/lines @{:mimeType "image/gif" :data (clipboard/base64 "GIF89a\x03\0\x05\0rest")} 80 :half-block))
  (is= [@[["[image image/jpeg]" :dim]]] (images/lines @{:mimeType "image/jpeg" :data ""} 80 :kitty))
  (is= [@[["[image image/png 1024×768]" :dim]]]
       (images/lines @{:mimeType "image/png" :data "" :widthPx 1024 :heightPx 768} 80 :kitty))
  (def ls (images/lines img 80 :kitty))
  (is= 4 (length ls))
  (is= {:image img :cols 20 :rows 4} (images/placement (ls 0)))
  # The kitty image goes out once; a move only places it again.
  (is= (string "\e_Ga=t,f=100,t=d,i=7,q=2,m=1;" (string/repeat "A" 4096) "\e\\\e_Gm=0;BB\e\\")
       (images/kitty-transmit 7 (string (string/repeat "A" 4096) "BB")))
  (def st @{:ids @{} :next-id 0 :drawn @{}})
  (def at3 [{:row 3 :col 2 :image img :cols 20 :rows 4}])
  (is= (string "\e7\e[4;3H" (images/kitty-transmit 1 png) (images/kitty-place 1 20 4) "\e8")
       (images/draw st :kitty [] at3 false))
  (is= "" (images/draw st :kitty at3 at3 false))
  (def at5 [{:row 5 :col 2 :image img :cols 20 :rows 4}])
  (is= (string "\e7" (images/kitty-delete 1) "\e[6;3H" (images/kitty-place 1 20 4) "\e8")
       (images/draw st :kitty at3 at5 false))
  (is= (string "\e7\e[6;3H\e]1337;File=inline=1;width=20;height=4;preserveAspectRatio=1:" png "\a\e8")
       (images/draw @{:ids @{} :next-id 0 :drawn @{}} :iterm2 [] at5 false))
  # In the chat: a cell's image under a protocol reserves its rows and is placed.
  (def a (attached {:terminal {:showImages true} :env {"KITTY_WINDOW_ID" "1"}}))
  (app/event a (frames/call "c1" "(attach-image \"x.png\")"))
  (app/event a (frames/result "c1" {:status "ok" :value "nil" :images [{:mimeType "image/png" :data png}]}))
  (layout/frame a 60 30)
  (is= 1 (length (a :placements)))
  (is= [20 4 2] [((first (a :placements)) :cols) ((first (a :placements)) :rows) ((first (a :placements)) :col)])
  # terminal.showImages off: the placeholder.
  (def b (attached {:terminal {:showImages false} :env {"KITTY_WINDOW_ID" "1"}}))
  (app/event b (frames/call "c1" "1"))
  (app/event b (frames/result "c1" {:status "ok" :value "nil" :images [{:mimeType "image/png" :data png}]}))
  (def scr (layout/frame b 60 30))
  (is (string/find "[image image/png 160×64]" (screen/text scr)) (screen/text scr))
  (is= @[] (b :placements)))

(os/execute ["rm" "-rf" tmp] :p)
(report)
