# The TUI's chrome in a real terminal (test/tui_tmux.janet): the clipboard
# request reaching tmux's buffer, the key references and a keybindings.json
# takeover, the turn-end bell of an unfocused window, clicks, an image's
# placeholder, and the death notice of a restarted daemon.
(use ./harness)
(use ./tui_tmux)
(import ../src/std/json :as json)
(import ../src/tui/clipboard :as clipboard)
(import ../src/tui/images :as images)

(def- null (file/open "/dev/null" :w))
(def- janet-bin (or (dyn *executable*) "janet"))

(defn- agent-dir
  "The agent dir `launch` will use for test `name`, made ahead so a test can put files in it."
  [name]
  (os/mkdir (string tmp "/" name))
  (def dir (string tmp "/" name "/agent"))
  (os/mkdir dir)
  dir)

(defn- wait-until
  "Call `f` until it answers truthy (20 s at most); its last answer."
  [f]
  (var v (f))
  (def deadline (+ (os/clock :monotonic) 20))
  (while (and (not v) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.05)
    (set v (f)))
  v)

(defn- send-raw "Send `bytes` to the TUI as terminal input." [t bytes]
  ((t :tmux) "send-keys" "-t" "pa:0" "-H" ;(map |(string/format "%02x" $) bytes)))

