# The TUI's remaining items, pure: reconnecting after the daemon's death.
(use ./harness)
(import ../src/tui/app :as app)
(import ../src/tui/chat :as chat)
(import ../src/tui/reconnect :as reconnect)
(import ../src/tui/layout :as layout)
(import ../src/tui/screens :as screens)
(import ../src/tui/autocomplete :as autocomplete)
(import ../src/tui/editor :as editor)
(import ../src/tui/queue_strip :as queue-strip)
(import ../src/tui/history_search :as history-search)
(import ../src/tui/bash_card :as bash-card)
(import ../src/tui/clipboard :as clipboard)
(import ../src/tui/mouse :as mouse)
(import ../src/tui/theme :as theme)
(import ../src/tui/tree_selector :as tree-selector)
(import ../src/tui/keybindings :as kb)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-rest-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- attached [&opt info]
  (def a (app/make (merge {:cwd tmp :model "faux" :env {}} (or info {}))))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/take-effects a)
  a)
(defn- notices [a] (seq [e :in (get-in a [:chat :entries]) :when (= (e :kind) :notice)] [(e :text) (e :role)]))
(defn- frame-text [a cols rows]
  (def scr (layout/frame a cols rows))
  (string/join (map (fn [row] (string/trimr (string/join (map first row)))) (scr :cells)) "\n"))

# ------------------------------------------------------------------
# Reconnecting

(deftest a-recovery-backs-off-doubling-to-its-cap-and-asks-for-a-daemon-once
  (def r (reconnect/start 100 5000))
  (is= [101 1] [(r :next) (r :delay)])
  (def steps (seq [_ :range [0 5]] (reconnect/back-off r 200) (r :delay)))
  (is= @[2 4 8 10 10] steps)
  (is= [true nil] [(reconnect/launch? r) (reconnect/launch? r)])
  (is= [false true] [(reconnect/expired? r 700) (reconnect/expired? r 701)]))

(deftest an-announced-stop-is-recovered-by-its-own-rules
  # A shutdown: 60 s at a fixed 0.1 s poll, never starting a daemon.
  (def down (reconnect/start 100 5000 :shutdown))
  (reconnect/back-off down 100.5)
  (is= [0.1 160 nil] [(down :delay) (down :deadline) (reconnect/launch? down)])
  # An update: the 10 minutes at the lost connection's pace; its successor is the update's.
  (def up (reconnect/start 100 5000 :update))
  (reconnect/back-off up 101)
  (is= [2 700 nil] [(up :delay) (up :deadline) (reconnect/launch? up)])
  (is= @[["The Prime Agent daemon shut down while this window was attached. The session transcript remains saved; restart Prime Agent and reopen it from Agents View." "daemon_closed"]
         ["could not reconnect to the daemon within 10 minutes — the update finished but this window is detached. Run `prime-agent attach` to resume." "update_reconnect_failed"]
         [reconnect/expiry-note reconnect/expiry-reason]]
       (map reconnect/expiry [down up (reconnect/start 100 5000)]))
  (is= [["Prime Agent is updating — restarting the daemon (about 7s). main, 0123abcd will resume automatically." :text]
        ["the daemon is restarting for an update (about 7s) — reconnecting…" :text]]
       (reconnect/update-notes {:estSeconds 7 :sessions [{:sessionId "s1" :name "main"} {:sessionId "0123abcd" :name ""}]}))
  (is= "Prime Agent is updating — restarting the daemon (about 1s). Your session will resume automatically."
       (first (first (reconnect/update-notes {:estSeconds 0})))))

