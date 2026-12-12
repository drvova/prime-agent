# The TUI's views, pure: the todo tray, the `!` card, the question panel,
# `/btw`, the context window, the bash view and the agents view, fed keys,
# stream events and daemon replies, read from their lines and the effects
# they queue.
(use ./harness)
(import ../src/tui/app :as app)
(import ../src/tui/screens :as screens)
(import ../src/tui/layout :as layout)
(import ../src/tui/screen :as screen)
(import ../src/tui/todo_panel :as todo-panel)
(import ../src/tui/bash_card :as bash-card)
(import ../src/tui/context_view :as context-view)
(import ../src/tui/bash_view :as bash-view)
(import ../src/tui/agents_view :as agents-view)
(import ../src/tui/usage_view :as usage-view)
(import ../src/tui/chat :as chat)
(import ../src/tui/editor :as editor)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-views-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- texts "Each line's text." [lines] (map |(string/join (map first $)) lines))
(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- attached []
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux"})
  (app/take-effects a)
  a)
(defn- shown [a w h] (let [s (screens/top a)] (texts ((s :render) s a w h))))

(defn- item [id text status &opt note phase] {:id id :text text :status status :note note :phase phase})
(def todos [(item "1" "Read the session engine" "done")
            (item "2" "Add the todo host requests" "done" "pa-core")
            (item "3" "Wire the daemon surface" "in_progress" "attach caps")
            (item "4" "Render the tray" "pending")
            (item "5" "Write the kernel e2e test" "pending")])

(deftest the-todo-tray-shows-folds-and-shrinks-like-pa-tui
  (is= @["  Todos 2/5"
         "  ✓ Read the session engine"
         "  ✓ Add the todo host requests · pa-core"
         "  ▸ Wire the daemon surface · attach caps"
         "  ○ Render the tray"
         "  ○ Write the kernel e2e test"]
       (texts (todo-panel/render todos false "Alt+T" 80 40)))
  # Narrow: notes drop, text truncates; narrower still, the header names the current item.
  (is= @["  Todos 2/5" "  ✓ Read the session engine" "  ✓ Add the todo host reque…" "  ▸ Wire the daemon surface"
         "  ○ Render the tray" "  ○ Write the kernel e2e te…"]
       (texts (todo-panel/render todos false "Alt+T" 28 40)))
  (is= @["  Todos 2/5 · Wire …"] (texts (todo-panel/render todos false "Alt+T" 20 40)))
  (is= @["  Todos 2/5 · Wire the daemon surface"] (texts (todo-panel/render todos false "Alt+T" 80 10)))
  # A long list folds around the current item, and expands.
  (def long [;todos ;(map |(item (string $) (string "step " $) "pending") (range 6 13))])
  (is= @["  Todos 2/12 · Alt+T expand" "  ✓ Add the todo host requests · pa-core"
         "  ▸ Wire the daemon surface · attach caps" "  ○ Render the tray" "  ○ Write the kernel e2e test"
         "  ○ step 6" "    +7 more"]
       (texts (todo-panel/render long false "Alt+T" 80 40)))
  (def expanded (texts (todo-panel/render long true "Alt+T" 80 40)))
  (is= [13 "  Todos 2/12 · Alt+T collapse" "  ○ step 12"] [(length expanded) (first expanded) (last expanded)])
  # Finished: one summary row; empty: nothing.
  (is= @["  ✓ Todos 2/2 · all done"] (texts (todo-panel/render (take 2 todos) false "Alt+T" 80 40)))
  (is= @[] (todo-panel/render [] false "Alt+T" 80 40))
  # Phases head their items; closed items are struck through.
  (def phased [(item "a" "Read the parser" "done" nil "Investigate") (item "b" "Try the old lexer" "dropped" nil "Investigate")
               (item "c" "Fix the parser" "in_progress" nil "Fix") (item "d" "Run the suite" "pending" nil "Fix")])
  (def tray (todo-panel/render phased false "Alt+T" 80 40))
  (is= @["  Todos 2/4" "  Investigate 2/2" "    ✓ Read the parser" "    ✕ Try the old lexer" "  Fix 0/2"
         "    ▸ Fix the parser" "    ○ Run the suite"]
       (texts tray))
  (is= [:todo-done :todo-dropped :todo-current] [((get-in tray [2 3]) 1) ((get-in tray [3 3]) 1) ((get-in tray [5 3]) 1)]))

(deftest the-todo-tray-docks-above-the-editor-and-its-key-folds-it
  (def a (attached))
  (app/event a {:type "todo_update" :items [;todos ;(map |(item (string $) (string "step " $) "pending") (range 6 13))]})
  (def scr (layout/frame a 80 30))
  (def rows (map |(screen/row-text scr $) (range 30)))
  (def at (find-index |(string/has-prefix? "  Todos 2/12" $) rows))
  (is (and at (string/has-prefix? "──" (rows (+ at 7)))) rows)
  (press a "alt+t")
  (is (a :todos-expanded))
  (is (string/find "Alt+T collapse" (screen/text (layout/frame a 80 30))))
  # A finished list leaves the tray as the next prompt starts.
  (app/event a {:type "todo_update" :items [(item "1" "only" "done")]})
  (press a "h" "i" "enter")
  (is= nil (a :todos)))

