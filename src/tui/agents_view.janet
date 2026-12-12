# The agents view (pa-tui `agents_view.rs`, `agents_view/traffic.rs`,
# `reply.rs`, `rename.rs`, `delete.rs`, `agents_view_search.rs`): the
# attached session's family and the saved-session catalog in one list,
# opened by `/agents` or its key (`app.subagents.focus`).
#
# The family renders from the runtime's live-only feeds, which the app
# follows once attached: `runtime/roster` ({:root :rows}, the root's row and
# its descendants' ledger rows each time one changes) and `runtime/traffic`
# (each message between a parent and a child); opening the view reads both
# (`runtime.roster`, `runtime.traffic`), whether agent messages are paused
# (`agent_messages`) and the saved catalog (`sessions.summaries`). The Saved
# section lists the catalog's other sessions, this folder's (the folder key
# shows every folder's), newest activity first.
#
#   Agents  2 running · messages paused  search: fix
#   › ● session_ab       active
#       ● helper         running   fix the parser
#   Saved  this folder · 1
#     ● old chat                       3 msgs  2026-12-01 10:00
#   Traffic
#     helper → session_ab  halfway
#   Enter open · → drill in · Space reply · …
#
# Keys: Up/Down select; typing searches the rows (name, id and folder, every
# word matching; Backspace edits, Esc clears it, then closes); a query
# starting with `?` also matches inside each session's conversation (the
# daemon's `sessions.search_text`, the newest query's answer applied; a row
# found there shows its count, `3 matches`); Enter opens the
# selected session (the TUI follows it); the open key (Right) scopes the
# family to the selected agent's subtree and the back key (Left) returns; the
# reply key (Space) types a prompt to the selected session (a saved one is
# opened first), where `/name <name>` renames it and `/kill` stops its
# runtime (it stays resumable); the rename key renames in place; the delete
# key cancels a sub-agent or, after a y/n, deletes a saved session (never the
# one this window follows); the pause key pauses or resumes the agent
# messages delivered to the session (`agent_messages.pause`/`.resume`); the
# new key (Ctrl+N) starts a session in this window's folder on its model and
# follows it; in a scope it is started under the scope's agent (`session.create
# {parent}`: its header names the agent's transcript as its parent), and the
# scope lists the saved sessions started under it.
# The traffic shown is the selected agent's (every agent's on the root row),
# newest last; in a scope the traffic key (`m`, with an empty search) hides
# or shows it. The expand key (Alt+Right) folds or unfolds the selected
# agent's sub-agents (its row then says how many are hidden), and the
# program key (Ctrl+O) shows or hides, above them, the code of the cells
# that spawned them (the roster row's `spawnCode`; unfolding them first).
# Each of the three reports one agents-view action.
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
(import ./new_session :as new-session)
(import ./incident_notices :as incident-notices)

(def traffic-rows "The traffic entries the view shows." 6)

(kb/define "app.subagents.focus" ["alt+a"] "Open the agents view")
(kb/define "app.agents.open" ["right"] "Agents view: drill into the selected agent")
(kb/define "app.agents.back" ["left"] "Agents view: return to the parent agent scope")
(kb/define "app.agents.reply" ["space"] "Agents view: reply to the selected session")
(kb/define "app.agents.rename" ["ctrl+r"] "Agents view: rename the selected session")
(kb/define "app.agents.delete" ["ctrl+x"] "Agents view: stop the selected agent or delete a saved session")
(kb/define "app.agents.folderScope" ["tab"] "Agents view: this folder's saved sessions or every folder's")
(kb/define "app.agents.pauseMessages" ["alt+p"] "Agents view: pause or resume agent messages")
(kb/define "app.agents.new" ["ctrl+n"] "Agents view: start a new session")
(kb/define "app.agents.expand" ["alt+right"] "Expand or collapse selected agent subagents")
(kb/define "app.agents.program" ["ctrl+o"] "Show the program that spawned subagents")
(kb/define "app.agents.traffic" ["m"] "Show or hide the scoped agents view's message traffic pane")

