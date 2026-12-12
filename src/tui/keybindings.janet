# The keybinding table (pa-tui `keybindings.rs`, `keybindings/definitions.rs`):
# every action the TUI binds, its default keys and what it does, in one
# table. A screen asks whether a key is bound to an action by the action's
# id, never by the key, so a user's `keybindings.json` (in the agent dir:
# {"<action id>": "<key>" | ["<key>", ...]}, an empty list unbinds) rebinds
# every surface at once.
#
# Key names are the decoder's (src/tui/keys.janet): modifiers first in the
# order ctrl, alt, shift, super; a spec is matched case- and
# order-insensitively ("Shift+Ctrl+Left" is "ctrl+shift+left").

(import ../std/json :as json)

(def definitions
  ```The actions, in order: [id default-keys doc]. Other modules add theirs
  with `define` before the keymap is built.```
  @[["tui.editor.cursorUp" ["up"] "Move cursor up"]
    ["tui.editor.cursorDown" ["down"] "Move cursor down"]
    ["tui.editor.cursorLeft" ["left" "ctrl+b"] "Move cursor left"]
    ["tui.editor.cursorRight" ["right" "ctrl+f"] "Move cursor right"]
    ["tui.editor.cursorWordLeft" ["alt+left" "ctrl+left" "alt+b"] "Move cursor word left"]
    ["tui.editor.cursorWordRight" ["alt+right" "ctrl+right" "alt+f"] "Move cursor word right"]
    ["tui.editor.cursorLineStart" ["home" "ctrl+a" "super+left"] "Move to line start"]
    ["tui.editor.cursorLineEnd" ["end" "ctrl+e" "super+right"] "Move to line end"]
    ["tui.editor.cursorDocStart" ["ctrl+home" "super+home" "super+up"] "Move to start of text"]
    ["tui.editor.cursorDocEnd" ["ctrl+end" "super+end" "super+down"] "Move to end of text"]
    ["tui.editor.cursorParagraphUp" ["ctrl+up"] "Move one paragraph up"]
    ["tui.editor.cursorParagraphDown" ["ctrl+down"] "Move one paragraph down"]
    ["tui.editor.jumpForward" ["ctrl+]"] "Jump forward to character"]
    ["tui.editor.jumpBackward" ["ctrl+alt+]"] "Jump backward to character"]
    ["tui.editor.deleteCharBackward" ["backspace"] "Delete character backward"]
    ["tui.editor.deleteCharForward" ["delete" "ctrl+d"] "Delete character forward"]
    ["tui.editor.deleteWordBackward" ["ctrl+w" "alt+backspace"] "Delete word backward"]
    ["tui.editor.deleteWordForward" ["alt+d" "alt+delete"] "Delete word forward"]
    ["tui.editor.deleteToLineStart" ["ctrl+u"] "Delete to line start"]
    ["tui.editor.deleteToLineEnd" ["ctrl+k"] "Delete to line end"]
    ["tui.editor.yank" ["ctrl+y"] "Yank"]
    ["tui.editor.yankPop" ["alt+y"] "Yank pop"]
    ["tui.editor.undo" ["ctrl+-" "super+z"] "Undo"]
    ["tui.editor.redo" ["ctrl+shift+z" "super+shift+z"] "Redo"]
    ["tui.editor.transposeChars" ["ctrl+t"] "Swap the characters around the cursor"]
    ["tui.editor.selectAll" ["super+a" "ctrl+shift+a"] "Select all text"]
    ["tui.editor.selectLeft" ["shift+left"] "Select left by character"]
    ["tui.editor.selectRight" ["shift+right"] "Select right by character"]
    ["tui.editor.selectUp" ["shift+up"] "Select up one line"]
    ["tui.editor.selectDown" ["shift+down"] "Select down one line"]
    ["tui.editor.selectWordLeft" ["shift+alt+left" "shift+ctrl+left"] "Select left by word"]
    ["tui.editor.selectWordRight" ["shift+alt+right" "shift+ctrl+right"] "Select right by word"]
    ["tui.editor.selectLineStart" ["shift+home"] "Select to start of line"]
    ["tui.editor.selectLineEnd" ["shift+end"] "Select to end of line"]
    ["tui.editor.selectParagraphUp" ["shift+ctrl+up"] "Select up one paragraph"]
    # `shift+ctrl+down` is tui.viewport.follow's, so this one is Shift+Alt+Down.
    ["tui.editor.selectParagraphDown" ["shift+alt+down"] "Select down one paragraph"]
    ["tui.editor.selectDocStart" ["shift+ctrl+home" "super+shift+up"] "Select to start of text"]
    ["tui.editor.selectDocEnd" ["shift+ctrl+end" "super+shift+down"] "Select to end of text"]
    ["tui.editor.cutSelection" ["ctrl+x" "super+x"] "Cut the selection to the clipboard"]
    ["tui.editor.copySelection" ["ctrl+shift+c" "super+c"] "Copy the selection to the clipboard"]
    ["tui.input.newLine" ["shift+enter" "ctrl+j"] "Insert newline"]
    ["tui.input.submit" ["enter"] "Submit input"]
    ["tui.input.tab" ["tab"] "Tab / autocomplete"]
    # Ahead of app.clear (also Ctrl+C): with text selected the key copies it.
    ["tui.input.copy" ["ctrl+c"] "Copy selection"]
    ["tui.viewport.pageUp" ["pageup"] "Scroll transcript up a page"]
    ["tui.viewport.pageDown" ["pagedown"] "Scroll transcript down a page"]
    ["tui.viewport.top" ["alt+shift+up"] "Scroll transcript to top"]
    ["tui.viewport.follow" ["ctrl+shift+down"] "Scroll to bottom and follow output"]
    ["tui.viewport.previousPrompt" ["alt+pageup"] "Jump to the previous prompt in the transcript"]
    ["tui.viewport.nextPrompt" ["alt+pagedown"] "Jump to the next prompt in the transcript"]
    # After the viewport's page keys, which take PageUp/PageDown first in the
    # chat (pa-tui's dispatch order): these move the editor once rebound.
    ["tui.editor.pageUp" ["pageup"] "Page up"]
    ["tui.editor.pageDown" ["pagedown"] "Page down"]
    ["tui.select.up" ["up" "ctrl+p"] "Move selection up"]
    ["tui.select.down" ["down" "ctrl+n"] "Move selection down"]
    ["tui.select.pageUp" ["pageup"] "Selection page up"]
    ["tui.select.pageDown" ["pagedown"] "Selection page down"]
    ["tui.select.top" ["home" "ctrl+home" "super+home" "super+up"] "Selection to first item"]
    ["tui.select.bottom" ["end" "ctrl+end" "super+end" "super+down"] "Selection to last item"]
    ["tui.select.confirm" ["enter"] "Confirm selection"]
    ["tui.select.cancel" ["escape" "ctrl+c"] "Cancel selection"]
    ["app.modal.back" ["left"] "Go back / close the current dialog" :list]
    ["app.modal.open" ["right"] "Open the selected row" :list]
    ["app.interrupt" [] "Interrupt current operation"]
    ["app.clear" ["ctrl+c"] "Interrupt running work, else clear the draft, then exit"]
    ["app.input.clear" ["escape"] "Interrupt response or clear prompt"]
    ["app.exit" ["ctrl+d"] "Exit when editor is empty"]
    ["app.editor.external" ["ctrl+g"] "Open external editor"]
    ["app.suspend" ["ctrl+z"] "Suspend to background"]
    ["app.message.followUp" ["alt+enter"] "Queue follow-up message"]
    ["app.shortcuts.open" ["?"] "Show the shortcut overview (on an empty prompt)"]
    ["app.thinking.cycle" ["shift+tab"] "Cycle thinking level"]
    ["app.tools.expand" ["ctrl+o"] "Show every row of cell results, or collapse them again"]])

