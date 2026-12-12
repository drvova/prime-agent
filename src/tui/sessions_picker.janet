# The sessions picker, /resume (pa-tui's resume list, `agents_view` in its
# folder scope): the saved sessions the daemon keeps (`sessions.summaries`),
# newest activity first, this folder's (the scope key shows every folder's).
# A row is the session's name (else its first message), whether the daemon
# holds it open or it is working, its message count and its last activity;
# the session this TUI follows is marked. Typing filters by name, first
# message and folder. Enter resumes the highlighted session (the TUI follows
# it: it is opened, its stream followed and its snapshot read); the fork key
# continues in a copy of it (`session.fork`), the rename key renames it
# (`session.rename`, typed in place), the delete key deletes it after a y/n
# (`session.delete`; never the session this TUI follows). A run ends with
# `tui resume picker closed` and counts the `resume` feature's outcome.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(kb/define "app.session.resume" [] "Resume a session")
(kb/define "app.sessions.folderScope" ["tab"] "Sessions picker: this folder's sessions or every folder's")
(kb/define "app.sessions.fork" ["ctrl+f"] "Sessions picker: continue in a copy of the selected session")
(kb/define "app.sessions.rename" ["ctrl+r"] "Sessions picker: rename the selected session")
(kb/define "app.sessions.delete" ["ctrl+x"] "Sessions picker: delete the selected session")