(deftest the-reconnect-banner-is-version-honest
  (is= @[["Daemon reconnected" :text]
         ["Daemon restarted (v1.2.3) - reconnected" :text]
         ["Daemon restarted (v1.3.0), this window still runs v1.2.3 - restart the window to pick up the update." :warning]
         ["Daemon restarted (v1.2.3), this window still runs v1.2.3-beta.1 - restart the window to pick up the update." :warning]
         ["Daemon restarted (v1.2.3-beta.2), this window still runs v1.2.3-beta.1 - restart the window to pick up the update." :warning]
         ["Daemon restarted (v1.2.2), this window runs v1.2.3." :text]
         ["Daemon restarted (v1.2.3-beta.1), this window runs v1.2.3." :text]]
       (map |(reconnect/banner ;$) [[nil "1.2.3"] ["1.2.3" "1.2.3"] ["1.3.0" "1.2.3"] ["1.2.3" "1.2.3-beta.1"]
                                    ["1.2.3-beta.2" "1.2.3-beta.1"] ["1.2.2" "1.2.3"] ["1.2.3-beta.1" "1.2.3"]])))

(deftest a-reconnect-reports-only-the-session-fault-it-follows
  (def crash {:at 1000 :kind "daemon_restart" :error "The daemon hosting this session stopped"})
  (is= @[["Session interrupted by a daemon restart: The daemon hosting this session stopped" :warning] nil nil]
       @[(reconnect/crash-row crash 1000 1010)
         # Recorded before the connection was lost: shown when it happened.
         (reconnect/crash-row crash 1005 1010)
         # Older than the report window.
         (reconnect/crash-row crash 1000 (+ 1001 reconnect/last-crash-window))]))

(deftest a-lost-window-keeps-its-editor-and-runs-what-was-typed-once-reattached
  (def a (attached))
  (app/stream-event a {:event "backfilled" :sub "faults/crashed" :through_seq 7})
  (app/lose-connection a)
  (is= ["the daemon connection closed — reconnecting…" :warning] (last (notices a)))
  (press a "h" "i" "enter")
  (is= @[] (app/take-effects a))
  (app/reattach a "s1" {:model "faux" :messages [] :lastEventSequence 3
                        :lastCrash {:at 1000 :kind "daemon_restart" :error "The daemon hosting this session stopped"}}
                {:version "0.1.0" :lastDeath {:at 0 :exitCode 137 :consecutive 1 :gaveUp false}} "0.1.0" 1000 1001)
  (def effects (app/take-effects a))
  # The stored fault topics are replayed after the last stored event seen.
  (is= @[[:call "subscribe" {:topic "agent/s1/crashed" :sub "faults/crashed" :since {:after 7}} :silent]
         [:call "subscribe" {:topic "agent/s1/recovered" :sub "faults/recovered" :since {:after 7}} :silent]
         [:call "subscribe" {:topic "agent/s1/failed" :sub "faults/failed" :since {:after 7}} :silent]]
       (filter |(and (= ($ 1) "subscribe") (string/find "faults" (get-in $ [2 :sub] ""))) effects))
  (is (find |(= $ [:prompt "hi"]) effects))
  (is= @[["Daemon restarted (v0.1.0) - reconnected" :text]
         ["The Prime Agent daemon was killed by signal 9 (SIGKILL) at 1970-01-01T00:00:00.000Z. It was restarted automatically; a turn that was running is reported in its session." :warning]
         ["Session interrupted by a daemon restart: The daemon hosting this session stopped" :warning]]
       (notices a))
  # A replayed fault is its row; after the marker, the live copy is the stream's.
  (app/stream-event a {:event "agent/s1/crashed" :sub "faults/crashed" :seq 8 :data {:kind "kernel" :error "boom"}})
  (app/stream-event a {:event "backfilled" :sub "faults/crashed" :through_seq 8})
  (app/stream-event a {:event "agent/s1/crashed" :sub "faults/crashed" :seq 9 :data {:kind "kernel" :error "again"}})
  (is= ["Session crashed (kernel): boom — the session is being rebuilt from its transcript." :error] (last (notices a)))
  (is= 9 (a :last-seq)))

# ------------------------------------------------------------------
# `@` file mentions

