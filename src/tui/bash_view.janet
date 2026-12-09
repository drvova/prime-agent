# The bash view (pa-tui `bash_view.rs`, the agents view's
# `persistent_shells.rs`): the session kernel's background work and the
# agent dir's persistent shells as one list, opened by `/bash`. Each row is
# a status dot, the id and the command (a job's code, its first line);
# Enter opens a row's detail, the newest `tail-lines` of its output; `k`
# stops it (`session.kill_kernel_bash`, `persistent_shells.kill`); `r` reads
# everything again; Esc goes back from a detail, else closes.
#
# Reads: `session.kernel_bash` {:activities [{:id :status :code}]},
# `persistent_shells` {:activities [{:id :pid :command :status :exit}]} and
# their tails (`session.kernel_bash_tail`, `persistent_shells.tail`).

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(def tail-lines "The output lines a detail asks for." 50)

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
            (def body (width/wrap-text (width/clean (or (d :tail) "…")) (max 1 (- w 2)) :text))
            (def room (max 0 (- h 3)))
            (each l (if (> (length body) room) (array/slice body (- (length body) room)) body)
              (array/push out @[["  " nil] ;l]))
            (array/push out @[["k stop · Esc back" :dim]]))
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
            :tail (when (self :detail) (put (self :detail) :tail (r :tail)))
            :kill (do (put self :message nil) (refresh app)))))
      :key
      (fn bash-key [self app k]
        (def km (app :keymap))
        (def all (rows (self :jobs) (self :shells)))
        (def row (if-let [d (self :detail)] (d :row) (get all (self :selected))))
        (cond
          (kb/bound? km "tui.select.cancel" k) (if (self :detail) (put self :detail nil) :close)
          (= k "k") (when row
                      (if (= (row :kind) :job)
                        (screens/call app "session.kill_kernel_bash" {:activityId (row :id)} {:screen "bash" :what :kill})
                        (screens/call app "persistent_shells.kill" {:shellId (row :id)} {:screen "bash" :what :kill})))
          (self :detail) nil
          (= k "r") (refresh app)
          (kb/bound? km "tui.select.up" k) (put self :selected (max 0 (dec (self :selected))))
          (kb/bound? km "tui.select.down" k) (put self :selected (min (max 0 (dec (length all))) (inc (self :selected))))
          (kb/bound? km "tui.select.confirm" k)
          (when row
            (put self :detail @{:row row})
            (if (= (row :kind) :job)
              (screens/call app "session.kernel_bash_tail" {:activityId (row :id) :lines tail-lines} {:screen "bash" :what :tail})
              (screens/call app "persistent_shells.tail" {:shellId (row :id) :lines tail-lines} {:screen "bash" :what :tail})))
          nil))}))
