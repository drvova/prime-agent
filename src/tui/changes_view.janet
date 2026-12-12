# The session changes panel (pa-tui `session_changes/`, `/diff`,
# `app.changes.open` Alt+G): the files the session changed in this turn or
# the whole session (`t` switches; `app.changes.scope`), each with the rows
# it added and removed; Enter (or Right) shows a file's diff, scrolled with
# the arrows and the page keys, Left goes back; `a` (`app.changes.attach`)
# puts the file's diff in the editor for the next message (a long one as a
# `[paste #N]` marker) and closes. The daemon reads them from the session's
# workspace checkpoints (`session.changes`, src/checkpoints.janet), up to the
# workspace as it is now. `tui session changes` reports each action once a
# run, with the scope's file count.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./editor :as editor)
(import ./screens :as screens)

(kb/define "app.changes.open" ["alt+g"] "Open the session changes panel")
(kb/define "app.changes.scope" ["t"] "Changes panel: switch between this turn and the whole session" :changes)
(kb/define "app.changes.attach" ["a"] "Changes panel: attach the selected file's diff to the next message" :changes)

(defn- plural [n word] (string n " " word (if (= n 1) "" "s")))
(defn- count-text [n] (if n (string n) "bin"))

(defn- track [self app action]
  (unless (get-in app [:changes-reported action])
    (put-in app [:changes-reported action] true)
    (screens/effect app :track "tui session changes"
                    {:action action :files (length (get self :files [])) :untested 0})))

(defn- load
  # Ask for the scope's files (and `path`'s diff); the answer reports `action`.
  [self app action &opt path]
  (screens/call app "session.changes" (merge {:scope (self :scope)} (if path {:path path} {}))
                {:screen "changes" :scope (self :scope) :path path :action action}))

(defn attachment
  "The text `a` puts in the editor for file `row` and its `diff`: its counts and the diff in a fence."
  [row diff]
  (string (row :path) ": +" (count-text (row :added)) " -" (count-text (row :removed))
          "\n```diff\n" (string/trimr diff) "\n```\n"))