(deftest fuzzy-scores-rank-consecutive-and-word-start-matches-first
  (is= [nil true true true]
       [(autocomplete/fuzzy-score "xyz" "main.janet")
        (< (autocomplete/fuzzy-score "main" "src/main.janet") (autocomplete/fuzzy-score "main" "src/m_a_i_n.janet"))
        (< (autocomplete/fuzzy-score "app" "app") (autocomplete/fuzzy-score "app" "apps"))
        # Letters and digits swapped still match, a little lower.
        (= (+ 5 (autocomplete/fuzzy-score "2fa" "2fa.md")) (autocomplete/fuzzy-score "fa2" "2fa.md"))]))

(deftest the-at-index-leaves-out-what-the-ignore-files-ignore
  # A repository whose root ignores build output at any depth, indexed from a
  # folder below the root whose own .gitignore and .ignore add rules.
  (def repo (string tmp "/mention-ignored"))
  (each d ["" "/.git" "/app" "/app/build" "/app/src" "/app/logs"] (os/mkdir (string repo d)))
  (spit (string repo "/.gitignore") "build/\n")
  (spit (string repo "/app/.gitignore") "*.log\n!keep.log\n")
  (spit (string repo "/app/.ignore") "/src/gen.janet\n")
  (each f ["/app/build/out.js" "/app/src/main.janet" "/app/src/gen.janet" "/app/logs/a.log" "/app/logs/keep.log"]
    (spit (string repo f) ""))
  (is= @[".gitignore" ".ignore" "logs/" "logs/keep.log" "src/" "src/main.janet"]
       (autocomplete/file-index (string repo "/app"))))

(deftest an-at-word-searches-the-folders-index-built-off-the-paint-path
  (def root (string tmp "/mention"))
  (each d ["" "/src" "/src/tui" "/.git" "/node_modules"] (os/mkdir (string root d)))
  (each f ["/src/main.janet" "/src/tui/app.janet" "/.git/HEAD" "/node_modules/x.js" "/.env" "/README.md"]
    (spit (string root f) ""))
  (is= @[".env" "README.md" "src/" "src/main.janet" "src/tui/" "src/tui/app.janet"] (autocomplete/file-index root))
  (def a (attached {:cwd root}))
  (press a "s" "e" "e" " " "@")
  (is= @[[:index-files root]] (app/take-effects a))
  (press a "m" "a")
  (app/file-index a (autocomplete/file-index root))
  (is= @["src/main.janet"] (map |($ :label) (get-in a [:complete :items])))
  (press a "tab")
  (is= "see @src/main.janet " (editor/text (a :editor)))
  # A directory completes to itself and lists what is inside it.
  (press a "@" "t" "u")
  (is= "src/tui/" ((first (get-in a [:complete :items])) :label))
  (press a "tab")
  (is= @["src/tui/app.janet"] (map |($ :label) (get-in a [:complete :items])))
  (is= 2 (get-in a [:counters :tui_mention_pill_count])))

# ------------------------------------------------------------------
# The follow-up key, the prompt stash, history search, the queue strip

(defn- texts [lines] (map |(string/join (map first $)) lines))

(deftest the-queue-strip-lists-steers-then-follow-ups-and-counts-the-rest
  (is= @[] (queue-strip/render nil 80))
  (is= @["⌎ Steering: turn right" "⌎ Follow-up: then summarize" "⌎ Follow-up: a" "⌎ Follow-up: b" "  +1 more queued"]
       (texts (queue-strip/render {:steering ["turn right"] :followUp ["then summarize\nmore" "a" "b" "c"]} 80))))

(deftest alt-enter-queues-a-follow-up-behind-the-running-turn
  (def a (attached))
  (press a "o" "n" "e" "alt+enter")
  # Idle, it is a plain prompt.
  (is= @[[:prompt "one"]] (app/take-effects a))
  (press a "t" "w" "o" "alt+enter")
  (is= @[[:prompt "two" "follow-up"]] (app/take-effects a))
  (app/event a {:type "queue_update" :queue {:steering [] :followUp ["two"]}})
  (is (string/find "⌎ Follow-up: two" (frame-text a 80 24))))

