# The TUI's remaining items in a real terminal (test/tui_tmux.janet): a
# window that reconnects after its daemon is killed.
(use ./harness)
(use ./tui_tmux)
(import ../src/std/json :as json)
(import ../src/lease :as lease)
(import ../src/kernel/processes :as processes)

(defn- wait-until
  "Call `f` until it answers truthy (20 s at most); its last answer."
  [f]
  (var v (f))
  (def deadline (+ (os/clock :monotonic) 20))
  (while (and (not v) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.05)
    (set v (f)))
  v)

(defn- kill-daemon
  "SIGKILL the daemon serving agent dir `dir` (its keeper restarts it); its pid."
  [dir]
  (def o (wait-until |(lease/live-owner dir (string dir "/daemon"))))
  (is (processes/signal-process (o :pid) (o :processStartId) "KILL"))
  (o :pid))

(if (tmux-missing?)
  (print "  skip tui-rest-in-tmux: tmux is not installed")
  (do
    (deftest a-window-reattaches-after-its-daemon-is-killed
      (def t (launch "reconnect" [{:text "first answer"} {:code "(bash \"sleep 60\")"}
                                     {:text "picked up"} {:text "answered after the restart"}] :rows 70))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "one" "Enter")
        ((t :wait-for) "first answer")
        # A turn runs a command when the daemon dies under it.
        (type-in t "two" "Enter")
        ((t :wait-for) "▸ eval")
        (kill-daemon (t :dir))
        (def s1 ((t :wait-for) "Session interrupted by a daemon restart"))
        (is (string/find "Daemon restarted" s1) (string "no reconnect row: " s1))
        (is (string/find "The Prime Agent daemon was killed by signal 9 (SIGKILL)" s1) (string "no death row: " s1))
        (is (string/find "Session interrupted by a daemon restart" s1) (string "no crash row: " s1))
        # Its chat was re-read, and the reattached session runs commands again.
        (is (string/find "first answer" s1) (string "the chat was not re-read: " s1))
        (type-in t "!echo reattached-ok" "Enter")
        (def s2 ((t :wait-for) "✓ exit 0"))
        (is (string/find "reattached-ok" s2) (string "the command did not run: " s2))
        # The revived session kept its faux script: a prompt is answered from what is left.
        (type-in t "three" "Enter")
        (def s3 ((t :wait-for) "answered after the restart"))
        (is (string/find "answered after the restart" s3) (string "the prompt was not answered: " s3))))

    (deftest an-at-word-lists-the-folders-files-and-tab-takes-one
      (def t (launch "mention" [{:text "ok"}]))
      (defer ((t :stop))
        ((t :wait-for) "faux:off")
        (type-in t "read @tui_tmu")
        (def s ((t :wait-for) "› test/tui_tmux.janet"))
        (is (string/find "› test/tui_tmux.janet" s) s)
        (type-in t "Tab")
        (is (string/find "> read @test/tui_tmux.janet" ((t :wait-for) "> read @test/tui_tmux.janet")))))

    (deftest a-follow-up-waits-in-the-strip-and-stash-and-history-search-recall-drafts
      (def t (launch "composer" [{:code "(bash \"sleep 2\")"} {:text "worked"} {:text "followed up"}]))
      (defer ((t :stop))
        ((t :wait-for) "faux:off")
        (type-in t "work" "Enter")
        ((t :wait-for) " working ")
        # Alt+Enter while the turn runs: the follow-up waits in the strip, then runs.
        (type-in t "later" "M-Enter")
        (def s1 ((t :wait-for) "⌎ Follow-up: later"))
        (is (string/find "⌎ Follow-up: later" s1) s1)
        (def s2 ((t :wait-for) "followed up"))
        (is (not (string/find "⌎ Follow-up" s2)) s2)
        # Ctrl+S sets a draft aside; a submit brings it back.
        (type-in t "half a thought" "C-s")
        ((t :wait-for) "draft stashed")
        (type-in t "/usage" "Enter")
        ((t :wait-for) "Spend · local sessions")
        # The editor shows under the page, so the stash is back before the
        # page closes: wait for the page to go, or the keys typed next reach
        # it (an Escape read together with Ctrl+U decodes as Alt+Ctrl+U).
        (type-in t "Escape")
        ((t :wait-gone) "Spend · local sessions")
        ((t :wait-for) "> half a thought")
        # Ctrl+R finds an earlier prompt by its words.
        (type-in t "C-u" "C-r" "lat")
        ((t :wait-for) "› later")
        (type-in t "Enter")
        (is (string/find "> later" ((t :wait-for) "> later")))))

    (deftest a-running-bang-command-shows-its-output-as-it-comes
      (def t (launch "bang-stream" [{:text "ok"}]))
      (defer ((t :stop))
        ((t :wait-for) "faux:off")
        (type-in t "!echo begun; sleep 30" "Enter")
        (def s1 ((t :wait-for) "│ begun"))
        (is (string/find "Running…" s1) s1)
        # Ctrl+C stops it; the card keeps what it printed.
        (type-in t "C-c")
        (def s2 ((t :wait-for) "cancelled"))
        (is (string/find "│ begun" s2) s2)))

    (deftest shift-arrows-select-in-the-editor-and-a-drag-in-the-chat-copies
      (def t (launch "select" [{:text "drag across these words"}]))
      (defer ((t :stop))
        # tmux takes an application's OSC 52 request into its buffer.
        ((t :tmux) "set-option" "-s" "set-clipboard" "on")
        ((t :wait-for) "faux:off")
        (type-in t "hi" "Enter")
        ((t :wait-for) "— answered")
        (type-in t "keep the tail")
        ((t :wait-for) "> keep the tail")
        (type-in t "S-Left" "S-Left" "S-Left" "S-Left" "C-x")
        (is (string/find "> keep the" ((t :wait-gone) "> keep the tail")))
        (is= "tail" (wait-until |(let [b ((t :tmux) "show-buffer")] (unless (empty? b) b))))
        ((t :tmux) "delete-buffer")
        # A press, a drag and a release over the reply copy what it covered.
        (def lines (string/split "\n" ((t :screen))))
        (def y (inc (find-index |(string/find "drag across" $) lines)))
        (def x (inc (string/find "across" (lines (dec y)))))
        ((t :tmux) "send-keys" "-t" "pa" "-l" (string "\e[<0;" x ";" y "M" "\e[<32;" (+ x 11) ";" y "M"
                                                     "\e[<0;" (+ x 11) ";" y "m"))
        (is= "across these" (wait-until |(let [b ((t :tmux) "show-buffer")] (unless (empty? b) b))))))

    (deftest prompts-reach-the-session-in-the-order-typed-while-a-mentions-image-is-read
      # A mentioned image that takes a while to read and encode: the prompt
      # typed after it waits for it rather than overtaking it.
      (def gif (string tmp "/big.gif"))
      (spit gif (string "GIF89a\x01\x00\x01\x00\x00\x00\x00" (string/repeat "x" (* 2 1024 1024))))
      (def t (launch "prompt-order" [{:text "reply one"} {:text "reply two"}]))
      (defer (do ((t :stop)) (os/rm gif))
        ((t :wait-for) "faux:off")
        (type-in t (string "first @" gif) "Enter" "second" "Enter")
        ((t :wait-for) "reply two")
        # The tree is the session's own order.
        ((t :wait-gone) "working")
        (type-in t "/tree" "Enter")
        ((t :wait-for) "Session tree")
        (def s ((t :wait-gone) "loading…"))
        (def at-first (string/find "first @" s (string/find "Session tree" s)))
        (def at-second (string/find "second" s (string/find "Session tree" s)))
        (is (and at-first at-second (< at-first at-second)) s)))

    (deftest the-first-run-welcome-signs-in-with-an-api-key-and-is-recorded
      # A model nothing signs in, on an agent dir that never showed the welcome.
      (def t (launch "welcome" [] :model "claude-sonnet-5-5"
                     :env ["ANTHROPIC_API_KEY=" "ANTHROPIC_OAUTH_TOKEN=" "GROQ_API_KEY=" "GROQ_API_KEYS="]))
      (defer ((t :stop))
        ((t :wait-for) "Welcome to Prime Agent")
        (type-in t "Down" "Enter")
        ((t :wait-for) "type to filter")
        (type-in t "groq")
        ((t :wait-for) "› Groq")
        (type-in t "Enter")
        ((t :wait-for) "Enter API key")
        (type-in t "gsk-1" "Enter")
        ((t :wait-for) "Signed in to groq")
        (def settings-path (string (t :dir) "/settings.json"))
        (def read-back |(when-let [st (os/stat settings-path)] (json/decode (slurp settings-path) :string)))
        (var settings (read-back))
        (def deadline (+ (os/clock :monotonic) 20))
        (while (and (not (get settings "onboardingShown")) (< (os/clock :monotonic) deadline))
          (ev/sleep 0.05)
          (set settings (read-back)))
        (is= [{"type" "api_key" "key" "gsk-1"} true]
             [(get (json/decode (slurp (string (t :dir) "/auth.json")) :string) "groq") (get settings "onboardingShown")])))

    (deftest the-tree-saves-a-label-and-folds-its-root
      (def t (launch "tree-label" [{:text "the answer"}]))
      (defer ((t :stop))
        ((t :wait-for) "faux:off")
        (type-in t "hi" "Enter")
        ((t :wait-for) "— answered")
        (type-in t "/tree" "Enter")
        # The selector's title shows while the tree loads, and a key then is
        # dropped: its filter line shows once the tree is there.
        ((t :wait-for) "filter: ")
        (type-in t "L")
        ((t :wait-for) "label: ")
        (type-in t "mark" "Enter")
        ((t :wait-for) "[mark]")
        # Under the all filter the root folds whole: Ctrl+Left climbs to it, then folds it.
        (type-in t "C-a" "C-Left" "C-Left")
        (is (string/find "⊞" ((t :wait-for) "⊞")))
        (type-in t "Escape")
        ((t :wait-gone) "Session tree")
        # Saved: the tree read again shows it.
        (type-in t "/tree" "Enter")
        (is (string/find "[mark]" ((t :wait-for) "[mark]")))))

    (deftest the-window-paints-in-the-theme-file-and-the-settings-row-switches-it
      (def t (launch "theme" [{:text "ok"}] :env ["COLORTERM=truecolor"]))
      (defer ((t :stop))
        (defn colored [] ((t :tmux) "capture-pane" "-p" "-e" "-t" "pa"))
        ((t :wait-for) "faux:off")
        # prime's accent, #7c6faf, in 24-bit color.
        (is (string/find "38;2;124;111;175" (colored)))
        (type-in t "/settings" "Enter")
        ((t :wait-for) "Auto-compact")
        (each _ (range 7) (type-in t "Down"))
        ((t :wait-for) "› Theme")
        # The theme list: moving onto dark previews it (#8abeb7, its accent)
        # before anything is saved; Enter keeps it for the next window.
        (type-in t "Enter")
        ((t :wait-for) "moving previews it")
        (type-in t "Down")
        (is (wait-until |(string/find "38;2;138;190;183" (colored))))
        (is (not (string/find `"theme"` (or (try (slurp (string (t :dir) "/settings.json")) ([_] nil)) ""))))
        (type-in t "Enter")
        ((t :wait-for) "Theme: dark, now")
        (is (string/find `"theme": "dark"` (slurp (string (t :dir) "/settings.json"))))))

    (deftest ctrl-z-suspends-to-the-shell-and-fg-brings-the-window-back
      (def t (launch "suspend" [{:text "ok"}] :job-control true))
      (defer ((t :stop))
        ((t :wait-for) "faux:off")
        (type-in t "draft")
        ((t :wait-for) "> draft")
        (type-in t "C-z")
        # The shell has the terminal back, as it was: its prompt, no frame.
        (def s1 ((t :wait-for) "Stopped"))
        (is (not (string/find "faux:off" s1)) s1)
        (type-in t "fg" "Enter")
        # The whole frame is back, the draft kept, and the keys reach it.
        (def s2 ((t :wait-for) "faux:off"))
        (is (string/find "> draft" s2) s2)
        (type-in t "!")
        (is (string/find "> draft!" ((t :wait-for) "> draft!")))))))

(report)
