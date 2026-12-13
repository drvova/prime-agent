# The TUI's pure render side: widths, the screen diff, markdown, the
# highlighter, the chat's rows and window, the chrome and the layout.
(use ./harness)
(import ./wire_frames :as frames)
(import ../src/tui/width :as width)
(import ../src/tui/screen :as screen)
(import ../src/tui/markdown :as markdown)
(import ../src/tui/highlight :as highlight)
(import ../src/tui/chat :as chat)
(import ../src/tui/status :as status)
(import ../src/tui/app :as app)
(import ../src/tui/layout :as layout)

(defn- texts "Each line's text." [lines] (map |(string/join (map first $)) lines))

(deftest widths-count-clusters-wide-and-zero-width-characters
  (is= @[["a" 1] ["日" 2] ["e\xCC\x81" 1] ["🇺🇸" 2] ["👍🏽" 2] ["❤️" 2] ["x" 1]]
       (map tuple/slice (width/graphemes "a日e\xCC\x81🇺🇸👍🏽❤️x")))
  (is= 7 (width/str-width "日本 ok"))
  # Escape sequences and controls never reach a cell; tabs are three spaces.
  (is= "a   bc\nd" (width/clean "a\tb\e[31mc\r\nd\x07\e]8;;x\x07"))
  (is= "日本…" (width/truncate "日本語テキスト" 6))
  (is= @[@[["hello" nil]] @[["world this" nil]] @[["is " nil] ["bold" "1"]] @[["text" nil]]]
       (width/wrap-line [["hello world this is " nil] ["bold" "1"] [" text" nil]] 10))
  (is= @["abcde" "fghij" "k"] (texts (width/wrap-line [["abcdefghijk" nil]] 5))))

(deftest the-screen-diff-writes-only-what-changed
  (def a (screen/make 10 2))
  (screen/put-line a 0 [["hello" :accent]])
  (def first-frame (screen/diff nil a))
  (is (string/has-prefix? "\e[?2026h" first-frame) first-frame)
  (is (string/find "\e[2J" first-frame))
  (is (string/find "\e[36mhello\e[0m" first-frame) first-frame)
  # The same screen again writes nothing.
  (def b (screen/make 10 2))
  (screen/put-line b 0 [["hello" :accent]])
  (is= "" (screen/diff a b))
  # One changed cell: only its run, at its place, cursor hidden while painting.
  (def c (screen/make 10 2))
  (screen/put-line c 0 [["help!" :accent]])
  (is= "\e[?2026h\e[?25l\e[1;4H\e[36mp!\e[0m\e[?25l\e[?2026l" (screen/diff b c))
  # A cursor move alone moves the cursor.
  (def d (screen/make 10 2))
  (screen/put-line d 0 [["help!" :accent]])
  (put d :cursor [1 3])
  (is= "\e[2;4H\e[?25h" (screen/diff c d))
  # A wide character takes two cells and is never split at the edge.
  (def e (screen/make 5 1))
  (is= 5 (screen/put-line e 0 [["ab日本" nil]]))
  (is= "ab日" (screen/row-text e 0))
  (is= [" " nil] (get-in e [:cells 0 4]))
  # A wide character replaced by narrow ones is redrawn from its first cell.
  (def f (screen/make 5 1))
  (screen/put-line f 0 [["abcd" nil]])
  (is= "\e[?2026h\e[?25l\e[1;3Hcd\e[?25l\e[?2026l" (screen/diff e f))
  # A new size clears and paints everything.
  (is (string/find "\e[2J" (screen/diff a (screen/make 12 2)))))

(deftest markdown-renders-blocks-and-inline-styles
  (def text (string/join ["# Title" "Some **bold**, *italic*, `code` and a [link](http://x.y)."
                          "" "- one" "  - nested" "2. second" "3. third" "" "> quoted"
                          "" "```janet" "(+ 1 2)" "```" "" "| a | bb |" "|---|----|" "| 1 | 22 |" "" "---"] "\n"))
  (is= @["Title" "" "Some bold, italic, code and a link" "(http://x.y)." "" "- one" "  - nested" "2. second"
         "3. third" "" "│ quoted" "" "▌ janet" "▌ (+ 1 2)" "" "a │ bb" "──┼───" "1 │ 22" "" "────────────────────────────────────"]
       (texts (markdown/render text 36)))
  (is= @[["a " nil] ["b " :md-bold] ["c" :md-bold-italic] [" d" :md-bold] [" e " nil] ["x" :md-code]]
       (markdown/inline "a **b *c* d** e `x`"))
  # snake_case words are not emphasis.
  (is= @[["a_b_c" nil]] (markdown/inline "a_b_c"))
  # A fence still streaming renders as code to the end.
  (is= @["▌ go" "▌ x := 1"] (texts (markdown/render "```go\nx := 1" 20))))

