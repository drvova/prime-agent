# The frame's layout (pa-tui `view.rs`, `chrome.rs`): where each part of the
# app goes on a screen of a given size, top to bottom:
#
#   the top bar                       one row
#   the chat window                   every row the rest leave
#   the queued messages               while prompts wait behind the turn
#   the todo tray                     while the session has a todo list
#   an open screen, or the
#   suggestions list                  above the editor
#   the editor's rule                 one row (it says when a turn runs)
#   the editor                        up to `editor-rows` rows
#   the tray                          one row
#
# `frame` is pure: the app and a size in, a screen model (src/tui/screen.janet)
# with its cursor out.

(import ./width :as width)
(import ./screen :as screen)
(import ./chat :as chat)
(import ./editor :as editor)
(import ./status :as status)
(import ./screens :as screens)
(import ./keybindings :as kb)
(import ./todo_panel :as todo-panel)
(import ./queue_strip :as queue-strip)
(import ./queue_browse :as queue-browse)
(import ./transcript_search :as transcript-search)
(import ./mouse :as mouse)
(import ./theme :as theme)
(import ./images :as images)
(import ./loader :as loader)

(def editor-rows "The most rows the editor takes before it scrolls." 8)
(def suggestion-rows "The most suggestions shown at once." 8)

(defn frame
  "The screen for `app` at `cols` x `rows`."
  [app cols rows]
  (def scr (screen/make cols rows))
  (def ed (app :editor))
  # A window recovering a lost connection keeps its editor: what is typed
  # meanwhile runs once reattached.
  (def connected (or (app :connected) (app :reconnecting)))
  # The editor: its visual rows at the width after the two-column prompt.
  (def lay (editor/layout ed (max 1 (- cols 2))))
  (def ed-rows (lay :rows))
  (def ed-h (max 1 (min editor-rows (length ed-rows))))
  (def [crow ccol] (lay :cursor))
  (def ed-first (max 0 (min (- crow (dec ed-h)) (- (length ed-rows) ed-h))))
  (def tray-row (dec rows))
  (def ed-top (- tray-row ed-h))
  (def rule-row (dec ed-top))
  # What sits above the editor: an open screen, else the suggestions.
  (def top-screen (screens/top app))
  (def room (max 0 (- rule-row 2)))
  (def over (cond
              top-screen ((top-screen :render) top-screen app cols (min room (max 6 (div rows 2))))
              (app :complete)
              (let [{:items items :selected sel} (app :complete)
                    first-row (max 0 (min (- sel (dec suggestion-rows)) (- (length items) suggestion-rows)))
                    label-w (min (div cols 2) (max 0 ;(map |(width/str-width ($ :label)) items)))]
                (seq [i :range [first-row (min (length items) (+ first-row suggestion-rows))]
                      :let [it (items i) on (= i sel) label (width/truncate (it :label) label-w)]]
                  (width/truncate-line @[[(if on "› " "  ") :accent] [label (if on :accent-bold :text)]
                                         [(string/repeat " " (- label-w (width/str-width label))) nil]
                                         ;(if (it :detail) [["  " nil] [(it :detail) :dim]] [])]
                                       cols)))
              []))
  (def over-lines (if (> (length over) room) (array/slice over 0 room) over))
  (def over-top (- rule-row (length over-lines)))
  # The todo tray docks above what sits over the editor, within what is left.
  (def todo (todo-panel/render (app :todos) (app :todos-expanded) (kb/hint (app :keymap) "app.todos.toggle") cols rows))
  (def todo-lines (array/slice todo 0 (min (length todo) (max 0 (- over-top 2)))))
  # The queued messages dock above the todo tray, in what is left.
  (def queued (queue-strip/render (app :queue) cols (queue-browse/selected app) (queue-browse/header app)
                                   (when (app :running) (kb/hint (app :keymap) "app.input.clear"))))
  (def queue-lines (array/slice queued 0 (min (length queued) (max 0 (- over-top (length todo-lines) 2)))))
  (def queue-top (- over-top (length todo-lines) (length queue-lines)))
  (eachp [i l] queue-lines (screen/put-line scr (+ queue-top i) l))
  (def dock-top queue-top)
  # The top bar, the chat window, the overlay.
  (screen/put-line scr 0 (status/top-bar (merge (app :status) {:name (or (get-in app [:status :name])
                                                                         (status/display-name (get-in app [:info :cwd])))})
                                         cols))
  # The live line of a working run follows the chat's last row (src/tui/loader.janet).
  (def live (let [l (loader/render app cols)] (array/slice l 0 (min (length l) (max 0 (- dock-top 2))))))
  (def chat-h (max 0 (- dock-top 1 (length live))))
  (put app :rows rows)
  (def window (chat/view (app :chat) cols chat-h))
  (eachp [i l] (window :lines) (screen/put-line scr (+ 1 i) l))
  (eachp [i l] live (screen/put-line scr (+ 1 (length (window :lines)) i) l))
  # An open transcript search lights its matches (src/tui/transcript_search.janet).
  (transcript-search/paint app scr 1 (window :lines))
  # The chat text a drag selected (src/tui/mouse.janet), highlighted.
  (when-let [[[r0 c0] [r1 c1]] (mouse/selection-range app)]
    (for r (max 1 r0) (min (inc r1) (+ 1 (length (window :lines))))
      (def cells ((scr :cells) r))
      (for c (if (= r r0) c0 0) (min cols (if (= r r1) (inc c1) cols))
        (put cells c [((cells c) 0) (theme/style :selected)]))))
  # Where things are, for a click (src/tui/mouse.janet).
  (put app :regions @{:chat-top 1 :chat-bottom (length (window :lines)) :chat-width cols :owners (window :owners) :chat-lines (window :lines)
                     :over-top over-top :over-rows (length over-lines) :over-lines over-lines
                     :editor-top ed-top :editor-rows ed-h :editor-first ed-first :editor-width (max 1 (- cols 2))})
  # A decoded image's half-block cells paint its reserved rows (a sixel
  # draws over them); one not decoded yet is wanted by the run loop, one
  # that does not decode names itself.
  (def proto (app :image-protocol))
  (def renders (app :image-renders))
  (def wanted @[])
  (put app :placements @[])
  (eachp [i l] (window :lines)
    (when-let [r (images/reserved l)]
      (def key [(r :image) (r :cols) (r :rows)])
      (def done (renders key))
      (if (index-of proto [:half-block :sixel])
        (cond
          (nil? done) (unless (index-of key wanted) (array/push wanted key))
          (done :error) (unless (r :row) (screen/put-line scr (+ 1 i) [[(images/placeholder (r :image)) :dim]] 2))
          (done :lines) (screen/put-line scr (+ 1 i) ((done :lines) (get r :row 0)) 2)))
      # The images whose rows the window shows whole, for the run loop to draw.
      (when-let [_ (nil? (r :row))
                 _ (<= (+ i (r :rows)) chat-h)
                 p (case proto
                     :half-block nil
                     :sixel (when-let [s (get done :sixel)] (merge r {:sixel s}))
                     r)]
        (array/push (app :placements) (merge p {:row (+ 1 i) :col 2})))))
  (put app :image-wanted wanted)
  (eachp [i l] todo-lines (screen/put-line scr (+ (- over-top (length todo-lines)) i) l))
  (eachp [i l] over-lines (screen/fill-row scr (+ over-top i) 0 nil) (screen/put-line scr (+ over-top i) l))
  # The screen's text a drag selects (src/tui/mouse.janet), highlighted.
  (when-let [sel (app :screen-selection)]
    (eachp [i _] over-lines
      (each [from to] (mouse/screen-selection-spans sel i)
        (def cells ((scr :cells) (+ over-top i)))
        (for c from (min cols to) (put cells c [((cells c) 0) (theme/style :selected)])))))
  # The editor's rule, the editor, the tray.
  (screen/put-line scr rule-row [[(string/repeat "─" cols) :border]])
  (cond
    (app :reconnecting) (screen/put-line scr rule-row [[" reconnecting… " :warning]] 2)
    (app :running) (screen/put-line scr rule-row [[" working " :dim]] 2))
  (if connected
    (for i 0 ed-h
      (def r (+ ed-first i))
      (screen/put-line scr (+ ed-top i) [(if (zero? r) ["> " :prompt] ["  " nil]) ;(get-in lay [:spans r] [])]))
    (screen/put-line scr ed-top [["  connecting to the daemon…" :dim]]))
  # The tray's left lane: the exit hint, else where a scrolled-back window is.
  (def c (app :chat))
  (def hint (cond
              (app :exit-armed) "Press Ctrl+C again to exit"
              (and (not (empty? (get app :stash []))) (editor/empty-text? ed))
              (string "draft stashed · " (or (kb/hint (app :keymap) "app.prompt.stash") "Ctrl+S") " restores")
              (pos? (c :scroll))
              (let [follow (or (kb/hint (app :keymap) "tui.viewport.follow") "PageDown")]
                (if (pos? (c :unseen)) (string "↓ " (c :unseen) " new · " follow " to follow")
                  (string "scrolled back · " follow " to follow")))))
  (def tray (status/tray (merge (app :status) {:hint hint}) cols))
  (screen/put-line scr tray-row tray)
  # The tray's click targets: its model id and its thinking level (the
  # glyph and the `:level` after the id), from the right.
  (let [model (get-in app [:status :model])
        effort (get-in app [:status :effort])
        widths (map |(width/str-width ($ 0)) tray)]
    (var col (sum widths))
    (put (app :regions) :tray-row tray-row)
    # The context gauge and its label: from the first drawn cell past the
    # hint to the model's separator.
    (put (app :regions) :tray-context
         (when (get-in app [:status :context])
           (def skip (if hint 1 0))
           (def drawn (find-index |(not (empty? (string/trim ($ 0)))) (slice tray skip)))
           (def sep (find-index |(= ($ 0) " · ") tray))
           (when drawn
             [(sum (take (+ skip drawn) widths)) (if sep (sum (take sep widths)) col)])))
    (loop [i :down-to [(dec (length tray)) 0] :let [[text] (tray i)]]
      (-= col (widths i))
      (when (and model (or (= text model) (= text (string model ":" effort))))
        (def mw (width/str-width model))
        (put (app :regions) :tray-model [col (+ col mw)])
        (when (= text (string model ":" effort))
          (def glyph-w (if (and (pos? i) (string/has-suffix? " " ((tray (dec i)) 0))) (widths (dec i)) 0))
          (put (app :regions) :tray-effort [[(- col glyph-w) col] [(+ col mw) (+ col (widths i))]]))
        (break))))
  # A screen that keeps the editor live (:editor, the /btw pane) keeps its cursor.
  (when (and connected (or (nil? top-screen) (top-screen :editor)))
    (put scr :cursor [(+ ed-top (- crow ed-first)) (min (dec cols) (+ 2 ccol))]))
  scr)
