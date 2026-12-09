# The /model picker (pa-tui `model_picker/`): the daemon's catalog
# (`session.model_catalog`) as a list grouped under the favorites and the
# recent models, then by provider (providers with a key first); the current
# model marked ●, a favorite ★, each thinking model's effort as squares and
# its level, its context window and price on the right, "no key" for a
# provider without one. Typing filters (every word must match the provider,
# id or name; an id that starts with the query ranks first); Left/Right step
# the highlighted model's effort (on an empty query, or once the list was
# moved into); Enter switches the session to it (`session.set_model`, then
# `session.set_effort` when its effort was changed). The scope key toggles
# between the session's scoped models and the whole catalog, the sort key
# cycles recent (grouped), name, price and context; the actions key opens the
# highlighted model's actions: the default for new sessions, a favorite, the
# effort of the running model. Each run ends with `tui model picker closed`
# and counts the `model` feature's outcome on `tui exit`.
#
# `rows` (the display rows) and `apply-key` are pure over the picker's state.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(kb/define "app.model.select" ["ctrl+l"] "Open the model selector")
(kb/define "app.model.toggleScope" ["alt+s"] "Model selector: toggle the scoped models and every model")
(kb/define "app.model.sort" ["alt+o"] "Model selector: cycle the sort")
(kb/define "app.model.actions" ["tab"] "Model selector: open the highlighted model's actions")
(kb/define "app.model.cycleForward" ["alt+m"] "Cycle to the next scoped model")
(kb/define "app.model.cycleBackward" ["shift+alt+m"] "Cycle to the previous scoped model")

(def sorts "The sort keys, in the order the sort key cycles them." [:recent :name :price :context])

(defn key-of "A model's provider/id key." [m] (string (m :provider) "/" (m :id)))

(defn context-label
  ```A context window as the list shows it (pa-tui `facts::context_cell`):
  200k, 1M (within 0.05M of a whole million, so 1,048,576 too), 1.5M; an
  unknown window is —.```
  [n]
  (cond (or (nil? n) (zero? n)) "—"
        (< n 1000000) (string (div (+ n 500) 1000) "k")
        (let [m (/ n 1000000)]
          (if (< (math/abs (- m (math/round m))) 0.05)
            (string/format "%dM" (math/round m))
            (string/format "%.1fM" m)))))

(defn- price-number [x]
  (if (= x (math/floor x)) (string/format "%d" x) (string/format "%.2f" x)))

(defn price-label
  "A model's input/output price per million tokens: $3/$15, or free."
  [m]
  (def c (get m :cost {}))
  (def [i o] [(get c :input 0) (get c :output 0)])
  (if (and (zero? i) (zero? o)) "free" (string "$" (price-number i) "/$" (price-number o))))

(defn rows
  ```The picker's display rows: [{:header text} | {:model m}], the models in
  the order the list shows them, for state `p` ({:models :configured
  :favorites :recent :scoped :scope :sort :query}).```
  [p]
  (def models (if (= (p :scope) :scoped)
                 (keep (tabseq [m :in (p :models)] (key-of m) m) (p :scoped))
                 (p :models)))
  (def q (string/ascii-lower (string/trim (p :query))))
  (cond
    (not (empty? q))
    (let [words (filter |(not (empty? $)) (string/split " " q))
          # Every word must match the provider, id or name; the rank is 0 for
          # the id itself, 1 for an id it starts, 2 for the rest; ties keep
          # the list's order.
          ranked (keep (fn [[i m]]
                         (def id (string/ascii-lower (m :id)))
                         (when (all |(string/find $ (string/ascii-lower (string (m :provider) " " (m :id) " " (m :name)))) words)
                           [(cond (= id q) 0 (string/has-prefix? q id) 1 2) i m]))
                       (pairs models))]
      (map |{:model ($ 2)} (sort-by |[($ 0) ($ 1)] ranked)))
    (= (p :scope) :scoped) (map |{:model $} models)
    (= (p :sort) :name) (map |{:model $} (sort-by |(string/ascii-lower ($ :name)) (array/slice models)))
    (= (p :sort) :price)
    (map |{:model $} (sort-by |(+ (get-in $ [:cost :input] 0) (get-in $ [:cost :output] 0)) (array/slice models)))
    (= (p :sort) :context) (map |{:model $} (reverse (sort-by |(get $ :contextWindow 0) (array/slice models))))
    # Recent: the favorites, the recent models, then each provider's.
    (let [by-key (tabseq [m :in models] (key-of m) m)
          placed @{}
          out @[]]
      (defn group [title ms]
        (def ms (filter |(not (placed (key-of $))) ms))
        (unless (empty? ms)
          (array/push out {:header title})
          (each m ms (put placed (key-of m) true) (array/push out {:model m}))))
      (group "Favorites" (keep by-key (p :favorites)))
      (group "Recent" (keep by-key (p :recent)))
      (def providers (sort (distinct (map |($ :provider) models))
                           (fn [a b] (def [ca cb] [(index-of a (p :configured)) (index-of b (p :configured))])
                             (if (= (nil? ca) (nil? cb)) (< a b) (not (nil? ca))))))
      (each pr providers
        (group pr (sort-by |(string/ascii-lower ($ :name)) (filter |(= ($ :provider) pr) models))))
      out)))