(deftest ctrl-s-stashes-the-draft-and-a-submit-brings-it-back
  (def a (attached))
  (press a "l" "o" "n" "g" "ctrl+s")
  (is= "" (editor/text (a :editor)))
  (is (string/find "draft stashed · Ctrl+S restores" (frame-text a 100 24)))
  (press a "q" "enter")
  (is= "long" (editor/text (a :editor)))
  # On an empty editor the key restores; with text, it stashes again.
  (press a "ctrl+s" "ctrl+s")
  (is= "long" (editor/text (a :editor)))
  (is= 2 (get-in a [:counters :tui_prompt_stash_count])))

(deftest ctrl-r-searches-the-prompt-history-by-every-word
  (def a (attached))
  (each p ["fix the parser" "run tests" "fix the tests" "run tests"] (editor/history-add (a :editor) p))
  (is= @["run tests" "fix the tests" "fix the parser"] (map |($ :text) (history-search/rows (get-in a [:editor :history]))))
  (press a "ctrl+r" "t" "e" "s" "t" " " "f")
  (is (string/find "› fix the tests" (frame-text a 80 24)))
  (press a "enter")
  (is= ["fix the tests" nil] [(editor/text (a :editor)) (screens/top a)]))

# ------------------------------------------------------------------
# Selection: the editor's, and the chat's with the mouse

(defn- osc52-of [effects] (seq [e :in effects :when (= (e 0) :terminal)] (e 1)))

(deftest shift-keys-select-in-the-editor-and-the-copy-keys-copy-it
  (def a (attached))
  (def ed (a :editor))
  (press a "h" "e" "l" "l" "o" " " "w" "o" "r" "l" "d" "shift+left" "shift+left" "shift+left")
  (is= "rld" (editor/selected-text ed))
  # The selection shows in its own role.
  (is= @[@[["hello wo" :text] ["rld" :selected]]] ((editor/layout ed 40) :spans))
  # Ctrl+C copies it (and leaves the editor be).
  (press a "ctrl+c")
  (is= @[(clipboard/osc52 "rld")] (osc52-of (app/take-effects a)))
  (is= ["hello world" nil] [(editor/text ed) (editor/selection ed)])
  # Typing replaces a selection; Backspace deletes one.
  (press a "alt+shift+left" "X")
  (is= "hello Xrld" (editor/text ed))
  (press a "end" "shift+home" "backspace")
  (is= "" (editor/text ed))
  # Select all across lines, then cut.
  (editor/set-text ed "one\ntwo")
  (press a "ctrl+shift+a" "ctrl+x")
  (is= ["" @[(clipboard/osc52 "one\ntwo")]] [(editor/text ed) (osc52-of (app/take-effects a))])
  # The cut text is on the kill ring: a yank puts it back.
  (press a "ctrl+y")
  (is= "one\ntwo" (editor/text ed)))

(deftest undo-takes-back-a-selection-replace-in-one-step
  (def a (attached))
  (def ed (a :editor))
  (editor/set-text ed "alpha beta")
  (press a "alt+shift+left" "b")
  (is= "alpha b" (editor/text ed))
  (press a "ctrl+-")
  (is= "alpha beta" (editor/text ed))
  (press a "ctrl+shift+z")
  (is= "alpha b" (editor/text ed)))

(deftest a-newline-replaces-the-selection
  (def a (attached))
  (def ed (a :editor))
  (editor/set-text ed "alpha beta")
  (press a "alt+shift+left" "shift+enter")
  (is= "alpha \n" (editor/text ed)))

