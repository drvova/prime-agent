# Screens: the overlays and pickers drawn over the chat, above the editor
# (pa-tui `menu_panel.rs`, `choice_picker.rs`, `shortcut_overlay.rs`).
#
# A screen is a table:
#   :render (fn [self app w h] lines)  at most `h` lines at `w` columns
#   :key    (fn [self app key] outcome)  :close closes it, :pass lets the
#                                        app handle the key, anything else
#                                        means the screen took it
#   :reply  (fn [self app tag ok r])     optional: the answer of a call it
#                                        queued with `call` and a tag
#                                        {:screen <its name> ...}
# The open screens are a stack on the app (:screens); the top one takes
# every key first. `register` is the one place a screen is named, so a
# command ({:screen name}) or a key opens it with `open`.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./editor :as editor)

(def registry "Screen name -> (fn [app arg] screen)." @{})

(defn register
  "Name a screen: `make` builds it from the app and the opening argument."
  [name make]
  (put registry name make))

(defn open
  "Open screen `name` over the app; raises for a name nothing registered."
  [app name &opt arg]
  (def make (or (registry name) (errorf "no screen named %v" name)))
  (array/push (app :screens) (merge (make app arg) {:name name}))
  (update-in app [:counters :tui_menu_open_count] |(inc (or $ 0))))

(defn top "The screen taking keys, or nil." [app] (last (app :screens)))

(defn close "Close the top screen." [app] (array/pop (app :screens)))

(defn close-named
  "Close every open screen named `name` for which `pred` (default: any) holds."
  [app name &opt pred]
  (def keep (filter |(not (and (= ($ :name) name) (or (nil? pred) (pred $)))) (app :screens)))
  (array/clear (app :screens))
  (array/concat (app :screens) keep))

(defn named "The open screen named `name`, or nil." [app name] (find |(= ($ :name) name) (app :screens)))

(defn call
  ```Queue a daemon call from a screen (the app's [:call] effect; the session
  id is added). Its answer comes back to the app's `reply` with `tag`; a
  tag {:screen name ...} goes to that open screen's :reply (fn [self app
  tag ok r]).```
  [app method params tag]
  (array/push (app :effects) [:call method params tag]))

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

(defn- matches [items query]
  (def q (string/ascii-lower query))
  (if (empty? q) items
    (filter |(string/find q (string/ascii-lower (string ($ :label) " " (or ($ :detail) "")))) items)))

(defn picker
  ```A picker screen: {:title :items [{:label :detail ...}] :on-pick (fn [app
  item] ...) :empty text}. Typing filters the items (label and detail,
  case-insensitive); Enter picks and closes unless :on-pick returns :keep.```
  [spec]
  (merge @{:query "" :selected 0
           :render
           (fn picker-render [self app w h]
             (def shown (matches (self :items) (self :query)))
             (def sel (self :selected))
             (def rows (max 1 (- h 3)))
             (def first-row (max 0 (min (- sel (div rows 2)) (- (length shown) rows))))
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
           :key
           (fn picker-key [self app k]
             (def km (app :keymap))
             (def shown (matches (self :items) (self :query)))
             (def n (length shown))
             (def page 8)
             (defn move [d] (put self :selected (max 0 (min (dec n) (+ (self :selected) d)))))
             (cond
               (kb/bound? km "tui.select.cancel" k) :close
               (kb/bound? km "tui.select.confirm" k)
               (if-let [item (get shown (self :selected))]
                 (do (def r ((self :on-pick) app item)) (if (= r :keep) nil :close))
                 nil)
               (kb/bound? km "tui.select.up" k) (move -1)
               (kb/bound? km "tui.select.down" k) (move 1)
               (kb/bound? km "tui.select.pageUp" k) (move (- page))
               (kb/bound? km "tui.select.pageDown" k) (move page)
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