(deftest bang-commands-run-on-the-session-and-show-as-cards
  (is= {:command "ls -la" :excluded false} (bash-card/parse-bang "  ! ls -la"))
  (is= {:command "env" :excluded true} (bash-card/parse-bang "!!env"))
  (is= :bare (bash-card/parse-bang "!! "))
  (is= nil (bash-card/parse-bang "hello !"))
  (def a (attached))
  (press a "!" "l" "s" "enter")
  (is= @[[:call "session.bash" {:command "ls" :excludeFromContext false} :silent]] (app/take-effects a))
  (is= false (a :running))
  (app/event a {:type "bash_start" :command "ls" :excluded false})
  (def card (last (get-in a [:chat :entries])))
  (is= @["! $ ls" "╰ Running…"] (texts (chat/render-entry card 40 false)))
  (app/event a {:type "bash_end" :command "ls" :exitCode 0 :output "a\nb\n" :cancelled false :truncated false})
  (is= @["! $ ls" "│ a" "│ b" "╰ ✓ exit 0"] (texts (chat/render-entry card 40 false)))
  # Ctrl+C stops a running command (no turn runs), and clears the editor once it ended.
  (app/event a {:type "bash_start" :command "sleep 9" :excluded false})
  (press a "ctrl+c")
  (is= @[[:call "session.abort_bash" {} :silent]] (app/take-effects a))
  (app/event a {:type "bash_end" :command "sleep 9" :cancelled true :truncated false})
  (press a "x" "ctrl+c")
  (is= @[] (app/take-effects a))
  (is= "" (editor/text (a :editor)))
  # A long output shows its tail; `!!` says it stays out of the context.
  (def out (string/join (map string (range 30)) "\n"))
  (is= ["!! $ seq" "│ … 10 earlier lines" "│ 10" "╰ ✖ exit 2 · not in the context"]
       (let [t (texts (bash-card/render {:command "seq" :excluded true :output out :exit-code 2} 40))]
         [(t 0) (t 1) (t 2) (last t)]))
  # A command that failed to run (no exit code, not cancelled) says so.
  (is= @["! $ ls" "│ error: spawn failed" "╰ ✖ failed to run"]
       (texts (bash-card/render {:command "ls" :output "error: spawn failed" :exit-code nil :cancelled false} 40)))
  # The replayed row renders the same card.
  (def c (chat/make))
  (chat/load-messages c [{:message {:role "bashExecution" :command "pwd" :output "/x\n" :exitCode 0 :cancelled false}}])
  (is= @["! $ pwd" "│ /x" "╰ ✓ exit 0"] (texts (chat/render-entry (last (c :entries)) 40 false))))

(defn- one-question
  "A question_open event of one question."
  [qid text &named choices kind default timeout expiresAt]
  {:type "question_open" :questionId qid :question text :timeout timeout :expiresAt expiresAt
   :items [{:text text :kind (or kind (if choices "single" "text")) :choices (map |{:value $} (or choices []))
            :default (or default []) :allowOther (truthy? choices) :cards []}]})

(defn- answered [qid & answers] [:call "session.answer_question" {:questionId qid :answers (array ;answers) :notes @[]} :silent])

(deftest a-question-opens-a-panel-that-answers-and-declines
  (def a (attached))
  (app/stream-event a {:event "agent/s1/stream" :data (one-question "q1" "Which one?" :choices ["red" "blue"])})
  (is= @["? Which one?" "› (•) 1. red" "  ( ) 2. blue" "      3. Other…" "↑↓ move · 1-9 pick · n note · Enter answer · Esc decline"]
       (shown a 60 10))
  (press a "down" "enter")
  (is= @[(answered "q1" ["blue"])] (app/take-effects a))
  (is= nil (screens/top a))
  # Several: Space toggles, Enter sends the checked ones.
  (app/event a (one-question "q2" "Which?" :choices ["a" "b" "c"] :kind "multi"))
  (press a " " "down" "down" " ")
  (is= "› [x] 3. c" ((shown a 60 10) 3))
  (press a "enter")
  (is= @[(answered "q2" @["a" "c"])] (app/take-effects a))
  # A typed answer through Other…, and a decline.
  (app/event a (one-question "q3" "Name?" :choices ["x" "y"]))
  (press a "down" "down" "enter" "z" "e" "d" "enter")
  (is= @[(answered "q3" ["zed"])] (app/take-effects a))
  (app/event a (one-question "q4" "Free?"))
  (is= @["? Free?" "  ┃ Type your answer" "Enter answer · Esc decline"] (shown a 60 10))
  (press a "escape")
  (is= @[[:call "session.answer_question" {:questionId "q4" :decline true} :silent]] (app/take-effects a))
  # Closed elsewhere (a timeout, another client): the panel goes.
  (app/event a (one-question "q5" "Later?" :choices ["y" "n"]))
  (app/event a {:type "question_closed" :questionId "q5" :status "timed_out"})
  (is= nil (screens/top a)))

(def- form-event
  {:type "question_open" :questionId "f1" :question "Which database?" :context "Compose runs **Postgres**."
   :items [{:key "db" :text "Which database?" :kind "single" :allowOther true :default ["sqlite"] :cards []
            :choices [{:value "pg" :label "Postgres" :description "in compose"} {:value "sqlite"}]}
           {:key "slow" :text "Run the slow suite?" :kind "yes_no" :default ["no"] :choices [] :cards []}
           {:key "keep" :text "Keep these?" :kind "deck" :default [] :choices [] :cards ["a.txt" "b.txt" "c.txt"]}]})

