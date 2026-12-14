# The TUI's live line and its run summary (src/tui/loader.janet), a cell
# card's tinted, highlighted edit diffs and the click that folds them
# (src/tui/cell_diffs.janet), and the exit counters of the bash shortcut,
# the scoped models, the parked messages' dispatch and the rewinds.
(use ./harness)
(import ./wire_frames :as frames)
(import ../src/tui/app :as app)
(import ../src/tui/chat :as chat)
(import ../src/tui/loader :as loader)
(import ../src/tui/layout :as layout)
(import ../src/tui/screen :as screen)
(import ../src/tui/theme :as theme)
(import ../src/tui/keybindings :as kb)
(import ../src/tui/queue_strip :as queue-strip)
(import ../src/tui/tree_selector :as tree-selector)

(def tmp (temp-dir "tui-live"))

(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- texts [lines] (map |(string/trimr (string/join (map first $))) lines))
(defn- attached []
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/take-effects a)
  a)
(defn- counters [a ks] (table ;(mapcat |[$ (get-in a [:counters $])] ks)))

(deftest the-elapsed-time-reads-as-the-live-line-writes-it
  (is= @["7s" "2m 05s" "1h 02m 05s" "1d 01h 02m 05s"] (map loader/elapsed-text [7 125 3725 90125])))

(deftest the-live-line-follows-the-run-and-leaves-its-summary
  (def a (attached))
  (put a :now-ms 1000)
  (press a "g" "o" "enter")
  (defn line [] (get (texts (loader/render a 100)) 1))
  (def stop (string " " (kb/hint (a :keymap) "app.input.clear") "   stop"))
  (put a :now-ms 3000)
  (app/event a {:type "message_update" :assistantMessageEvent {:type "text_delta" :delta "abcd"}
                :message {:role "assistant" :content [{:type "text" :text (string/repeat "abcd" 10)}]}})
  (is (string/has-suffix? stop (line)) (line))
  (is (string/find "Writing · 2s · ↓ 10 tokens" (line)) (line))
  # A running cell names itself: its first bash command.
  (app/event a {:type "tool_execution_start" :toolCallId "c1" :args {:code "(bash \"ls -la\")"}})
  (is (string/find "Running bash ls -la · 2s · ↑ 10 tokens" (line)) (line))
  (app/event a {:type "tool_execution_end" :toolCallId "c1" :result {:details {:status "ok" :result "x"}}})
  (is (string/find "Waiting · 2s · ↑ 10 tokens" (line)) (line))
  # Quiet past three seconds with no cell running: the model is waited on.
  (put a :now-ms 7000)
  (is (string/find "Waiting on the model · 6s · quiet 4s · ↑ 10 tokens" (line)) (line))
  # The stall a frame showed counts once, when the session is heard again.
  (app/event a {:type "message_start" :message {:role "assistant"}})
  (app/event a {:type "message_end" :message {:role "assistant" :usage {:input 40 :output 12 :cacheRead 40 :cacheWrite 0
                                                                       :totalTokens 120}}})
  (app/event a {:type "agent_end" :stop "stop"})
  (is (empty? (loader/render a 100)))
  (is= @["— stop" "" "Worked for 6s · 1 tool call · 120 tokens · 50% cached"]
       (array/slice (texts ((chat/view (a :chat) 60 20) :lines)) -4))
  # A row too narrow for the cache's share drops it.
  (is= "Worked for 6s · 1 tool call · 120 tokens" (last (texts ((chat/view (a :chat) 50 20) :lines))))
  (is= @{:tui_live_tool_timer_count 1 :tui_stall_shown_count 1 :feature_summary_completed_count 1}
       (counters a [:tui_live_tool_timer_count :tui_stall_shown_count :feature_summary_completed_count])))

(deftest the-live-line-sits-under-the-chat-while-the-run-works
  (def a (attached))
  (put a :now-ms 0)
  (press a "h" "i" "enter")
  (def scr (layout/frame a 60 12))
  (def rows (seq [r :range [0 12]] (screen/row-text scr r)))
  (def at (find-index |(string/find "Waiting · 0s" $) rows))
  (is (and at (string/find "› hi" (rows (- at 2)))) (string/join rows "\n")))

(def- edit
  {:path "src/app.py" :diff "-10 x = 1\n+10 x = 2\n 11 y = 3"})

