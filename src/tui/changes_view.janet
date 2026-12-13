# The session changes panel (pa-tui `session_changes/`, `/diff`,
# `app.changes.open` Alt+G): the files the agent changed in this turn or the
# whole session (`t` switches; `app.changes.scope`), each with its added and
# removed rows, its number of edits, and whether a test or build ran after
# its last edit and how it went; Enter (or Right) shows the file's diffs as
# its cells made them, scrolled with the arrows and the page keys, Left goes
# back; `a` (`app.changes.attach`) puts them in the editor for the next
# message (a long one as a `[paste #N]` marker) and closes.
#
# Everything comes from the chat the view holds (each cell's
# `details.diffs` and the checks changes_ledger reads), never from the
# daemon: the panel paints from what is already on screen. A chat attached
# from a snapshot with older rows holds part of the session, and a scope
# that reaches past it says "from loaded history". `tui session
# changes` reports each action once a run, with the scope's file count and
# the files no check ran after.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./editor :as editor)
(import ./screens :as screens)
(import ./changes_ledger :as ledger)

(kb/define "app.changes.open" ["alt+g"] "Open the session changes panel")
(kb/define "app.changes.scope" ["t"] "Changes panel: switch between this turn and the whole session" :changes)
(kb/define "app.changes.attach" ["a"] "Changes panel: attach the selected file's diff to the next message" :changes)

(defn- plural [n word] (string n " " word (if (= n 1) "" "s")))

(defn- display-path
  # `path` relative to `cwd` when it lies inside it.
  [path cwd]
  (def root (string/trimr (or cwd "") "/"))
  (if (and (not (empty? root)) (string/has-prefix? (string root "/") path) (> (length path) (inc (length root))))
    (string/slice path (inc (length root)))
    path))

(defn evidence-label
  "The evidence cell's words (`:long` or `:short`) and tone for a row's `evidence` (a check, or nil)."
  [evidence labels]
  (def [long short tone]
    (match evidence
      {:kind :test :passed true} ["tests ran after ✓" "tests ✓" :success]
      {:kind :test} ["tests failed after ✗" "tests ✗" :error]
      {:kind :build :passed true} ["built after ✓" "built ✓" :success]
      {:kind :build} ["build failed after ✗" "build ✗" :error]
      _ ["no test after" "untested" :warning]))
  [(if (= labels :long) long short) tone])

(defn attachment
  "The text `a` puts in the editor for file `row` and its `diffs` (in the order its cells made them)."
  [row diffs cwd]
  (string (display-path (row :path) cwd) ": " (plural (row :edits) "edit") ", +" (row :added) " -" (row :removed)
          "\n```diff\n" (string/join (map |(string/trimr $ "\n") diffs) "\n...\n") "\n```\n"))

(defn- rows-of [self app] (ledger/summary (get-in app [:chat :entries] []) (self :scope)))

(defn- track [self app action]
  (unless (get-in app [:changes-reported action])
    (put-in app [:changes-reported action] true)
    (def rows (rows-of self app))
    (screens/effect app :track "tui session changes"
                    {:action action :files (length rows) :untested (count |(nil? ($ :evidence)) rows)})))

(defn- selected-row [self rows]
  (or (find |(= ($ :path) (self :selected)) rows) (first rows)))

(defn- list-lines [self app rows w h]
  (def cwd (get-in app [:info :cwd]))
  # The scope reaches back past the loaded rows (pa-tui `render_list`): the
  # session always, the turn when its prompt is not loaded.
  (def partial (and (app :history-partial)
                    (or (= (self :scope) :session)
                        (not (some |(= :user ($ :kind)) (get-in app [:chat :entries] []))))))
  (def from-loaded (if partial " · from loaded history" ""))
  (def out @[@[[(if (= (self :scope) :turn) "Changes · this turn" "Changes · whole session") :accent-bold]]])
  (if (empty? rows)
    (array/push out @[[(cond (= (self :scope) :turn) "  No file edits in this turn"
                             partial "  No file edits in the loaded history"
                             "  No file edits in this session") :dim]])
    (let [sel (selected-row self rows)
          at (index-of sel rows)
          widest |(max 0 ;(map $ rows))
          added-w (widest |(length (string "+" ($ :added))))
          removed-w (widest |(length (string "-" ($ :removed))))
          edits-w (widest |(length (plural ($ :edits) "edit")))
          evidence-w |(widest (fn [r] (width/str-width ((evidence-label (r :evidence) $) 0))))
          path-w (widest |(width/str-width (display-path ($ :path) cwd)))
          counts (+ 2 added-w 1 removed-w)
          room (fn [edits ev] (- w 2 counts (if edits (+ 2 edits) 0) 2 ev))
          fits (fn [edits ev] (>= (room edits ev) (min 16 path-w)))
          [edits labels] (cond (fits edits-w (evidence-w :long)) [edits-w :long]
                               (fits nil (evidence-w :long)) [nil :long]
                               [nil :short])
          ev-w (evidence-w labels)
          col (max 1 (min path-w (room edits ev-w)))
          room-rows (max 1 (- h 4))
          first-row (screens/window-start (length rows) at room-rows)]
      (array/push out @[[(string "  " (plural (length rows) "file") " · +" (sum (map |($ :added) rows))
                                 " -" (sum (map |($ :removed) rows)) from-loaded)
                         :dim]])
      (for i first-row (min (length rows) (+ first-row room-rows))
        (def r (rows i))
        (def on (= i at))
        (def shown (display-path (r :path) cwd))
        # A path too long keeps its file name: cut from the left.
        (def path (if (<= (width/str-width shown) col) shown
                    (string "…" (string/slice shown (- (length shown) (max 0 (dec col)))))))
        (def added (string "+" (r :added)))
        (def removed (string "-" (r :removed)))
        (def [label tone] (evidence-label (r :evidence) labels))
        (array/push out (width/truncate-line
                          @[[(if on "› " "  ") :accent] [path (if on :accent-bold :text)]
                            [(string/repeat " " (+ 2 (- col (width/str-width path)) (- added-w (length added)))) nil]
                            [added :success] [(string/repeat " " (+ 1 (- removed-w (length removed)))) nil] [removed :error]
                            ;(if edits [["  " nil] [(string/format (string "%-" edits "s") (plural (r :edits) "edit")) :dim]] [])
                            ["  " nil] [label tone]]
                          w)))))
  (array/push out (screens/footer app w [["diff" "tui.select.confirm"] ["attach" "app.changes.attach"]
                                         [(if (= (self :scope) :turn) "session" "turn") "app.changes.scope"]
                                         ["close" "tui.select.cancel"]]))
  out)

