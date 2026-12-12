# The TUI's input side: key decoding, the keybinding table, the editor,
# autocomplete, the external editor, screens and what keys do to the app.
(use ./harness)
(import ./wire_frames :as frames)
(import ../src/tui/keys :as keys)
(import ../src/tui/keybindings :as kb)
(import ../src/tui/editor :as editor)
(import ../src/tui/autocomplete :as autocomplete)
(import ../src/tui/external_editor :as external-editor)
(import ../src/tui/screens :as screens)
(import ../src/tui/app :as app)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-input-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest keys-decode-named-keys-modifiers-pastes-and-mouse
  (def d (keys/decoder))
  (is= @["up" "a" "é" "enter" "delete" "ctrl+c" "backspace" "ctrl+right" "shift+enter" "shift+enter"
         "alt+b" "shift+tab" "ctrl+j" "ctrl+-" {:mouse :wheel-up :x 2 :y 3 :button 64} {:paste "hi\nthere"} "escape"]
       (keys/decode d "\e[Aaé\r\e[3~\x03\x7f\e[1;5C\e[13;2u\e[27;2;13~\eb\e[Z\n\x1f\e[<64;3;4M\e[200~hi\nthere\e[201~\e"))
  # A sequence or a character cut between two reads waits for the rest.
  (is= @[] (keys/decode d "\e[1;"))
  (is= @["alt+left"] (keys/decode d "3D"))
  (is= @[] (keys/decode d "\xE6\x97"))
  (is= @["日"] (keys/decode d "\xA5"))
  (is= @[] (keys/decode d "\e[200~abc"))
  (is= @[] (keys/decode d "def\e[20"))
  (is= @[{:paste "abcdef"} "z"] (keys/decode d "1~z")))

(deftest keybindings-are-one-table-a-user-file-rebinds
  (is= @["ctrl+shift+left" "pageup" " " "L" "escape"]
       (map kb/canonical ["Shift+Ctrl+Left" "pageUp" "space" "shift+l" "Esc"]))
  (def user (kb/parse-user `{"app.editor.external": "ctrl+e", "tui.editor.undo": [], "app.exit": 3}`))
  (is= @["app.exit"] (user :dropped))
  (def km (kb/keymap (user :overrides)))
  (is (kb/bound? km "app.editor.external" "ctrl+e"))
  (is (not (kb/bound? km "app.editor.external" "ctrl+g")))
  (is= nil (kb/hint km "tui.editor.undo"))
  # A key the user binds is taken from the action it was a default of.
  (is= @["app.editor.external"] (get-in km [:by-key "ctrl+e"]))
  (is= @[{:key "ctrl+e" :action "tui.editor.cursorLineEnd" :taken-by @["app.editor.external"]}] (km :takeovers))
  (is= "Ctrl+Shift+Down" (kb/hint (kb/keymap) "tui.viewport.follow")))

(defn- act [ed & ids] (each id ids (editor/act ed id)) ed)

(deftest the-editor-moves-by-words-kills-yanks-and-undoes
  (def ed (editor/make))
  (editor/insert ed "hello, wide world")
  (act ed "tui.editor.cursorWordLeft")
  (is= 12 (ed :col))
  (act ed "tui.editor.cursorWordLeft" "tui.editor.cursorWordLeft")
  (is= 5 (ed :col))
  (act ed "tui.editor.cursorWordRight")
  (is= 6 (ed :col))
  # Kills in a row are one ring entry; a yank brings it back, yank-pop the one before.
  (act ed "tui.editor.cursorLineEnd" "tui.editor.deleteWordBackward" "tui.editor.deleteWordBackward")
  (is= "hello, " (editor/text ed))
  (act ed "tui.editor.cursorLineStart" "tui.editor.deleteToLineEnd")
  (is= "" (editor/text ed))
  (act ed "tui.editor.yank")
  (is= "hello, " (editor/text ed))
  (act ed "tui.editor.yankPop")
  (is= "wide world" (editor/text ed))
  (act ed "tui.editor.undo")
  (is= "hello, " (editor/text ed))
  (act ed "tui.editor.redo")
  (is= "wide world" (editor/text ed))
  (act ed "tui.editor.transposeChars")
  (is= "wide wordl" (editor/text ed)))

