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
# effort of the running model, for a provider holding named credentials the
# account new sessions pin (Left/Right step it from the session's own, Enter
# keeps it for the sessions this window starts: session.create's
# `credential`), and its details (api, context and max output,
# inputs, effort levels, the four prices, how it is billed, the provider's
# named accounts; Esc back to the actions). The filter chips under the
# search (pa-tui `model_picker/filters.rs`), each cycled by its key: the
# provider (each provider of the list in turn, then all), the billing class
# (plan, pay-as-you-go, free), a capability (vision, reasoning) and a
# minimum context (≥128k, ≥200k, ≥1M); a non-default chip shows in the
# accent. Each run ends with `tui model picker closed` and counts the `model`
# feature's outcome on `tui exit`.
#
# `rows` (the display rows) and `apply-key` are pure over the picker's state.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(kb/define "app.model.select" ["ctrl+l"] "Open the model selector")
(kb/define "app.model.toggleScope" ["alt+s"] "Model selector: toggle the scoped models and every model")
(kb/define "app.model.sort" ["alt+o"] "Model selector: cycle the sort")
(kb/define "app.model.filterProvider" ["alt+1"] "Model selector: cycle the provider filter")
(kb/define "app.model.filterBilling" ["alt+2"] "Model selector: cycle the billing filter")
(kb/define "app.model.filterCapability" ["alt+3"] "Model selector: cycle the capability filter")
(kb/define "app.model.filterContext" ["alt+4"] "Model selector: cycle the minimum context filter")
(kb/define "app.model.actions" ["tab"] "Model selector: open the highlighted model's actions")
(kb/define "app.model.cycleForward" ["alt+m"] "Cycle to the next scoped model")
(kb/define "app.model.cycleBackward" ["shift+alt+m"] "Cycle to the previous scoped model")
(kb/define "app.model.cycleRecent" ["f2"] "Switch to the next recently used model")

(def sorts "The sort keys, in the order the sort key cycles them." [:recent :name :price :context])
(def billing-chips "The billing chip's values, as it cycles (a model's catalog :billing)." ["any" "plan" "pay_as_you_go" "free"])
(def capability-chips "The capability chip's values, as it cycles." ["any" "vision" "reasoning"])
(def context-chips "The minimum-context chip's values, as it cycles." [0 128000 200000 1000000])

(defn admits?
  "Whether model `m` passes filter chips `f` ({:provider :billing :capability :context})."
  [f m]
  (and (or (nil? (f :provider)) (= (f :provider) (m :provider)))
       (or (= (f :billing) "any") (= (f :billing) (m :billing)))
       (case (f :capability)
         "vision" (truthy? (index-of "image" (get m :input [])))
         "reasoning" (truthy? (m :reasoning))
         true)
       (>= (get m :contextWindow 0) (f :context))))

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
  (def models (filter |(admits? (p :filters) $)
                      (if (= (p :scope) :scoped)
                        (keep (tabseq [m :in (p :models)] (key-of m) m) (p :scoped))
                        (p :models))))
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
           :view :list :action 0 :accounts (get catalog :accounts {})
           # The account row's choices per provider ({:id :label}), its picks
           # (provider -> position: 0 default, n the nth choice), and the
           # account the session serves each pinned provider with.
           :account-choices (get catalog :accountChoices {}) :account-picks @{}
           :session-accounts (get catalog :sessionAccounts {})
           :filters @{:provider nil :billing "any" :capability "any" :context 0}
           :stats @{:chip_change_count 0 :sort_change_count 0 :action_menu_count 0 :favorite_toggle_count 0
                    :default_set_count 0 :effort_set_count 0 :details_count 0 :account_set_count 0}})
  (select-key p (p :current))
  p)

(defn- account-position
  ```The account row's position for `provider`: 0 is `default`, n its nth
  named credential; it starts on the account the session serves it with.```
  [p provider]
  (or (get-in p [:account-picks provider])
      (let [label (get-in p [:session-accounts provider])]
        (if-let [i (find-index |(= ($ :label) label) (get-in p [:account-choices provider] []))] (inc i) 0))))