(deftest alt-page-keys-jump-between-the-prompts
  (def a (attached))
  (each [q n] [["q1" 20] ["q2" 20] ["q3" 2]]
    (chat/add (a :chat) @{:kind :user :text q})
    (chat/add (a :chat) @{:kind :notice :role :text :text (string/join (map |(string q " line " $) (range n)) "\n")}))
  (defn top-line [] (frame-text a 40 12) ((string/split "\n" (frame-text a 40 12)) 1))
  (frame-text a 40 12)
  # q3 shows at the end: the previous prompt is q2, then q1; the next is q2
  # again, and q3 cannot reach the top, so the window follows the end.
  (def seen @[])
  (each k ["alt+pageup" "alt+pageup" "alt+pagedown" "alt+pagedown"]
    (app/key a k)
    (array/push seen [(top-line) (get-in a [:chat :scroll])]))
  (is= @["› q2" "› q1" "› q2" "q2 line 17"] (map first seen))
  (is= 0 (get-in seen [3 1]))
  # Each jump is reported once per run.
  (is= @[[:track "tui transcript navigation" {:action "previous_prompt"}]
         [:track "tui transcript navigation" {:action "next_prompt"}]]
       (filter |(= :track ($ 0)) (app/take-effects a))))

(deftest a-double-press-selects-the-word-and-a-triple-the-row
  (def row "  see src/main.rs. then run_all(now)")
  (is= [[6 17] [24 31] nil [2 36]]
       [(mouse/word-span row 10) (mouse/word-span row 27) (mouse/word-span row 1) (mouse/line-span row)])
  (def a (attached))
  (chat/add (a :chat) @{:kind :notice :text "see src/main.rs. now" :role :text})
  # Presses on one cell step drag, word, line, then drag again; a late one
  # starts over. (Each frame is painted first: a copy's notice moves the row.)
  (def copied @[])
  (each [dx at] [[0 0] [1 0.1] [0 0.2] [0 0.3] [0 2] [0 2.1]]
    (def lines (string/split "\n" (frame-text a 40 12)))
    (def y (find-index |(string/find "src/main" $) lines))
    (def x (+ 2 (string/find "src/main" (lines y))))
    (app/key a {:mouse :press :x (+ x dx) :y y :button 0 :at at})
    (app/key a {:mouse :release :x (+ x dx) :y y :button 0})
    (array/push copied (get (osc52-of (app/take-effects a)) 0)))
  (def word (clipboard/osc52 "src/main.rs"))
  (is= @[nil word (clipboard/osc52 "see src/main.rs. now") nil nil word] copied)
  (is= @{"word" true "line" true} (a :selection-kinds-reported)))

(deftest a-drag-in-the-chat-selects-its-text-and-the-release-copies-it
  (def a (attached))
  (chat/add (a :chat) @{:kind :notice :text "alpha beta" :role :text})
  (chat/add (a :chat) @{:kind :notice :text "gamma delta" :role :text})
  (def text (frame-text a 40 12))
  (def lines (string/split "\n" text))
  (def r1 (find-index |(string/find "alpha" $) lines))
  (def r2 (find-index |(string/find "gamma" $) lines))
  (app/key a {:mouse :press :x 6 :y r1 :button 0})
  (app/key a {:mouse :drag :x 4 :y r2 :button 32})
  (layout/frame a 40 12)
  (is= "beta\n\ngamma" (mouse/selected-text a))
  (app/key a {:mouse :release :x 4 :y r2 :button 0})
  (def effects (app/take-effects a))
  (is= @[(clipboard/osc52 "beta\n\ngamma")] (osc52-of effects))
  (is= @[[:track "tui mouse selection" {:kind "drag"}]] (filter |(= :track ($ 0)) effects))
  # The highlight stays until the next press.
  (is= (theme/style :selected) (get-in (layout/frame a 40 12) [:cells r1 6 1]))
  (app/key a {:mouse :press :x 0 :y 0 :button 0})
  (is= nil (a :mouse-selection))
  # A second drag copies again; its kind was reported already this run.
  (app/key a {:mouse :press :x 6 :y r1 :button 0})
  (app/key a {:mouse :drag :x 4 :y r2 :button 32})
  (layout/frame a 40 12)
  (app/key a {:mouse :release :x 4 :y r2 :button 0})
  (def again (app/take-effects a))
  (is= [1 @[]] [(length (osc52-of again)) (filter |(= :track ($ 0)) again)]))

