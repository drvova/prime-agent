# The keybinding ids ported last (pa-tui `keybindings/definitions.rs`): the
# editor's paragraph, page and jump motions, tui.input.copy, app.interrupt,
# app.modal.back/open, app.session.new and /new, app.clipboard.copyLoginUrl.
(use ./harness)
(import ../src/tui/keys :as keys)
(import ../src/tui/keybindings :as kb)
(import ../src/tui/editor :as editor)
(import ../src/tui/screens :as screens)
(import ../src/tui/app :as app)
(import ../src/tui/new_session :as new-session)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-more-keys-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- attached [&opt snap km]
  (def a (app/make {:cwd tmp :model "faux" :env {}} km))
  (app/attach a "s1" (merge {:model "faux" :messages []} (or snap {})))
  (app/take-effects a)
  a)
(defn- at [ed] [(ed :row) (ed :col)])

(deftest the-editor-moves-and-selects-by-paragraphs
  (def ed (editor/make))
  (editor/set-text ed "one\ntwo\n  \nthree\nfour")
  # Up: the paragraph's first line, then the previous paragraph's.
  (def ups (seq [_ :range [0 2]] (editor/act ed "tui.editor.cursorParagraphUp") (at ed)))
  (is= @[[3 0] [0 0]] ups)
  # Down: the end of the paragraph's last line, then the next one's.
  (def downs (seq [_ :range [0 2]] (editor/act ed "tui.editor.cursorParagraphDown") (at ed)))
  (is= @[[1 3] [4 4]] downs)
  (editor/act ed "tui.editor.selectParagraphUp")
  (is= "three\nfour" (editor/selected-text ed)))

(deftest page-keys-move-the-editor-by-a-third-of-the-terminal-once-rebound
  # PageUp scrolls the chat by default; rebound, the editor's page key moves 30% of the rows.
  (def km (kb/keymap {"tui.viewport.pageUp" [] "tui.viewport.pageDown" []}))
  (def a (attached nil km))
  (put a :rows 40)
  (editor/set-text (a :editor) (string/join (map string (range 30)) "\n"))
  (press a "pageup")
  (is= [17 2] (at (a :editor)))
  (press a "pageup" "pageup" "pageup")
  (is= [0 1] (at (a :editor)))
  (press a "pagedown")
  (is= [12 2] (at (a :editor))))

(deftest a-jump-key-moves-to-the-next-typed-character-across-lines
  (is= @["ctrl+]" "ctrl+alt+]" "alt+enter"] (keys/decode (keys/decoder) "\x1d\e\x1d\e\r"))
  (def a (attached))
  (editor/set-text (a :editor) "abc\nxbx")
  (put (a :editor) :row 0)
  (put (a :editor) :col 0)
  (press a "ctrl+]" "x")
  (is= [1 0] (at (a :editor)))
  (press a "ctrl+]" "x")
  (is= [1 2] (at (a :editor)))
  (press a "ctrl+alt+]" "b")
  (is= [1 1] (at (a :editor)))
  # The character is taken, never typed.
  (is= "abc\nxbx" (editor/text (a :editor))))

(deftest ctrl-c-copies-a-selection-and-the-interrupt-key-keeps-the-draft
  (def a (attached {:isStreaming true} (kb/keymap {"app.interrupt" ["f9"]})))
  (editor/set-text (a :editor) "keep this")
  (press a "shift+left" "shift+left" "shift+left" "shift+left" "ctrl+c")
  # tui.input.copy took Ctrl+C: the turn runs on.
  (is= @[:terminal] (map first (app/take-effects a)))
  (is (a :running))
  (press a "f9")
  (is= @[[:abort]] (app/take-effects a))
  (is= "keep this" (editor/text (a :editor))))

(deftest left-goes-back-and-right-opens-in-a-picker
  (def a (attached))
  (editor/history-add (a :editor) "earlier prompt")
  (press a "ctrl+r" "left")
  (is= nil (screens/top a))
  (press a "ctrl+r" "right")
  (is= nil (screens/top a))
  (is= "earlier prompt" (editor/text (a :editor)))
  # With a query typed, Left is the query's, not the dialog's.
  (press a "ctrl+r" "e" "left")
  (is= "history-search" ((screens/top a) :name)))

(deftest new-parses-its-name-and-prompt-as-pa-tui
  (each [raw expected] [[" write a\n  multiline prompt  " {:prompt "write a\n  multiline prompt  "}]
                        [" --name stable" {:name "stable"}]
                        [" --name \"stable name\" --  \n  --keep\nformat  " {:name "stable name" :prompt "  --keep\nformat  "}]
                        [" -- prompt" {:prompt "prompt"}]
                        ["" {}]]
    (is= [raw expected] [raw (new-session/parse raw)]))
  (each [raw message] [[" --name" "Missing value for /new option \"--name\""]
                       [" --name \"one\" --name \"two\"" "Duplicate /new option: \"--name\""]
                       [" --other value" "Unknown /new option: --other"]
                       [" --name \"broken" "Unterminated quote in /new --name"]
                       [" --name x prompt" "Expected \"--\" before the /new prompt"]]
    (is= [raw false message] [raw ;(protect (new-session/parse raw))])))

(deftest new-starts-a-session-names-it-and-sends-its-prompt
  (def a (attached))
  (editor/history-add (a :editor) "old")
  (editor/set-text (a :editor) "/new --name fresh -- hello there")
  (press a "enter")
  (def [create] (filter |(= ($ 1) "session.create") (app/take-effects a)))
  (is= {:cwd tmp :model "faux" :env {} :parent nil :credential nil} (table/to-struct (put (merge (create 2)) :id nil)))
  ((get-in create [3 :on-reply]) a true {:id "s2"})
  (def effects (app/take-effects a))
  (is= [:switch "s2"] (find |(= (first $) :switch) effects))
  (is= {:id "s2" :name "fresh"} (get (find |(= ($ 1) "session.rename") effects) 2))
  (is= @["hello there"] (a :pending))
  (is= @[] (get-in a [:editor :history]))
  # The key does the same, unbound until a user binds it.
  (is= nil (kb/hint (a :keymap) "app.session.new"))
  (def b (attached nil (kb/keymap {"app.session.new" ["f9"]})))
  (press b "f9")
  (is (find |(= ($ 1) "session.create") (app/take-effects b))))

(deftest the-login-urls-copy-key-is-not-a-character-the-paste-field-takes
  (def a (attached))
  (screens/open a "login" {})
  (def s (screens/top a))
  (put s :mode :oauth)
  (put s :input "")
  (put s :url "https://example.test/authorize?x=1")
  (press a "c")
  (is= "c" (s :input))
  (app/take-effects a)
  (press a "alt+c")
  (is= @[:terminal] (map first (filter |(not= (first $) :call) (app/take-effects a)))))

(os/rmdir tmp)
