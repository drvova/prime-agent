# The /heartbeats view (pa-tui `heartbeats_picker.rs`): this session's
# heartbeats, the user's own (`/heartbeat`) and the agent's, from the
# daemon's job store (`schedules.list`), active and paused ones; the user's
# first, then oldest first. A row is the heartbeat's name (its label, else
# its instruction, else who made it), its schedule, its state and its next
# run. Typing filters by name, instruction and schedule. Enter opens one:
# its instruction in full, who made it, how it is delivered, when it was
# made and last ran, and its actions: pause or resume, and stop
# (`session.manage_heartbeat`); the list reads the store again after one.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(defn- one-line [s] (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\n" " " (or s "")))) " "))

(defn name-of
  "A heartbeat's name: its label, else its instruction on one line, else who made it."
  [j]
  (def label (string/trim (or (j :label) "")))
  (def prompt (one-line (j :prompt)))
  (cond (not (empty? label)) label
        (not (empty? prompt)) prompt
        (= (j :source) "heartbeat") "Your heartbeat"
        "Agent-created heartbeat"))

(defn schedule-of "A heartbeat's schedule as written." [j] (one-line (get-in j [:schedule :expression] "")))

(defn time-label "An ISO time as YYYY-MM-DD HH:MM, or —." [iso]
  (if (and (string? iso) (>= (length iso) 16)) (string (string/slice iso 0 10) " " (string/slice iso 11 16)) "—"))

(defn sorted
  ```The live heartbeats (the user's or the agent's, active or paused) among
  jobs `jobs`, the user's first, then oldest first.```
  [jobs]
  (sort-by |[(if (= ($ :source) "heartbeat") 0 1) (or ($ :createdAt) "")]
           (filter |(and (index-of ($ :source) ["heartbeat" "rlm_heartbeat"]) (index-of ($ :status) ["active" "paused"]))
                   jobs)))

(defn make "A view over jobs `jobs`." [jobs] @{:jobs (sorted jobs) :query "" :selected 0 :detail nil :action 0})

(defn shown "The heartbeats view `v` lists (those matching its query)." [v]
  (def q (string/ascii-lower (v :query)))
  (filter |(or (empty? q) (string/find q (string/ascii-lower (string (name-of $) " " (or ($ :prompt) "") " " (schedule-of $)))))
          (v :jobs)))

(defn actions-of "The actions on heartbeat `j`, as manage_heartbeat names them." [j]
  [(if (= (j :status) "paused") "resume" "pause") "stop"])

(defn apply-key
  "One key on view `v`: :close, [:manage job action], or nil."
  [v km k]
  (def rows (shown v))
  (def n (length rows))
  (if-let [j (v :detail)]
    (cond
      (or (kb/bound? km "tui.select.cancel" k) (kb/bound? km "app.modal.back" k)) (put v :detail nil)
      (kb/bound? km "tui.select.up" k) (put v :action (max 0 (dec (v :action))))
      (kb/bound? km "tui.select.down" k) (put v :action (min 1 (inc (v :action))))
      (kb/bound? km "tui.select.confirm" k) (do (put v :detail nil) [:manage j ((actions-of j) (v :action))]))
    (cond
      (kb/bound? km "tui.select.cancel" k) (if (empty? (v :query)) :close (do (put v :query "") (put v :selected 0) nil))
      (and (empty? (v :query)) (kb/bound? km "app.modal.back" k)) :close
      (or (kb/bound? km "tui.select.confirm" k) (kb/bound? km "app.modal.open" k))
      (when-let [j (get rows (v :selected))] (put v :detail j) (put v :action 0) nil)
      (kb/bound? km "tui.select.up" k) (do (when (pos? n) (put v :selected (mod (dec (v :selected)) n))) nil)
      (kb/bound? km "tui.select.down" k) (do (when (pos? n) (put v :selected (mod (inc (v :selected)) n))) nil)
      (= k "backspace") (do (put v :query (string/slice (v :query) 0 (max 0 (dec (length (v :query)))))) (put v :selected 0) nil)
      (and (string? k) (= 1 (length (width/graphemes k)))) (do (put v :query (string (v :query) k)) (put v :selected 0) nil))))

