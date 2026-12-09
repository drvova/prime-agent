# The key references (pa-tui `shortcut_overlay.rs`, `hotkeys.rs`,
# `keybinding_notice.rs`): the overview `?` opens on an empty prompt, the
# keys most worth knowing in groups, and `/keys` (alias `/hotkeys`), every
# action with its keys. Both read the EFFECTIVE bindings, so a key the
# user's keybindings.json rebinds shows its new key and an unbound action
# drops its row (the overview) or says so (/keys).

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./editor :as editor)
(import ./screens :as screens)

(def groups
  ```The overview's groups in reading order: [title rows], a row [key
  action]: key an action id (or a pair of them), a literal string, or
  [:mouse gesture] (listed only while the terminal reports the mouse).```
  [["Composer" [["tui.input.submit" "send"]
                ["app.message.followUp" "queue a follow-up"]
                ["/" "commands"]
                ["tui.input.tab" "complete a path"]
                ["app.editor.external" "edit in $EDITOR"]
                ["app.history.search" "search past prompts"]
                ["app.prompt.stash" "stash the draft"]]]
   ["Transcript" [[["tui.viewport.pageUp" "tui.viewport.pageDown"] "scroll a page"]
                  ["tui.viewport.follow" "follow new output"]
                  ["app.tools.expand" "more or less detail"]
                  [[:mouse "wheel"] "scroll"]
                  [[:mouse "click"] "open a cell, place the caret"]]]
   ["Panels" [["app.model.select" "pick a model"]
              ["app.thinking.cycle" "cycle the effort"]
              ["app.context.open" "context window"]
              ["app.subagents.focus" "focus the activity dock"]
              ["app.todos.toggle" "expand the todo list"]]]
   ["Session" [["app.input.clear" "stop the turn"]
               ["app.clear" "clear; twice: exit"]
               ["app.exit" "exit (empty prompt)"]
               ["app.suspend" "suspend"]]]])

(def- closing "Type to start a message · /keys lists every key")

(defn sheet
  ```The overview's groups resolved against keymap `km`: [[title [[label
  action] ...]] ...]; `mouse` whether the mouse rows show. Rows with no key
  and groups with no rows are left out.```
  [km mouse]
  (seq [[title rows] :in groups
        :let [resolved (seq [[key action] :in rows
                             :let [label (cond
                                           (string? key) (if (string/find "." key)
                                                           (or (kb/hint km key) "")
                                                           key)
                                           (= :mouse (first key)) (if mouse (key 1) "")
                                           (string/join (keep |(kb/hint km $) key) "/"))]
                             :unless (empty? label)]
                         [label action])]
        :unless (empty? resolved)]
    [title resolved]))

(defn- column [groups w]
  (def key-w (max 0 ;(seq [[_ rows] :in groups [label _] :in rows :when (<= (width/str-width label) 14)]
                      (width/str-width label))))
  (def out @[])
  (eachp [i [title rows]] groups
    (when (pos? i) (array/push out @[]))
    (array/push out @[[(width/truncate title w) :accent]])
    (each [label action] rows
      (def label (width/truncate label w))
      (def pad (+ 2 (- (max key-w (width/str-width label)) (width/str-width label))))
      (array/push out @[[label :text] [(string/repeat " " pad) nil]
                        [(width/truncate action (max 0 (- w (width/str-width label) pad))) :muted]])))
  out)

(defn overview-lines
  ```The overview's rows at `w`: the way out first, then the groups in two
  columns on a pane 76 columns wide or more (the odd groups on the left),
  else one.```
  [sh w]
  (def inner (max 0 (dec w)))
  (def body
    (if (>= inner 76)
      (let [cw (div (- inner 4) 2)
            left (column (seq [i :range [0 (length sh) 2]] (sh i)) cw)
            right (column (seq [i :range [1 (length sh) 2]] (sh i)) cw)]
        (seq [i :range [0 (max (length left) (length right))]]
          (def l (get left i @[]))
          @[;l [(string/repeat " " (+ 4 (- cw (width/line-width l)))) nil] ;(get right i @[])]))
      (column sh inner)))
  @[@[[" " nil] [(width/truncate closing inner) :dim]] @[]
    ;(map |@[[" " nil] ;$] body)])

(screens/register "shortcuts"
  (fn [app _]
    (array/push (app :effects) [:track "tui shortcut overlay opened" {}])
    @{:sheet (sheet (app :keymap) (get-in app [:info :terminal :fullscreenMouse] true))
      :render (fn [self app w h] (overview-lines (self :sheet) w))
      :key (fn [self app k]
             (cond
               (kb/bound? (app :keymap) "tui.select.cancel" k) :close
               # A typed character closes the overview and starts the message.
               (and (string? k) (= 1 (length (width/graphemes k))))
               (do (editor/insert (app :editor) k) :close)
               nil))}))

(screens/register "keys"
  (fn [app _]
    (def km (app :keymap))
    (def taken (kb/takeover-lines km))
    (screens/picker
      {:title "Keys (keybindings.json in the agent dir rebinds them)"
       :items [;(map |{:label ($ 0) :detail (string "taken: " ($ 1))} taken)
               ;(seq [d :in kb/definitions
                      :let [ks (get-in km [:by-action (d 0)] [])]]
                  {:label (if (empty? ks) "(unbound)" (string/join (map kb/key-label ks) "/"))
                   :detail (string (d 2) "  " (d 0))})]
       :on-pick (fn [_ _] :keep)})))

(commands/define "keys" {:usage "/keys" :doc "every key, its action, and what keybindings.json changed"
                         :to (fn [_ _] {:screen "keys"})})
(commands/define "hotkeys" {:usage "/hotkeys" :doc "the same as /keys" :to (fn [_ _] {:screen "keys"})})