(defn account-choice
  "The named credential the account row stands on for `provider` ({:id :label}), or nil for `default`."
  [p provider]
  (def at (account-position p provider))
  (when (pos? at) (get-in p [:account-choices provider (dec at)])))

(defn actions-of
  ```The action menu's rows for model `m`: [{:label :do}]. A provider holding
  named credentials has the account row: the credential new sessions pin
  (Left/Right step it, Enter keeps it).```
  [p m]
  (def favorite (index-of (key-of m) (p :favorites)))
  (def level (effort-of p m))
  (def provider (m :provider))
  [{:label "Set as default for new sessions" :do :default}
   {:label (if favorite "Remove from favorites" "Add to favorites") :do :favorite}
   ;(if (and level (= (key-of m) (p :current))) [{:label (string "Apply effort " level) :do :effort}] [])
   ;(if (empty? (get-in p [:account-choices provider] []))
      []
      [{:label (string "Account for new sessions ← " (get (account-choice p provider) :label "default") " →") :do :account}])
   {:label "Details" :do :details}])

(defn details-of
  "The details view's [label value] rows for model `m`."
  [p m]
  (def c (get m :cost {}))
  (defn money [x]
    (cond (or (nil? x) (<= x 0)) "$0" (>= x 100) (string/format "$%d" (math/round x))
          (string "$" (string/trimr (string/trimr (string/format "%.3f" x) "0") "."))))
  (def accounts (get-in p [:accounts (m :provider)] []))
  [["api" (or (m :api) "—")]
   ["context" (string (context-label (m :contextWindow)) " · max output " (context-label (m :maxTokens)))]
   ["input" (string/join (get m :input ["text"]) ", ")]
   ["effort" (if (empty? (get m :thinkingLevels [])) "none" (string/join (m :thinkingLevels) ", "))]
   ["price" (string (money (c :input)) " in · " (money (c :output)) " out · " (money (c :cacheRead)) " cache read · "
                    (money (c :cacheWrite)) " cache write per 1M")]
   ["billing" (case (m :billing) "plan" "plan" "free" "free" "pay_as_you_go" (price-label m) "—")]
   ["accounts" (if (empty? accounts) "default" (string/join ["default" ;accounts] ", "))]])