(defn render
  "View `v`'s lines at `w` x `h`."
  [v app w h]
  (def out @[])
  (if-let [j (v :detail)]
    (do
      (array/push out [["Heartbeat" :accent-bold] [(string "  " (name-of j)) :text]])
      (each [label value] [["Instruction" (one-line (j :prompt))] ["Schedule" (schedule-of j)] ["State" (j :status)]
                           ["Created by" (if (= (j :source) "heartbeat") "you" "the agent")]
                           ["Delivery" (if (= (j :deliveryMode) "follow_up") "after the current turn" "steered into the turn")]
                           ["Next run" (time-label (j :nextRunAt))] ["Last run" (time-label (j :lastRunAt))]
                           ["Runs" (string (get j :runCount 0))]]
        (array/push out (width/truncate-line [[(string "  " label ": ") :dim] [(width/clean (or value "")) :text]] w)))
      (eachp [i a] (actions-of j)
        (def on (= i (v :action)))
        (array/push out [[(if on "› " "  ") :accent] [(string/ascii-upper (string/slice a 0 1)) (if on :accent-bold :text)]
                         [(string/slice a 1) (if on :accent-bold :text)]]))
      (array/push out (screens/footer app w [["move" "tui.select.up"] ["apply" "tui.select.confirm"] ["back" "tui.select.cancel"]])))
    (let [rows (shown v)
          room (max 1 (- h 2))
          start (screens/window-start (length rows) (v :selected) room)]
      (array/push out [["Heartbeats" :accent-bold] [(string "  " (length rows)) :dim]
                       ;(if (empty? (v :query)) [["  type to search" :dim]] [["  " nil] [(v :query) :text]])])
      (if (empty? rows)
        (array/push out [["  no heartbeat in this session" :dim]])
        (for i start (min (length rows) (+ start room))
          (def j (rows i))
          (def on (= i (v :selected)))
          (array/push out (screens/spread w
                                          [[(if on "› " "  ") :accent]
                                           [(if (= (j :status) "paused") "‖ " "● ") (if (= (j :status) "paused") :warning :success)]
                                           [(width/clean (name-of j)) (if on :accent-bold :text)]]
                                          [[(width/clean (schedule-of j)) :dim] ["  " nil]
                                           [(j :status) :muted] ["  next " :dim] [(time-label (j :nextRunAt)) :dim]]))))
      (array/push out (screens/footer app w [["move" "tui.select.up"] ["open" "tui.select.confirm"] ["close" "tui.select.cancel"]]))))
  out)

(defn- load [s app]
  (screens/call app "schedules.list" {}
                (fn [app ok r]
                  (if ok
                    (let [v (or (s :view) (make []))]
                      (put v :jobs (sorted r))
                      (put v :selected (min (v :selected) (max 0 (dec (length (shown v))))))
                      (put s :view v))
                    (put s :error (string r))))))

(screens/register "heartbeats"
  (fn [app _]
    (def s @{:view nil :error nil})
    (load s app)
    (merge-into s
      {:render (fn [self app w h]
                 (if (self :view)
                   (let [ls (render (self :view) app w (if (self :error) (dec h) h))]
                     (when (self :error) (array/insert ls 1 [[(string "  " (self :error)) :error]]))
                     ls)
                   @[[["Heartbeats" :accent-bold]]
                     (if (self :error) [[(string "  " (self :error)) :error]] [["  loading…" :dim]])]))
       :key (fn [self app k]
              (put self :error nil)
              (if-let [v (self :view)]
                (match (apply-key v (app :keymap) k)
                  :close :close
                  [:manage j action]
                  (screens/call app "session.manage_heartbeat" {:jobId (j :id) :action action}
                                (fn [app ok r] (if ok (load self app) (put self :error (string r)))))
                  _ nil)
                (when (kb/bound? (app :keymap) "tui.select.cancel" k) :close)))})))

(commands/define "heartbeats" {:usage "/heartbeats" :doc "this session's heartbeats: pause, resume or stop one"
                               :to (fn [_ _] {:screen "heartbeats"})})
