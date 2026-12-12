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
# A second plain press on the same chat cell (or the column beside it)
# within `multi-click-window` selects the word under it (a path or an
# identifier whole, without the sentence's closing `.`, `:` or `?`), a third
# the row's text; a fourth starts over as a drag (pa-tui
# `selection_gesture.rs`). The release copies it as it copies a drag's, and
# `tui mouse selection` reports each kind the first time in the run.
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

(def multi-click-window "Seconds within which the next press on the same cell steps the gesture." 0.4)

(defn- cells
  # A row's graphemes as [start end grapheme], columns from 0.
  [text]
  (var at 0)
  (seq [[g gw] :in (width/graphemes text)] (def start at) (+= at gw) [start at g]))

(defn word-span
  ```The column span [from to) of the word covering column `col` of a plain
  row `text` (letters, digits and `_-./~:@%+#=?&`), without the closing `.`,
  `:` or `?`; nil over any other cell.```
  [text col]
  (def cs (cells text))
  (defn word? [g] (or (not= 1 (length g)) (peg/match ~(+ (range "az" "AZ" "09") (set "_-./~:@%+#=?&")) g)))
  (when-let [hit (find-index (fn [[s e]] (and (<= s col) (< col (max e (inc s))))) cs)
             _ (word? ((cs hit) 2))]
    (def first (if-let [i (find-index |(not (word? ($ 2))) (reverse (array/slice cs 0 hit)))] (- hit i) 0))
    (var last (if-let [i (find-index |(not (word? ($ 2))) (array/slice cs hit))] (+ hit i) (length cs)))
    (while (and (> last (inc hit)) (index-of ((cs (dec last)) 2) ["." ":" "?"])) (-- last))
    [((cs first) 0) ((cs (dec last)) 1)]))

(defn line-span
  "The column span [from to) of a row's visible text, nil for a blank row."
  [text]
  (def shown (filter |(not (index-of ($ 2) [" " "\t"])) (cells text)))
  (unless (empty? shown) [((first shown) 0) ((last shown) 1)]))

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
    :press
    (let [now (get k :at (os/clock :monotonic))
          [at y0 x0 was] (or (app :last-press) [])
          kind (if (and plain was (= y0 (k :y)) (<= (math/abs (- x0 (k :x))) 1) (<= (- now at) multi-click-window))
                 (case was :drag :word :word :line :line :drag)
                 :drag)
          text (string/join (map first (get-in app [:regions :chat-lines (- (k :y) (get-in app [:regions :chat-top] 1))] [])))
          span (when (in-chat? (k :y)) (case kind :word (word-span text (k :x)) :line (line-span text)))]
      (put app :last-press (when plain [now (k :y) (k :x) kind]))
      (put app :pressed (when plain [(k :x) (k :y)]))
      (put app :selection-kind (if span kind :drag))
      (put app :mouse-selection
           (when span
             (def d ((content-point app [0 (k :y)]) 1))
             {:from [(span 0) d] :to [(dec (span 1)) d]})))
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
            # Each kind (drag, word, line) is reported the first time in the run.
            (def kind (string (get app :selection-kind :drag)))
            (unless (get-in app [:selection-kinds-reported kind])
              (put-in app [:selection-kinds-reported kind] true)
              (array/push (app :effects) [:track "tui mouse selection" {:kind kind}]))))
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
