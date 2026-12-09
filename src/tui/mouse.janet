# Mouse clicks (pa-tui `mouse.rs`, `click_dispatch.rs`): a plain left press
# records where it landed; a release on the same row fires what is there.
# A press with shift, alt or ctrl, or one that turned into a drag, fires
# nothing (the terminal's own selection gestures).
#
#   an eval cell's card in the chat   expands to every row of its result,
#                                     or collapses again
#   the editor                        puts the caret under the click
#   outside an open screen            closes it, back to the prompt
#
# The wheel scrolls the chat (src/tui/app.janet). Mouse reports arrive only
# while `terminal.fullscreenMouse` is on (src/tui.janet asks for them).
# Where things are comes from the last frame's layout (app :regions).

(import ./chat :as chat)
(import ./editor :as editor)
(import ./screens :as screens)

(defn click
  ```A press or release report `k` ({:mouse :press|:release :x :y :button
  ...}): a plain left press is remembered, its release on the same row
  fires what is under it.```
  [app k]
  (def plain (and (= 0 (k :button)) (not (k :shift)) (not (k :alt)) (not (k :ctrl))))
  (case (k :mouse)
    :press (put app :pressed (when plain [(k :x) (k :y)]))
    :release
    (let [p (app :pressed)
          [x y] [(k :x) (k :y)]
          reg (or (app :regions) {})
          chat-row (- y (get reg :chat-top 1))
          owner (get (get reg :owners []) chat-row)
          ed-row (- y (get reg :editor-top math/inf))]
      (put app :pressed nil)
      (when (and p (= (p 1) y))
        (update-in app [:counters :tui_click_count] |(inc (or $ 0)))
        (cond
          # A click outside the open screen gives the prompt its keys back.
          (screens/top app)
          (unless (and (>= y (get reg :over-top math/inf)) (< y (+ (get reg :over-top 0) (get reg :over-rows 0))))
            (while (screens/top app) (screens/close app)))
          (and owner (= (owner :kind) :call) (>= chat-row 0))
          (do (chat/toggle-open owner) (update app :card-toggles |(inc (or $ 0))))
          (and (app :connected) (>= ed-row 0) (< ed-row (get reg :editor-rows 0)))
          (editor/place (app :editor) (+ ed-row (reg :editor-first)) (max 0 (- x 2)) (reg :editor-width)))))
    # A drag leaves the press to the terminal's selection.
    :drag (put app :pressed nil)
    nil))