(deftest a-form-walks-its-questions-with-notes-and-a-deck
  (def a (attached))
  (app/event a form-event)
  # The recommendation is preselected; the context shows above.
  (is= @["  Compose runs Postgres." "" "? Which database? (1/3)" "  ( ) 1. Postgres  in compose" "› (•) 2. sqlite"
         "      3. Other…" "2 more questions" "↑↓ move · 1-9 pick · n note · Enter next · Esc decline"]
       (shown a 60 20))
  # A note on Postgres, then pick it.
  (press a "up" "n" "p" "1" "6" "enter")
  (is= "› (•) 1. Postgres  ✎ note  in compose" ((shown a 60 20) 3))
  (press a "enter")
  (is= @["  Compose runs Postgres." "" "✓ Which database? → Postgres" "? Run the slow suite? (2/3)"
         "  ( ) 1. Yes" "› (•) 2. No" "1 more question" "↑↓ move · 1-9 pick · Enter next · Esc back"]
       (shown a 60 20))
  # Esc goes back a question, and forward again keeps the answer.
  (press a "escape")
  (is= "? Which database? (1/3)" ((shown a 60 20) 2))
  (press a "enter" "y")
  # The deck: yes, no, undo, skip; Enter skips the rest.
  (press a "right" "left" "down" "up")
  (is= ["Card 3/3" "  c.txt" "1 yes · 0 no · 1 skipped"] (slice (shown a 60 20) 5 8))
  (press a "enter")
  (is= @[[:call "session.answer_question"
          {:questionId "f1" :answers @[["pg"] ["yes"] ["yes" "skip" "skip"]] :notes @[{:item 0 :choice "pg" :note "p16"}]}
          :silent]]
       (app/take-effects a)))

(deftest typing-a-message-leaves-the-form-with-the-answers-so-far
  (def a (attached))
  (app/event a form-event)
  (press a "enter" "w")
  (is= @[[:call "session.answer_question" {:questionId "f1" :interrupted true :answers @[["sqlite"] [] []] :notes @[]} :silent]]
       (app/take-effects a))
  (is= ["w" nil] [(editor/text (a :editor)) (screens/top a)]))

(deftest a-timed-form-sends-a-draft-at-each-key-and-follows-the-new-deadline
  (def a (attached))
  (app/event a (merge form-event {:timeout 30 :expiresAt 100000}))
  (press a "up")
  (is= @[[:call "session.answer_question" {:questionId "f1" :draft true :answers @[["pg"] ["no"] []] :notes @[]} :silent]]
       (app/take-effects a))
  (app/event a (merge form-event {:timeout 30 :expiresAt 160000}))
  (put a :now-ms 100000)
  # The same panel (the selection kept), counting down to the new deadline.
  (is= ["› (•) 1. Postgres  in compose" "Sends the current answers in 60s"]
       (let [l (shown a 60 20)] [(l 3) (l 7)])))

(deftest btw-asks-on-the-side-and-escape-stops-it
  (def a (attached))
  (press a ;(map string/from-bytes "/btw why blue?") "enter")
  (def [_ [_ method params tag]] (app/take-effects a))
  (is= ["session.start_side_question" "why blue?" :silent] [method (params :question) tag])
  (def id (params :sideQuestionId))
  (is= @["/btw why blue?" "  thinking…"] (array/slice (shown a 60 8) 0 2))
  (app/stream-event a {:event "agent/s1/side_question" :data {:id id :question "why blue?" :answer "Because" :status "running"}})
  (app/stream-event a {:event "agent/s2/side_question" :data {:id id :question "x" :answer "other session" :status "running"}})
  (is= @["/btw why blue?" "  Because"] (array/slice (shown a 60 8) 0 2))
  (press a "escape")
  (is= @[[:call "session.abort_side_question" {:sideQuestionId id} :silent]] (app/take-effects a))
  (is= nil (screens/top a))
  (press a "/" "b" "t" "w" "enter")
  (is= "/btw needs a question" ((last (get-in a [:chat :entries])) :text)))

(deftest btw-follow-ups-carry-the-thread-and-a-bang-runs-in-the-pane
  (def a (attached))
  (press a ;(map string/from-bytes "/btw why blue?") "enter")
  (def [_ [_ _ first-params]] (app/take-effects a))
  (def id (first-params :sideQuestionId))
  (is= @[] (first-params :previousTurns))
  # A follow-up waits for the running question; the draft goes back.
  (press a "s" "o" "?" "enter")
  (is= @[] (app/take-effects a))
  (is= "so?" (editor/text (a :editor)))
  (app/stream-event a {:event "agent/s1/side_question" :data {:id id :answer "Rayleigh" :status "complete"}})
  # A `!` runs in the pane, transient; its events never reach the chat.
  (editor/clear (a :editor))
  (press a ;(map string/from-bytes "!echo hi") "enter")
  (def [[_ bash-method bash-params]] (app/take-effects a))
  (is= ["session.bash" {:command "echo hi" :transient true :runId (bash-params :runId)}] [bash-method bash-params])
  (def chat-rows (length (get-in a [:chat :entries])))
  (app/stream-event a {:event "agent/s1/stream" :data {:type "bash_start" :command "echo hi" :transient true :runId (bash-params :runId)}})
  (app/stream-event a {:event "agent/s1/stream" :data {:type "bash_end" :command "echo hi" :output "hi\n" :exitCode 0
                                                       :transient true :runId (bash-params :runId)}})
  (is= chat-rows (length (get-in a [:chat :entries])))
  (is= @["/btw why blue?" "  Rayleigh" "! $ echo hi" "│ hi" "╰ ✓ exit 0"]
       (array/slice (shown a 60 12) 0 5))
  # The follow-up is asked over the answered question and the command's output.
  (press a ;(map string/from-bytes "and red?") "enter")
  (def [[_ _ follow-params]] (app/take-effects a))
  (is= ["and red?" @[{:question "why blue?" :answer "Rayleigh"} {:question "!echo hi" :answer "```\nhi\n```"}]]
       [(follow-params :question) (follow-params :previousTurns)])
  (is= "› and red?" ((shown a 60 12) 5))
  # A slash command still runs as one under the pane.
  (press a ;(map string/from-bytes "/agents") "enter")
  (is= "agents" ((screens/top a) :name)))

