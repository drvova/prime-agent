# The agents view (pa-tui `agents_view.rs`, `agents_view/traffic.rs`): the
# attached session's family, opened by `/agents` or its key
# (`app.subagents.focus`). It renders from the runtime's live-only feeds,
# which the app follows once attached: `runtime/roster` ({:root :rows}, the
# root's row and its descendants' ledger rows each time one changes) and
# `runtime/traffic` (each message between a parent and a child); opening it
# reads both (`runtime.roster`, `runtime.traffic`) and whether agent
# messages are paused (`agent_messages`).
#
#   Agents  2 running · messages paused
#   › ● session_ab       active
#       ● helper         running   fix the parser
#   Traffic
#     helper → session_ab  halfway
#   c cancel · p pause messages · Esc close
#
# Keys: Up/Down select; `c` cancels the selected child
# (`session.cancel_child`); `p` pauses or resumes the agent messages
# delivered to the session (`agent_messages.pause`/`.resume`); Esc closes.
# The traffic shown is the selected agent's (every agent's on the root row),
# newest last.
#
# Above the roster, the daemon log's incident notice when there is one
# (src/tui/incident_notices.janet, app :incident), wrapped:
#
#    ⚠ worker 5b1d3aeb91ee crashed at 20:23 — run prime-agent incident for the timeline
#
# Esc dismisses it first (`Incident notice dismissed`); with none showing,
# Esc closes the view.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)
(import ./incident_notices :as incident-notices)

(def traffic-rows "The traffic entries the view shows." 6)

(kb/define "app.subagents.focus" ["alt+a"] "Open the agents view")

(commands/define "agents" {:usage "/agents" :doc "this session's sub-agents, their traffic, cancel and pause"
                           :to (fn [_ _] {:screen "agents"})})

(defn tree
  ```The roster `rows` of root `root` in tree order, each with its :depth: the
  root first, then each agent's children (oldest first) under it.```
  [rows root]
  (def out @[])
  (def by-parent (group-by |($ :parent) (filter |(not= ($ :id) root) rows)))
  (var walk nil)
  (set walk (fn [row depth]
              (array/push out (merge row {:depth depth}))
              (each c (get by-parent (row :id) []) (walk c (inc depth)))))
  (walk (or (find |(= ($ :id) root) rows) {:id root :status "active"}) 0)
  out)

(defn fold-feed
  ```Fold one feed event into the app: a `runtime/roster` payload of the
  attached session's root replaces its rows, a `runtime/traffic` entry of it
  joins its traffic (the newest kept).```
  [app topic d]
  (when (= (d :root) (app :sid))
    (case topic
      "runtime/roster" (put app :roster (d :rows))
      "runtime/traffic" (put app :traffic [;(take -50 (or (app :traffic) [])) d])
      nil)))

(defn- name-of [rows id]
  (or (get (find |(= ($ :id) id) rows) :name) id))

(screens/register "agents"
  (fn [app _]
    (def root (app :sid))
    (screens/call app "runtime.roster" {:root root} {:screen "agents" :what :roster})
    (screens/call app "runtime.traffic" {:root root} {:screen "agents" :what :traffic})
    (screens/call app "agent_messages" {} {:screen "agents" :what :paused})
    @{:selected 0 :message nil
      :render
      (fn agents-render [self app w h]
        (def rows (tree (or (app :roster) []) root))
        (def running (count |(= ($ :status) "running") rows))
        (def out @[@[["Agents" :accent-bold] [(string "  " running " running") :dim]
                     ;(if (app :messages-paused) [[" · messages paused" :warning]] [])]])
        (when-let [n (get-in app [:incident :notice])]
          (each row (width/wrap-line [[(string "⚠ " (width/clean (n :text)) " " incident-notices/pointer) :warning]] (dec w))
            (array/push out @[[" " nil] ;row])))
        (eachp [i r] rows
          (def on (= i (self :selected)))
          (array/push out (width/truncate-line
                            @[[(if on "› " "  ") :accent] [(string/repeat "  " (r :depth)) nil]
                              ["● " (case (r :status) "running" :success "active" :accent "failed" :error
                                      "cancelled" :warning "interrupted" :warning :dim)]
                              [(width/clean (string (or (r :name) (r :id)))) (if on :accent-bold :text)]
                              [(string "  " (r :status)) :dim]
                              ;(if (r :task) [[(string "  " (width/clean (r :task))) :text]] [])]
                            w)))
        (def sel (get rows (self :selected)))
        # The selected agent's outcome, once it settled.
        (when-let [e (get sel :error)] (array/push out (width/truncate-line @[["  ✖ " :error] [(width/clean e) :error]] w)))
        (when-let [r (get sel :result)] (array/push out (width/truncate-line @[["  → " :success] [(width/clean (string r)) :text]] w)))
        (def traffic (filter |(or (nil? sel) (= (sel :id) root) (= ($ :from) (sel :id)) (= ($ :to) (sel :id)))
                             (or (app :traffic) [])))
        (unless (empty? traffic)
          (array/push out @[["Traffic" :md-bold]])
          (def all-rows (or (app :roster) []))
          (each t (take (- traffic-rows) traffic)
            (array/push out (width/truncate-line
                              @[["  " nil] [(string (name-of all-rows (t :from)) " → " (name-of all-rows (t :to))) :accent]
                                ;(if (t :progress) [[" (progress)" :dim]] [])
                                [(string "  " (width/clean (first (string/split "\n" (or (t :text) ""))))) :text]]
                              w))))
        (when-let [m (self :message)] (array/push out @[[m :warning]]))
        (array/push out @[[(string "↑↓ move · c cancel · p " (if (app :messages-paused) "resume" "pause")
                                   " messages · Esc close") :dim]])
        (if (> (length out) h) (array/slice out 0 h) out))
      :reply
      (fn agents-reply [self app tag ok r]
        (if (not ok)
          (put self :message (string "✖ " r))
          (case (tag :what)
            :roster (put app :roster r)
            :traffic (put app :traffic r)
            :paused (put app :messages-paused (r :paused))
            :cancel (put self :message (string (or (r :name) (r :id)) " " (r :status))))))
      :key
      (fn agents-key [self app k]
        (def km (app :keymap))
        (def rows (tree (or (app :roster) []) root))
        (cond
          (kb/bound? km "tui.select.cancel" k)
          (if (and (app :incident) (incident-notices/dismiss (app :incident)))
            (put self :message "Incident notice dismissed")
            :close)
          (kb/bound? km "tui.select.up" k) (put self :selected (max 0 (dec (self :selected))))
          (kb/bound? km "tui.select.down" k) (put self :selected (min (max 0 (dec (length rows))) (inc (self :selected))))
          (= k "c") (let [r (get rows (self :selected))]
                      (if (or (nil? r) (= (r :id) root))
                        (put self :message "select a sub-agent to cancel")
                        (screens/call app "session.cancel_child" {:childId (r :id)} {:screen "agents" :what :cancel})))
          (= k "p") (screens/call app (if (app :messages-paused) "agent_messages.resume" "agent_messages.pause") {}
                                  {:screen "agents" :what :paused})
          nil))}))
