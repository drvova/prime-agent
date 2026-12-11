# The /settings menu (pa-tui `settings_menu/`, `session_ui/settings.rs`):
# tabs of label/value rows over the settings the daemon switches or keeps
# (`session.settings` reads them all). The tab keys (or a tab's number) move
# between tabs; Up/Down move between rows; Enter, Space or Right take the
# next value, Left the one before. A change goes to the daemon at once:
# the live switches (`session.set_auto_compaction`, `set_steering_mode`,
# `set_follow_up_mode`, `set_auto_retry`, `set_effort`, `set_transport`)
# and, for the others, `session.set_setting` (the global settings file).
# The row shows the value the daemon kept and the hint row when it takes
# effect; a refused change leaves the value and shows the reason. A kept
# change of the threshold, the harness refinements or the web search
# provider sends its adoption event (pa-cli `client_settings.rs`). The
# theme row lists the built-in themes and the agent dir's themes/ files and
# repaints in the kept one at once (an effect, [:theme name]); Enter on it
# opens the theme list, where moving previews each theme live, Enter keeps
# the selected one and Esc restores the theme it opened on.

(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)
(import ./theme :as theme)

(kb/define "app.settings.nextTab" ["tab"] "Settings: next tab")
(kb/define "app.settings.previousTab" ["shift+tab"] "Settings: previous tab")

(defn- on-off [v] (if v "on" "off"))
(defn- setting [path] (fn [v] ["session.set_setting" {:path path :value v}]))

(def tabs "The menu's tabs, in order." ["General" "Models" "Agents"])

(def rows
  ```The rows: {:id :tab :label :field (in session.settings' answer) :choices
  (fn [settings] values) :show (fn [v] text) :send (fn [v] [method params])
  :effect text :track (optional: fn [v] [event properties])}.```
  [{:id "autocompact" :tab "General" :label "Auto-compact" :field :autoCompaction
    :choices (fn [_] [true false]) :show on-off :effect "now"
    :send (fn [v] ["session.set_auto_compaction" {:enabled v}])}
   {:id "autocompact-threshold" :tab "General" :label "Auto-compact threshold" :field :compactionThreshold
    :choices (fn [_] [50 60 70 75 80 85 90 95]) :show |(string $ "%") :effect "for the next session"
    :send (setting "compaction.thresholdPercent")
    :track (fn [v] ["autocompact threshold changed" {:threshold_percent v}])}
   {:id "compaction-strategy" :tab "General" :label "Compaction strategy" :field :compactionStrategy
    :choices (fn [_] ["summary" "stub"]) :show string :effect "for the next session"
    :send (setting "compaction.strategy")}
   {:id "steering-mode" :tab "General" :label "Steering mode" :field :steeringMode
    :choices (fn [_] ["all" "one-at-a-time"]) :show string :effect "now"
    :send (fn [v] ["session.set_steering_mode" {:mode v}])}
   {:id "follow-up-mode" :tab "General" :label "Follow-up mode" :field :followUpMode
    :choices (fn [_] ["all" "one-at-a-time"]) :show string :effect "on the next turn"
    :send (fn [v] ["session.set_follow_up_mode" {:mode v}])}
   {:id "auto-retry" :tab "General" :label "Auto-retry" :field :autoRetry
    :choices (fn [_] [true false]) :show on-off :effect "now"
    :send (fn [v] ["session.set_auto_retry" {:enabled v}])}
   {:id "quiet-startup" :tab "General" :label "Quiet startup" :field :quietStartup
    :choices (fn [_] [false true]) :show on-off :effect "at the next start"
    :send (setting "quietStartup")}
   {:id "theme" :tab "General" :label "Theme" :field :theme
    :choices (fn [s] (get s :availableThemes theme/builtins)) :show string :effect "now"
    :send (setting "theme")}
   {:id "thinking" :tab "Models" :label "Thinking level" :field :thinkingLevel
    :choices (fn [s] (if (empty? (get s :availableThinkingLevels [])) ["off"] (s :availableThinkingLevels)))
    :show string :effect "now" :send (fn [v] ["session.set_effort" {:level v}])}
   {:id "transport" :tab "Models" :label "Transport" :field :transport
    :choices (fn [_] ["auto" "sse" "websocket"]) :show string :effect "on the next turn"
    :send (fn [v] ["session.set_transport" {:transport v}])}
   {:id "tree-filter-mode" :tab "Agents" :label "Tree filter" :field :treeFilterMode
    :choices (fn [_] ["default" "no-tools" "user-only" "labeled-only" "all"]) :show string
    :effect "the next time /tree opens" :send (setting "treeFilterMode")}
   {:id "harness-refinements" :tab "Agents" :label "Harness refinements" :field :harnessRefinements
    :choices (fn [_] [true false]) :show on-off :effect "for the next session" :send (setting "harnessRefinements")
    :track (fn [v] ["harness refinements changed" {:enabled v}])}
   {:id "web-search-provider" :tab "Agents" :label "Web search provider" :field :webSearchProvider
    :choices (fn [s] (get s :webSearchProviders ["auto"])) :show string :effect "for the next session"
    :send (setting "webSearchProvider")
    :track (fn [v] ["web search provider changed" {:provider v}])}])

