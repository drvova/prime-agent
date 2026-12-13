# Screens: the overlays and pickers drawn over the chat, above the editor
# (pa-tui `menu_panel.rs`, `choice_picker.rs`, `shortcut_overlay.rs`).
#
# A screen is a table:
#   :render (fn [self app w h] lines)  at most `h` lines at `w` columns
#   :key    (fn [self app key] outcome)  :close closes it, :pass lets the
#                                        app handle the key, anything else
#                                        means the screen took it
#   :on-close (fn [self app])            optional: runs as it closes
#   :reply  (fn [self app tag ok r])     optional: the answer of a call it
#                                        queued with `call` and a tag
#                                        {:screen <its name> ...}
#   :click  (fn [self app row col] outcome)  optional: a plain click on its
#                                        `row`th rendered line (0 the first)
#                                        at column `col`; outcome as :key's
# The open screens are a stack on the app (:screens); the top one takes
# every key first. `register` is the one place a screen is named, so a
# command ({:screen name}) or a key opens it with `open`.
#
# A screen reaches the daemon and the run loop through the app's effects:
# `call` sends a daemon call whose answer comes back to its own function
# (never through the chat), `effect` queues any other effect (see
# src/tui/app.janet), `switch-to` follows another session, `count-use`
# bumps a counter `tui exit` carries.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./editor :as editor)
(import ./chat :as chat)

(def registry "Screen name -> (fn [app arg] screen)." @{})

(def actions
  ```Keybinding action id -> (fn [app] taken?): what a screen module's key does
  in the chat (no screen open), consulted by app/key for an id it does not
  handle itself; nil or false leaves the key to the next action bound to it.```
  @{})

(defn effect "Queue effect `e` for the run loop." [app & e] (array/push (app :effects) (tuple ;e)))

(defn call
  ```Queue daemon call `method` with `params` (the app's [:call] effect; the
  session id is added). `answer` is either a function, which gets (app ok
  answer) when it answers, or a tag {:screen name ...}, whose answer goes to
  that open screen's :reply (fn [self app tag ok r]).```
  [app method params answer]
  (effect app :call method params (if (function? answer) {:on-reply answer} answer)))

(defn later
  ```Run (f app) on the run loop once `seconds` have passed (the app's
  [:after] effect): a debounce or a deadline, never a wait on the paint path.```
  [app seconds f]
  (effect app :after seconds f))

(defn work
  ```Run (f info) off the paint path (the app's [:work] effect: a file it
  reads or writes, a program it waits for), `info` the launch's (agent dir,
  env, cwd); (then app [ok result]) runs on the run loop once it returns.```
  [app f then]
  (effect app :work f then))

(defn notice "Show `text` in the chat as a notice (role `kind`, default :text)." [app text &opt kind]
  (chat/notice (app :chat) text (or kind :text)))

(defn count-use "Bump counter `key` of the run's exit event." [app key]
  (update-in app [:counters key] |(inc (or $ 0))))

(defn switch-to
  ```Follow session `sid` from now on (its own stream and snapshot, src/tui.janet's
  :switch); the same session again re-reads its snapshot.```
  [app sid]
  (put app :switching sid)
  (effect app :switch sid))

(defn spread
  "A line of `left` spans and `right` spans at `w` columns: `right` flush with the edge, `left` cut first."
  [w left right]
  (def rw (width/line-width right))
  (def l (width/truncate-line left (max 0 (- w rw 1))))
  (width/truncate-line [;l [(string/repeat " " (max 1 (- w (width/line-width l) rw))) nil] ;right] w))

(defn footer
  ```A screen's key hint line: `items` are [verb action-id] pairs (shown
  with the action's first key, left out when it has none) or plain strings.```
  [app w items]
  (def parts (keep |(if (string? $) $
                      (when-let [k (kb/hint (app :keymap) ($ 1))] (string k " " ($ 0))))
                   items))
  [[(width/truncate (string/join parts " · ") w) :dim]])

(defn window-start
  "The first of `rows` visible rows that keeps item `sel` of `n` near the middle."
  [n sel rows]
  (max 0 (min (- sel (div rows 2)) (- n rows))))

(defn register
  "Name a screen: `make` builds it from the app and the opening argument."
  [name make]
  (put registry name make))

(defn open
  "Open screen `name` over the app; raises for a name nothing registered."
  [app name &opt arg]
  (def make (or (registry name) (errorf "no screen named %v" name)))
  # The screen itself is kept (never a copy): the answers its calls bring
  # change the table its functions closed over.
  (array/push (app :screens) (put (make app arg) :name name))
  (count-use app :tui_menu_open_count))

(defn top "The screen taking keys, or nil." [app] (last (app :screens)))

(defn close "Close the top screen (its :on-close runs)." [app]
  (def s (array/pop (app :screens)))
  (when-let [f (get s :on-close)] (f s app))
  s)

(defn close-named
  "Close every open screen named `name` for which `pred` (default: any) holds."
  [app name &opt pred]
  (def keep (filter |(not (and (= ($ :name) name) (or (nil? pred) (pred $)))) (app :screens)))
  (array/clear (app :screens))
  (array/concat (app :screens) keep))

(defn named "The open screen named `name`, or nil." [app name] (find |(= ($ :name) name) (app :screens)))