(defn apply-key
  ```One key on picker `p` with keymap `km`. Returns what the caller does:
  :close, [:switch model effort-or-nil], [:default model], [:favorites keys],
  [:effort level], [:account provider choice-or-nil], or nil (the picker's
  own state changed, or nothing).```
  [p km k]
  (def ms (listed p))
  (def n (length ms))
  (defn move [d]
    (put p :navigated true)
    (when (pos? n) (put p :selected (mod (+ (p :selected) d n) n))))
  (cond
    (= (p :view) :details)
    (when (kb/bound? km "tui.select.cancel" k) (put p :view :actions) nil)
    (= (p :view) :actions)
    (let [m (selected-model p)
          acts (actions-of p m)]
      (cond
        (kb/bound? km "tui.select.cancel" k) (put p :view :list)
        (kb/bound? km "tui.select.up" k) (put p :action (max 0 (dec (p :action))))
        (kb/bound? km "tui.select.down" k) (put p :action (min (dec (length acts)) (inc (p :action))))
        # The arrows step the account row's value.
        (and (= :account (get-in acts [(p :action) :do]))
             (or (kb/bound? km "tui.editor.cursorLeft" k) (kb/bound? km "tui.editor.cursorRight" k)))
        (let [provider (m :provider)
              n (inc (length (get-in p [:account-choices provider])))]
          (put-in p [:account-picks provider]
                  (mod (+ (account-position p provider) (if (kb/bound? km "tui.editor.cursorLeft" k) -1 1)) n))
          nil)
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
            :effort (do (update-in p [:stats :effort_set_count] inc) [:effort (effort-of p m)])
            :account (do (update-in p [:stats :account_set_count] inc)
                       [:account (m :provider) (account-choice p (m :provider))])
            :details (do (update-in p [:stats :details_count] inc) (put p :view :details) nil)))))
    (some |(kb/bound? km $ k) ["app.model.filterProvider" "app.model.filterBilling"
                                "app.model.filterCapability" "app.model.filterContext"])
    (let [f (p :filters)
          step (fn [values v] (values (mod (inc (or (index-of v values) 0)) (length values))))]
      (cond
        (kb/bound? km "app.model.filterProvider" k)
        # Each provider of the list (unfiltered by provider) in turn, then all.
        (let [providers (distinct (map |(get-in $ [:model :provider])
                                       (filter |($ :model) (rows (merge p {:filters (put (merge f) :provider nil)})))))]
          (put f :provider (if-let [i (index-of (f :provider) providers)] (get providers (inc i)) (first providers))))
        (kb/bound? km "app.model.filterBilling" k) (put f :billing (step billing-chips (f :billing)))
        (kb/bound? km "app.model.filterCapability" k) (put f :capability (step capability-chips (f :capability)))
        (put f :context (step context-chips (f :context))))
      (update-in p [:stats :chip_change_count] inc)
      (select-key p (p :current))
      nil)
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
    (kb/bound? km "tui.select.top" k) (do (put p :navigated true) (put p :selected 0) nil)
    (kb/bound? km "tui.select.bottom" k) (do (put p :navigated true) (put p :selected (max 0 (dec n))) nil)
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
  (def f (p :filters))
  (def chips [["sort" (string (p :sort)) (not= (p :sort) :recent)]
              ["provider" (or (f :provider) "all") (truthy? (f :provider))]
              ["billing" (string/replace-all "_" "-" (f :billing)) (not= (f :billing) "any")]
              ["caps" (f :capability) (not= (f :capability) "any")]
              ["ctx" (if (zero? (f :context)) "any" (string "≥" (context-label (f :context)))) (pos? (f :context))]])
  (def out @[title (width/truncate-line (mapcat (fn [[name value on]] [[(string "  " name " ") :dim] [value (if on :accent :text)]])
                                                chips)
                                        w)])
  (cond
    (= (p :view) :details)
    (let [m (selected-model p)]
      (array/push out [[(string "  " (m :name)) :accent-bold] [(string "  " (key-of m)) :dim]])
      (each [label value] (details-of p m)
        (array/push out (width/truncate-line [[(string "    " label (string/repeat " " (- 10 (length label)))) :muted]
                                              [value :text]] w)))
      (array/push out (screens/footer app w [["back" "tui.select.cancel"]])))
    (= (p :view) :actions)
    (let [m (selected-model p)]
      (array/push out [[(string "  " (m :name)) :text] [(string "  " (key-of m)) :dim]])
      (eachp [i a] (actions-of p m)
        (array/push out [[(if (= i (p :action)) "› " "  ") :accent] [(a :label) (if (= i (p :action)) :accent-bold :text)]]))
      (array/push out (screens/footer app w [["move" "tui.select.up"] ["apply" "tui.select.confirm"] ["back" "tui.select.cancel"]])))
    (let [rs (rows p)
          ms (keep |($ :model) rs)
          sel-key (when-let [m (get ms (p :selected))] (key-of m))
          sel-row (or (find-index |(and ($ :model) (= (key-of ($ :model)) sel-key)) rs) 0)
          room (max 1 (- h 3))
          start (screens/window-start (length rs) sel-row room)
          name-w (min (div w 3) (max 8 ;(map |(width/str-width (get-in $ [:model :name] "")) rs)))]
      (if (empty? rs)
        (array/push out [[(if (some |($ 2) (array/slice chips 1)) "  no model passes the filters" "  no model matches") :dim]])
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

(defn recent-advance
  ```The model (provider/id) the next recent-cycle press switches to, or nil
  when no other usable recent model exists (pa-tui `RecentCycle::advance`).
  `run` is the app's cycle state ({:order :position}, emptied when there is
  none), carried across presses: while the session's model is the one the
  run last switched to, the run keeps its order (the current model, then the
  usable recent models newest first), so each press goes one model further
  back; otherwise a new run starts from `recent`. `usable` says whether a
  recent entry can serve now.```
  [run recent current usable]
  (unless (and current (run :order) (= current (get (run :order) (run :position))))
    (def order (if current @[current] @[]))
    (each key recent
      (when (and (not (index-of key order)) (usable key)) (array/push order key)))
    (if (<= (length order) (if current 1 0))
      (table/clear run)
      (merge-into run {:order order :position (if current 0 (dec (length order)))})))
  (when (run :order)
    (put run :position (% (inc (run :position)) (length (run :order))))
    (get (run :order) (run :position))))

(defn- recent-used
  "Send `tui model recent used` for `action` the first time it happens in the run."
  [app action]
  (unless (get-in app [:recent-model-reported action])
    (put-in app [:recent-model-reported action] true)
    (screens/effect app :track "tui model recent used" {:action action})))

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
                (match (let [scope (p :scope)
                             r (apply-key p (app :keymap) k)]
                         # The scope key moved between the scoped models and all (`tui_scoped_models_count`).
                         (unless (= scope (p :scope)) (screens/count-use app :tui_scoped_models_count))
                         r)
                  :close :close
                  [:switch m effort]
                  (do
                    (put self :switched true)
                    # A pick from the grouped view's Recent group.
                    (var group nil)
                    (each r (rows p)
                      (if (r :header) (set group (r :header)) (when (= (r :model) m) (break))))
                    (when (and (= group "Recent") (= (p :sort) :recent) (empty? (p :query)) (= (p :scope) :all))
                      (recent-used app "recent_pick"))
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
                  # New sessions this window starts pin the account (the
                  # create's `credential`); this session keeps its own.
                  [:account provider choice]
                  (do (put app :new-session-credential (get choice :id))
                    (screens/notice app (string "New sessions: " provider " account " (get choice :label "default"))))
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
                      # A cycle counts once it moved the model (pa-tui counts the answer, not the key).
                      (do (screens/count-use app :tui_scoped_models_count)
                        (put-in app [:status :model] (get-in r [:model :id]))
                        (put-in app [:status :effort] (r :thinkingLevel)))))))
  true)