(defn- diff-lines [self app row w h]
  (def cwd (get-in app [:info :cwd]))
  (def lines (mapcat |(string/split "\n" (string/trimr $ "\n"))
                     (interpose "    ..." (ledger/row-diffs (get-in app [:chat :entries] []) row))))
  (def room (max 1 (- h 4)))
  (def top (min (self :scroll) (max 0 (- (length lines) room))))
  (put self :rows room)
  (def [label tone] (evidence-label (row :evidence) :long))
  @[@[[(string "Changes › " (display-path (row :path) cwd)) :accent-bold]]
    @[["  " nil] [(string "+" (row :added)) :success] [" " nil] [(string "-" (row :removed)) :error]
      [(string " · " (plural (row :edits) "edit") " · ") :dim] [label tone]]
    ;(seq [l :in (array/slice lines top (min (length lines) (+ top room)))]
       (width/truncate-line
         @[[(width/clean l) (cond (string/has-prefix? "…" l) :dim (string/has-prefix? "+" l) :success
                                  (string/has-prefix? "-" l) :error :text)]]
         w))
    (screens/footer app w [(string "rows " (inc top) "–" (min (length lines) (+ top room)) " of " (length lines))
                           ["attach" "app.changes.attach"] ["back" "app.modal.back"]])])

(defn- attach [self app row]
  (track self app "attach")
  (screens/close-named app "changes")
  (editor/paste (app :editor) (attachment row (ledger/row-diffs (get-in app [:chat :entries] []) row) (get-in app [:info :cwd])))
  (screens/notice app (string "Attached the diff of " (last (string/split "/" (row :path)))) :dim))

(screens/register "changes"
  (fn [app _]
    (def self @{:scope :turn :selected nil :diff nil :scroll 0 :rows 10
                :render
                (fn changes-render [self app w h]
                  (def rows (rows-of self app))
                  # A diff whose file left the scope goes back to the list.
                  (def open (when-let [p (self :diff)] (find |(= ($ :path) p) rows)))
                  (unless open (put self :diff nil))
                  (if open (diff-lines self app open w h) (list-lines self app rows w h)))
                :key
                (fn changes-key [self app k]
                  (def km (app :keymap))
                  (def rows (rows-of self app))
                  (def row (selected-row self rows))
                  (if-let [open (when-let [p (self :diff)] (find |(= ($ :path) p) rows))]
                    (cond
                      (kb/bound? km "tui.select.cancel" k) :close
                      (kb/bound? km "app.modal.back" k) (put self :diff nil)
                      (kb/bound? km "app.changes.attach" k) (attach self app open)
                      (kb/bound? km "tui.select.up" k) (put self :scroll (max 0 (dec (self :scroll))))
                      (kb/bound? km "tui.select.down" k) (put self :scroll (inc (self :scroll)))
                      (kb/bound? km "tui.select.pageUp" k) (put self :scroll (max 0 (- (self :scroll) (self :rows))))
                      (kb/bound? km "tui.select.pageDown" k) (put self :scroll (+ (self :scroll) (self :rows)))
                      nil)
                    (cond
                      (or (kb/bound? km "tui.select.cancel" k) (kb/bound? km "app.modal.back" k)) :close
                      (kb/bound? km "app.changes.scope" k)
                      (do (put self :scope (if (= (self :scope) :turn) :session :turn))
                        (put self :selected nil)
                        (track self app "scope"))
                      (and row (kb/bound? km "tui.select.up" k))
                      (put self :selected ((rows (max 0 (dec (index-of row rows)))) :path))
                      (and row (kb/bound? km "tui.select.down" k))
                      (put self :selected ((rows (min (dec (length rows)) (inc (index-of row rows)))) :path))
                      (and row (or (kb/bound? km "tui.select.confirm" k) (kb/bound? km "app.modal.open" k)))
                      (do (put self :selected (row :path)) (put self :diff (row :path)) (put self :scroll 0)
                        (track self app "diff"))
                      (and row (kb/bound? km "app.changes.attach" k)) (attach self app row)
                      nil)))})
    (track self app "open")
    self))

(commands/define "diff" {:usage "/diff" :doc "the files this turn or session changed, and their diffs"
                         :to (fn [_ _] {:screen "changes"})})

(put screens/actions "app.changes.open" (fn [app] (if (app :connected) (do (screens/open app "changes") true) false)))