(defn define
  ```Add action `id` with its default `keys` and `doc` to the table (an
  existing id is replaced). `surface` (default: from the id, see
  `surface-of`) is where its keys are read: a user binding takes a default
  key only from an action on its own surface.```
  [id keys doc &opt surface]
  (def d (if surface [id keys doc surface] [id keys doc]))
  (if-let [i (find-index |(= ($ 0) id) definitions)]
    (put definitions i d)
    (array/push definitions d)))

(defn surface-of
  ```Where definition `d`'s keys are read: its own fourth element, else :list
  for a list's (tui.select.*) and :chat for every other.```
  [d]
  (or (get d 3) (if (string/has-prefix? "tui.select." (d 0)) :list :chat)))

(def- modifier-order ["ctrl" "alt" "shift" "super"])
(def- base-aliases {"esc" "escape" "return" "enter" "del" "delete" "pgup" "pageup" "pgdn" "pagedown"
                    "cmd" "super" "meta" "alt" "option" "alt" "control" "ctrl"})

(defn canonical
  ```A key spec in the decoder's spelling: lower case, modifiers in order,
  "space" alone as " ", shift with one character as that character upper
  case. Nil for an empty spec.```
  [spec]
  (def parts (filter |(not (empty? $)) (string/split "+" (string/ascii-lower (string/trim spec)))))
  (when-let [base (last parts)]
    (def base (get base-aliases base base))
    (def mods (map |(get base-aliases $ $) (slice parts 0 -2)))
    (def ordered (filter |(index-of $ mods) modifier-order))
    (cond
      (and (empty? ordered) (= base "space")) " "
      (and (deep= ordered @["shift"]) (= 1 (length base))) (string/ascii-upper base)
      # Alt+Shift with a letter arrives as the Alt prefix and the upper-case letter.
      (and (deep= ordered @["alt" "shift"]) (= 1 (length base))) (string "alt+" (string/ascii-upper base))
      (string ;(map |(string $ "+") ordered) base))))