(defn- listed [p] (keep |($ :model) (rows p)))

(defn selected-model "The highlighted model, or nil." [p] (get (listed p) (p :selected)))

(defn- select-key
  "Select the model of provider/id `key` when it is listed, else the top."
  [p key]
  (put p :selected (or (find-index |(= (key-of $) key) (listed p)) 0)))

(defn- effort-of
  ```Model `m`'s effort in picker `p`: the one picked for it, else the
  session's level when `m` has it, else the nearest lower level it has (else
  its lowest); nil for a model without levels.```
  [p m]
  (def levels (get m :thinkingLevels []))
  (def level (p :level))
  (def order ["off" "minimal" "low" "medium" "high" "xhigh" "max"])
  (cond
    (get-in p [:efforts (key-of m)]) (get-in p [:efforts (key-of m)])
    (empty? levels) nil
    (index-of level levels) level
    (let [i (or (index-of level order) 0)]
      (or (last (filter |(< (index-of $ order) i) levels)) (first levels)))))

(defn make
  ```A picker over catalog answer `catalog` (session.model_catalog), its search
  prefilled with `query`.```
  [catalog query]
  (def p @{:models (catalog :models) :configured (catalog :configuredProviders)
           :favorites (array/slice (get catalog :favoriteModels []))
           :recent (get catalog :recentModels []) :scoped (get catalog :scopedModels [])
           :current (key-of (catalog :current)) :level (catalog :thinkingLevel)
           :default (catalog :defaultModel)
           :scope (if (empty? (get catalog :scopedModels [])) :all :scoped) :sort :recent
           :query (or query "") :selected 0 :navigated false :efforts @{} :edited @{}
           :view :list :action 0
           :stats @{:chip_change_count 0 :sort_change_count 0 :action_menu_count 0 :favorite_toggle_count 0
                    :default_set_count 0 :effort_set_count 0 :details_count 0 :account_set_count 0}})
  (select-key p (p :current))
  p)

(defn actions-of
  "The action menu's rows for model `m`: [{:label :do}]."
  [p m]
  (def favorite (index-of (key-of m) (p :favorites)))
  (def level (effort-of p m))
  [{:label "Set as default for new sessions" :do :default}
   {:label (if favorite "Remove from favorites" "Add to favorites") :do :favorite}
   ;(if (and level (= (key-of m) (p :current))) [{:label (string "Apply effort " level) :do :effort}] [])])