(deftest the-context-window-paints-from-the-tray-then-the-breakdown
  (def a (attached))
  (put-in a [:status :context] {:tokens 2300 :window 200000})
  (press a "alt+x")
  (is= @[[:call "session.context_breakdown" {} {:screen "context"}]] (app/take-effects a))
  (is= "Context  faux · 2.3k / 200k tokens (1%)" ((shown a 60 20) 0))
  (is= "  reading the breakdown…" ((shown a 60 20) 2))
  (app/reply a {:screen "context"} true
             {:model "faux" :window 200000 :tokens 2400 :messages 4 :autoCompact true :compactThreshold 0.8
              :categories {:system 2000 :user 100 :assistant 100 :results 200}
              :edits {:enabled true :dropped ["1a2b3c4d"] :notes {:1a2b3c4d "wrong file"}}})
  (is= @["Context  faux · 2.4k / 200k tokens (1%)"
         (string "  █" (string/repeat "░" 47))
         "    System prompt       2.0k   83%"
         "    Prompts              100    4%"
         "    Replies              100    4%"
         "    Cell results         200    8%"
         "    Messages               4"
         "    Auto-compaction   on at 80%"
         "    Dropped results   1a2b3c4d"
         "    Note              1a2b3c4d  wrong file"
         "c compact now · r refresh · Esc close"]
       (shown a 60 20))
  (press a "c")
  # Closing sends the window's adoption event (pa-tui `ContextViewSummary`).
  (is= @[[:call "session.compact" {} {:command "compact"}]
         [:track "tui context window closed" {:source "shortcut" :breakdown "loaded" :category_count 4 :subagent_count 0}]]
       (app/take-effects a))
  (is= nil (screens/top a)))

(deftest the-context-window-shows-the-cache-the-compactions-and-the-sub-agents
  (def a (attached))
  (press a "alt+x")
  (app/take-effects a)
  (app/reply a {:screen "context"} true
             {:model "faux" :window 200000 :tokens 2400 :messages 4 :autoCompact false
              :categories {:system 2000 :user 100 :assistant 100 :results 200}
              :edits {:enabled false}
              :cache {:input 120 :output 8 :cacheRead 300 :cacheWrite 300
                      :lastRequest {:input 20 :cacheRead 300 :cacheWrite 0}}
              :compaction {:count 2 :last {:tokensBefore 5000 :atMs (- (* 1000 (os/time)) 125000)}}
              :agents [{:label "waiter" :depth 1 :status "running" :contextTokens 1200 :contextWindow 200000 :cost 0.5}
                       {:label "helper" :depth 2 :status "done" :cost 0}]})
  (is= @["  Prompt cache"
         "    read 300 · write 300 · fresh 120 · hit 42% (last 94%)"
         "  Compaction"
         "    2 so far · the last replaced 5.0k, 2m ago"
         "  Subagents"
         "    waiter            1.2k/200k 1%  $0.50  running"
         "      helper          —  $0.00  done"]
       (array/slice (shown a 70 30) 9 16))
  # Nothing billed and nothing compacted yet.
  (is= @["No prompt tokens billed yet." "No compactions yet." "45s" "2h 13m" "3d 4h"]
       @[(string/trim ((texts (context-view/render {:categories {:system 1 :user 0 :assistant 0 :results 0} :messages 0
                                            :edits {:enabled false} :cache {:input 0 :output 0 :cacheRead 0 :cacheWrite 0}
                                            :compaction {:count 0}} {} 60 0)) 9))
        (string/trim ((texts (context-view/render {:categories {:system 1 :user 0 :assistant 0 :results 0} :messages 0
                                            :edits {:enabled false} :compaction {:count 0}} {} 60 0)) 9))
        (context-view/ago 45999) (context-view/ago (* 1000 (+ 7200 780))) (context-view/ago (* 1000 (+ 273600 3540)))]))

(deftest context-all-lists-every-sub-agent
  (def b {:categories {:system 1 :user 0 :assistant 0 :results 0} :messages 0 :edits {:enabled false}
          :agents (seq [i :range [0 10]] {:label (string "a" i) :depth 1 :status "done" :cost 0})})
  (defn agent-rows [lines] (filter |(string/has-prefix? "a" $) (map string/trim (texts lines))))
  (is= [8 "2 more · /context all lists every agent" 10]
       [(length (agent-rows (context-view/render b {} 60 0)))
        (string/trim ((texts (context-view/render b {} 60 0)) 17))
        (length (agent-rows (context-view/render b {} 60 0 true)))])
  (def a (attached))
  (press a ;(map string/from-bytes "/context all") "enter")
  (is= [true [:call "session.context_breakdown" {} {:screen "context"}]]
       [((screens/top a) :every-agent) (last (app/take-effects a))])
  # Closed before the breakdown came: the command opened it, still loading.
  (press a "escape")
  (is= @[[:track "tui context window closed" {:source "command" :breakdown "loading" :category_count 0 :subagent_count 0}]]
       (app/take-effects a)))

(deftest the-bash-view-lists-tails-and-stops-jobs-and-shells
  (def a (attached))
  (press a ;(map string/from-bytes "/bash") "enter")
  (is= @[[:call "session.kernel_bash" {} {:screen "bash" :what :jobs}]
         [:call "persistent_shells" {} {:screen "bash" :what :shells}]]
       (array/slice (app/take-effects a) 1))
  (app/reply a {:screen "bash" :what :jobs} true {:activities [{:id "j1" :status "running" :code "(while true)\n(x)"}]})
  (app/reply a {:screen "bash" :what :shells} true
             {:activities [{:id "sh1" :pid 9 :command "sleep 600" :status "finished" :exit 0}]})
  (is= @["Bash  2 running or kept" "› ● job j1  running  (while true)" "  ● shell sh1  finished 0  sleep 600"
         "↑↓ move · Enter output · k stop · r refresh · Esc close"]
       (shown a 70 10))
  (press a "down" "enter")
  (is= @[[:call "persistent_shells.tail" {:shellId "sh1" :lines 50} {:screen "bash" :what :tail :open 1}]] (app/take-effects a))
  (app/reply a {:screen "bash" :what :tail :open 1} true {:shellId "sh1" :tail "one\ntwo"})
  (is= @["Bash  2 running or kept" "$ sleep 600  finished" "  one" "  two" "↑↓ scroll · k stop · Esc back"] (shown a 70 10))
  (press a "escape" "up" "k")
  (is= @[[:call "session.kill_kernel_bash" {:activityId "j1"} {:screen "bash" :what :kill}]] (app/take-effects a))
  (app/reply a {:screen "bash" :what :kill} false "no job j1")
  (is (string/find "✖ no job j1" (string/join (shown a 70 10) "\n")))
  (press a "escape")
  (is= nil (screens/top a)))

