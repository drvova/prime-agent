# /effort (pa-tui `effort_picker.rs`): with a level, the session's thinking
# level is set to it at once (`session.set_effort`, `unlisted`: a standard
# level the model's catalog entry does not list is applied as asked, so a
# level the model takes before the catalog catches up can still be picked,
# and a provider that refuses it answers its error); with none, a picker of
# the levels the model takes (`session.settings`'s availableThinkingLevels,
# just "off" for a model that does not think), the current one marked (•),
# then the standard levels it does not list. A word that is no thinking
# level is an error naming the levels. The `effort` feature's outcomes are
# counted on `tui exit`, an unlisted level applied on `tui toolbar pickers
# used`.

(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(def levels "Every standard thinking level, lowest first." ["off" "minimal" "low" "medium" "high" "xhigh" "max"])

(def descriptions
  "What each level means, as the picker says it."
  {"off" "No reasoning" "minimal" "Very brief reasoning" "low" "Light reasoning" "medium" "Moderate reasoning"
   "high" "Deep reasoning" "xhigh" "Very deep reasoning" "max" "Maximum reasoning"})

(def unlisted-description "The description an unlisted level's row carries." "Not listed for this model; sent as asked")

(defn items
  ```The picker's rows for the model's `available` levels with `current`
  checked, then the standard levels it does not list (:unlisted).```
  [available current]
  (def listed (if (empty? available) ["off"] available))
  [;(map |{:label (string (if (= $ current) "(•) " "( ) ") $) :detail (descriptions $) :level $} listed)
   ;(seq [l :in levels :unless (index-of l listed)]
      {:label (string (if (= l current) "(•) " "( ) ") l) :detail unlisted-description :level l :unlisted true})])

(defn applied
  ```A level `session.set_effort` answered `r` with: the tray shows it, an
  unlisted one is counted.```
  [app r]
  (when (get r :unlisted) (update-in app [:toolbar-counts :unlisted_effort_count] |(inc (or $ 0))))
  (put-in app [:status :effort] (or (get r :level) "off")))

(screens/register "effort"
  (fn [app _]
    (def s @{:picked false})
    (screens/count-use app :feature_effort_initiated_count)
    (screens/call app "session.settings" {}
                  (fn [app ok r]
                    (if ok
                      (merge-into s (screens/picker
                                      {:title "Thinking level"
                                       :items (items (r :availableThinkingLevels) (r :thinkingLevel))
                                       :on-pick (fn [app item]
                                                  (put s :picked true)
                                                  (screens/call app "session.set_effort" {:level (item :level) :unlisted (item :unlisted)}
                                                                (fn [app ok r]
                                                                  (if ok
                                                                    (do (screens/count-use app :feature_effort_completed_count)
                                                                      (applied app r)
                                                                      (screens/notice app (string "thinking level: " (or (get r :level) "off"))))
                                                                    (do (screens/count-use app :feature_effort_failed_count)
                                                                      (screens/notice app (string "error: " r) :error))))))}))
                      (put s :error (string r)))))
    (merge-into s
      {:render (fn [self app w h]
                 @[[["Thinking level" :accent-bold]]
                   (if (self :error) [[(string "  " (self :error)) :error]] [["  loading…" :dim]])])
       :key (fn [self app k] (when (kb/bound? (app :keymap) "tui.select.cancel" k) :close))
       :on-close (fn [self app] (unless (self :picked) (screens/count-use app :feature_effort_canceled_count)))})))

(commands/define "effort" {:usage "/effort [level]" :doc "pick this session's thinking level"
                           :to (fn [args _]
                                 (def level (string/ascii-lower (or (first args) "")))
                                 (cond
                                   (empty? level) {:screen "effort"}
                                   # The daemon says whether the model lists it.
                                   (index-of level levels) {:method "session.set_effort" :params {:level level :unlisted true}}
                                   {:error (string "Unknown thinking level '" level "'. Available: "
                                                   (string/join levels ", "))}))
                           :render |(string "thinking level: " (or (get $ :level) "off"))
                           :on-reply applied})