(deftest the-editor-spans-lines-and-recalls-history-with-the-draft
  (def ed (editor/make))
  (editor/insert ed "one")
  (act ed "tui.input.newLine")
  (editor/insert ed "two")
  (is= "one\ntwo" (editor/text ed))
  (act ed "tui.editor.cursorUp")
  (is= [0 3] [(ed :row) (ed :col)])
  (act ed "tui.editor.cursorDown" "tui.editor.cursorLineStart" "tui.editor.deleteCharBackward")
  (is= "onetwo" (editor/text ed))
  (is= [0 3] [(ed :row) (ed :col)])
  # Wrapped at the width, the cursor sits on its visual row.
  (is= {:rows @["one" "two"] :spans @[@[["one" :text]] @[["two" :text]]] :cursor [1 0]} (editor/layout ed 3))
  (editor/history-add ed "first")
  (editor/history-add ed "second")
  (editor/set-text ed "draft")
  (act ed "tui.editor.cursorUp")
  (is= "second" (editor/text ed))
  (act ed "tui.editor.cursorUp" "tui.editor.cursorUp")
  (is= "first" (editor/text ed))
  (act ed "tui.editor.cursorDown" "tui.editor.cursorDown")
  (is= "draft" (editor/text ed)))

(deftest a-large-paste-is-one-marker-the-submit-expands
  (def ed (editor/make))
  (editor/insert ed "see")
  (editor/paste ed "/tmp/x")
  (is= "see /tmp/x" (editor/text ed))
  (def big (string/join (map string (range 12)) "\n"))
  (editor/paste ed big)
  (is= "see /tmp/x[paste #1 +12 lines]" (editor/text ed))
  (is= (string "see /tmp/x" big) (editor/submit-text ed))
  # The marker goes whole with one backspace; controls in a paste are dropped.
  (act ed "tui.editor.deleteCharBackward")
  (is= "see /tmp/x" (editor/text ed))
  (editor/paste ed "\e[31m!\x07")
  (is= "see /tmp/x!" (editor/text ed)))

(deftest autocomplete-lists-commands-and-paths
  (is= ["/clone" "/compact" "/checkpoints" "/context"] (take 4 (map |($ :label) (autocomplete/slash "/c"))))
  (is= nil (autocomplete/slash "c"))
  # A session's own commands follow the TUI's, with their descriptions.
  (is= @[{:label "/skill:deploy" :value "/skill:deploy " :detail "Deploys"}]
       (autocomplete/slash "/skill" [{:name "skill:deploy" :description "Deploys"}]))
  (os/mkdir (string tmp "/proj"))
  (os/mkdir (string tmp "/proj/src"))
  (spit (string tmp "/proj/setup.txt") "")
  (spit (string tmp "/proj/.secret") "")
  (is= @[{:label "setup.txt" :value "setup.txt" :detail nil} {:label "src/" :value "src/" :detail nil}]
       (autocomplete/paths "s" (string tmp "/proj") nil))
  (is= @[".secret"] (map |($ :value) (autocomplete/paths "." (string tmp "/proj") nil)))
  (is= @["~/proj/src/"] (map |($ :value) (autocomplete/paths "~/proj/sr" "/" tmp)))
  (is= "ab" (autocomplete/common-prefix ["abc" "abd"])))

(deftest the-external-editor-hands-over-the-draft-and-takes-it-back
  (is= "vi" (external-editor/command {"VISUAL" "" "EDITOR" "vi"}))
  (is= nil (external-editor/command {}))
  (def script (string tmp "/ed.sh"))
  (spit script "#!/bin/sh\ncat \"$1\" > \"$1.seen\"\nprintf 'saved\\n\\n' > \"$1\"\n")
  (os/chmod script 8r755)
  (def dir (string tmp "/drafts"))
  (os/mkdir dir)
  (is= "saved\n" (external-editor/edit script "the draft" :tmpdir dir))
  # The draft reached the editor; only the editor's own file is left, the temp one removed.
  (def left (os/dir dir))
  (is= 1 (length left))
  (is= "the draft" (string (slurp (string dir "/" (first left)))))
  (def failing (string tmp "/fail.sh"))
  (spit failing "#!/bin/sh\nexit 3\n")
  (os/chmod failing 8r755)
  (is= nil (external-editor/edit failing "kept" :tmpdir dir)))