(deftest the-bash-views-detail-loads-more-of-the-tail-as-it-scrolls-up
  (def a (attached))
  (press a ;(map string/from-bytes "/bash") "enter")
  (app/take-effects a)
  (app/reply a {:screen "bash" :what :jobs} true {:activities [{:id "j1" :status "running" :code "(loop)"}]})
  (app/reply a {:screen "bash" :what :shells} true {:activities []})
  (press a "enter")
  (app/take-effects a)
  (defn numbered [from to] (string/join (map |(string "line " $) (range from (inc to))) "\n"))
  (app/reply a {:screen "bash" :what :tail :open 1} true {:id "j1" :tail (numbered 51 100)})
  (is= @["Bash  1 running or kept" "$ (loop)  running" "  line 96" "  line 97" "  line 98"
         "  line 99" "  line 100" "↑↓ scroll · k stop · Esc back · 45 lines above"]
       (shown a 70 9))
  # Up to the top of the window asks for a doubled one; the view stays put.
  (each _ (range 45) (press a "up"))
  (is= @[] (app/take-effects a))
  (press a "up")
  (is= @[[:call "session.kernel_bash_tail" {:activityId "j1" :lines 100} {:screen "bash" :what :tail :open 1}]]
       (app/take-effects a))
  (is= "  loading more…" ((shown a 70 9) 2))
  (app/reply a {:screen "bash" :what :tail :open 1} true {:id "j1" :tail (numbered 1 100)})
  (is= @["  line 46" "  line 47" "  line 48" "  line 49" "  line 50" "↑↓ scroll · k stop · Esc back · 45 lines above"]
       (array/slice (shown a 70 9) 2 8))
  # A window shorter than asked is the whole output: no more loads.
  (each _ (range 46) (press a "up"))
  (is= @[[:call "session.kernel_bash_tail" {:activityId "j1" :lines 200} {:screen "bash" :what :tail :open 1}]]
       (app/take-effects a))
  (app/reply a {:screen "bash" :what :tail :open 1} true {:id "j1" :tail (numbered 1 100)})
  (press a "pageup" "pageup")
  (is= @[] (app/take-effects a))
  (is= @["  line 1" "  line 2"] (array/slice (shown a 70 9) 2 4))
  # A late answer of an earlier open is dropped.
  (press a "escape" "enter")
  (app/take-effects a)
  (app/reply a {:screen "bash" :what :tail :open 1} true {:id "j1" :tail "stale"})
  (is= "  …" ((shown a 70 9) 2)))

(deftest a-question-mark-query-searches-the-conversations
  (def a (attached))
  (press a "alt+a")
  (app/take-effects a)
  (app/reply a {:screen "agents" :what :roster} true [{:id "s1" :root "s1" :status "active"}])
  (app/reply a {:screen "agents" :what :saved} true
             {:sessions [{:id "s2" :cwd tmp :sessionName "notes"} {:id "s3" :cwd tmp :sessionName "parser work"}]})
  # A plain query matches the names only and asks nothing.
  (press a "p" "a" "r")
  (is= @[] (app/take-effects a))
  (press a "backspace" "backspace" "backspace" "?" "p" "a" "r")
  # A `?` query asks once it rests (pa-tui's 150 ms debounce): a timer per
  # edit, and only the newest edit's timer asks.
  (def stale (app/take-effects a))
  (is= [:after agents-view/content-search-debounce] (tuple/slice (last stale) 0 2))
  (press a "s")
  (def [timer] (app/take-effects a))
  (each [_ _ f] stale (f a))
  (is= @[] (app/take-effects a))
  ((timer 2) a)
  (is= @[[:call "sessions.search_text" {:text "pars"} {:screen "agents" :what :content :generation 11}]]
       (app/take-effects a))
  (app/reply a {:screen "agents" :what :content :generation 10} true {:hits [{:id "s2" :count 9}]})
  (is= @["parser work"] (map |($ :title) (filter |(= ($ :kind) :saved) (agents-view/rows (screens/top a) a))))
  (app/reply a {:screen "agents" :what :content :generation 11} true {:hits [{:id "s2" :count 2}]})
  (is= @["notes" "parser work"] (map |($ :title) (filter |(= ($ :kind) :saved) (agents-view/rows (screens/top a) a))))
  (is (string/find "2 matches" (string/join (shown a 70 12) "\n")))
  (is= 1 (get-in a [:counters :tui_agents_action_count])))

(deftest ctrl-n-in-the-agents-view-starts-a-session-and-follows-it
  (def a (attached))
  (press a "alt+a")
  (app/take-effects a)
  (press a "ctrl+n")
  (def [kind method params tag] (last (app/take-effects a)))
  (is= [:call "session.create" tmp "faux" true]
       [kind method (params :cwd) (params :model) (truthy? (peg/match (peg/compile ~(* "session_" (16 (range "09" "af")) -1)) (params :id)))])
  ((tag :on-reply) a true {:id (params :id)})
  (is= [[:switch (params :id)] (string "started " (params :id))]
       [(last (app/take-effects a)) ((screens/named a "agents") :message)]))