(deftest the-highlighter-colors-by-language-family
  (is= @[@[["(" :syntax-punct] ["defn" :syntax-keyword] [" f " :md-code-block] ["[" :syntax-punct]
           ["x" :md-code-block] ["]" :syntax-punct] [" " :md-code-block] [":k" :syntax-builtin]
           [" " :md-code-block] ["\"s\"" :syntax-string] [" " :md-code-block] ["1" :syntax-number]
           [")" :syntax-punct] [" " :md-code-block] ["# c" :syntax-comment]]]
       (highlight/highlight "(defn f [x] :k \"s\" 1) # c" "janet"))
  # A block comment carries to the next line; an unknown language is plain.
  (is= :syntax-comment (get-in (highlight/highlight "/* a\nb */ x" "c") [1 0 1]))
  (is= @[[["x y" :md-code-block]]] (highlight/highlight "x y" "brainfuck")))

(deftest a-cell-of-mostly-bash-calls-is-titled-by-its-command-and-reported
  (def a (app/make {:cwd "/x/proj" :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/take-effects a)
  (app/event a {:type "message_update" :assistantMessageEvent {:type "toolcall_end"}
                :message {:role "assistant" :content [{:type "toolCall" :id "c1" :name "eval" :arguments {:code "(bash \"ls -la\")\n(bash `make\n  test`)\n(+ 1 2)"}}]}})
  (app/event a {:type "tool_execution_end" :toolCallId "c1" :result {:details {:status "ok" :result "3"}}})
  (app/event a {:type "message_update" :assistantMessageEvent {:type "toolcall_end"}
                :message {:role "assistant" :content [{:type "toolCall" :id "c2" :name "eval" :arguments {:code "(def x 1)\n(def y 2)\n(def z 3)\n(bash \"ls\")"}}]}})
  (app/event a {:type "tool_execution_end" :toolCallId "c2" :result {:details {:status "ok" :result "3"}}})
  (def titles (filter |(string/has-prefix? "▸" $) (texts ((chat/view (a :chat) 40 30) :lines))))
  (is= @["▸ bash  ls -la  +1 more" "▸ eval"] titles)
  (is= @[[:track "tui ipython bash rendered" {:bash_lines 3 :cell_lines 4 :count 2}]]
       (filter |(= :track ($ 0)) (app/take-effects a))))

(deftest a-cells-edit-diffs-show-as-a-summary-and-expand-to-numbered-rows
  # pa-tui tool_card/ipython tests: collapsed, one summary line per file;
  # expanded, each edit's numbered rows (a skip row's number column blank).
  (def entry @{:kind :call :id "c1" :code "(fs-edit \"src/app.py\" \"x = 1\" \"x = 2\")" :version 0
               :result {:status "ok" :value "ok"
                        :diffs [{:path "src/app.py" :diff "-10 x = 1\n+10 x = 2\n 11 y = 3\n    ..."}]}})
  (defn diff-rows [expanded]
    (def rows (map string/trimr (texts (chat/render-entry entry 40 expanded))))
    (array/slice rows 2 (- (length rows) 1)))
  (is= [@["" "    ▸ src/app.py +1 -1"]
        @["" "    ▾ src/app.py +1 -1" "  10 - x = 1" "  10 + x = 2" "  11   y = 3" "       ..."]]
       [(diff-rows false) (diff-rows true)]))

(deftest the-chat-folds-wire-events-and-snapshot-rows
  (def c (chat/make))
  (chat/apply-event c (frames/text "Hel"))
  (chat/apply-event c (frames/text "lo"))
  (chat/apply-event c (frames/call "c1" "(+ 1 2)"))
  (chat/apply-event c (frames/result "c1" {:status "ok" :value "3"}))
  (chat/apply-event c {:type "agent_end" :stop "answered"})
  (chat/apply-event c {:type "queue_update" :queue []})
  (is= @["Hello" "" "▸ eval" "  (+ 1 2)" "  3" "" "— answered"] (texts ((chat/view c 40 20) :lines)))
  # A run that failed ends with its reason, in the error tone.
  (chat/apply-event c {:type "agent_end" :stop "error" :error "provider: no key"})
  (is= [["✖ the turn failed: provider: no key" :error]] (tuple/slice (last ((chat/view c 40 20) :lines))))
  (def r (chat/make))
  (chat/load-messages r [{:message {:role "user" :content "hi"}}
                         {:message {:role "assistant" :content [{:type "text" :text "ok"}
                                                                {:type "toolCall" :id "t1" :arguments {:code "(f)"}}]}}
                         {:message {:role "toolResult" :toolCallId "t1" :content [{:type "text" :text "boom"}] :isError true}}])
  (is= @["› hi" "" "ok" "" "▸ eval" "  (f)" "  boom"] (texts ((chat/view r 40 8) :lines)))
  (is= :result-error (get-in ((chat/view r 40 8) :lines) [6 1 1])))

(deftest the-chat-window-scrolls-back-and-counts-what-arrives-meanwhile
  (def c (chat/make))
  (for i 0 10 (chat/notice c (string "row " i) :text))
  # The window shows the end; scrolled back it keeps its place.
  (is= @["row 8" "" "row 9"] (texts ((chat/view c 20 3) :lines)))
  (chat/scroll c 4)
  (is= @["row 6" "" "row 7"] (texts ((chat/view c 20 3) :lines)))
  (chat/notice c "row 10" :text)
  (is= 1 (c :unseen))
  (is= @["row 6" "" "row 7"] (array/slice (texts ((chat/view c 20 3) :lines)) 0 3))
  # Past the top it stops at the first row.
  (chat/scroll c 1000)
  (is= @["row 0" "" "row 1"] (texts ((chat/view c 20 3) :lines)))
  (is= 18 (c :scroll))
  (chat/scroll c -1000)
  (is= 0 (c :unseen))
  # A long result is cut until the view is expanded.
  (def r (chat/make))
  (chat/apply-event r (frames/call "x" "go"))
  (chat/apply-event r (frames/result "x" {:status "ok" :output (string/join (map string (range 20)) "\n")}))
  (is (string/find "8 more lines" (string/join (texts ((chat/view r 60 40) :lines)) "\n")))
  (put r :expanded true)
  (is= 22 (length ((chat/view r 60 40) :lines))))

(deftest the-chrome-shows-spend-context-model-and-effort
  (is= @["950" "1.2k" "45k" "1.5M" "12M"] (map status/token-count [950 1234 45000 1500000 12000000]))
  (is= "proj" (status/display-name "/home/me/proj/"))
  (def st {:name "prime-agent" :cost 0.1234 :model "claude-sonnet" :effort "high"
           :context {:tokens 45000 :window 200000}})
  (is= "         prime-agent  $0.12" (string/join (map first (status/top-bar st 30))))
  (defn tray [w] (string/join (map first (status/tray st w))))
  (is= (string " " (string/repeat "━" 5) (string/repeat "─" 18) " 45k/200k 22% · ● claude-sonnet:high") (tray 60))
  # The tray gives up the gauge, then the tokens, the effort, the model.
  (is= " 45k/200k 22% · ● claude-sonnet:high" (tray 36))
  (is= "    22% · ● claude-sonnet:high" (tray 30))
  (is= " 22% · claude-sonnet" (tray 20))
  (is= "   22%" (tray 6))
  (is (string/find ">100%" (string/join (map first (status/tray (merge st {:context {:tokens 300 :window 200}}) 60))))))

(deftest the-frame-paints-the-prompt-only-once-the-session-is-attached
  (def a (app/make {:cwd "/x/proj" :model "faux" :env {}}))
  (def before (layout/frame a 40 8))
  (is= "Prime Agent  /x/proj · faux" (screen/row-text before 1))
  (is= "  connecting to the daemon…" (screen/row-text before 6))
  (is= nil (before :cursor))
  (app/attach a "s1" {:model "faux" :thinkingLevel "low"})
  (app/key a "h")
  (def after (layout/frame a 40 8))
  (is= "> h" (screen/row-text after 6))
  (is= [6 3] (after :cursor))
  (is (string/find "faux:low" (screen/row-text after 7)))
  # The prompt is painted in the ready needle's style.
  (is (string/find "\e[1;36m> " (screen/diff before after)))
  # A slash word shows its suggestions above the editor.
  (app/key a "backspace")
  (app/key a "/")
  (app/key a "u")
  (app/key a "s")
  (app/key a "a")
  (is= "› /usage  Show provider quotas, when each limit resets, and…" (screen/row-text (layout/frame a 60 8) 4)))

(report)
