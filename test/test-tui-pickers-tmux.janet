# The pickers and settings screens in a real terminal: tmux runs
# `prime-agent` (test/tui_tmux.janet), the test types into it and waits for
# what each screen should show.
(use ./harness)
(use ./tui_tmux)

(defn- tray "The screen's last non-empty row (the tray)." [s] (last (string/split "\n" (string/trimr s))))

(if (tmux-missing?)
  # Skipped, not failed: tmux is what these tests drive.
  (print "  skip pickers-in-tmux: tmux is not installed")
  (do
    (deftest the-model-and-effort-pickers-switch-the-session
      (def t (launch "model" []))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/model" "Enter")
        (def s1 ((t :wait-for) "Select model"))
        (is (string/find "● faux" ((t :wait-for) "● faux")) s1)
        (type-in t "haiku-5")
        (is (string/find "claude-haiku-5-5" ((t :wait-gone) "● faux")))
        (type-in t "Enter")
        (def s2 ((t :wait-for) "model: claude-haiku-5-5"))
        (is (string/find "claude-haiku-5-5" (tray s2)) s2)
        (is (not (string/find "Select model" s2)) s2)
        # /effort lists the new model's levels, the current one marked.
        (type-in t "/effort" "Enter")
        (def s3 ((t :wait-for) "( ) high"))
        (is (string/find "(•) off" s3) s3)
        (type-in t "hi" "Enter")
        (def s4 ((t :wait-for) "thinking level: high"))
        (is (string/find "claude-haiku-5-5:high" (tray s4)) s4)
        # Ctrl+L opens the picker again, Escape closes it.
        (type-in t "C-l")
        ((t :wait-for) "Select model")
        (type-in t "Escape")
        (is (not (string/find "Select model" ((t :wait-gone) "Select model"))))))

    (deftest the-trays-model-and-a-pickers-row-take-clicks
      (def t (launch "clicks" []))
      (defn click-on "A plain click on `text`'s first cell in screen `s`." [s text]
        (def lines (string/split "\n" s))
        (def row (find-index |(string/find text $) lines))
        (def col (string/find text (lines row)))
        (def at (string ";" (inc col) ";" (inc row)))
        ((t :tmux) "send-keys" "-t" "pa" "-l" (string "\e[<0" at "M\e[<0" at "m")))
      (defer ((t :stop))
        (def s0 ((t :wait-for) "> "))
        # The tray's model id opens the model picker.
        (click-on s0 (string/trim (tray s0)))
        ((t :wait-for) "Select model")
        (type-in t "Escape")
        ((t :wait-gone) "Select model")
        # A click on the effort picker's row applies it, unlisted for faux.
        (type-in t "/effort" "Enter")
        (def s1 ((t :wait-for) "( ) max"))
        (is (string/find "Not listed for this model; sent as asked" s1) s1)
        (click-on s1 "( ) max")
        (def s2 ((t :wait-for) "thinking level: max"))
        (is (string/find "faux:max" (tray s2)) s2)))

    (deftest the-sessions-picker-renames-resumes-and-deletes
      # The clone copies its source's messages with their times, so the two
      # rows tie on their modified time and are ordered by their random ids:
      # a row is reached by where the screen shows it, never by a fixed order.
      (def t (launch "sessions" [{:text "first answer"}]))
      (defn to-row
        "Move the highlight of a two-row picker on `screen` to the row holding `text`."
        [screen text]
        (def rows (filter |(string/find "msgs" $) (string/split "\n" screen)))
        (def at (find-index |(string/has-prefix? "› " $) rows))
        (def want (find-index |(string/find text $) rows))
        (cond (< want at) (type-in t "Up") (> want at) (type-in t "Down")))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "hello there" "Enter")
        ((t :wait-for) "— answered")
        # A copy of the session to have two. The command's answer prints
        # "now in" before the window follows the copy; the copy's own chat
        # (its restore notice) is the switch done.
        (type-in t "/clone" "Enter")
        ((t :wait-for) "with a fresh kernel")
        (type-in t "/resume" "Enter")
        (def s1 ((t :wait-for) "(this session)"))
        (is (string/find "Resume a session  this folder · 2" s1) s1)
        (is (string/find "  ● hello there  " s1) s1)
        # Rename this one in place.
        (to-row s1 "(this session)")
        (type-in t "C-r")
        ((t :wait-for) "Rename:")
        (type-in t "copy one" "Enter")
        (def s2 ((t :wait-for) "copy one"))
        (is (string/find "copy one  (this session)" s2) s2)
        (is (string/find "copy one" (first (string/split "\n" s2))) s2)
        # Resume the other one.
        (to-row s2 "hello there")
        (type-in t "Enter")
        (def s3 ((t :wait-gone) "Resume a session"))
        (is (string/find "first answer" s3) s3)
        # Delete the copy from there.
        (type-in t "/resume" "Enter")
        (def s4 ((t :wait-for) "this folder · 2"))
        (to-row s4 "copy one")
        (type-in t "C-x")
        ((t :wait-for) "Delete \"copy one\"? y/n")
        (type-in t "y")
        (def s5 ((t :wait-gone) "copy one"))
        (is (string/find "this folder · 1" s5) s5)))

    (deftest the-heartbeats-view-pauses-a-heartbeat
      (def t (launch "heartbeats"
                     [{:code `(event-define "build watch" :kind "heartbeat" :prompt "check the build" :timer {:every "1h"})`}
                      {:text "watching"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "watch the build" "Enter")
        ((t :wait-for) "— answered")
        (type-in t "/heartbeats" "Enter")
        (def s1 ((t :wait-for) "every 1h"))
        (is (string/find "› ● build watch" s1) s1)
        (type-in t "Enter")
        (def s2 ((t :wait-for) "Created by: the agent"))
        (is (string/find "› Pause" s2) s2)
        (type-in t "Enter")
        (def s3 ((t :wait-for) "‖ build watch"))
        (is (string/find "paused" s3) s3)))

    (deftest the-settings-menu-switches-a-setting
      (def t (launch "settings" []))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "/settings" "Enter")
        (def s1 ((t :wait-for) "Auto-compact"))
        (is (string/find "1 General" s1) s1)
        (type-in t "Enter")
        ((t :wait-for) "Auto-compact: off, now")
        (type-in t "3" "Enter")
        (def s2 ((t :wait-for) "Tree filter: labeled-only"))
        (is (string/find "the next time /tree opens" s2) s2)
        (def saved (slurp (string (t :dir) "/settings.json")))
        (is (string/find "\"treeFilterMode\": \"labeled-only\"" saved) saved)))

    (deftest the-tree-moves-back-and-the-fork-selector-forks
      (def t (launch "tree" [{:text "answer one"} {:text "answer two"} {:text "the reply it left was two"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "first question" "Enter")
        ((t :wait-for) "answer one")
        (type-in t "second question" "Enter")
        ((t :wait-for) "answer two")
        # The tree opens on the user messages, the leaf's prompt selected.
        (type-in t "/tree" "Enter")
        (def s1 ((t :wait-for) "Session tree"))
        (is (string/find "› • user: second question" ((t :wait-for) "user: second question")) s1)
        # Enter asks what to restore (the conversation only), then to summarize the branch left.
        (type-in t "Enter")
        ((t :wait-for) "› Restore code and conversation")
        (type-in t "Down")
        ((t :wait-for) "› Restore conversation only")
        (type-in t "Enter")
        ((t :wait-for) "Summarize branch?")
        (type-in t "Down")
        ((t :wait-for) "› Summarize")
        (type-in t "Enter")
        # The second prompt is re-entered: back in the editor, its answer gone
        # from the chat and summarized under the first.
        (def s2 ((t :wait-for) "the reply it left was two"))
        (is (string/find "> second question" s2) s2)
        (is (string/find "answer one" s2) s2)
        (is (not (string/find "answer two" s2)) s2)
        (type-in t "C-u")
        ((t :wait-gone) "> second question")
        # /fork continues in a new session from before the newest prompt,
        # that prompt back in the editor.
        (type-in t "/fork" "Enter")
        # The selector's title shows while its list loads: wait for the list.
        (def s3 ((t :wait-for) "› second question"))
        (is (string/find "Fork from a message" s3) s3)
        (type-in t "Enter")
        (def s4 ((t :wait-for) "now in"))
        (is (string/find "> second question" s4) s4)
        (is (string/find "answer one" s4) s4)
        (is (not (string/find "answer two" s4)) s4)))))

(report)