(defn apply-key
  ```One key on picker `p` with keymap `km`. Returns what the caller does:
  :close, [:switch model effort-or-nil], [:default model], [:favorites keys],
  [:effort level], or nil (the picker's own state changed, or nothing).```
  [p km k]
  (def ms (listed p))
  (def n (length ms))
  (defn move [d]
    (put p :navigated true)
    (when (pos? n) (put p :selected (mod (+ (p :selected) d n) n))))
  (cond
    (= (p :view) :actions)
    (let [m (selected-model p)
          acts (actions-of p m)]
      (cond
        (kb/bound? km "tui.select.cancel" k) (put p :view :list)
        (kb/bound? km "tui.select.up" k) (put p :action (max 0 (dec (p :action))))
        (kb/bound? km "tui.select.down" k) (put p :action (min (dec (length acts)) (inc (p :action))))
        (kb/bound? km "tui.select.confirm" k)
        (do
          (put p :view :list)
          (case ((acts (p :action)) :do)
            :default (do (update-in p [:stats :default_set_count] inc) (put p :default (key-of m)) [:default m])
            :favorite (let [key (key-of m)]
                        (update-in p [:stats :favorite_toggle_count] inc)
                        (if-let [i (index-of key (p :favorites))]
                          (array/remove (p :favorites) i)
                          (array/push (p :favorites) key))
                        # The model moves between groups; the selection follows it.
                        (select-key p key)
                        [:favorites (tuple/slice (p :favorites))])
            :effort (do (update-in p [:stats :effort_set_count] inc) [:effort (effort-of p m)])))))
    (kb/bound? km "app.model.actions" k)
    (when (selected-model p)
      (update-in p [:stats :action_menu_count] inc)
      (put p :view :actions)
      (put p :action 0)
      nil)
    (kb/bound? km "app.model.toggleScope" k)
    (unless (empty? (p :scoped))
      (put p :scope (if (= (p :scope) :scoped) :all :scoped))
      (update-in p [:stats :chip_change_count] inc)
      (select-key p (p :current))
      nil)
    (kb/bound? km "app.model.sort" k)
    (do (put p :sort (sorts (mod (inc (index-of (p :sort) sorts)) (length sorts))))
      (update-in p [:stats :sort_change_count] inc)
      (select-key p (p :current))
      nil)
    (and (or (empty? (p :query)) (p :navigated))
         (or (kb/bound? km "tui.editor.cursorLeft" k) (kb/bound? km "tui.editor.cursorRight" k))
         (selected-model p)
         (not (empty? (get (selected-model p) :thinkingLevels []))))
    (let [m (selected-model p)
          levels (m :thinkingLevels)
          i (index-of (effort-of p m) levels)
          d (if (kb/bound? km "tui.editor.cursorLeft" k) -1 1)]
      (put-in p [:efforts (key-of m)] (levels (max 0 (min (dec (length levels)) (+ i d)))))
      (put-in p [:edited (key-of m)] true)
      nil)
    (kb/bound? km "tui.select.up" k) (move -1)
    (kb/bound? km "tui.select.down" k) (move 1)
    (kb/bound? km "tui.select.pageUp" k) (do (put p :navigated true) (put p :selected (max 0 (- (p :selected) 8))) nil)
    (kb/bound? km "tui.select.pageDown" k) (do (put p :navigated true) (put p :selected (max 0 (min (dec n) (+ (p :selected) 8)))) nil)
    (kb/bound? km "tui.select.confirm" k)
    (when-let [m (selected-model p)]
      [:switch m (when (get-in p [:edited (key-of m)]) (effort-of p m))])
    (kb/bound? km "tui.select.cancel" k)
    (if (empty? (p :query)) :close (do (put p :query "") (put p :navigated false) (select-key p (p :current)) nil))
    (= k "backspace")
    (do (put p :query (string/slice (p :query) 0 (max 0 (dec (length (p :query)))))) (put p :navigated false)
      (put p :selected 0) nil)
    (and (string? k) (= 1 (length (width/graphemes k))))
    (do (put p :query (string (p :query) k)) (put p :navigated false) (put p :selected 0) nil)))

(defn render
  "Picker `p`'s lines at `w` x `h` (keymap hints from `app`)."
  [p app w h]
  (def title [["Select model" :accent-bold]
              [(string "  " (if (= (p :scope) :scoped) "scoped" "all models")
                       (if (= (p :sort) :recent) "" (string " · by " (p :sort)))) :dim]
              ;(if (empty? (p :query)) [["  type to search" :dim]] [["  " nil] [(p :query) :text]])])
  (def out @[title])
  (if (= (p :view) :actions)
    (let [m (selected-model p)]
      (array/push out [[(string "  " (m :name)) :text] [(string "  " (key-of m)) :dim]])
      (eachp [i a] (actions-of p m)
        (array/push out [[(if (= i (p :action)) "› " "  ") :accent] [(a :label) (if (= i (p :action)) :accent-bold :text)]]))
      (array/push out (screens/footer app w [["move" "tui.select.up"] ["apply" "tui.select.confirm"] ["back" "tui.select.cancel"]])))
    (let [rs (rows p)
          ms (keep |($ :model) rs)
          sel-key (when-let [m (get ms (p :selected))] (key-of m))
          sel-row (or (find-index |(and ($ :model) (= (key-of ($ :model)) sel-key)) rs) 0)
          room (max 1 (- h 2))
          start (screens/window-start (length rs) sel-row room)
          name-w (min (div w 3) (max 8 ;(map |(width/str-width (get-in $ [:model :name] "")) rs)))]
      (if (empty? rs)
        (array/push out [["  no model matches" :dim]])
        (for i start (min (length rs) (+ start room))
          (def r (rs i))
          (if-let [m (r :model)]
            (let [key (key-of m)
                  on (= key sel-key)
                  name (width/truncate (width/clean (m :name)) name-w)
                  level (effort-of p m)]
              (array/push out
                          (screens/spread w
                                          [[(if on "› " "  ") :accent]
                                           [(cond (= key (p :current)) "● " (index-of key (p :favorites)) "★ " "  ")
                                            (if (= key (p :current)) :success :warning)]
                                           [name (if on :accent-bold :text)]
                                           [(string/repeat " " (- name-w (width/str-width name))) nil]
                                           ;(if level
                                              (let [levels (m :thinkingLevels)
                                                    i (index-of level levels)]
                                                [["  " nil]
                                                 [(string (string/repeat "■" i) (string/repeat "□" (- (length levels) 1 i))) :accent]
                                                 [(string " " level) :dim]])
                                              [])]
                                          [[(context-label (m :contextWindow)) :dim] ["  " nil]
                                           [(price-label m) :dim]
                                           ;(if (index-of (m :provider) (get p :configured [])) [] [["  no key" :warning]])])))
            (array/push out [[(string "  " (r :header)) :muted]]))))
      (array/push out (screens/footer app w [["move" "tui.select.up"] ["effort" "tui.editor.cursorLeft"]
                                             ["switch" "tui.select.confirm"] ["actions" "app.model.actions"]
                                             ["scope" "app.model.toggleScope"] ["sort" "app.model.sort"]
                                             ["close" "tui.select.cancel"]]))))
  out)