(defn title-of
  "A session row's title: its name, else its first message on one line, else its id."
  [row]
  (def name (string/trim (or (row :sessionName) "")))
  (def first-message (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\n" " " (or (row :firstMessage) "")))) " "))
  (cond (not (empty? name)) name (not (empty? first-message)) first-message (row :id)))

(defn shown
  ```The rows picker `p` lists: its scope's (:folder keeps those of folder
  (p :cwd)), those matching its query.```
  [p]
  (def q (string/ascii-lower (p :query)))
  (filter |(and (or (= (p :scope) :all) (= ($ :cwd) (p :cwd)))
                (or (empty? q) (string/find q (string/ascii-lower (string (title-of $) " " (or ($ :firstMessage) "")
                                                                          " " (or ($ :cwd) ""))))))
          (p :rows)))

(defn make
  "A picker over summaries `rows` for the session `current` in folder `cwd`."
  [rows current cwd]
  @{:rows rows :current current :cwd cwd :scope :folder :query "" :selected 0 :mode :list :input ""
    :toggles 0})

(defn apply-key
  ```One key on picker `p` with keymap `km`. Returns what the caller does:
  :close, [:resume row], [:fork row], [:rename row name], [:delete row],
  [:refused text], or nil.```
  [p km k]
  (def rows (shown p))
  (def row (get rows (p :selected)))
  (def n (length rows))
  (case (p :mode)
    :rename
    (cond
      (kb/bound? km "tui.select.cancel" k) (put p :mode :list)
      (kb/bound? km "tui.select.confirm" k)
      (do (put p :mode :list)
        (unless (empty? (string/trim (p :input))) [:rename row (string/trim (p :input))]))
      (= k "backspace") (put p :input (string/slice (p :input) 0 (max 0 (dec (length (p :input))))))
      (and (string? k) (= 1 (length (width/graphemes k)))) (put p :input (string (p :input) k)))
    :delete
    (do (put p :mode :list)
      (when (index-of k ["y" "Y"]) [:delete row]))
    (cond
      (kb/bound? km "tui.select.cancel" k)
      (if (empty? (p :query)) :close (do (put p :query "") (put p :selected 0) nil))
      (kb/bound? km "tui.select.confirm" k) (when row [:resume row])
      (kb/bound? km "app.sessions.folderScope" k)
      (do (put p :scope (if (= (p :scope) :folder) :all :folder)) (update p :toggles inc) (put p :selected 0) nil)
      (kb/bound? km "app.sessions.fork" k) (when row [:fork row])
      (kb/bound? km "app.sessions.rename" k)
      (when row (put p :mode :rename) (put p :input (or (row :sessionName) "")) nil)
      (kb/bound? km "app.sessions.delete" k)
      (when row
        (if (= (row :id) (p :current))
          [:refused "the session this window follows cannot be deleted; resume another one first"]
          (do (put p :mode :delete) nil)))
      (kb/bound? km "tui.select.up" k) (do (when (pos? n) (put p :selected (mod (dec (p :selected)) n))) nil)
      (kb/bound? km "tui.select.down" k) (do (when (pos? n) (put p :selected (mod (inc (p :selected)) n))) nil)
      (kb/bound? km "tui.select.pageUp" k) (do (put p :selected (max 0 (- (p :selected) 8))) nil)
      (kb/bound? km "tui.select.pageDown" k) (do (put p :selected (max 0 (min (dec n) (+ (p :selected) 8)))) nil)
      (kb/bound? km "tui.select.top" k) (do (put p :selected 0) nil)
      (kb/bound? km "tui.select.bottom" k) (do (put p :selected (max 0 (dec n))) nil)
      (= k "backspace") (do (put p :query (string/slice (p :query) 0 (max 0 (dec (length (p :query)))))) (put p :selected 0) nil)
      (and (string? k) (= 1 (length (width/graphemes k))))
      (do (put p :query (string (p :query) k)) (put p :selected 0) nil))))

(defn render
  "Picker `p`'s lines at `w` x `h`."
  [p app w h]
  (def rows (shown p))
  (def out @[[["Resume a session" :accent-bold]
              [(string "  " (if (= (p :scope) :folder) "this folder" "every folder") " · " (length rows)) :dim]
              ;(if (empty? (p :query)) [["  type to search" :dim]] [["  " nil] [(p :query) :text]])]])
  (def room (max 1 (- h 2)))
  (def start (screens/window-start (length rows) (p :selected) room))
  (if (empty? rows)
    (array/push out [[(if (= (p :scope) :folder) "  no saved session in this folder" "  no saved session") :dim]])
    (for i start (min (length rows) (+ start room))
      (def r (rows i))
      (def on (= i (p :selected)))
      (array/push out
                  (screens/spread w
                                  [[(if on "› " "  ") :accent]
                                   [(cond (= (r :activity) "working") "◆ " (r :open) "● " "  ")
                                    (if (= (r :activity) "working") :warning :success)]
                                   [(width/clean (title-of r)) (if on :accent-bold :text)]
                                   ;(if (= (r :id) (p :current)) [["  (this session)" :dim]] [])
                                   ;(if (= (p :scope) :all) [["  " nil] [(width/clean (or (r :cwd) "")) :muted]] [])]
                                  [[(string (or (r :messageCount) 0) " msgs  "
                                            # The modified time as YYYY-MM-DD HH:MM.
                                            (let [iso (r :modified)]
                                              (if (and (string? iso) (>= (length iso) 16))
                                                (string (string/slice iso 0 10) " " (string/slice iso 11 16))
                                                "")))
                                    :dim]]))))
  (array/push out
              (case (p :mode)
                :rename [["Rename: " :accent] [(p :input) :text] ["▏" :accent]]
                :delete [[(string "Delete \"" (title-of (get rows (p :selected) {})) "\"? y/n") :warning]]
                (screens/footer app w [["resume" "tui.select.confirm"] ["folders" "app.sessions.folderScope"]
                                       ["fork" "app.sessions.fork"] ["rename" "app.sessions.rename"]
                                       ["delete" "app.sessions.delete"] ["close" "tui.select.cancel"]])))
  out)

(defn- load [s app]
  (screens/call app "sessions.summaries" {}
                (fn [app ok r]
                  (if ok
                    (let [p (or (s :picker) (make [] (app :sid) (get-in app [:info :cwd])))]
                      (put p :rows (r :sessions))
                      (put p :selected (min (p :selected) (max 0 (dec (length (shown p))))))
                      (put s :picker p))
                    (put s :error (string r))))))

(screens/register "sessions"
  (fn [app _]
    (def s @{:picker nil :error nil :opened false})
    (screens/count-use app :feature_resume_initiated_count)
    (load s app)
    (merge-into s
      {:render (fn [self app w h]
                 (cond
                   (self :picker) (let [ls (render (self :picker) app w (if (self :error) (dec h) h))]
                                    (when (self :error) (array/insert ls 1 [[(string "  " (self :error)) :error]]))
                                    ls)
                   @[[["Resume a session" :accent-bold]]
                     (if (self :error) [[(string "  " (self :error)) :error]] [["  loading…" :dim]])]))
       :key (fn [self app k]
              (put self :error nil)
              (if-let [p (self :picker)]
                (match (apply-key p (app :keymap) k)
                  :close :close
                  [:resume row] (do
                                  (put self :opened true)
                                  (screens/count-use app :feature_resume_completed_count)
                                  (unless (= (row :id) (app :sid)) (screens/switch-to app (row :id)))
                                  :close)
                  [:fork row] (do
                                (put self :opened true)
                                (screens/call app "session.fork" {:id (row :id)}
                                              (fn [app ok r]
                                                (if ok (screens/switch-to app (r :id))
                                                  (screens/notice app (string "error: " r) :error))))
                                :close)
                  [:rename row name] (screens/call app "session.rename" {:id (row :id) :name name}
                                                   (fn [app ok r]
                                                     (if ok
                                                       (do (when (= (row :id) (app :sid)) (put-in app [:status :name] name))
                                                         (load self app))
                                                       (put self :error (string r)))))
                  [:delete row] (screens/call app "session.delete" {:id (row :id)}
                                              (fn [app ok r] (if ok (load self app) (put self :error (string r)))))
                  [:refused text] (put self :error text)
                  _ nil)
                (when (kb/bound? (app :keymap) "tui.select.cancel" k) :close)))
       :on-close (fn [self app]
                   (unless (self :opened) (screens/count-use app :feature_resume_canceled_count))
                   (screens/effect app :track "tui resume picker closed"
                                   {:scope (if (= (get-in self [:picker :scope]) :all) "all_folders" "current_folder")
                                    :scope_toggle_count (get-in self [:picker :toggles] 0)
                                    :outcome (if (self :opened) "opened" "exited")}))})))

(commands/define "resume" {:usage "/resume" :doc "resume, fork, rename or delete a saved session"
                           :to (fn [_ _] {:screen "sessions"})})

(put screens/actions "app.session.resume" (fn [app] (when (app :connected) (screens/open app "sessions") true)))