(deftest a-drag-on-an-open-screen-selects-its-rows-text
  # A screen's rows select within their text (pa-tui's frame selection):
  # the blank row and the cells past a row's text are left out.
  (def clicks @[])
  (screens/register "selectable"
    (fn [_ _] @{:render (fn [_ _ w _] @[@[["  Title" :accent-bold]] @[["  alpha beta" :text]] @[]
                                         @[["  gamma   delta" :text]]])
                :click (fn [_ _ row x] (array/push clicks [row x]) nil)}))
  (def a (attached))
  (screens/open a "selectable")
  (def lines (string/split "\n" (frame-text a 40 14)))
  (def r1 (find-index |(string/find "alpha" $) lines))
  (def r2 (find-index |(string/find "gamma" $) lines))
  # From `beta` to past the end of `gamma   delta`: the end clamps to the text.
  (app/key a {:mouse :press :x 8 :y r1 :button 0})
  (app/key a {:mouse :drag :x 30 :y r2 :button 32})
  (is= (theme/style :selected) (get-in (layout/frame a 40 14) [:cells r2 14 1]))
  (is= (theme/style :selected) (get-in (layout/frame a 40 14) [:cells r1 8 1]))
  (app/key a {:mouse :release :x 30 :y r2 :button 0})
  (def effects (app/take-effects a))
  (is= @[(clipboard/osc52 "beta\ngamma   delta")] (osc52-of effects))
  (is= nil (a :screen-selection))
  # A press off the text starts none; a press and release on it is the screen's click.
  (app/key a {:mouse :press :x 30 :y r1 :button 0})
  (is= nil (a :screen-selection))
  (app/key a {:mouse :press :x 4 :y r1 :button 0})
  (app/key a {:mouse :release :x 4 :y r1 :button 0})
  (is= [@[] @[[(- r1 (get-in a [:regions :over-top])) 4]]] [(osc52-of (app/take-effects a)) clicks]))

(deftest a-drag-past-the-chats-top-scrolls-it-and-the-selection-follows
  (def a (attached))
  (each i (range 30) (chat/add (a :chat) @{:kind :notice :text (string "line " i) :role :text}))
  (def lines (string/split "\n" (frame-text a 40 12)))
  (def r (find-index |(string/find "line 29" $) lines))
  (app/key a {:mouse :press :x 30 :y r :button 0})
  # Three reports above the window: three rows back, the end pinned to the top row.
  (each _ (range 3) (app/key a {:mouse :drag :x 0 :y 0 :button 32}) (layout/frame a 40 12))
  (is= 3 (get-in a [:chat :scroll]))
  (def text (mouse/selected-text a))
  (is= ["line 29" true] [(last (string/split "\n" text)) (string/has-prefix? "line " text)])
  # A drag back down past the bottom scrolls toward the end again.
  (app/key a {:mouse :drag :x 2 :y 11 :button 32})
  (is= 2 (get-in a [:chat :scroll])))

# ------------------------------------------------------------------
# A running `!` command's output

(deftest a-running-cards-output-grows-with-bash-output-and-keeps-its-tail
  (def c (chat/make))
  (chat/apply-event c {:type "bash_start" :command "make" :excluded false})
  (chat/apply-event c {:type "bash_output" :chunk "one\n"})
  (chat/apply-event c {:type "bash_output" :chunk "two\n"})
  (def card (last (c :entries)))
  (is= ["one\ntwo\n" true] [(card :output) (card :running)])
  (chat/apply-event c {:type "bash_output" :chunk (string/repeat "x" bash-card/live-tail)})
  (is= bash-card/live-tail (length (card :output)))
  (chat/apply-event c {:type "bash_end" :command "make" :exitCode 0 :output "done\n"})
  (is= ["done\n" false] [(card :output) (card :running)]))