(defn value-of
  "Row `row`'s value in settings answer `s` (the transport as the switch names it)."
  [row s]
  (def v (get s (row :field)))
  (if (and (= (row :id) "transport") (= v "web-socket")) "websocket" v))

(defn tab-rows "The rows of tab `tab`." [tab] (filter |(= ($ :tab) tab) rows))

(defn make "A menu over settings answer `s`." [s] @{:settings (table ;(kvs s)) :tab 0 :selected 0 :hint nil})

(defn apply-key
  ```One key on menu `m`: :close, [:change row value], [:preview theme] (the
  theme list's selection moved), [:restore theme] (it closed unkept), or nil.```
  [m km k]
  (def rs (tab-rows (tabs (m :tab))))
  (def row (get rs (m :selected)))
  (when-let [sub (m :sub)]
    (def choices (sub :choices))
    (defn move [d]
      (put sub :selected (mod (+ (sub :selected) d) (length choices)))
      [:preview (choices (sub :selected))])
    (break (cond
             (kb/bound? km "tui.select.cancel" k) (do (put m :sub nil) [:restore (sub :original)])
             (kb/bound? km "tui.select.up" k) (move -1)
             (kb/bound? km "tui.select.down" k) (move 1)
             (kb/bound? km "tui.select.confirm" k) (do (put m :sub nil) [:change (sub :row) (choices (sub :selected))]))))
  (defn step [d]
    (def choices ((row :choices) (m :settings)))
    (def i (or (index-of (value-of row (m :settings)) choices) -1))
    [:change row (choices (mod (+ i d (length choices)) (length choices)))])
  (defn go-tab [t] (put m :tab (mod t (length tabs))) (put m :selected 0) (put m :hint nil) nil)
  (cond
    (kb/bound? km "tui.select.cancel" k) :close
    (kb/bound? km "app.settings.nextTab" k) (go-tab (inc (m :tab)))
    (kb/bound? km "app.settings.previousTab" k) (go-tab (dec (m :tab)))
    (and (string? k) (= 1 (length k)) (<= (chr "1") (k 0) (+ (chr "0") (length tabs)))) (go-tab (- (k 0) (chr "1")))
    (kb/bound? km "tui.select.up" k) (do (put m :selected (mod (dec (m :selected)) (length rs))) nil)
    (kb/bound? km "tui.select.down" k) (do (put m :selected (mod (inc (m :selected)) (length rs))) nil)
    (and (= (row :id) "theme") (kb/bound? km "tui.select.confirm" k))
    (let [choices ((row :choices) (m :settings))
          current (value-of row (m :settings))]
      (put m :sub @{:row row :choices choices :original current :selected (or (index-of current choices) 0)})
      nil)
    (or (kb/bound? km "tui.select.confirm" k) (= k " ") (kb/bound? km "tui.editor.cursorRight" k)) (step 1)
    (kb/bound? km "tui.editor.cursorLeft" k) (step -1)))

