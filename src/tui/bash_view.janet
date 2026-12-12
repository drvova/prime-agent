# The bash view (pa-tui `bash_view.rs`, the agents view's
# `persistent_shells.rs`): the session kernel's background work and the
# agent dir's persistent shells as one list, opened by `/bash`. Each row is
# a status dot, the id and the command (a job's code, its first line);
# Enter opens a row's detail, the newest `tail-lines` of its output, which
# Up/Down and the page keys scroll; scrolling past the top loads more of the
# tail (pa-tui's lazy load: the window doubles, up to `max-tail-lines`, the
# view staying where it was; a window that came back shorter than asked is
# the whole output). `k` stops it (`session.kill_kernel_bash`,
# `persistent_shells.kill`); `r` reads everything again; Esc goes back from
# a detail, else closes.
#
# Reads: `session.kernel_bash` {:activities [{:id :status :code}]},
# `persistent_shells` {:activities [{:id :pid :command :status :exit}]} and
# their tails (`session.kernel_bash_tail`, `persistent_shells.tail`).

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(def tail-lines "The output lines a detail asks for first." 50)
(def max-tail-lines "The most output lines one tail call reads (the daemon's cap)." 200)

(commands/define "bash" {:usage "/bash" :doc "the kernel's background jobs and the persistent shells"
                         :to (fn [_ _] {:screen "bash"})})

(defn rows
  ```The list's rows from the two reads: {:kind :job|:shell :id :status
  :command}, the kernel's jobs first.```
  [jobs shells]
  [;(map |{:kind :job :id ($ :id) :status (string ($ :status))
           :command (first (string/split "\n" (string/trim (or ($ :code) ""))))}
         (or jobs []))
   ;(map |{:kind :shell :id ($ :id) :status (string ($ :status)) :command (or ($ :command) "")
           :exit ($ :exit)}
         (or shells []))])

(defn- load-tail
  "Ask for detail `d`'s newest `lines` output lines; the answer names the detail's open."
  [app d lines]
  (put d :window lines)
  (def tag {:screen "bash" :what :tail :open (d :open)})
  (if (= ((d :row) :kind) :job)
    (screens/call app "session.kernel_bash_tail" {:activityId ((d :row) :id) :lines lines} tag)
    (screens/call app "persistent_shells.tail" {:shellId ((d :row) :id) :lines lines} tag)))

(defn- refresh [app]
  (screens/call app "session.kernel_bash" {} {:screen "bash" :what :jobs})
  (screens/call app "persistent_shells" {} {:screen "bash" :what :shells}))