(defn- press [a & ks] (each k ks (app/key a k)) a)

(deftest keys-submit-prompts-and-commands-and-complete-slash-words
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  # Typed before the daemon answers, a prompt waits for the attach.
  (press a "h" "i" "enter")
  (is= @[] (app/take-effects a))
  (app/attach a "s1" {:model "faux" :thinkingLevel "off"})
  (is= @[["session.usage" {}]
         ["session.commands" {}]
         ["subscribe" {:topic "agent/s1/side_question"}]
         ["subscribe" {:topic "runtime/roster"}]
         ["subscribe" {:topic "runtime/traffic"}]
         ["subscribe" {:topic "agent/s1/crashed" :sub "faults/crashed" :since "now"}]
         ["subscribe" {:topic "agent/s1/recovered" :sub "faults/recovered" :since "now"}]
         ["subscribe" {:topic "agent/s1/failed" :sub "faults/failed" :since "now"}]
         ["session.attach" {:userQuestions true}]
         [:prompt "hi"]]
       (map |(if (= ($ 0) :call) [($ 1) ($ 2)] $) (app/take-effects a)))
  (is (a :running))
  # Enter on a partly typed command takes the suggestion; on a whole one it runs.
  (press a "/" "u" "s" "enter")
  (is= "/usage " (editor/text (a :editor)))
  (press a "backspace" "enter")
  (is= @[[:track "agent command used" {:command_name "usage"}] [:call "usage" {} {:screen "usage"}]]
       (app/take-effects a))
  (press a "escape")
  (is= 1 (get-in a [:counters :tui_slash_accept_count]))
  # A session's own command is a prompt: the session expands it.
  (app/reply a :commands true {:commands [{:name "skill:go" :source "skill"} {:name "usage" :source "prompt"}]})
  (put a :running false)
  (press a "/" "s" "k" "i" "l" "l" ":" "g" "o" " " "x" "enter")
  (is= [:prompt "/skill:go x"] (last (app/take-effects a)))
  # A template named as a TUI command does not shadow it.
  (press a "/" "u" "s" "a" "g" "e" "enter")
  (is= [:call "usage" {} {:screen "usage"}] (last (app/take-effects a)))
  (press a "escape")
  # A fork follows the new session: its stream's events, numbered from its
  # own start, are held until its snapshot and kept past what that holds;
  # the old session's are dropped.
  (app/stream-event a {:event "agent/s1/stream" :data {:type "agent_end" :stop "answered" :sequence 40}})
  (app/take-effects a)
  (app/event a {:type "question_open" :questionId "q1" :question "Old?" :choices ["y" "n"]})
  (app/reply a {:command "clone"} true {:id "s2"})
  (is= @[[:call "session.detach" {} :silent] [:switch "s2"]] (app/take-effects a))
  (is= nil (screens/top a))
  (app/stream-event a {:event "agent/s2/stream" :data (merge (frames/text "held ") {:sequence 1})})
  (app/stream-event a {:event "agent/s2/stream" :data (merge (frames/text "after") {:sequence 2})})
  (app/attach a "s2" {:model "faux" :lastEventSequence 1 :messages [{:message {:role "user" :content "copied"}}]})
  (app/stream-event a {:event "agent/s1/stream" :data (merge (frames/text "old") {:sequence 41})})
  (app/stream-event a {:event "agent/s2/stream" :data (merge (frames/text " more") {:sequence 3})})
  (is= [:splash :user :notice :assistant] (tuple/slice (map |($ :kind) (get-in a [:chat :entries]))))
  (is= ["copied" "now in s2" "after more"] (tuple/slice (map |($ :text) (array/slice (get-in a [:chat :entries]) 1)))))

