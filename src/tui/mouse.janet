# Mouse clicks and selection (pa-tui `mouse.rs`, `click_dispatch.rs`,
# `selection.rs`): a plain left press records where it landed; a release on
# the same row with no drag fires what is there. A press with shift, alt or
# ctrl fires nothing (the terminal's own selection gestures).
#
#   an eval cell's card in the chat   expands to every row of its result,
#                                     or collapses again
#   the editor                        puts the caret under the click
#   outside an open screen            closes it, back to the prompt
#
# A drag from a press in the chat selects the chat's text from the press to
# the pointer (highlighted, src/tui/layout.janet); its release copies the
# selected text (an OSC 52 request, src/tui/clipboard.janet) and the
# highlight stays until the next press. The selection holds its ends in the
# chat's content, not on the screen, so a drag past the window's top or
# bottom edge scrolls the chat a row per report and the selection follows.
#
# The wheel scrolls the chat (src/tui/app.janet). Mouse reports arrive only
# while `terminal.fullscreenMouse` is on (src/tui.janet asks for them).
# Where things are comes from the last frame's layout (app :regions).

(import ./chat :as chat)
(import ./editor :as editor)
(import ./screens :as screens)
(import ./width :as width)
(import ./clipboard :as clipboard)

(defn- chat-bottom [app] (get-in app [:regions :chat-bottom] 1))

(defn- content-point
  # A screen point [x y] in the chat as [x rows-above-the-end]: the same
  # content keeps it while the chat scrolls.
  [app [x y]]
  [x (+ (- (chat-bottom app) y) (get-in app [:chat :scroll] 0))])

(defn selection-range
  ```The chat selection's ordered screen range [[row col] [row col]]
  (inclusive), or nil when nothing is selected.```
  [app]
  (when-let [{:from a :to b} (app :mouse-selection)]
    (defn screen [[x d]] [(+ (- (chat-bottom app) d) (get-in app [:chat :scroll] 0)) x])
    (def p (screen a))
    (def q (screen b))
    (if (< (compare p q) 1) [p q] [q p])))

(defn selected-text
  ```The chat text the selection spans, scrolled out of the window or not:
  the first row from the press's column, the last to the pointer's,
  trailing spaces dropped, rows joined by newlines.```
  [app]
  (when-let [{:from [x0 d0] :to [x1 d1]} (app :mouse-selection)]
    # Ordered top to bottom: farther from the end first.
    (def [[c0 top] [c1 bottom]] (if (or (> d0 d1) (and (= d0 d1) (<= x0 x1))) [[x0 d0] [x1 d1]] [[x1 d1] [x0 d0]]))
    # The content from `top` rows above the end down to the end, read at
    # the end (the window's own scroll restored after).
    (def chat (app :chat))
    (def scroll (chat :scroll))
    (put chat :scroll 0)
    (def lines ((chat/view chat (get-in app [:regions :chat-width] 80) (inc top)) :lines))
    (put chat :scroll scroll)
    (defn row-of [d] (get lines (- (length lines) 1 d) @[]))
    (string/join
      (seq [d :down-to [top bottom]]
        (def from (if (= d top) c0 0))
        (def to (if (= d bottom) c1 math/inf))
        (def out @"")
        (var col 0)
        (each [g gw] (width/graphemes (string/join (map first (row-of d))))
          (when (and (>= col from) (<= col to)) (buffer/push out g))
          (+= col gw))
        (string/trimr out))
      "\n")))

(defn- in-span? [x span] (and span (<= (span 0) x) (< x (span 1))))

(defn click
  ```A press, drag or release report `k` ({:mouse :press|:drag|:release :x :y
  :button ...}): a plain left press is remembered; a drag from one in the
  chat selects; a release copies a selection, or on the press's row fires
  what is under it.```
  [app k]
  (def plain (and (= 0 (k :button)) (not (k :shift)) (not (k :alt)) (not (k :ctrl))))
  (def reg (or (app :regions) {}))
  (defn in-chat? [y] (and (>= y (get reg :chat-top 1)) (< y (+ (get reg :chat-top 1) (length (get reg :chat-lines []))))))
  (case (k :mouse)
    :press (do (put app :pressed (when plain [(k :x) (k :y)]))
             (put app :mouse-selection nil))
    # A drag from elsewhere leaves the press to the terminal's own selection.
    :drag (when-let [p (app :pressed)]
            (if (in-chat? (p 1))
              (let [top (get reg :chat-top 1)
                    bottom (get reg :chat-bottom top)
                    y (k :y)
                    from (get-in app [:mouse-selection :from] (content-point app p))]
                # Past an edge the chat scrolls a row and the end sits on that edge.
                (cond
                  (< y top) (chat/scroll (app :chat) 1)
                  (> y bottom) (chat/scroll (app :chat) -1))
                (put app :mouse-selection {:from from :to (content-point app [(k :x) (max top (min bottom y))])}))
              (put app :pressed nil)))
    :release
    (let [p (app :pressed)
          [x y] [(k :x) (k :y)]
          chat-row (- y (get reg :chat-top 1))
          owner (get (get reg :owners []) chat-row)
          ed-row (- y (get reg :editor-top math/inf))]
      (put app :pressed nil)
      (cond
        (app :mouse-selection)
        (let [t (selected-text app)]
          (unless (empty? t)
            (clipboard/copy app t)
            (update-in app [:counters :tui_selection_count] |(inc (or $ 0)))
            # The chat's selection is a drag (pa-tui's word and line gestures
            # are not ported), reported the first time in the run.
            (unless (get-in app [:selection-kinds-reported "drag"])
              (put-in app [:selection-kinds-reported "drag"] true)
              (array/push (app :effects) [:track "tui mouse selection" {:kind "drag"}]))))
        (and p (= (p 1) y))
        (do
          (update-in app [:counters :tui_click_count] |(inc (or $ 0)))
          (cond
            # A click outside the open screen gives the prompt its keys back;
            # one on it goes to the screen's own targets (a picker's rows).
            (screens/top app)
            (if (and (>= y (get reg :over-top math/inf)) (< y (+ (get reg :over-top 0) (get reg :over-rows 0))))
              (let [s (screens/top app)]
                (when-let [f (s :click)]
                  (when (= :close (f s app (- y (reg :over-top)) x)) (screens/close app))))
              (while (screens/top app) (screens/close app)))
            # The tray's model and thinking level open their pickers.
            (and (app :connected) (= y (get reg :tray-row)) (in-span? x (get reg :tray-model)))
            (do (screens/open app "model") (update-in app [:toolbar-counts :model_picker_open_count] |(inc (or $ 0))))
            (and (app :connected) (= y (get reg :tray-row)) (some |(in-span? x $) (get reg :tray-effort [])))
            (do (screens/open app "effort") (update-in app [:toolbar-counts :effort_picker_open_count] |(inc (or $ 0))))
            # The gauge and the context label open the context view.
            (and (app :connected) (= y (get reg :tray-row)) (in-span? x (get reg :tray-context)))
            (screens/open app "context" {:source "click"})
            (and owner (= (owner :kind) :call) (>= chat-row 0))
            (do (chat/toggle-open owner) (update app :card-toggles |(inc (or $ 0))))
            (and (app :connected) (>= ed-row 0) (< ed-row (get reg :editor-rows 0)))
            (editor/place (app :editor) (+ ed-row (reg :editor-first)) (max 0 (- x 2)) (reg :editor-width))))))
    nil))