(deftest a-diffs-rows-are-tinted-and-highlighted-by-the-files-language
  (def entry @{:kind :call :id "c1" :code "(fs-edit \"src/app.py\" \"x = 1\" \"x = 2\")" :version 0
               :result {:status "ok" :value "ok" :diffs [edit]}})
  (defn rows [] (array/slice (chat/render-entry entry 24 true) 5 8))
  (def before (theme/terminal :color-mode))
  (defer (put theme/terminal :color-mode before)
    (put theme/terminal :color-mode :truecolor)
    (is= @[@[[" " nil] [" 10 - " [:diff-removed :diff-removed-bg]] ["x = " [:md-code-block :diff-removed-bg]]
             ["1" [:syntax-number :diff-removed-bg]] [(string/repeat " " 12) :diff-removed-bg]]
           @[[" " nil] [" 10 + " [:diff-added :diff-added-bg]] ["x = " [:md-code-block :diff-added-bg]]
             ["2" [:syntax-number :diff-added-bg]] [(string/repeat " " 12) :diff-added-bg]]
           @[[" " nil] [" 11   " [:diff-context :tool-panel-bg]] ["y = " [:md-code-block :tool-panel-bg]]
             ["3" [:syntax-number :tool-panel-bg]] [(string/repeat " " 12) :tool-panel-bg]]]
         (rows))
    # A terminal without 24-bit color marks a changed row by its text's color, untinted.
    (put theme/terminal :color-mode :256)
    (put entry :version 1)
    (is= @[" " " 10 - " "x = 1"] (map first (array/slice ((rows) 0) 0 3)))
    (is= @[[:diff-removed :tool-panel-bg] [:diff-removed :tool-panel-bg]] (map |($ 1) (array/slice ((rows) 0) 1 3))))
  # A tuple of roles paints as their parameters together.
  (is= (string (theme/style :syntax-number) ";" (theme/style :diff-added-bg)) (theme/style [:syntax-number :diff-added-bg])))

(deftest a-click-on-a-diffs-summary-folds-that-cells-diffs-and-the-expansion-key-resets-it
  (def a (attached))
  (app/event a (frames/call "c1" "(fs-write \"src/app.py\" \"x = 2\")"))
  (app/event a {:type "tool_execution_end" :toolCallId "c1" :result {:details {:status "ok" :result "ok" :diffs [edit]}}})
  (defn screen-rows [] (def scr (layout/frame a 60 20)) (seq [r :range [0 20]] (screen/row-text scr r)))
  (def at (find-index |(string/find "▸ src/app.py +1 -1" $) (screen-rows)))
  (is at)
  (app/key a {:mouse :press :x 8 :y at :button 0 :at 0})
  (app/key a {:mouse :release :x 8 :y at :button 0})
  (def shown (screen-rows))
  (is (find |(string/find "▾ src/app.py +1 -1" $) shown) (string/join shown "\n"))
  (is (find |(string/find "10 + x = 2" $) shown) (string/join shown "\n"))
  # A click elsewhere on the card is the card's own (its result rows).
  (is= [1 nil] [(a :diff-toggles) (a :card-toggles)])
  # The expansion key puts every block back at the view's level: expanded.
  (press a "ctrl+o")
  (is (find |(string/find "▾ src/app.py" $) (screen-rows)))
  (press a "ctrl+o")
  (is (find |(string/find "▸ src/app.py" $) (screen-rows))))

(deftest the-shortcut-the-dispatch-the-scope-and-the-rewinds-count-on-exit
  (def a (attached))
  # A ! command counts as it is sent, its run as it settles.
  (press a "!" "l" "s" "enter")
  (is= @{:tui_bash_shortcut_count 1} (counters a [:tui_bash_shortcut_count :tui_bash_bang_count]))
  (app/event a {:type "bash_end" :command "ls" :exitCode 0 :output ""})
  # Esc on a running turn with parked messages dispatches them now; the strip says so.
  (press a "w" "o" "r" "k" "enter" "l" "a" "t" "e" "r" "enter")
  (app/event a {:type "queue_update" :queue {:steering ["later"] :followUp []}})
  (is= @["⌎ Steering: later — Esc dispatches now"]
       (texts (queue-strip/render (a :queue) 60 nil nil (kb/hint (a :keymap) "app.input.clear"))))
  (press a "escape")
  # Alt+M cycles the scoped models: a cycle counts once its answer moved the model.
  (press a "alt+m" "alt+m")
  (def cycles (filter |(= (get $ 1) "session.cycle_model") (app/take-effects a)))
  (app/reply a (last (cycles 0)) false "no scoped models")
  (app/reply a (last (cycles 1)) true {:model {:provider "anthropic" :id "claude-haiku"} :thinkingLevel "low"})
  (tree-selector/count-rewind a {:restoreFiles true} {:restored 2 :removed []})
  (tree-selector/count-rewind a {:restoreFiles true} {:error "dirty"})
  (is= @{:tui_bash_shortcut_count 1 :tui_bash_bang_count 1 :tui_queue_dispatch_count 1 :tui_scoped_models_count 1
         :feature_rewind_completed_count 1 :feature_rewind_failed_count 1}
       (counters a [:tui_bash_shortcut_count :tui_bash_bang_count :tui_queue_dispatch_count :tui_scoped_models_count
                    :feature_rewind_completed_count :feature_rewind_failed_count])))

(report)