(defn key
  "Hand `k` to the top screen; returns true when the screen took it."
  [app k]
  (def s (top app))
  (def outcome ((s :key) s app k))
  (case outcome
    :close (do (close app) true)
    :pass false
    true))

# ------------------------------------------------------------------
# The picker: a filtered, scrolling list.

(defn matches
  "The items whose :label or :detail holds `query` (case-insensitive)."
  [items query]
  (def q (string/ascii-lower query))
  (if (empty? q) items
    (filter |(string/find q (string/ascii-lower (string ($ :label) " " (or ($ :detail) "")))) items)))

(defn picker
  ```A picker screen: {:title :items [{:label :detail ...}] :on-pick (fn [app
  item] ...) :empty text :match (fn [items query] shown)}. Typing filters
  the items (by default `matches`: label and detail,
  case-insensitive); Enter, or a click on an item's row, picks and closes
  unless :on-pick returns :keep.```
  [spec]
  (merge @{:query "" :selected 0
           :render
           (fn picker-render [self app w h]
             (def shown ((get self :match matches) (self :items) (self :query)))
             (def sel (self :selected))
             (def rows (max 1 (- h 3)))
             (def first-row (window-start (length shown) sel rows))
             # Where the rows went, for a click.
             (put self :first-row first-row)
             (put self :rows-shown (min rows (max 0 (- (length shown) first-row))))
             (def label-w (min (div w 2) (max 0 ;(map |(width/str-width ($ :label)) shown))))
             (def out @[[[(self :title) :accent-bold]
                         ;(if (empty? (self :query)) [["  type to filter" :dim]] [["  " nil] [(self :query) :text]])]])
             (if (empty? shown)
               (array/push out [[(string "  " (or (self :empty) "nothing matches")) :dim]])
               (for i first-row (min (length shown) (+ first-row rows))
                 (def it (shown i))
                 (def on (= i sel))
                 (def label (width/truncate (width/clean (it :label)) label-w))
                 (array/push out (width/truncate-line
                                   @[[(if on "› " "  ") :accent]
                                     [label (if on :accent-bold :text)]
                                     [(string/repeat " " (- label-w (width/str-width label))) nil]
                                     ;(if (it :detail) [["  " nil] [(width/clean (it :detail)) :dim]] [])]
                                   w))))
             (array/push out [["↑↓ move · Enter select · Esc close" :dim]])
             out)
           :click
           (fn picker-click [self app row col]
             (def shown ((get self :match matches) (self :items) (self :query)))
             (def i (+ (get self :first-row 0) (dec row)))
             (when-let [_ (<= 1 row (get self :rows-shown 0))
                        item (get shown i)]
               (put self :selected i)
               (if (= :keep ((self :on-pick) app item)) nil :close)))
           :key
           (fn picker-key [self app k]
             (def km (app :keymap))
             (def shown ((get self :match matches) (self :items) (self :query)))
             (def n (length shown))
             (def page 8)
             (defn move [d] (put self :selected (max 0 (min (dec n) (+ (self :selected) d)))))
             (cond
               (kb/bound? km "tui.select.cancel" k) :close
               # Left with nothing typed goes back (pa-tui app.modal.back);
               # Right opens the selected row as Enter does (app.modal.open).
               (and (empty? (self :query)) (kb/bound? km "app.modal.back" k)) :close
               (or (kb/bound? km "tui.select.confirm" k) (kb/bound? km "app.modal.open" k))
               (if-let [item (get shown (self :selected))]
                 (do (def r ((self :on-pick) app item)) (if (= r :keep) nil :close))
                 nil)
               (kb/bound? km "tui.select.up" k) (move -1)
               (kb/bound? km "tui.select.down" k) (move 1)
               (kb/bound? km "tui.select.pageUp" k) (move (- page))
               (kb/bound? km "tui.select.pageDown" k) (move page)
               (kb/bound? km "tui.select.top" k) (move (- n))
               (kb/bound? km "tui.select.bottom" k) (move n)
               (= k "backspace") (do (put self :query (string/slice (self :query) 0 (max 0 (dec (length (self :query))))))
                                   (put self :selected 0))
               (and (string? k) (= 1 (length (width/graphemes k))))
               (do (put self :query (string (self :query) k)) (put self :selected 0)
                 (update-in app [:counters :tui_menu_search_count] |(inc (or $ 0))))
               (dictionary? k) nil
               nil))}
         spec))

# ------------------------------------------------------------------
# The help screen: the commands, then the keys.

(register "help"
  (fn [app _]
    (def km (app :keymap))
    (def cmd-items (map |{:label (get-in commands/registry [$ :usage]) :detail (get-in commands/registry [$ :doc])
                          :command $}
                        commands/order))
    (def key-items (seq [[id _ doc] :in kb/definitions
                         :let [ks (get-in km [:by-action id] [])]
                         :when (not (empty? ks))]
                     {:label (string/join (map kb/key-label ks) ", ") :detail doc}))
    (picker {:title "Commands and keys"
             :items [;cmd-items ;key-items]
             :on-pick (fn [app item]
                        # A command goes into the editor, ready for its arguments.
                        (when-let [c (item :command)]
                          (editor/set-text (app :editor) (string "/" c " "))))})))