(screens/register "bash"
  (fn [app _]
    (refresh app)
    @{:jobs nil :shells nil :selected 0 :detail nil :message nil
      :render
      (fn bash-render [self app w h]
        (def all (rows (self :jobs) (self :shells)))
        (def out @[@[["Bash" :accent-bold] [(string "  " (length all) " running or kept") :dim]]])
        (if-let [d (self :detail)]
          (do
            (array/push out (width/truncate-line @[["$ " :bash] [(width/clean ((d :row) :command)) :md-bold]
                                                   [(string "  " ((d :row) :status)) :dim]] w))
            (def body (or (d :lines) []))
            (def more (not (d :complete)))
            (def room (max 1 (- h 3 (if more 1 0))))
            (put d :room room)
            (def end (- (length body) (min (d :scroll) (max 0 (- (length body) room)))))
            (def start (max 0 (- end room)))
            (when (and more (d :lines) (zero? start))
              (array/push out @[[(if (d :loading) "  loading more…" "  ↑ more output above") :dim]]))
            (if (nil? (d :lines))
              (array/push out @[["  …" :dim]])
              (for i start end (array/push out (width/truncate-line @[["  " nil] [(body i) :text]] w))))
            (array/push out @[[(string "↑↓ scroll · k stop · Esc back"
                                       (if (pos? start) (string " · " start " lines above") "")) :dim]]))
          (do
            (if (and (self :jobs) (self :shells) (empty? all))
              (array/push out @[["  no background jobs or persistent shells" :dim]])
              (eachp [i r] all
                (def on (= i (self :selected)))
                (array/push out (width/truncate-line
                                  @[[(if on "› " "  ") :accent]
                                    ["● " (case (r :status) "running" :success "unverified" :warning :dim)]
                                    [(string (if (= (r :kind) :shell) "shell " "job ") (r :id)) (if on :accent-bold :text)]
                                    [(string "  " (r :status) (if (r :exit) (string " " (r :exit)) "")) :dim]
                                    [(string "  " (width/clean (r :command))) :text]]
                                  w))))
            (when-let [m (self :message)] (array/push out @[[m :warning]]))
            (array/push out @[["↑↓ move · Enter output · k stop · r refresh · Esc close" :dim]])))
        (if (> (length out) h) (array/slice out 0 h) out))
      :reply
      (fn bash-reply [self app tag ok r]
        (if (not ok)
          (put self :message (string "✖ " r))
          (case (tag :what)
            :jobs (put self :jobs (r :activities))
            :shells (put self :shells (r :activities))
            :tail
            (when-let [d (self :detail)
                       _ (= (tag :open) (d :open))]
              (def lines (map width/clean (string/split "\n" (string/trimr (or (r :tail) "") "\n"))))
              (def loaded (length (or (d :lines) [])))
              (if (d :loading)
                # A grown window lands just above where the scroll stopped.
                (when (> (length lines) loaded)
                  (put d :scroll loaded)
                  (put d :lines lines))
                (do (put d :scroll 0) (put d :lines lines)))
              (put d :loading false)
              (put d :complete (or (< (length (d :lines)) (d :window)) (>= (d :window) max-tail-lines))))
            :kill (do (put self :message nil) (refresh app)))))
      :key
      (fn bash-key [self app k]
        (def km (app :keymap))
        (def all (rows (self :jobs) (self :shells)))
        (def row (if-let [d (self :detail)] (d :row) (get all (self :selected))))
        (cond
          (or (kb/bound? km "tui.select.cancel" k) (kb/bound? km "app.modal.back" k))
          (if (self :detail) (put self :detail nil) :close)
          (= k "k") (when row
                      (if (= (row :kind) :job)
                        (screens/call app "session.kill_kernel_bash" {:activityId (row :id)} {:screen "bash" :what :kill})
                        (screens/call app "persistent_shells.kill" {:shellId (row :id)} {:screen "bash" :what :kill})))
          (self :detail)
          (let [d (self :detail)
                n (length (or (d :lines) []))
                top (max 0 (- n (get d :room 1)))
                step (cond (kb/bound? km "tui.select.up" k) 1 (kb/bound? km "tui.select.down" k) -1
                           (kb/bound? km "tui.select.pageUp" k) (get d :room 1)
                           (kb/bound? km "tui.select.pageDown" k) (- (get d :room 1)) 0)]
            (when (and (pos? step) (>= (d :scroll) top) (d :lines) (not (d :complete)) (not (d :loading)))
              (put d :loading true)
              (load-tail app d (min max-tail-lines (* 2 (d :window)))))
            (put d :scroll (max 0 (min top (+ (d :scroll) step)))))
          (= k "r") (refresh app)
          (kb/bound? km "tui.select.up" k) (put self :selected (max 0 (dec (self :selected))))
          (kb/bound? km "tui.select.down" k) (put self :selected (min (max 0 (dec (length all))) (inc (self :selected))))
          (or (kb/bound? km "tui.select.confirm" k) (kb/bound? km "app.modal.open" k))
          (when row
            # Each open is numbered: a late answer of an earlier one is dropped.
            (def d @{:row row :scroll 0 :open (inc (get self :opens 0))})
            (put self :opens (d :open))
            (put self :detail d)
            (load-tail app d tail-lines))
          nil))}))