(commands/define "agents" {:usage "/agents" :doc "this session's sub-agents and the saved sessions: open, reply, rename, delete"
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

(defn saved-title
  "A saved row's title: its name, else its first message on one line, else its id."
  [row]
  (def name (string/trim (or (row :sessionName) "")))
  (def first-message (string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\n" " " (or (row :firstMessage) "")))) " "))
  (cond (not (empty? name)) name (not (empty? first-message)) first-message (row :id)))

(defn matches?
  "Whether every word of `query` is in one of `fields` (case ignored)."
  [query fields]
  (def hay (string/ascii-lower (string/join (map |(string (or $ "")) fields) " ")))
  (all |(string/find $ hay) (filter |(not (empty? $)) (string/split " " (string/ascii-lower query)))))

(defn transcript-needle
  ```The conversation text a query opts into with its `?` prefix (pa-tui
  `content_search.rs`), or nil for a plain, empty or `re:` query.```
  [query]
  (def q (string/trim query))
  (when (string/has-prefix? "?" q)
    (def rest (string/trim (string/slice q 1)))
    (unless (or (empty? rest) (string/has-prefix? "re:" rest)) rest)))

(def content-search-debounce
  "How long a `?` query rests before the conversations are searched (pa-tui's CONTENT_SEARCH_DEBOUNCE)."
  0.15)

(defn- search-content
  ```A query edit: the last conversation answer drops, and a `?` query that
  rests for `content-search-debounce` asks the daemon to search the
  conversations; only the newest query's answer lands.```
  [self app]
  (put self :hits @{})
  (def generation (inc (get self :generation 0)))
  (put self :generation generation)
  (when (transcript-needle (self :query))
    (screens/later app content-search-debounce
                   (fn [app]
                     (when-let [_ (= (self :generation) generation)
                                needle (transcript-needle (self :query))]
                       (screens/call app "sessions.search_text" {:text needle}
                                     {:screen "agents" :what :content :generation (self :generation)}))))))

(defn rows
  ```The view's rows: the family under the scope's root (each {:kind :family
  :id :title :depth :row}), then, unscoped, the saved sessions the family
  does not hold (each {:kind :saved :id :title :row}), in the folder scope,
  every row matching the query (the `?` prefix is not search text; a row
  the conversation search found matches too).```
  [self app]
  (def root (app :sid))
  (def scope (last (self :scopes)))
  (def roster (or (app :roster) []))
  (def family (tree roster root))
  (def scoped (if scope
                (let [at (or (find-index |(= ($ :id) scope) family) 0)
                      base ((family at) :depth)]
                  # The scope's row and every row under it, up to the next row at
                  # its depth, the scope's row at depth 0.
                  (def out @[(merge (family at) {:depth 0})])
                  (loop [r :in (array/slice family (inc at)) :while (> (r :depth) base)]
                    (array/push out (merge r {:depth (- (r :depth) base)})))
                  out)
                family))
  # A folded agent's descendants are hidden (the rows under it deeper than it).
  (def folded (get self :folded {}))
  (var hide-below nil)
  (def shown (seq [r :in scoped
                   :when (do (when (and hide-below (<= (r :depth) hide-below)) (set hide-below nil)) (nil? hide-below))]
               (when (folded (r :id)) (set hide-below (r :depth)))
               r))
  (def q (let [t (string/trim (self :query))] (if (string/has-prefix? "?" t) (string/slice t 1) t)))
  (def hits (get self :hits {}))
  (def held (tabseq [r :in roster] (r :id) true))
  (put held root true)
  [;(seq [r :in shown :when (or (hits (r :id)) (matches? q [(r :name) (r :id) (r :task)]))]
      {:kind :family :id (r :id) :title (string (or (r :name) (r :id))) :depth (r :depth) :row r})
   ;(if scope
      # Scoped: the saved sessions started under the scope's agent (their
      # header names its transcript as their parent), in any folder.
      (let [path (get (find |(= ($ :id) scope) (or (self :saved) [])) :path)]
        (seq [r :in (or (self :saved) [])
              :when (and path (= (r :parentSessionPath) path) (not (held (r :id))))
              :when (or (hits (r :id)) (matches? q [(saved-title r) (r :id) (r :cwd)]))]
          {:kind :saved :id (r :id) :title (saved-title r) :row r}))
      (seq [r :in (or (self :saved) [])
            :when (not (held (r :id)))
            :when (or (= (self :folder) :all) (= (r :cwd) (get-in app [:info :cwd])))
            :when (or (hits (r :id)) (matches? q [(saved-title r) (r :id) (r :cwd)]))]
        {:kind :saved :id (r :id) :title (saved-title r) :row r}))])

(defn- load-saved [app]
  (screens/call app "sessions.summaries" {} {:screen "agents" :what :saved}))


(screens/register "agents"
  (fn [app _]
    (def root (app :sid))
    (screens/call app "runtime.roster" {:root root} {:screen "agents" :what :roster})
    (screens/call app "runtime.traffic" {:root root} {:screen "agents" :what :traffic})
    (screens/call app "agent_messages" {} {:screen "agents" :what :paused})
    (load-saved app)
    @{:selected 0 :message nil :query "" :folder :folder :scopes @[] :mode :list :input "" :target nil :saved nil
      :folded @{} :program @{} :traffic-hidden false
      :render
      (fn agents-render [self app w h]
        (def all (rows self app))
        (def family (filter |(= ($ :kind) :family) all))
        (def saved (filter |(= ($ :kind) :saved) all))
        (def running (count |(= (get-in $ [:row :status]) "running") family))
        (def out @[@[["Agents" :accent-bold] [(string "  " running " running") :dim]
                     ;(if (app :messages-paused) [[" · messages paused" :warning]] [])
                     ;(if-let [s (last (self :scopes))] [[(string "  scope: " (width/clean s)) :accent]] [])
                     ;(if (empty? (self :query)) [] [["  search: " :dim] [(self :query) :text]])]])
        (when-let [n (get-in app [:incident :notice])]
          (each row (width/wrap-line [[(string "⚠ " (width/clean (n :text)) " " incident-notices/pointer) :warning]] (dec w))
            (array/push out @[[" " nil] ;row])))
        (defn row-line [i e]
          (def on (= i (self :selected)))
          (def r (e :row))
          (if (= (e :kind) :family)
            (width/truncate-line
              @[[(if on "› " "  ") :accent] [(string/repeat "  " (e :depth)) nil]
                ["● " (case (r :status) "running" :success "active" :accent "failed" :error
                        "cancelled" :warning "interrupted" :warning :dim)]
                [(width/clean (e :title)) (if on :accent-bold :text)]
                [(string "  " (r :status)) :dim]
                ;(if (get-in self [:folded (r :id)])
                   (let [n (count |(= ($ :parent) (r :id)) (or (app :roster) []))]
                     [[(string "  ▸ " n (if (= n 1) " sub-agent" " sub-agents") " hidden") :dim]])
                   [])
                ;(if-let [n (get-in self [:hits (r :id)])] [[(string "  " n (if (= n 1) " match" " matches")) :accent]] [])
                ;(if (r :task) [[(string "  " (width/clean (r :task))) :text]] [])]
              w)
            (screens/spread w
                            [[(if on "› " "  ") :accent]
                             [(cond (= (r :activity) "working") "◆ " (r :open) "● " "  ")
                              (if (= (r :activity) "working") :warning :success)]
                             [(width/clean (e :title)) (if on :accent-bold :text)]
                             ;(if (= (self :folder) :all) [["  " nil] [(width/clean (or (r :cwd) "")) :muted]] [])]
                            [;(if-let [n (get-in self [:hits (r :id)])]
                                [[(string n (if (= n 1) " match  " " matches  ")) :accent]] [])
                             [(string (or (r :messageCount) 0) " msgs  "
                                      (let [iso (r :modified)]
                                        (if (and (string? iso) (>= (length iso) 16))
                                          (string (string/slice iso 0 10) " " (string/slice iso 11 16))
                                          "")))
                              :dim]])))
        (eachp [i e] family
          (array/push out (row-line i e))
          # The programs that spawned a shown parent's children, each once.
          (when (get-in self [:program (e :id)])
            (each code (distinct (keep |(when (= ($ :parent) (e :id)) ($ :spawnCode)) (or (app :roster) [])))
              (each l (take 8 (string/split "\n" code))
                (array/push out (width/truncate-line @[[(string/repeat "  " (+ 2 (e :depth))) nil] ["│ " :muted] [(width/clean l) :dim]] w))))))
        (unless (last (self :scopes))
          (array/push out @[["Saved" :md-bold]
                            [(string "  " (if (= (self :folder) :folder) "this folder" "every folder") " · "
                                     (if (self :saved) (length saved) "loading…")) :dim]])
          (eachp [i e] saved (array/push out (row-line (+ i (length family)) e))))
        (def sel (get all (self :selected)))
        (when (= (get sel :kind) :family)
          (def r (sel :row))
          # The selected agent's outcome, once it settled.
          (when-let [e (get r :error)] (array/push out (width/truncate-line @[["  ✖ " :error] [(width/clean e) :error]] w)))
          (when-let [x (get r :result)] (array/push out (width/truncate-line @[["  → " :success] [(width/clean (string x)) :text]] w)))
          (def traffic (filter |(or (= (r :id) root) (= ($ :from) (r :id)) (= ($ :to) (r :id)))
                               (or (app :traffic) [])))
          (unless (or (empty? traffic) (and (self :traffic-hidden) (last (self :scopes))))
            (array/push out @[["Traffic" :md-bold]])
            (def roster (or (app :roster) []))
            (defn name-of [id] (or (get (find |(= ($ :id) id) roster) :name) id))
            (each t (take (- traffic-rows) traffic)
              (array/push out (width/truncate-line
                                @[["  " nil] [(string (name-of (t :from)) " → " (name-of (t :to))) :accent]
                                  ;(if (t :progress) [[" (progress)" :dim]] [])
                                  [(string "  " (width/clean (first (string/split "\n" (or (t :text) ""))))) :text]]
                                w)))))
        (def last-line
          (case (self :mode)
            :rename @[["Rename: " :accent] [(self :input) :text] ["▏" :accent]]
            :reply @[[(string "Reply to " (width/clean (get-in self [:target :title] "")) ": ") :accent]
                     [(self :input) :text] ["▏" :accent]]
            :delete @[[(string "Delete \"" (width/clean (get-in self [:target :title] "")) "\"? y/n") :warning]]
            (if-let [m (self :message)]
              @[[m :warning]]
              (screens/footer app w [["open" "tui.select.confirm"] ["drill in" "app.agents.open"]
                                     ;(if (empty? (self :scopes)) [] [["back" "app.agents.back"]
                                                                      [(if (self :traffic-hidden) "show traffic" "hide traffic") "app.agents.traffic"]])
                                     ["reply" "app.agents.reply"] ["rename" "app.agents.rename"]
                                     ["stop/delete" "app.agents.delete"] ["folders" "app.agents.folderScope"]
                                     [(if (app :messages-paused) "resume messages" "pause messages") "app.agents.pauseMessages"]
                                     ["close" "tui.select.cancel"]]))))
        # The last line stays on screen: rows give way first.
        (array/push (if (>= (length out) h) (array/slice out 0 (max 0 (dec h))) out) last-line))
      :reply
      (fn agents-reply [self app tag ok r]
        (if (not ok)
          (put self :message (string "✖ " r))
          (case (tag :what)
            :roster (put app :roster r)
            :traffic (put app :traffic r)
            :paused (put app :messages-paused (r :paused))
            :saved (put self :saved (r :sessions))
            :content (when (= (tag :generation) (self :generation))
                       (put self :hits (tabseq [h :in (r :hits)] (h :id) (h :count)))
                       # One adoption action per view run that found conversation matches.
                       (when (and (not (empty? (r :hits))) (not (self :content-counted)))
                         (put self :content-counted true)
                         (screens/count-use app :tui_agents_action_count)))
            :cancel (put self :message (string (or (r :name) (r :id)) " " (r :status)))
            :renamed (do (when (= (r :session) (app :sid)) (put-in app [:status :name] (r :name)))
                       (put self :message (string "renamed to " (r :name)))
                       (load-saved app))
            :deleted (do (put self :message (if (r :trash) "moved to the trash" "deleted")) (load-saved app))
            :killed (do (put self :message (string (tag :title) " stopped; it stays resumable")) (load-saved app))
            :replied (do (put self :message (string "sent to " (tag :title))) (load-saved app)))))
      :key
      (fn agents-key [self app k]
        (def km (app :keymap))
        (def all (rows self app))
        (def row (get all (self :selected)))
        (def typed? (and (string? k) (= 1 (length (width/graphemes k))) (not (kb/bound? km "app.agents.reply" k))))
        (unless (= (self :mode) :list) (put self :message nil))
        (case (self :mode)
          :rename
          (cond
            (kb/bound? km "tui.select.cancel" k) (put self :mode :list)
            (kb/bound? km "tui.select.confirm" k)
            (do (put self :mode :list)
              (def name (string/trim (self :input)))
              (unless (empty? name)
                (screens/call app "session.rename" {:id (get-in self [:target :id]) :name name}
                              {:screen "agents" :what :renamed})))
            (= k "backspace") (put self :input (string/slice (self :input) 0 (max 0 (dec (length (self :input))))))
            (and (string? k) (= 1 (length (width/graphemes k)))) (put self :input (string (self :input) k)))
          :reply
          (cond
            (kb/bound? km "tui.select.cancel" k) (put self :mode :list)
            (kb/bound? km "tui.select.confirm" k)
            (do (put self :mode :list)
              (def text (string/trim (self :input)))
              # `/name <name>` renames the session, `/kill` stops its runtime,
              # anything else is a prompt to it (a session the daemon does
              # not hold is opened first).
              (def row (self :target))
              (def id (get row :id))
              (def name (get (peg/match ~(* "/name" (some " ") (<- (any 1))) text) 0))
              (cond
                (empty? text) nil
                name (screens/call app "session.rename" {:id id :name name} {:screen "agents" :what :renamed})
                (= text "/kill") (if (= id (app :sid))
                                   (put self :message "this window's session is stopped with /quit, not from here")
                                   (screens/call app "session.stop" {:id id} {:screen "agents" :what :killed :title (row :title)}))
                (let [send |(screens/call $ "session.prompt" {:id id :text text :kind "follow-up"}
                                          {:screen "agents" :what :replied :title (row :title)})]
                  (if (or (= (row :kind) :family) (get-in row [:row :open]))
                    (send app)
                    (screens/call app "session.open" {:id id :env (get-in app [:info :env] {})}
                                  (fn [app ok r]
                                    (if ok (send app)
                                      (when-let [s (screens/named app "agents")] (put s :message (string "✖ " r))))))))))
            (= k "backspace") (put self :input (string/slice (self :input) 0 (max 0 (dec (length (self :input))))))
            (and (string? k) (= 1 (length (width/graphemes k)))) (put self :input (string (self :input) k)))
          :delete
          (do (put self :mode :list)
            (when (index-of k ["y" "Y"])
              (screens/call app "session.delete" {:id (get-in self [:target :id])} {:screen "agents" :what :deleted})))
          (do
            (put self :message nil)
            (cond
              (kb/bound? km "tui.select.cancel" k)
              (cond
                # Esc first dismisses the incident notice the view shows.
                (and (app :incident) (incident-notices/dismiss (app :incident))) (put self :message "Incident notice dismissed")
                (empty? (self :query)) :close
                (do (put self :query "") (put self :selected 0) (search-content self app)))
              # Before the list's down key, which Ctrl+N also is.
              (kb/bound? km "app.agents.new" k)
              (do (put self :message "starting a new session…")
                # In a scope, the new session is started under the scope's agent.
                (new-session/create app (last (self :scopes))
                                    (fn [app ok r]
                                      (if ok
                                        (do (screens/switch-to app (r :id))
                                          (when-let [s (screens/named app "agents")] (put s :message (string "started " (r :id)))))
                                        (when-let [s (screens/named app "agents")] (put s :message (string "✖ " r)))))))
              (kb/bound? km "tui.select.up" k) (put self :selected (max 0 (dec (self :selected))))
              (kb/bound? km "tui.select.down" k) (put self :selected (min (max 0 (dec (length all))) (inc (self :selected))))
              (kb/bound? km "tui.select.confirm" k)
              (when row
                (if (= (row :id) root) :close
                  (do (screens/count-use app :feature_agents_open_count) (screens/switch-to app (row :id)) :close)))
              (kb/bound? km "app.agents.open" k)
              (if (and (= (get row :kind) :family) (find |(= ($ :parent) (row :id)) (or (app :roster) [])))
                (do (array/push (self :scopes) (row :id)) (put self :selected 0)
                  (screens/count-use app :tui_scoped_agent_count))
                (put self :message "select an agent with sub-agents to drill into"))
              (kb/bound? km "app.agents.back" k)
              (when-let [s (array/pop (self :scopes))]
                # The scope left is selected again.
                (put self :selected (max 0 (find-index |(= ($ :id) s) (rows self app)))))
              (and (empty? (self :query)) (kb/bound? km "app.agents.expand" k))
              (if (and (= (get row :kind) :family) (find |(= ($ :parent) (row :id)) (or (app :roster) [])))
                (let [id (row :id)]
                  # Folding also hides the program, which shows inside the open list.
                  (if (get-in self [:folded id])
                    (put-in self [:folded id] nil)
                    (do (put-in self [:folded id] true) (put-in self [:program id] nil)))
                  (screens/count-use app :tui_agents_action_count))
                (put self :message "select an agent with sub-agents to expand"))
              (and (empty? (self :query)) (kb/bound? km "app.agents.program" k))
              (if (and (= (get row :kind) :family)
                       (find |(and (= ($ :parent) (row :id)) (not (empty? (string/trim (or ($ :spawnCode) ""))))) (or (app :roster) [])))
                (let [id (row :id)]
                  (put-in self [:folded id] nil)
                  (put-in self [:program id] (if (get-in self [:program id]) nil true))
                  (screens/count-use app :tui_agents_action_count))
                (put self :message "No program recorded for these subagents"))
              (and (empty? (self :query)) (last (self :scopes)) (kb/bound? km "app.agents.traffic" k))
              (do (put self :traffic-hidden (not (self :traffic-hidden)))
                (unless (self :traffic-hidden) (screens/count-use app :tui_agents_action_count)))
              (kb/bound? km "app.agents.reply" k)
              (when row (put self :target row) (put self :input "") (put self :mode :reply))
              (kb/bound? km "app.agents.rename" k)
              (when row (put self :target row) (put self :input (or (get-in row [:row :sessionName]) (get-in row [:row :name]) ""))
                (put self :mode :rename))
              (kb/bound? km "app.agents.delete" k)
              (cond
                (nil? row) nil
                (= (row :id) root) (put self :message "the session this window follows cannot be stopped or deleted from here")
                (= (row :kind) :family) (screens/call app "session.cancel_child" {:childId (row :id)} {:screen "agents" :what :cancel})
                (do (put self :target row) (put self :mode :delete)))
              (kb/bound? km "app.agents.folderScope" k)
              (do (put self :folder (if (= (self :folder) :folder) :all :folder)) (put self :selected 0))
              (kb/bound? km "app.agents.pauseMessages" k)
              (screens/call app (if (app :messages-paused) "agent_messages.resume" "agent_messages.pause") {}
                            {:screen "agents" :what :paused})
              (= k "backspace") (do (put self :query (string/slice (self :query) 0 (max 0 (dec (length (self :query))))))
                                  (put self :selected 0) (search-content self app))
              typed? (do (put self :query (string (self :query) k)) (put self :selected 0) (search-content self app))
              nil))))}))
