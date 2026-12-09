# The context window (pa-tui `context_view.rs`): what fills the model's
# context and where compaction stands, opened by `/context` or its key
# (`app.context.open`). It paints at once from what the tray already holds
# (the tokens, the window, the model), and the one
# `session.context_breakdown` call fills in the categories, the message
# count, the auto-compaction threshold and the context edits when it lands.
#
#   Context  faux · 2.3k / 200k tokens (1%)
#   ████░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░
#     System prompt      2.1k   93%
#     Prompts              12    1%
#     Replies              40    2%
#     Cell results         90    4%
#     Messages              4
#     Auto-compaction      on at 80%
#     Dropped results    1a2b3c4d
#     Notes              1a2b3c4d  the note
#   c compact now · r refresh · Esc close
#
# `c` compacts now (the /compact command's call; the chat reports it), `r`
# reads the breakdown again.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)
(import ./status :as status)

(def max-bar "The usage bar's widest run." 48)

(kb/define "app.context.open" ["alt+x"] "Open the context window")

(commands/define "context" {:usage "/context" :doc "what fills the model's context, and compaction"
                            :to (fn [_ _] {:screen "context"})})

(defn render
  ```The view's lines at `w` columns: `b` is the breakdown (nil while it
  loads), `st` the tray's status ({:model :context {:tokens :window}}).```
  [b st w]
  (def tokens (or (get b :tokens) (get-in st [:context :tokens])))
  (def window (or (get b :window) (get-in st [:context :window])))
  (def share (when (and tokens window (pos? window)) (/ tokens window)))
  (def out @[(width/truncate-line
               @[["Context" :accent-bold]
                 [(string "  " (or (get b :model) (st :model) "")) :dim]
                 ;(if tokens [[(string " · " (status/token-count tokens)
                                       (if window (string " / " (status/token-count window)) "") " tokens"
                                       (if share (string/format " (%d%%)" (math/round (* 100 share))) ""))
                               :text]] [])]
               w)])
  (when share
    (def bar (min max-bar (max 1 (- w 4))))
    (def filled (min bar (math/round (* bar share))))
    (array/push out @[["  " nil] [(string/repeat "█" filled) (if (> share 0.8) :warning :accent)]
                      [(string/repeat "░" (- bar filled)) :border]]))
  (if (nil? b)
    (array/push out @[["  reading the breakdown…" :dim]])
    (do
      (def c (b :categories))
      (def total (max 1 (+ (c :system) (c :user) (c :assistant) (c :results))))
      (defn row [label detail &opt extra]
        (width/truncate-line @[[(string "    " label (string/repeat " " (max 1 (- 18 (length label))))) :text]
                               [detail :accent] ;(if extra [[(string "  " extra) :dim]] [])]
                             w))
      (each [label k] [["System prompt" :system] ["Prompts" :user] ["Replies" :assistant] ["Cell results" :results]]
        (array/push out (row label (string/format "%6s" (status/token-count (c k)))
                             (string/format "%3d%%" (math/round (* 100 (/ (c k) total)))))))
      (array/push out (row "Messages" (string/format "%6d" (b :messages))))
      (array/push out (row "Auto-compaction" (if (b :autoCompact)
                                               (string/format "on at %d%%" (math/round (* 100 (or (b :compactThreshold) 0.8))))
                                               "off")))
      (def edits (b :edits))
      (if (not (edits :enabled))
        (array/push out (row "Context edits" "off"))
        (do
          (unless (empty? (edits :dropped))
            (array/push out (row "Dropped results" (string/join (edits :dropped) " "))))
          (eachp [h note] (edits :notes)
            (array/push out (row "Note" (string h) (width/clean note))))))))
  (array/push out @[["c compact now · r refresh · Esc close" :dim]])
  out)

(screens/register "context"
  (fn [app _]
    (screens/call app "session.context_breakdown" {} {:screen "context"})
    @{:breakdown nil
      :render (fn context-render [self app w h]
                (def out (if-let [e (self :error)]
                           @[@[["Context" :accent-bold]] @[[(string "✖ " e) :error]] @[["r refresh · Esc close" :dim]]]
                           (render (self :breakdown) (app :status) w)))
                (if (> (length out) h) (array/slice out 0 h) out))
      :reply (fn context-reply [self app tag ok r]
               (if ok (put self :breakdown r) (put self :error (string r))))
      :key (fn context-key [self app k]
             (cond
               (kb/bound? (app :keymap) "tui.select.cancel" k) :close
               (= k "c") (do (screens/call app "session.compact" {} {:command "compact"}) :close)
               (= k "r") (do (put self :breakdown nil) (put self :error nil)
                           (screens/call app "session.context_breakdown" {} {:screen "context"}))
               nil))}))