# ------------------------------------------------------------------
# The question panel

(deftest a-question-open-before-the-attach-is-shown-from-its-answer
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (def [_ method params tag] (find |(= ($ 1) "session.attach") (app/take-effects a)))
  (app/reply a tag true {:openQuestion "q3" :question {:questionId "q3" :question "Keep going?"
                                                         :items [{:text "Keep going?" :kind "yes_no" :default []}]}})
  (is= ["q3" "question"] [(get-in a [:question :questionId]) ((screens/top a) :name)]))

(deftest a-timed-question-counts-down-to-its-deadline
  (def a (attached))
  (app/event a {:type "question_open" :questionId "q1" :question "Ship?" :timeout 30 :expiresAt 100000
                :items [{:text "Ship?" :kind "single" :choices [{:value "yes"} {:value "no"}] :default ["no"] :allowOther true}]})
  (put a :now-ms 88500)
  (is (string/find "Continues with no in 12s" (frame-text a 80 24)))
  (put a :now-ms 99999)
  (is (string/find "Continues with no in 1s" (frame-text a 80 24))))

# ------------------------------------------------------------------
# The tree's folds and labels

# u1 -> a1 -> {u2 -> a2, u3 -> a3}
(def- tree-nodes
  [{:id "u1" :parentId :null :kind "user" :text "hello"}
   {:id "a1" :parentId "u1" :kind "assistant" :text "hi"}
   {:id "u2" :parentId "a1" :kind "user" :text "first"}
   {:id "a2" :parentId "u2" :kind "assistant" :text "one"}
   {:id "u3" :parentId "a1" :kind "user" :text "second"}
   {:id "a3" :parentId "u3" :kind "assistant" :text "two"}])

(defn- tree-texts [v] (map |(string/trimr (string/join (map first $))) (tree-selector/render v @{:keymap (kb/keymap)} 60 20)))
(defn- tree-key [v & ks] (var r nil) (each k ks (set r (tree-selector/apply-key v (kb/keymap) k))) r)
(defn- selected-id [v] (get-in (tree-selector/rows-of v) [(v :selected) :node :id]))

(deftest the-tree-folds-a-branch-and-moves-between-branch-segments
  (def v (tree-selector/make {:nodes tree-nodes :leaf "a2" :filterMode "all"}))
  (is= "a2" (selected-id v))
  # a2 does not fold: Ctrl+Left moves up to its segment's start, u2, which folds.
  (tree-key v "ctrl+left")
  (is= "u2" (selected-id v))
  (tree-key v "ctrl+left")
  (is= @["u1" "a1" "u2" "u3" "a3"] (map |(get-in $ [:node :id]) (tree-selector/rows-of v)))
  (def lines (tree-texts v))
  (is (index-of "› ├⊞ • user: first" lines) (string/join lines "\n"))
  (is (index-of "  └⊟   user: second" lines) (string/join lines "\n"))
  # Ctrl+Right unfolds it, then moves down its chain to the end.
  (tree-key v "ctrl+right")
  (is= 6 (length (tree-selector/rows-of v)))
  (tree-key v "ctrl+right")
  (is= "a2" (selected-id v))
  # The root folds whole; a filter change clears the folds.
  (tree-key v "up" "up" "up" "ctrl+left")
  (is= ["u1" @["u1"]] [(selected-id v) (map |(get-in $ [:node :id]) (tree-selector/rows-of v))])
  (is (index-of "› ⊞ • user: hello" (tree-texts v)))
  (tree-key v "ctrl+o")
  (is= @{} (v :folded)))

