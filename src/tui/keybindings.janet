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
    ["tui.editor.cursorLineStart" ["home" "ctrl+a"] "Move to line start"]
    ["tui.editor.cursorLineEnd" ["end" "ctrl+e"] "Move to line end"]
    ["tui.editor.cursorDocStart" ["ctrl+home"] "Move to start of text"]
    ["tui.editor.cursorDocEnd" ["ctrl+end"] "Move to end of text"]
    ["tui.editor.deleteCharBackward" ["backspace"] "Delete character backward"]
    ["tui.editor.deleteCharForward" ["delete" "ctrl+d"] "Delete character forward"]
    ["tui.editor.deleteWordBackward" ["ctrl+w" "alt+backspace"] "Delete word backward"]
    ["tui.editor.deleteWordForward" ["alt+d" "alt+delete"] "Delete word forward"]
    ["tui.editor.deleteToLineStart" ["ctrl+u"] "Delete to line start"]
    ["tui.editor.deleteToLineEnd" ["ctrl+k"] "Delete to line end"]
    ["tui.editor.yank" ["ctrl+y"] "Yank"]
    ["tui.editor.yankPop" ["alt+y"] "Yank pop"]
    ["tui.editor.undo" ["ctrl+-"] "Undo"]
    ["tui.editor.redo" ["ctrl+shift+z"] "Redo"]
    ["tui.editor.transposeChars" ["ctrl+t"] "Swap the characters around the cursor"]
    ["tui.input.newLine" ["shift+enter" "ctrl+j"] "Insert newline"]
    ["tui.input.submit" ["enter"] "Submit input"]
    ["tui.input.tab" ["tab"] "Tab / autocomplete"]
    ["tui.viewport.pageUp" ["pageup"] "Scroll transcript up a page"]
    ["tui.viewport.pageDown" ["pagedown"] "Scroll transcript down a page"]
    ["tui.viewport.top" ["alt+shift+up"] "Scroll transcript to top"]
    ["tui.viewport.follow" ["ctrl+shift+down"] "Scroll to bottom and follow output"]
    ["tui.select.up" ["up" "ctrl+p"] "Move selection up"]
    ["tui.select.down" ["down" "ctrl+n"] "Move selection down"]
    ["tui.select.pageUp" ["pageup"] "Selection page up"]
    ["tui.select.pageDown" ["pagedown"] "Selection page down"]
    ["tui.select.confirm" ["enter"] "Confirm selection"]
    ["tui.select.cancel" ["escape" "ctrl+c"] "Cancel selection"]
    ["app.clear" ["ctrl+c"] "Interrupt running work, else clear the draft, then exit"]
    ["app.input.clear" ["escape"] "Interrupt response or clear prompt"]
    ["app.exit" ["ctrl+d"] "Exit when editor is empty"]
    ["app.editor.external" ["ctrl+g"] "Open external editor"]
    ["app.shortcuts.open" ["?"] "Show the shortcut overview (on an empty prompt)"]
    ["app.thinking.cycle" ["shift+tab"] "Cycle thinking level"]
    ["app.tools.expand" ["ctrl+o"] "Show every row of cell results, or collapse them again"]])

(defn define
  "Add action `id` with its default `keys` and `doc` to the table (an existing id is replaced)."
  [id keys doc]
  (if-let [i (find-index |(= ($ 0) id) definitions)]
    (put definitions i [id keys doc])
    (array/push definitions [id keys doc])))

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
  ({id [keys]}, from `parse-user`) in place of theirs. Returns
  {:by-action {id [keys]} :by-key {key [ids in definition order]}}.```
  [&opt overrides]
  (def by-action @{})
  (def by-key @{})
  (each [id keys _] definitions
    (def ks (filter truthy? (map canonical (get overrides id keys))))
    (put by-action id ks)
    (each k ks (put by-key k (array/push (get by-key k @[]) id))))
  {:by-action by-action :by-key by-key})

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