(defn render
  "Menu `m`'s lines at `w`."
  [m app w h]
  (def out @[[["Settings" :accent-bold]]])
  (def strip @[["  " nil]])
  (eachp [i t] tabs
    (array/push strip [(string (inc i) " " t) (if (= i (m :tab)) :accent-bold :dim)] ["    " nil]))
  (array/push out strip)
  (def rs (tab-rows (tabs (m :tab))))
  (def label-w (max ;(map |(length ($ :label)) rs)))
  (eachp [i row] rs
    (def on (= i (m :selected)))
    (def v (value-of row (m :settings)))
    (array/push out [[(if on "› " "  ") :accent]
                     [(row :label) (if on :accent-bold :text)]
                     [(string/repeat " " (+ 2 (- label-w (length (row :label))))) nil]
                     [(if (nil? v) "—" ((row :show) v)) (if on :accent :muted)]]))
  (when-let [sub (m :sub)]
    (array/push out [["  Theme" :md-bold] ["  (moving previews it)" :dim]])
    (eachp [i name] (sub :choices)
      (def on (= i (sub :selected)))
      (array/push out [[(if on "    › " "      ") :accent] [name (if on :accent-bold :text)]])))
  (when-let [[text role] (m :hint)] (array/push out [[(string "  " text) role]]))
  (array/push out (screens/footer app w [["move" "tui.select.up"] ["change" "tui.select.confirm"]
                                         ["tab" "app.settings.nextTab"] ["close" "tui.select.cancel"]]))
  out)

(screens/register "settings"
  (fn [app _]
    (def s @{:menu nil :error nil})
    (screens/call app "session.settings" {}
                  (fn [app ok r]
                    (if ok
                      (put s :menu (make (merge r {:availableThemes (theme/available (get-in app [:info :agent-dir]) :paths (get-in app [:info :theme-paths])
                                                                                                       :no-discovery (get-in app [:info :no-themes]))})))
                      (put s :error (string r)))))
    (merge-into s
      {:render (fn [self app w h]
                 (if (self :menu)
                   (render (self :menu) app w h)
                   @[[["Settings" :accent-bold]]
                     (if (self :error) [[(string "  " (self :error)) :error]] [["  loading…" :dim]])]))
       :key (fn [self app k]
              (if-let [m (self :menu)]
                (match (apply-key m (app :keymap) k)
                  :close :close
                  [:preview name] (screens/effect app :theme name)
                  [:restore name] (screens/effect app :theme name)
                  [:change row v]
                  (let [[method params] ((row :send) v)]
                    (screens/call app method params
                                  (fn [app ok r]
                                    (if ok
                                      (let [kept (if (= (row :id) "thinking") (or (get r :level) "off") v)]
                                        (put-in m [:settings (row :field)] kept)
                                        (when (= (row :id) "thinking") (put-in app [:status :effort] kept))
                                        (when (= (row :id) "theme") (screens/effect app :theme kept))
                                        (when-let [track (row :track)] (screens/effect app :track ;(track kept)))
                                        (put m :hint [(string (row :label) ": " ((row :show) kept) ", " (row :effect)) :success]))
                                      (put m :hint [(string "not saved: " r) :error])))))
                  _ nil)
                (when (kb/bound? (app :keymap) "tui.select.cancel" k) :close)))})))

(commands/define "settings" {:usage "/settings" :doc "the session's and the agent's settings"
                             :to (fn [_ _] {:screen "settings"})})