(deftest shift-l-edits-a-label-the-daemon-saves-and-shift-t-shows-its-time
  (def a (attached))
  (screens/open a "tree")
  (def [[_ method _ tag]] (app/take-effects a))
  (is= "session.tree" method)
  (app/reply a tag true {:nodes tree-nodes :leaf "a3" :filterMode "all"})
  # Shift+L opens the input on the selected entry's label; Esc leaves it.
  (press a "L")
  (is (string/find "label: " (frame-text a 60 20)))
  (press a "escape")
  (is (not (string/find "label: " (frame-text a 60 20))))
  (press a "L" "o" "k" "enter")
  (def [[_ m2 p2 tag2]] (app/take-effects a))
  (is= ["session.label" {:entry "a3" :label "ok"}] [m2 p2])
  (app/reply a tag2 true {:session "s1" :entry "a3" :label "ok"})
  (is (string/find "[ok] assistant: two" (frame-text a 60 20)))
  # Shift+T shows the label's time (today's as HH:MM).
  (press a "T")
  (def d (os/date (os/time)))
  (is (string/find (string/format "[ok] %02d:%02d assistant: two" (d :hours) (d :minutes)) (frame-text a 60 20))))

# ------------------------------------------------------------------
# Theme files

(deftest a-theme-file-colors-the-roles-in-the-terminals-color-mode
  (def truecolor {"COLORTERM" "truecolor" "TERM" "xterm-256color"})
  (def [prime used] (theme/load nil nil truecolor))
  (def r (from-pairs prime))
  (is= ["prime" "38;2;124;111;175" "1;38;2;124;111;175" "48;2;34;34;38" nil]
       [used (r :accent) (r :accent-bold) (r :selected) (r :text)])
  # A limited terminal gets the 256-color cube.
  (is= [16 231] [(theme/rgb->256 0 0 0) (theme/rgb->256 255 255 255)])
  (is= (string "38;5;" (theme/rgb->256 124 111 175)) ((from-pairs ((theme/load "prime" nil {"TERM" "linux"}) 0)) :accent))
  # The agent dir's themes/ files: vars, indexes, and a slot that does not parse left as it was.
  (def dir (string tmp "/themes-agent"))
  (os/mkdir dir)
  (os/mkdir (string dir "/themes"))
  (spit (string dir "/themes/mine.json")
        `{"name": "mine", "vars": {"red": "#f00"}, "colors": {"accent": "red", "error": "nope", "text": 7}}`)
  (is= ["prime" "dark" "light" "mine"] (theme/available dir))
  (def [mine used2] (theme/load "mine" dir truecolor))
  (is= ["mine" @[[:text "38;5;7"] [:accent "38;2;255;0;0"]]]
       [used2 (sort (filter |(index-of ($ 0) [:text :accent :error]) mine) |(> (string ($ 0)) (string ($1 0))))])
  # An unknown theme falls back to prime.
  (is= "prime" ((theme/load "nope" dir truecolor) 1))
  # A --theme file answers its name; --no-themes leaves the agent dir's out.
  (def given (string tmp "/given.json"))
  (spit given `{"name": "given", "colors": {"accent": "#00ff00"}}`)
  (is= [["prime" "dark" "light" "given"] "given" "prime"]
       [(theme/available dir :paths [given] :no-discovery true)
        ((theme/load "given" dir truecolor :paths [given]) 1)
        ((theme/load "mine" dir truecolor :no-discovery true) 1)]))

(deftest the-settings-theme-row-saves-the-theme-and-repaints-in-it
  (def a (attached))
  (screens/open a "settings")
  (def [[_ _ _ tag]] (app/take-effects a))
  (app/reply a tag true {:theme "prime" :autoCompaction true})
  (press a "down" "down" "down" "down" "down" "down" "down")
  (is (string/find "› Theme" (frame-text a 80 24)))
  # The theme list: moving previews, Enter keeps.
  (press a "enter" "down")
  (is= @[[:theme "dark"]] (app/take-effects a))
  (press a "enter")
  (def [[_ method params tag2]] (app/take-effects a))
  (is= ["session.set_setting" {:path "theme" :value "dark"}] [method params])
  (app/reply a tag2 true nil)
  (is= @[[:theme "dark"]] (app/take-effects a)))

(os/execute ["rm" "-rf" tmp] :p)
(report)