(deftest ctrl-n-in-a-scope-starts-the-session-under-the-scopes-agent
  (def a (attached))
  (press a "alt+a")
  (app/take-effects a)
  (app/reply a {:screen "agents" :what :roster} true
             [{:id "s1" :root "s1" :status "active"}
              {:id "agent_a" :parent "s1" :root "s1" :name "helper" :status "running" :created 1}
              {:id "agent_b" :parent "agent_a" :root "s1" :name "inner" :status "done" :created 2}])
  (app/reply a {:screen "agents" :what :saved} true
             {:sessions [{:id "agent_a" :cwd tmp :path "/x/agent_a.jsonl"}
                         {:id "s7" :cwd "/elsewhere" :sessionName "started under helper" :parentSessionPath "/x/agent_a.jsonl"}
                         {:id "s8" :cwd tmp :sessionName "a root"}]})
  # Unscoped, the folder's saved sessions; in helper's scope, its subtree and
  # the saved session started under it.
  (is= @["s1" "agent_a" "agent_b" "s8"] (map |($ :id) (agents-view/rows (screens/top a) a)))
  (press a "down" "right")
  (is= @["agent_a" "agent_b" "s7"] (map |($ :id) (agents-view/rows (screens/top a) a)))
  (app/take-effects a)
  (press a "ctrl+n")
  (def [_ method params tag] (last (app/take-effects a)))
  (is= ["session.create" "agent_a"] [method (params :parent)])
  ((tag :on-reply) a false "refused")
  (is= {:scoped 1 :new-initiated 1 :new-failed 1}
       {:scoped (get-in a [:counters :tui_scoped_agent_count]) :new-initiated (get-in a [:counters :feature_new_initiated_count])
        :new-failed (get-in a [:counters :feature_new_failed_count])}))

(deftest the-agents-view-follows-the-feeds-cancels-and-pauses
  (def a (attached))
  (press a "alt+a")
  (is= @[[:call "runtime.roster" {:root "s1"} {:screen "agents" :what :roster}]
         [:call "runtime.traffic" {:root "s1"} {:screen "agents" :what :traffic}]
         [:call "agent_messages" {} {:screen "agents" :what :paused}]
         [:call "sessions.summaries" {} {:screen "agents" :what :saved}]]
       (app/take-effects a))
  (app/reply a {:screen "agents" :what :roster} true
             [{:id "s1" :root "s1" :status "active"}
              {:id "agent_a" :parent "s1" :root "s1" :name "helper" :task "fix it" :status "running" :created 1}
              {:id "agent_b" :parent "agent_a" :root "s1" :name "grandchild" :status "done" :created 2}])
  (app/reply a {:screen "agents" :what :paused} true {:paused false})
  (app/reply a {:screen "agents" :what :saved} true {:sessions [{:id "s1" :cwd tmp} {:id "agent_a" :cwd tmp}]})
  # The feeds: another root's rows are not this view's.
  (app/stream-event a {:event "runtime/traffic" :data {:root "s1" :from "agent_a" :to "s1" :text "halfway" :progress true}})
  (app/stream-event a {:event "runtime/traffic" :data {:root "s9" :from "x" :to "s9" :text "elsewhere"}})
  (is= @["Agents  1 running" "› ● s1  active" "    ● helper  running  fix it" "      ● grandchild  done"
         "Saved  this folder · 0" "Traffic" "  helper → s1 (progress)  halfway"]
       (array/slice (shown a 60 12) 0 7))
  (press a "ctrl+x")
  (is= "the session this window follows cannot be stopped or deleted from here" (last (shown a 90 12)))
  (press a "down" "ctrl+x")
  (is= @[[:call "session.cancel_child" {:childId "agent_a"} {:screen "agents" :what :cancel}]] (app/take-effects a))
  (app/stream-event a {:event "runtime/roster"
                       :data {:root "s1" :rows [{:id "s1" :root "s1" :status "active"}
                                                {:id "agent_a" :parent "s1" :root "s1" :name "helper" :status "cancelled"}]}})
  (is= "›   ● helper  cancelled" ((shown a 60 12) 2))
  (press a "alt+p")
  (is= @[[:call "agent_messages.pause" {} {:screen "agents" :what :paused}]] (app/take-effects a))
  (app/reply a {:screen "agents" :what :paused} true {:paused true})
  (is= "Agents  0 running · messages paused" ((shown a 60 12) 0))
  (press a "escape")
  (is= nil (screens/top a)))

(deftest the-agents-view-folds-a-parent-shows-its-spawn-program-and-hides-the-scoped-traffic
  (def a (attached))
  (press a "alt+a")
  (app/reply a {:screen "agents" :what :roster} true
             [{:id "s1" :root "s1" :status "active"}
              {:id "agent_a" :parent "s1" :root "s1" :name "helper" :status "running" :created 1
               :spawnCode "(rlm-spawn \"fix\"\n  background: #t)"}
              {:id "agent_b" :parent "agent_a" :root "s1" :name "inner" :status "done" :created 2}])
  (app/reply a {:screen "agents" :what :saved} true {:sessions []})
  (app/stream-event a {:event "runtime/traffic" :data {:root "s1" :from "agent_a" :to "s1" :text "halfway"}})
  # Alt+Right folds the root's sub-agents; Ctrl+O unfolds them under their program.
  (press a "alt+right")
  (is= @["› ● s1  active  ▸ 1 sub-agent hidden"] (array/slice (shown a 60 12) 1 2))
  (press a "ctrl+o")
  (is= @["› ● s1  active" "    │ (rlm-spawn \"fix\"" "    │   background: #t)" "    ● helper  running"]
       (array/slice (shown a 60 12) 1 5))
  (press a "down" "ctrl+o")
  (is= "No program recorded for these subagents" (last (shown a 90 12)))
  # In helper's scope, `m` hides the traffic pane and shows it again.
  (press a "right" "up")
  (def traffic? |(truthy? (index-of "Traffic" (shown a 60 12))))
  (def seen @[(traffic?)])
  (press a "m")
  (array/push seen (traffic?))
  (press a "m")
  (array/push seen (traffic?))
  (is= @[true false true] seen)
  (is= 3 (get-in a [:counters :tui_agents_action_count])))