(defn- summary [p outcome]
  (merge (p :stats) {:outcome outcome :sort (string (p :sort))
                     :filters_active (and (= (p :scope) :all) (not (empty? (p :scoped))))}))

(screens/register "model"
  (fn [app query]
    (def s @{:picker nil :error nil :switched false})
    (screens/count-use app :feature_model_initiated_count)
    (screens/call app "session.model_catalog" {}
                  (fn [app ok r] (if ok (put s :picker (make r query)) (put s :error (string r)))))
    (merge-into s
      {:render (fn [self app w h]
                 (cond
                   (self :picker) (render (self :picker) app w h)
                   (self :error) @[[["Select model" :accent-bold]] [[(string "  " (self :error)) :error]]]
                   @[[["Select model" :accent-bold]] [["  loading the catalog…" :dim]]]))
       :key (fn [self app k]
              (def p (self :picker))
              (if (nil? p)
                (if (kb/bound? (app :keymap) "tui.select.cancel" k) :close nil)
                (match (apply-key p (app :keymap) k)
                  :close :close
                  [:switch m effort]
                  (do
                    (put self :switched true)
                    (screens/call app "session.set_model" {:model (m :ref)}
                                  (fn [app ok r]
                                    (if ok
                                      (do (put-in app [:status :model] r)
                                        (screens/count-use app :feature_model_completed_count)
                                        (screens/notice app (string "model: " r))
                                        (when effort
                                          (screens/call app "session.set_effort" {:level effort}
                                                        (fn [app ok r]
                                                          (unless ok (screens/notice app (string "error: " r) :error))))))
                                      (do (screens/count-use app :feature_model_failed_count)
                                        (screens/notice app (string "error: " r) :error)))))
                    :close)
                  [:default m] (screens/call app "settings.set_default_model" {:provider (m :provider) :model (m :id)}
                                             (fn [app ok r]
                                               (if ok (screens/notice app (string "default for new sessions: " (key-of m)))
                                                 (screens/notice app (string "error: " r) :error))))
                  [:favorites keys] (screens/call app "settings.set_favorite_models" {:favorites keys}
                                                  (fn [app ok r] (unless ok (screens/notice app (string "error: " r) :error))))
                  [:effort level] (screens/call app "session.set_effort" {:level level}
                                                (fn [app ok r] (unless ok (screens/notice app (string "error: " r) :error))))
                  _ nil)))
       :on-close (fn [self app]
                   (unless (self :switched) (screens/count-use app :feature_model_canceled_count))
                   (when-let [p (self :picker)]
                     (screens/effect app :track "tui model picker closed"
                                     (summary p (if (self :switched) "switched" "closed")))))})))

(commands/define "model" {:usage "/model [search]" :doc "pick this session's model (and its effort)"
                          :to (fn [_ rest] {:screen "model" :arg rest})})

(defn- cycle [app direction]
  (when (app :connected)
    (screens/call app "session.cycle_model" {:direction direction}
                  (fn [app ok r]
                    (cond
                      (not ok) (screens/notice app (string "error: " r) :error)
                      (nil? r) (screens/notice app "only one model to cycle through")
                      (do (put-in app [:status :model] (get-in r [:model :id]))
                        (put-in app [:status :effort] (r :thinkingLevel)))))))
  true)

(put screens/actions "app.model.select" (fn [app] (when (app :connected) (screens/open app "model" "") true)))
(put screens/actions "app.model.cycleForward" |(cycle $ "forward"))
(put screens/actions "app.model.cycleBackward" |(cycle $ "backward"))