(defn keymap
  ```The effective bindings: the definitions' defaults with `overrides`
  ({id [keys]}, from `parse-user`) in place of theirs. A key the user binds
  to an action that is another action's default on the same surface is
  taken from that action (pa-tui's takeover). Returns {:by-action {id
  [keys]} :by-key {key [ids in definition order]} :takeovers [{:key :action
  :taken-by [ids]}]}.```
  [&opt overrides]
  (def overrides (or overrides {}))
  (def by-id (tabseq [d :in definitions] (d 0) d))
  # The keys each user binding adds beyond its own defaults, with its surface.
  (def claims @[])
  (each [id d] (sort (pairs by-id))
    (when-let [ks (get overrides id)]
      (def own (map canonical (d 1)))
      (each k (filter truthy? (map canonical ks))
        (unless (index-of k own) (array/push claims [k (surface-of d) id])))))
  (def by-action @{})
  (def by-key @{})
  (def takeovers @[])
  (each d definitions
    (def id (d 0))
    (def ks (if-let [user (get overrides id)]
              (filter truthy? (map canonical user))
              (seq [k :in (filter truthy? (map canonical (d 1)))
                    :let [taken-by (distinct (seq [[ck surface claimant] :in claims
                                                   :when (and (= ck k) (= surface (surface-of d)))]
                                               claimant))]
                    :when (or (empty? taken-by)
                              (do (array/push takeovers {:key k :action id :taken-by taken-by}) false))]
                k)))
    (put by-action id ks)
    (each k ks (put by-key k (array/push (get by-key k @[]) id))))
  {:by-action by-action :by-key by-key :takeovers takeovers})

(defn parse-user
  ```A user's keybindings file text as overrides: each id maps to a key
  string or a list of them; malformed values are dropped (and reported in
  :dropped), never an error that stops the TUI.```
  [text]
  (def doc (try (json/decode text) ([_] nil)))
  (def overrides @{})
  (def dropped @[])
  (if (dictionary? doc)
    (eachp [id v] doc
      (def id (string id))
      (cond
        (string? v) (put overrides id [v])
        (and (indexed? v) (all string? v)) (put overrides id (tuple/slice v))
        (array/push dropped id)))
    (array/push dropped "<file>"))
  {:overrides overrides :dropped dropped})

(defn load-user
  "The overrides in `<dir>/keybindings.json` (none when it is missing)."
  [dir]
  (def path (string dir "/keybindings.json"))
  (if (os/stat path) (parse-user (slurp path)) {:overrides {} :dropped []}))

(defn bound?
  "Whether `key` is bound to action `id` in keymap `km`."
  [km id key]
  (and (string? key) (truthy? (index-of key (get-in km [:by-action id] [])))))

(defn key-label
  "A key as hints show it: \"ctrl+g\" -> \"Ctrl+G\", \"pageup\" -> \"PageUp\"."
  [key]
  (def names {"pageup" "PageUp" "pagedown" "PageDown" "escape" "Esc" "enter" "Enter" "tab" "Tab"
              "backspace" "Backspace" "delete" "Delete" " " "Space"})
  (string/join (map |(get names $ (if (= 1 (length $)) (string/ascii-upper $)
                                    (string (string/ascii-upper (string/slice $ 0 1)) (string/slice $ 1))))
                    (string/split "+" key)) "+"))

(defn hint
  "The first key of action `id` as a hint label, or nil when it is unbound."
  [km id]
  (when-let [k (first (get-in km [:by-action id] []))] (key-label k)))

(defn- doc-of [id]
  (if-let [d (find |(= ($ 0) id) definitions)] (d 2) id))

(defn takeover-lines
  ```The takeovers of keymap `km` as the lines /keys shows, one per default
  key and the user bindings that took it, in key order: [label text].```
  [km]
  (def groups @{})
  (each t (km :takeovers)
    (def k [(t :key) (tuple ;(t :taken-by))])
    (put groups k (array/push (get groups k @[]) (t :action))))
  (seq [[[k taken-by] actions] :in (sort (pairs groups))]
    (def label (key-label k))
    (def lost (map |(let [left (get-in km [:by-action $] [])]
                      (if (empty? left) (string (doc-of $) " has no key")
                        (string (doc-of $) " keeps " (string/join (map key-label left) "/"))))
                   actions))
    [label (string label " → " (string/join (map doc-of taken-by) " and ") " (yours); " (string/join lost "; "))]))

(defn takeover-notice
  ```The one row a launch shows for the takeovers of keymap `km`: the line
  itself, or the keys with a pointer to /keys when there are several; nil
  when there are none.```
  [km]
  (def lines (takeover-lines km))
  (case (length lines)
    0 nil
    1 (string "Your keybindings.json takes a default key: " ((lines 0) 1))
    (string "Your keybindings.json takes " (length lines) " default keys (" (string/join (map first lines) ", ")
            "); /keys lists what each replaced")))