(put screens/actions "app.model.cycleRecent"
     (fn [app]
       (when (app :connected)
         (screens/call app "session.model_catalog" {}
                       (fn [app ok catalog]
                         (if (not ok)
                           (screens/notice app (string "error: " catalog) :error)
                           (let [by-key (tabseq [m :in (catalog :models)] (key-of m) m)
                                 configured (get catalog :configuredProviders [])
                                 run (or (app :recent-cycle) (let [t @{}] (put app :recent-cycle t) t))
                                 next (recent-advance run (get catalog :recentModels [])
                                                      (key-of (catalog :current))
                                                      |(when-let [m (by-key $)] (index-of (m :provider) configured)))]
                             (if (nil? next)
                               (do (recent-used app "cycle_none")
                                 (screens/notice app "No other recent model to switch to"))
                               (screens/call app "session.set_model" {:model ((by-key next) :ref)}
                                             (fn [app ok r]
                                               (if ok
                                                 (do (put-in app [:status :model] r)
                                                   (recent-used app "cycle")
                                                   (screens/notice app (string "Model: " r)))
                                                 (do (table/clear run)
                                                   (screens/notice app (string "error: " r) :error))))))))))
         true)))

(put screens/actions "app.model.select" (fn [app] (when (app :connected) (screens/open app "model" "") true)))
(put screens/actions "app.model.cycleForward" |(cycle $ "forward"))
(put screens/actions "app.model.cycleBackward" |(cycle $ "backward"))