(screens/register "changes"
  (fn [app _]
    (def self @{:scope "turn" :files nil :selected 0 :diff nil :scroll 0 :rows 10
                :render
                (fn changes-render [self app w h]
                  (def km (app :keymap))
                  (def out @[])
                  (if-let [d (self :diff)]
                    (let [row (d :row)
                          lines (string/split "\n" (string/trimr (d :text)))
                          room (max 1 (- h 4))
                          last-top (max 0 (- (length lines) room))
                          top (min (self :scroll) last-top)]
                      (put self :rows room)
                      (array/push out @[[(string "Changes › " (row :path)) :accent-bold]])
                      (array/push out @[["  " nil] [(string "+" (count-text (row :added))) :success] [" " nil]
                                        [(string "-" (count-text (row :removed))) :error]
                                        ;(if (d :truncated) [["  · the diff is cut" :dim]] [])])
                      (each l (array/slice lines top (min (length lines) (+ top room)))
                        (array/push out (width/truncate-line
                                          @[[(width/clean l) (cond (string/has-prefix? "+++" l) :dim (string/has-prefix? "---" l) :dim
                                                                   (string/has-prefix? "+" l) :success (string/has-prefix? "-" l) :error
                                                                   (string/has-prefix? "@@" l) :accent :text)]]
                                          w)))
                      (array/push out (screens/footer app w [(string "rows " (inc top) "–" (min (length lines) (+ top room)) " of " (length lines))
                                                             ["attach" "app.changes.attach"] ["back" "app.modal.back"]])))
                    (let [files (self :files)]
                      (array/push out @[[(if (= (self :scope) "turn") "Changes · this turn" "Changes · whole session") :accent-bold]])
                      (cond
                        (self :error) (array/push out @[[(string "  " (self :error)) :error]])
                        (nil? files) (array/push out @[["  reading the workspace…" :dim]])
                        (empty? files)
                        (array/push out @[[(if (= (self :scope) "turn") "  No file edits in this turn" "  No file edits in this session") :dim]])
                        (do
                          (array/push out @[[(string "  " (plural (length files) "file") " · +" (sum (map |(or ($ :added) 0) files))
                                                     " -" (sum (map |(or ($ :removed) 0) files)))
                                             :dim]])
                          (def room (max 1 (- h 4)))
                          (def first-row (screens/window-start (length files) (self :selected) room))
                          (def path-w (min (div w 2) (max 0 ;(map |(width/str-width ($ :path)) files))))
                          (for i first-row (min (length files) (+ first-row room))
                            (def f (files i))
                            (def on (= i (self :selected)))
                            (def path (width/truncate (f :path) path-w))
                            (array/push out (width/truncate-line
                                              @[[(if on "› " "  ") :accent] [path (if on :accent-bold :text)]
                                                [(string/repeat " " (- path-w (width/str-width path))) nil]
                                                ["  " nil] [(string "+" (count-text (f :added))) :success]
                                                [" " nil] [(string "-" (count-text (f :removed))) :error]]
                                              w)))))
                      (array/push out (screens/footer app w [["diff" "tui.select.confirm"] ["attach" "app.changes.attach"]
                                                             [(if (= (self :scope) "turn") "session" "turn") "app.changes.scope"]
                                                             ["close" "tui.select.cancel"]]))))
                  out)
                :reply
                (fn changes-reply [self app tag ok r]
                  (cond
                    # An answer for a scope left meanwhile is dropped.
                    (not= (tag :scope) (self :scope)) nil
                    (not ok) (put self :error (string r))
                    (= (tag :action) "attach")
                    (let [row (find |(= ($ :path) (tag :path)) (r :files))]
                                    (when row
                                      (track self app "attach")
                                      (screens/close-named app "changes")
                                      (editor/paste (app :editor) (attachment row (r :diff)))
                                      (screens/notice app (string "Attached the diff of " (last (string/split "/" (row :path)))) :dim)))
                    (do (put self :files (r :files))
                      (put self :error nil)
                      (put self :selected (min (self :selected) (max 0 (dec (length (r :files))))))
                      (when-let [path (tag :path)
                                 row (find |(= ($ :path) path) (r :files))]
                        (put self :diff {:row row :text (r :diff) :truncated (r :truncated)})
                        (put self :scroll 0))
                      (track self app (tag :action)))))
                :key
                (fn changes-key [self app k]
                  (def km (app :keymap))
                  (def files (or (self :files) []))
                  (def row (get files (self :selected)))
                  (if-let [d (self :diff)]
                    (cond
                      (kb/bound? km "tui.select.cancel" k) :close
                      (kb/bound? km "app.modal.back" k) (put self :diff nil)
                      (kb/bound? km "app.changes.attach" k) (load self app "attach" (get-in d [:row :path]))
                      (kb/bound? km "tui.select.up" k) (put self :scroll (max 0 (dec (self :scroll))))
                      (kb/bound? km "tui.select.down" k) (put self :scroll (inc (self :scroll)))
                      (kb/bound? km "tui.select.pageUp" k) (put self :scroll (max 0 (- (self :scroll) (self :rows))))
                      (kb/bound? km "tui.select.pageDown" k) (put self :scroll (+ (self :scroll) (self :rows)))
                      nil)
                    (cond
                      (or (kb/bound? km "tui.select.cancel" k) (kb/bound? km "app.modal.back" k)) :close
                      (kb/bound? km "app.changes.scope" k)
                      (do (put self :scope (if (= (self :scope) "turn") "session" "turn"))
                        (put self :files nil) (put self :selected 0)
                        (load self app "scope"))
                      (kb/bound? km "tui.select.up" k) (put self :selected (max 0 (dec (self :selected))))
                      (kb/bound? km "tui.select.down" k) (put self :selected (min (max 0 (dec (length files))) (inc (self :selected))))
                      (and row (or (kb/bound? km "tui.select.confirm" k) (kb/bound? km "app.modal.open" k)))
                      (load self app "diff" (row :path))
                      (and row (kb/bound? km "app.changes.attach" k)) (load self app "attach" (row :path))
                      nil)))})
    (load self app "open")
    self))

(commands/define "diff" {:usage "/diff" :doc "the files this turn or session changed, and their diffs"
                         :to (fn [_ _] {:screen "changes"})})

(put screens/actions "app.changes.open" (fn [app] (if (app :connected) (do (screens/open app "changes") true) false)))