(if (tmux-missing?)
  (print "  skip tui-chrome-in-tmux: tmux is not installed")
  (do
    (deftest copy-puts-the-last-reply-in-the-terminals-clipboard
      (def t (launch "copy" [{:text "copy me please"}]))
      (defer ((t :stop))
        # tmux takes an application's OSC 52 request into its buffer.
        ((t :tmux) "set-option" "-s" "set-clipboard" "on")
        ((t :wait-for) "> ")
        (type-in t "/copy" "Enter")
        (is (string/find "No agent messages to copy yet." ((t :wait-for) "No agent messages")))
        (type-in t "hi" "Enter")
        ((t :wait-for) "— answered")
        (type-in t "/copy" "Enter")
        (is (string/find "Clipboard request sent" ((t :wait-for) "Clipboard request sent")))
        (is= "copy me please" (wait-until |(let [b ((t :tmux) "show-buffer")] (unless (empty? b) b))))))

    (deftest copy-goes-through-the-machines-clipboard-program
      (def bin (string tmp "/clip-bin"))
      (os/mkdir bin)
      (def out (string tmp "/clip-bin/copied"))
      # A stand-in xclip: what it reads is what the clipboard took.
      (spit (string bin "/xclip") (string "#!/bin/sh\ncat > " out "\n"))
      (os/chmod (string bin "/xclip") 8r755)
      (def t (launch "clip" [{:text "via the program"}]
                     :env ["DISPLAY=:9" (string "PATH=" bin ":" (os/getenv "PATH"))]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "hi" "Enter")
        ((t :wait-for) "— answered")
        (type-in t "/copy" "Enter")
        (is (string/find "Copied to clipboard via xclip" ((t :wait-for) "Copied to clipboard")))
        (is= "via the program" (string (slurp out)))))

    (deftest keys-are-listed-rebound-and-overviewed
      (def dir (agent-dir "keys"))
      (spit (string dir "/keybindings.json") `{"app.editor.external": ["ctrl+e", "ctrl+g"]}`)
      (def t (launch "keys" [{:text "fine"}]))
      (defer ((t :stop))
        (def s1 ((t :wait-for) "takes a default key"))
        (is (string/find "Ctrl+E → Open external editor (yours); Move to line end keeps End/Super+Right" s1) s1)
        ((t :wait-for) "> ")
        # ? on an empty prompt: the overview, with the rebound key.
        (type-in t "?")
        (def s2 ((t :wait-for) "Type to start a message"))
        (is (string/find "Ctrl+E     edit in $EDITOR" s2) s2)
        # A typed key closes it and starts the message.
        (type-in t "x")
        (is (string/find "> x" ((t :wait-gone) "Type to start a message")))
        (type-in t "C-u" "/keys" "Enter")
        (def s3 ((t :wait-for) "taken: Ctrl+E"))
        (is (string/find "End/Super+Right                     Move to line end  tui.editor.cursorLineEnd" s3) s3)
        (type-in t "Escape")
        (is (not (string/find "taken: Ctrl+E" ((t :wait-gone) "taken: Ctrl+E"))))))

    (deftest an-unfocused-window-rings-the-bell-when-the-turn-ends
      (def dir (agent-dir "bell"))
      (spit (string dir "/settings.json") `{"terminal": {"notifyOnTurnEnd": "bell"}}`)
      (def t (launch "bell" [{:text "first"} {:text "second"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        # A second window is the one shown, so the TUI's bell marks its own
        # (window 0, which the test types into and reads by name).
        ((t :tmux) "new-window" "-d" "-t" "pa:1")
        ((t :tmux) "select-window" "-t" "pa:1")
        (defn type-0 [& ks] ((t :tmux) "send-keys" "-t" "pa:0" ;ks))
        (defn screen-0 [] ((t :tmux) "capture-pane" "-p" "-t" "pa:0"))
        (defn bell? [] (= "1" (string/trim ((t :tmux) "display-message" "-p" "-t" "pa:0" "#{window_bell_flag}"))))
        # Focused (no report yet): no bell.
        (type-0 "one" "Enter")
        (is (wait-until |(string/find "first" (screen-0))))
        (is (wait-until |(string/find "— answered" (screen-0))))
        (is (not (bell?)) "a focused terminal was signalled")
        # The terminal reports the focus gone (CSI O): the next turn's end rings.
        (send-raw t "\e[O")
        (type-0 "two" "Enter")
        (is (wait-until bell?) "no bell after the turn ended unfocused")
        (is (string/find "second" (screen-0)))))

    (deftest a-click-expands-a-cell-and-an-image-shows-its-placeholder
      (def base (string tmp "/click"))
      (os/mkdir base)
      (def png (string base "/dot.png"))
      (defn be32 [n] (string/from-bytes (band 0xFF (brshift n 24)) (band 0xFF (brshift n 16)) (band 0xFF (brshift n 8)) (band 0xFF n)))
      (spit png (string "\x89PNG\r\n\x1a\n" (be32 13) "IHDR" (be32 160) (be32 64) "\x08\x06\0\0\0" (be32 0)))
      (def t (launch "click" [{:code (string `(print (string/join (map string (range 40)) "\n")) (attach-image "` png `")`)}
                              {:text "looked"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        # Under tmux the image is its placeholder (a multiplexer owns the
        # grid), once its decode on a thread of its own has failed, which
        # may be before or after the turn has ended.
        ((t :wait-for) "— answered")
        (def s1 ((t :wait-for) "[image image/png 160×64]"))
        (is (string/find "— answered" s1) s1)
        (is (string/find "more lines" s1) s1)
        # A plain click on the card shows every row of its result.
        (def card (find-index |(string/find "▸ eval" $) (string/split "\n" s1)))
        (send-raw t (string "\e[<0;3;" (inc card) "M\e[<0;3;" (inc card) "m"))
        (is (not (string/find "more lines" ((t :wait-gone) "more lines"))))))

    (deftest a-png-under-tmux-is-drawn-in-half-blocks
      (def base (string tmp "/halfblock"))
      (os/mkdir base)
      (def png (string base "/red.png"))
      # 128 x 32, opaque red: 16 x 2 cells.
      (spit png (images/base64-decode "iVBORw0KGgoAAAANSUhEUgAAAIAAAAAgCAYAAADaInAlAAAAaUlEQVR4nO3SMQEAIAzAsIF/z0MGRxMFPXp2Zoes+zuAvwwQZ4A4A8QZIM4AcQaIM0CcAeIMEGeAOAPEGSDOAHEGiDNAnAHiDBBngDgDxBkgzgBxBogzQJwB4gwQZ4A4A8QZIM4AcQaIewbdAj5QI2v5AAAAAElFTkSuQmCC"))
      # Telemetry on (the harness's PI_OFFLINE cleared), its events read from the
      # local mirror; the live catalog names a port nothing listens on.
      (spit (string (agent-dir "halfblock") "/settings.json") `{"catalogUrl": "http://127.0.0.1:9/catalog.v1.json"}`)
      (def t (launch "halfblock" [{:code (string `(attach-image "` png `")`)} {:text "drawn"}] :env ["PI_OFFLINE="]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        (def s ((t :wait-for) "▀▀▀▀"))
        (is (string/find "▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀" s) s)
        (is (not (string/find "[image image/png" s)) s)
        # Narrowed, the window decodes it again at its new width.
        (defn widest [s] (max ;(map |(length (string/find-all "▀" $)) (string/split "\n" s))))
        ((t :tmux) "resize-window" "-t" "pa" "-x" "12" "-y" "40")
        (var narrow ((t :screen)))
        (def deadline (+ (os/clock :monotonic) 20))
        (while (and (not (< 0 (widest narrow) 16)) (< (os/clock :monotonic) deadline))
          (ev/sleep 0.05)
          (set narrow ((t :screen))))
        (is (< 0 (widest narrow) 16) narrow)
        (type-in t "/quit" "Enter")
        (def gone (+ (os/clock :monotonic) 10))
        (while (and ((t :alive?)) (< (os/clock :monotonic) gone)) (ev/sleep 0.05))
        # Its exit counts the one image once, and says what it painted before attaching.
        (def tracked (seq [line :in (string/split "\n" (slurp (string (t :dir) "/telemetry.jsonl")))
                           :when (not (empty? line)) :let [e (json/decode line)]
                           :when (index-of (e :name) ["tui inline images rendered" "tui first frames"])]
                       [(e :name) (get-in e [:properties :half_block_count] (get-in e [:properties :prepainted]))]))
        (is= @[["tui first frames" false] ["tui inline images rendered" 1]] tracked)
        # The attach recorded its tray for the next launch's first frame.
        (is= "faux" ((json/decode (slurp (string (t :dir) "/tui-prepaint.json"))) :modelId))))

    (deftest a-window-opening-after-a-daemon-death-says-so
      (def dir (agent-dir "death"))
      (def death {:at (math/floor (* 1000 (os/clock :realtime))) :pid 4242 :exitCode 137 :consecutive 1 :gaveUp false})
      # The daemon the keeper restarted after a death: the record rides its welcome.
      (def d (os/spawn [janet-bin "bin/prime-agent" "--mode" "daemon" "--agent-dir" dir] :pe
                       (merge (os/environ) {"PRIME_AGENT_DAEMON_DEATH" (string (json/encode death)) "PRIME_AGENT_TELEMETRY" "1"
                                            :out null :err null})))
      (wait-until |(and (os/stat (string dir "/daemon.port")) (pos? (or (os/stat (string dir "/daemon.token") :size) 0))))
      (def t (launch "death" [{:text "ok"}]))
      (defer (do ((t :stop)) (os/proc-wait d))
        (def s ((t :wait-for) "The Prime Agent daemon was killed"))
        (is (string/find "The Prime Agent daemon was killed by signal 9 (SIGKILL)" s) s)))))

(report)