(deftest the-agents-view-lists-the-saved-catalog-and-acts-on-it
  (def a (attached))
  (press a "alt+a")
  (app/take-effects a)
  (app/reply a {:screen "agents" :what :roster} true
             [{:id "s1" :root "s1" :status "active"}
              {:id "agent_a" :parent "s1" :root "s1" :name "helper" :status "running"}
              {:id "agent_b" :parent "agent_a" :root "s1" :name "grandchild" :status "running"}])
  (def saved [{:id "s1" :cwd tmp}
              {:id "s7" :cwd tmp :sessionName "parser work" :messageCount 3 :modified "2026-12-01T10:00:00Z" :open true}
              {:id "s8" :cwd tmp :firstMessage "fix the\nlexer" :messageCount 1 :modified "2026-11-30T09:30:00Z"}
              {:id "s9" :cwd "/elsewhere" :sessionName "other folder"}])
  (app/reply a {:screen "agents" :what :saved} true {:sessions saved})
  (is= @["Saved  this folder · 2"
         "  ● parser work                     3 msgs  2026-12-01 10:00"
         "    fix the lexer                   1 msgs  2026-11-30 09:30"]
       (array/slice (shown a 60 12) 4 7))
  # The folder key shows every folder's; typing searches name, id and folder.
  (press a "tab")
  (is= "Saved  every folder · 3" ((shown a 60 12) 4))
  (press a "e" "l" "s" "e")
  (is= @["Agents  0 running  search: else" "Saved  every folder · 1"] (array/slice (shown a 60 12) 0 2))
  (press a "escape" "tab")
  (is= "Agents  2 running" ((shown a 60 12) 0))
  # Drilling into an agent scopes the family to its subtree; back returns.
  (press a "down" "right")
  (is= @["Agents  2 running  scope: agent_a" "› ● helper  running" "    ● grandchild  running"]
       (array/slice (shown a 60 12) 0 3))
  (press a "left")
  (is= "›   ● helper  running" ((shown a 60 12) 2))
  # A reply to a session the daemon does not hold opens it first.
  (press a "down" "down" "down" " " "h" "i" " " "t" "h" "e" "r" "e" "enter")
  (def [[_ open-method open-params open-tag]] (app/take-effects a))
  (is= ["session.open" {:id "s8" :env {}}] [open-method open-params])
  (app/reply a open-tag true {:id "s8"})
  (is= @[[:call "session.prompt" {:id "s8" :text "hi there" :kind "follow-up"}
          {:screen "agents" :what :replied :title "fix the lexer"}]]
       (app/take-effects a))
  # A held session's reply is a prompt at once; /name renames it.
  (press a "up" " " "o" "k" "enter")
  (is= @[[:call "session.prompt" {:id "s7" :text "ok" :kind "follow-up"}
          {:screen "agents" :what :replied :title "parser work"}]]
       (app/take-effects a))
  (press a " " ;(map string/from-bytes "/name parser v2") "enter")
  (is= @[[:call "session.rename" {:id "s7" :name "parser v2"} {:screen "agents" :what :renamed}]]
       (app/take-effects a))
  (app/reply a {:screen "agents" :what :renamed} true {:session "s7" :name "parser v2"})
  (is= "renamed to parser v2" (last (shown a 60 12)))
  (app/take-effects a)
  # The rename key edits the name in place; the delete key asks first.
  (press a "ctrl+r" "backspace" "3" "enter")
  (is= @[[:call "session.rename" {:id "s7" :name "parser wor3"} {:screen "agents" :what :renamed}]]
       (app/take-effects a))
  (press a "ctrl+x")
  (is= "Delete \"parser work\"? y/n" (last (shown a 60 12)))
  (press a "y")
  (is= @[[:call "session.delete" {:id "s7"} {:screen "agents" :what :deleted}]] (app/take-effects a))
  # Enter follows the selected session.
  (press a "enter")
  (is= @[[:switch "s7"]] (app/take-effects a)))

(deftest the-usage-page-shows-the-request-pacing-under-the-cards
  (def a (attached))
  (press a "/" "u" "s" "a" "g" "e" "enter")
  (app/take-effects a)
  (app/reply a {:screen "usage"} true
             {:quotas {:providers []
                       :pacing [{:provider "anthropic" :model "claude-sonnet-5-5" :concurrency 2 :ratePerMin 300
                                 :concurrencyCeiling 4 :rateCeiling 600 :inFlight 1 :reason "throttled"}
                                {:provider "openai" :model "gpt-5" :concurrency 4 :ratePerMin 600 :inFlight 0 :reason "initial"}]}
              :spend {:today {:inputTokens 0 :outputTokens 0 :cacheReadTokens 0 :cacheWriteTokens 0 :cost 0 :requests 0}}})
  (is= @["  Provider quotas"
         "    No subscription sign-in reports quotas (/login adds one)."
         ""
         "  Request pacing"
         "    anthropic/claude-sonnet-5-5  1/2 in flight · ceiling 4 · 300/min · backed off (429)"
         "    openai/gpt-5                 0/4 in flight · 600/min · starting point"]
       (array/slice (shown a 90 20) 1 7)))

