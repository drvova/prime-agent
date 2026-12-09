# /effort (pa-tui `effort_picker.rs`): with a level, the session's thinking
# level is set to it at once (`session.set_effort`; a standard level the
# model does not list is sent as asked and the daemon clamps it to one the
# model takes); with none, a picker of the levels the model takes
# (`session.settings`'s availableThinkingLevels, just "off" for a model that
# does not think), the current one marked (•). A word that is no thinking
# level is an error naming the levels. The `effort` feature's outcomes are
# counted on `tui exit`.

(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(def levels "Every standard thinking level, lowest first." ["off" "minimal" "low" "medium" "high" "xhigh" "max"])

(def descriptions
  "What each level means, as the picker says it."
  {"off" "No reasoning" "minimal" "Very brief reasoning" "low" "Light reasoning" "medium" "Moderate reasoning"
   "high" "Deep reasoning" "xhigh" "Very deep reasoning" "max" "Maximum reasoning"})

(defn items
  "The picker's rows for the model's `available` levels with `current` checked."
  [available current]
  (map |{:label (string (if (= $ current) "(•) " "( ) ") $) :detail (descriptions $) :level $}
       (if (empty? available) ["off"] available)))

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
                                                  (screens/call app "session.set_effort" {:level (item :level)}
                                                                (fn [app ok r]
                                                                  (if ok
                                                                    (do (screens/count-use app :feature_effort_completed_count)
                                                                      (put-in app [:status :effort] (or (get r :level) "off"))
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
                                   (index-of level levels) {:method "session.set_effort" :params {:level level}}
                                   {:error (string "Unknown thinking level '" level "'. Available: "
                                                   (string/join levels ", "))}))
                           :render |(string "thinking level: " (or (get $ :level) "off"))})
