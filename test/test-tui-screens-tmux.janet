# The screens ported last, in a real terminal (test/tui_tmux.janet): the
# transcript search, the queued messages' browse, the session changes
# panel, /new, and the image paste.
(use ./harness)
(use ./tui_tmux)

(if (tmux-missing?)
  (print "  skip tui-screens-in-tmux: tmux is not installed")
  (do
    (deftest the-transcript-search-finds-and-counts-matches
      (def t (launch "search" [{:text "alpha one"} {:text "beta two"} {:text "alpha three"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (each [p a] [["first" "alpha one"] ["second" "beta two"] ["third" "alpha three"]]
          (type-in t p "Enter")
          ((t :wait-for) a))
        (type-in t "M-/")
        ((t :wait-for) "/ ")
        (type-in t "alpha")
        (is (string/find "of 2" ((t :wait-for) "of 2")))
        (type-in t "Escape")
        (is (not (string/find "of 2" ((t :wait-gone) "of 2"))))))

    (deftest a-queued-message-is-browsed-while-a-turn-runs
      (def t (launch "queue" [{:code "(bash \"/bin/sleep 30\")"} {:text "done"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "go" "Enter")
        ((t :wait-for) " working ")
        # Typed while the turn runs, the follow-up waits in the strip.
        (type-in t "later")
        ((t :wait-for) "> later")
        (type-in t "M-Enter")
        ((t :wait-for) "⌎ Follow-up: later")
        (type-in t "M-Up")
        (def s ((t :wait-for) "Alt+Up/Alt+Down browse"))
        (is (string/find "› later" s) s)
        (is (string/find "> later" s) s)
        (type-in t "C-c")))

    (deftest the-changes-panel-lists-a-turns-files-and-attaches-a-diff
      (def work (string tmp "/changes-work"))
      (os/mkdir work)
      (spit (string work "/kept.txt") "kept\n")
      (def t (launch "changes" [{:code "(fs-write \"new.txt\" \"hi\\n\")"} {:text "wrote it"}] :cwd work))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "write" "Enter")
        ((t :wait-for) "wrote it")
        (type-in t "/diff" "Enter")
        (def s ((t :wait-for) "1 file · +1 -0"))
        (is (string/find "1 file · +1 -0" s) s)
        (is (string/find "Changes · this turn" s) s)
        (is (string/find "› new.txt" s) s)
        # The cell's diff: no check ran after it.
        (is (string/find "1 edit  no test after" s) s)
        (type-in t "a")
        (is (string/find "Attached the diff of new.txt" ((t :wait-for) "Attached the diff of new.txt")))))

    (deftest new-starts-a-named-session-and-an-empty-clipboard-says-so
      (def t (launch "new" [{:text "first"}]))
      (defer ((t :stop))
        ((t :wait-for) "> ")
        (type-in t "C-v")
        (is (string/find "Clipboard has no image" ((t :wait-for) "Clipboard has no image")))
        (type-in t "/new --name fresh" "Enter")
        (is (string/find "started session" ((t :wait-for) "started session")))))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