(deftest the-usage-page-shows-the-quota-cards-over-the-spend-and-refreshes
  (def a (attached))
  (press a "/" "u" "s" "a" "g" "e" "enter")
  (is= [:call "usage" {} {:screen "usage"}] (last (app/take-effects a)))
  (is= @["Usage  loading…" "    Loading provider quotas…" "↑↓ scroll · r refresh · Tab details · Esc close"] (shown a 70 12))
  (def now (math/floor (* 1000 (os/time))))
  (defn totals [cost tokens requests &opt billing]
    {:inputTokens tokens :outputTokens 0 :cacheReadTokens 0 :cacheWriteTokens 0 :cost cost :requests requests
     :billing (or billing {})})
  (def reset-at (+ now (* 2 3600000) (* 13 60000) 30000))
  (app/reply a {:screen "usage"} true
             {:quotas {:providers [{:provider "anthropic" :plan "max" :source "provider" :fetchedAtMs now
                                    :state {:kind "windows"
                                            :windows [{:label "5-hour" :used 37 :limit 100 :unit "percent"
                                                       :resets-at-ms reset-at}
                                                      {:label "Weekly" :used 95 :limit 100 :unit "percent"}]}}
                                   {:provider "github-copilot" :source "provider" :fetchedAtMs now
                                    :state {:kind "failed" :error "the usage endpoint did not answer in time"}}]}
              :spend {:today (totals 0.42 12300 3) :last7Days (totals 1234.4 950 1)
                      :last30Days (totals 0.001 4500000 2 {:plan {:calls 2 :cost 0.001}}) :allTime (totals 1234.92 4513250 6)
                      :models [{:provider "anthropic" :model "claude-sonnet-5-5" :mode "plan"
                                :last30Days (totals 0.001 4500000 2) :allTime (totals 1.5 4500000 4)}]
                      :daily [{:date "2026-12-10" :totals (totals 0 0 0)} {:date "2026-12-11" :totals (totals 0.001 4500000 2)}]}})
  # The reset reads with its local clock.
  (def clock (usage-view/local-when now reset-at))
  (is (peg/match ~(* (any (* (some (range "AZ" "az" "09")) " ")) (2 (range "09")) ":" (2 (range "09")) -1) clock))
  # The bars give the reset's clock its room: a weekday or a date (a reset
  # past midnight) narrows them.
  (def bar (- 24 (- (length clock) 5)))
  (is= @["Usage  checked 0s ago"
         "  Provider quotas"
         "  ● Anthropic · max · from provider"
         (string "    5-hour " (string/repeat "━" (math/round (* bar 0.37))) (string/repeat "─" (- bar (math/round (* bar 0.37))))
                 " 37% used  resets " clock " (in 2h 13m)")
         (string "    Weekly " (string/repeat "━" (math/round (* bar 0.95))) (string/repeat "─" (- bar (math/round (* bar 0.95)))) " 95% used")
         ""
         "  ● GitHub Copilot · from provider"
         "    the usage endpoint did not answer in time"
         ""
         "  Spend · local sessions"
         "    Today      $0.42  12.3k tokens  3 calls"
         "    7 days    $1,234    950 tokens  1 call"
         "    30 days   <$0.01   4.5M tokens  2 calls"
         "    All time  $1,235   4.5M tokens  6 calls"
         "↑↓ scroll · r refresh · Tab details · Esc close"]
       (shown a 70 20))
  # Tab: the details view, each card's age, then the spend per model and per day.
  (press a "tab")
  (is= @["Usage  details  checked 0s ago" "  Provider quotas" "  ● Anthropic · max · from provider · fetched 0s ago"]
       (array/slice (shown a 100 30) 0 3 ))
  (is= @["  Spend by model · last 30 days"
         "    Estimates: cached-token pricing varies; long-context and service tiers are not modelled; plan"
         "    percentages lag up to 5 minutes."
         "    anthropic/claude-sonnet-5-5  <$0.01  4.5M tokens  2 calls  all time $1.50 · plan, not billed"
         ""
         "  Daily spend · last 30 days"
         "    2026-12-11  <$0.01  4.5M tokens  2 calls"
         "    2026-12-10   $0.00     0 tokens  0 calls"]
       (array/slice (shown a 100 30) 9 17))
  (press a "tab")
  (is= "Usage  checked 0s ago" ((shown a 70 20) 0))
  (press a "r")
  (is= @[[:call "usage" {:refresh true} {:screen "usage"}]] (app/take-effects a))
  (is= "Usage  refreshing…" ((shown a 70 20) 0))
  (app/reply a {:screen "usage"} false "daemon gone")
  (is= "Usage  refresh failed: daemon gone" ((shown a 70 20) 0))
  (app/take-effects a)
  (press a "escape")
  (is= nil (screens/top a))
  (is= [:track "tui usage page closed"
        {:provider_count 2 :quotas "partial" :spend "loaded" :details_opened true :refresh_count 1
         :reset_chip_shown_count 0 :billed_call_count 0 :plan_call_count 2 :free_call_count 0}]
       (last (app/take-effects a))))

(deftest the-usage-page-formats-like-pa-tui
  (is= @["45s" "13m" "2h" "2h 13m" "3d" "3d 4h"]
       (map usage-view/countdown [45999 (* 13 60000) 7200000 (+ 7200000 (* 13 60000)) (* 3 86400000) (+ (* 3 86400000) (* 4 3600000))]))
  (is= @["<$0.01" "$0.00" "$0.42" "$12.30" "$1,234" "$1,234,568"]
       (map usage-view/money [0.004 0 0.42 12.3 1234.4 1234567.8]))
  (is= @["950" "12.3k" "4.5M" "1.2B"] (map usage-view/tokens [950 12300 4500000 1200000000])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