(deftest the-exit-counters-count-queued-prompts-bangs-recalls-clones-and-the-agents-view
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :thinkingLevel "off"})
  # A prompt typed while a turn runs is queued; a ! command runs in the shell.
  (press a "o" "n" "e" "enter" "t" "w" "o" "enter" "!" "l" "s" "enter")
  # Up steps into the history once; a /clone is started, then answered.
  (press a "up" "up" "down" "down" "/" "c" "l" "o" "n" "e" "enter")
  (app/reply a {:command "clone"} true {:id "s2"})
  (app/reply a {:command "clone"} false "no such session")
  (press a "alt+a")
  (is= @{:tui_input_queued_count 1 :tui_bash_bang_count 1 :tui_draft_recall_count 1
         :feature_clone_initiated_count 1 :feature_clone_completed_count 1 :feature_clone_failed_count 1
         :tui_subagents_open_count 1}
       (table ;(mapcat |[$ (get-in a [:counters $])]
                       [:tui_input_queued_count :tui_bash_bang_count :tui_draft_recall_count :feature_clone_initiated_count
                        :feature_clone_completed_count :feature_clone_failed_count :tui_subagents_open_count]))))

(deftest skill-commands-complete-only-while-enable-skill-commands-is-on
  (defn labels [info]
    (def a (app/make info))
    (app/reply a :commands true {:commands [{:name "skill:go" :source "skill"} {:name "summarize" :source "prompt"}]})
    (press a "/" "s")
    (map |($ :label) (get-in a [:complete :items] [])))
  (def on (labels {:cwd tmp :model "faux" :env {}}))
  (def off (labels {:cwd tmp :model "faux" :env {} :enable-skill-commands false}))
  (is= [true true false true]
       [(truthy? (index-of "/skill:go" on)) (truthy? (index-of "/summarize" on))
        (truthy? (index-of "/skill:go" off)) (truthy? (index-of "/summarize" off))]))

(deftest ctrl-c-aborts-a-turn-clears-the-draft-then-exits-on-a-second-press
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :isStreaming true})
  (app/take-effects a)
  (press a "ctrl+c")
  (is= @[[:abort]] (app/take-effects a))
  (app/event a {:type "agent_end" :stop "aborted"})
  (app/take-effects a)
  (press a "x" "ctrl+c")
  (is= "" (editor/text (a :editor)))
  (press a "ctrl+c")
  (is (a :exit-armed))
  (press a "a" "backspace" "ctrl+c")
  (is= @[] (app/take-effects a))
  (press a "ctrl+c")
  (is= @[[:quit "ctrl_c_twice"]] (app/take-effects a))
  (press a "ctrl+d")
  (is= @[[:quit "ctrl_d"]] (app/take-effects a))
  (press a "ctrl+g")
  (is= @[[:external-editor]] (app/take-effects a)))

(deftest screens-register-open-filter-pick-and-close
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (var picked nil)
  (screens/register "test-picker"
                    (fn [_ arg] (screens/picker {:title arg :items [{:label "alpha"} {:label "beta" :detail "second"}]
                                                 :on-pick (fn [_ item] (set picked (item :label)))})))
  (screens/open a "test-picker" "Pick one")
  (defn shown [] (let [s (screens/top a)] (map |(string/join (map first $)) ((s :render) s a 40 6))))
  (is= @["Pick one  type to filter" "› alpha" "  beta   second" "↑↓ move · Enter select · Esc close"] (shown))
  (press a "s" "e" "c")
  (is= @["Pick one  sec" "› beta  second" "↑↓ move · Enter select · Esc close"] (shown))
  (press a "enter")
  (is= "beta" picked)
  (is= nil (screens/top a))
  # ? on an empty prompt opens the shortcut overview: Escape closes it.
  (press a "?")
  (is= "shortcuts" ((screens/top a) :name))
  (press a "escape")
  (is= nil (screens/top a))
  (is= 2 (get-in a [:counters :tui_menu_open_count])))

(report)
