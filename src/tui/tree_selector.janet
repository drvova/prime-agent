# The session tree, /tree (pa-tui `tree_selector.rs`, `tree_list.rs`,
# `tree_display.rs`), and the fork selector, /fork
# (`user_message_selector.rs`).
#
# /tree lists every entry of the session's transcript (`session.tree`) as a
# tree: a chain of entries stays in one column, a branch point's children
# hang under ├─ and └─ with a │ gutter while a branch continues. Entries on
# the path to the session's leaf are marked •, the leaf "(current)". The
# filter (opened on the treeFilterMode setting) shows: default (no settings
# entries and no tool-only assistant messages), no-tools (and no tool
# results), user-only, labeled-only, all; an entry the filter hides passes
# its children to its nearest shown ancestor. Typing searches the entries'
# text and labels. Enter moves the session there (`session.navigate_tree`):
# a user message is re-entered (the leaf goes to its parent and its text
# comes back to the editor), any other entry becomes the leaf; the chat is
# then read again from the session's snapshot.
#
# /fork lists the session's user messages (`session.fork_messages`), the
# newest selected; Enter continues in a new session holding the
# conversation before that message (`session.fork` with its entryId), its
# text back in the editor.
#
# The `tree` and `fork` features' outcomes are counted on `tui exit`.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./editor :as editor)
(import ./screens :as screens)

(kb/define "app.session.tree" [] "Open the session tree")
(kb/define "app.session.fork" [] "Fork the session at one of its messages")
(kb/define "app.tree.filter.default" ["ctrl+d"] "Tree filter: default view")
(kb/define "app.tree.filter.noTools" ["ctrl+t"] "Tree filter: hide tool results")
(kb/define "app.tree.filter.userOnly" ["ctrl+u"] "Tree filter: user messages only")
(kb/define "app.tree.filter.labeledOnly" ["ctrl+l"] "Tree filter: labeled entries only")
(kb/define "app.tree.filter.all" ["ctrl+a"] "Tree filter: show all entries")
(kb/define "app.tree.filter.cycleForward" ["ctrl+o"] "Tree filter: cycle forward")
(kb/define "app.tree.filter.cycleBackward" ["shift+ctrl+o"] "Tree filter: cycle backward")

(def modes "The filter modes, in the order the cycle keys step them." ["default" "no-tools" "user-only" "labeled-only" "all"])

(def- mode-keys
  {"app.tree.filter.default" "default" "app.tree.filter.noTools" "no-tools" "app.tree.filter.userOnly" "user-only"
   "app.tree.filter.labeledOnly" "labeled-only" "app.tree.filter.all" "all"})

(defn flatten
  ```The tree's display rows [{:node :prefix :active}] for nodes `nodes` (file
  order) with leaf `leaf`, filter `mode` and search `query`. Walks the tree
  with a stack of its own, so a long session never deepens the call stack.```
  [nodes leaf mode query]
  (def by-id (tabseq [n :in nodes] (n :id) n))
  (def active @{})
  (var at (by-id leaf))
  (while (and at (not (active (at :id))))
    (put active (at :id) true)
    (set at (by-id (at :parentId))))
  (def q (string/ascii-lower query))
  (def shown (tabseq [n :in nodes
                      :when (and (case mode
                                   "all" true
                                   "user-only" (= (n :kind) "user")
                                   "labeled-only" (truthy? (n :label))
                                   "no-tools" (not (index-of (n :kind) ["model" "thinking" "title" "label" "call" "tool"]))
                                   (not (index-of (n :kind) ["model" "thinking" "title" "label" "call"])))
                                 (or (empty? q) (string/find q (string/ascii-lower (string (n :text) " " (or (n :label) ""))))))]
               (n :id) true))
  (defn shown-parent [n]
    (var p (by-id (n :parentId)))
    (def seen @{})
    (while (and p (not (shown (p :id))) (not (seen (p :id))))
      (put seen (p :id) true)
      (set p (by-id (p :parentId))))
    (when (and p (shown (p :id))) (p :id)))
  (def children @{})
  (each n nodes
    (when (shown (n :id))
      (def k (or (shown-parent n) :root))
      (put children k (array/push (get children k @[]) n))))
  (def out @[])
  # Each stack item: [node gutter connector].
  (def stack @[])
  (defn push-children [cs gutter]
    (def many (> (length cs) 1))
    (loop [i :down-to [(dec (length cs)) 0]]
      (array/push stack [(cs i) gutter (cond (not many) "" (= i (dec (length cs))) "└─ " "├─ ")])))
  (push-children (get children :root @[]) "")
  (while (not (empty? stack))
    (def [n gutter connector] (array/pop stack))
    (array/push out {:node n :prefix (string gutter connector) :active (truthy? (active (n :id)))})
    (push-children (get children (n :id) @[])
                   (string gutter (case connector "├─ " "│  " "└─ " "   " ""))))
  out)

(defn make
  "A selector over tree answer `t` (session.tree)."
  [t]
  (def v @{:nodes (t :nodes) :leaf (t :leaf) :mode (if (index-of (t :filterMode) modes) (t :filterMode) "default")
           :query "" :selected 0})
  (def rows (flatten (v :nodes) (v :leaf) (v :mode) ""))
  (put v :selected (or (find-index |(= (get-in $ [:node :id]) (v :leaf)) rows)
                       (last (keep |(when (($ 1) :active) ($ 0)) (pairs rows)))
                       (max 0 (dec (length rows)))))
  v)

(defn rows-of "Selector `v`'s display rows." [v] (flatten (v :nodes) (v :leaf) (v :mode) (v :query)))

(defn apply-key
  "One key on selector `v`: :close, [:navigate entry-id], or nil."
  [v km k]
  (def rows (rows-of v))
  (def n (length rows))
  # A filter change keeps the selected entry when it still shows.
  (defn set-mode [m]
    (def id (get-in rows [(v :selected) :node :id]))
    (put v :mode m)
    (def now (rows-of v))
    (put v :selected (or (find-index |(= (get-in $ [:node :id]) id) now) (max 0 (min (v :selected) (dec (length now))))))
    nil)
  (def filter-id (find |(kb/bound? km $ k) (keys mode-keys)))
  (cond
    (kb/bound? km "tui.select.cancel" k) (if (empty? (v :query)) :close (do (put v :query "") (set-mode (v :mode))))
    (kb/bound? km "tui.select.confirm" k) (when-let [r (get rows (v :selected))] [:navigate (get-in r [:node :id])])
    filter-id (set-mode (mode-keys filter-id))
    (kb/bound? km "app.tree.filter.cycleForward" k) (set-mode (modes (mod (inc (index-of (v :mode) modes)) (length modes))))
    (kb/bound? km "app.tree.filter.cycleBackward" k) (set-mode (modes (mod (dec (index-of (v :mode) modes)) (length modes))))
    (kb/bound? km "tui.select.up" k) (do (when (pos? n) (put v :selected (mod (dec (v :selected)) n))) nil)
    (kb/bound? km "tui.select.down" k) (do (when (pos? n) (put v :selected (mod (inc (v :selected)) n))) nil)
    (kb/bound? km "tui.select.pageUp" k) (do (put v :selected (max 0 (- (v :selected) 8))) nil)
    (kb/bound? km "tui.select.pageDown" k) (do (put v :selected (max 0 (min (dec n) (+ (v :selected) 8)))) nil)
    (= k "backspace") (do (put v :query (string/slice (v :query) 0 (max 0 (dec (length (v :query)))))) (put v :selected 0) nil)
    (and (string? k) (= 1 (length (width/graphemes k)))) (do (put v :query (string (v :query) k)) (put v :selected 0) nil)))

(def- kind-roles {"user" :accent "assistant" :success "call" :muted "tool" :muted "branch_summary" :warning})

(defn render
  "Selector `v`'s lines at `w` x `h`."
  [v app w h]
  (def rows (rows-of v))
  (def out @[[["Session tree" :accent-bold] [(string "  filter: " (v :mode)) :dim]
              ;(if (empty? (v :query)) [["  type to search" :dim]] [["  " nil] [(v :query) :text]])]])
  (def room (max 1 (- h 2)))
  (def start (screens/window-start (length rows) (v :selected) room))
  (if (empty? rows)
    (array/push out [["  no entry shows under this filter" :dim]])
    (for i start (min (length rows) (+ start room))
      (def r (rows i))
      (def nd (r :node))
      (def on (= i (v :selected)))
      (array/push out (width/truncate-line
                        [[(if on "› " "  ") :accent] [(r :prefix) :border]
                         [(if (r :active) "• " "  ") :accent]
                         ;(if (nd :label) [[(string "[" (width/clean (nd :label)) "] ") :warning]] [])
                         ;(case (nd :kind)
                            "user" [["user: " :accent]]
                            "assistant" [["assistant: " :success]]
                            [])
                         [(width/clean (nd :text)) (if on :accent-bold (get kind-roles (nd :kind) :text))]
                         ;(if (= (nd :id) (v :leaf)) [[" (current)" :dim]] [])]
                        w))))
  (array/push out (screens/footer app w [["move" "tui.select.up"] ["go there" "tui.select.confirm"]
                                         ["filter" "app.tree.filter.cycleForward"] ["close" "tui.select.cancel"]]))
  out)

(defn- after-move
  "The session moved to another point of its tree or a new session: follow `sid` and put `text` in the editor."
  [app sid text]
  (screens/switch-to app sid)
  (when (and text (not (empty? text))) (editor/set-text (app :editor) text)))

(screens/register "tree"
  (fn [app _]
    (def s @{:view nil :error nil :moved false})
    (screens/count-use app :feature_tree_initiated_count)
    (screens/call app "session.tree" {}
                  (fn [app ok r] (if ok (put s :view (make r)) (put s :error (string r)))))
    (merge-into s
      {:render (fn [self app w h]
                 (if (self :view)
                   (render (self :view) app w h)
                   @[[["Session tree" :accent-bold]]
                     (if (self :error) [[(string "  " (self :error)) :error]] [["  loading…" :dim]])]))
       :key (fn [self app k]
              (if-let [v (self :view)]
                (match (apply-key v (app :keymap) k)
                  :close :close
                  [:navigate id]
                  (do
                    (put self :moved true)
                    (screens/call app "session.navigate_tree" {:targetId id}
                                  (fn [app ok r]
                                    (if ok
                                      (do (screens/count-use app :feature_tree_completed_count)
                                        (after-move app (app :sid) (r :editorText)))
                                      (do (screens/count-use app :feature_tree_failed_count)
                                        (screens/notice app (string "error: " r) :error)))))
                    :close)
                  _ nil)
                (when (kb/bound? (app :keymap) "tui.select.cancel" k) :close)))
       :on-close (fn [self app] (unless (self :moved) (screens/count-use app :feature_tree_canceled_count)))})))

(screens/register "fork"
  (fn [app _]
    (def s @{:forked false})
    (screens/count-use app :feature_fork_initiated_count)
    (screens/call app "session.fork_messages" {}
                  (fn [app ok r]
                    (cond
                      (not ok) (put s :error (string r))
                      (empty? (r :messages)) (put s :error "no message to fork from")
                      (let [items (map |{:label (string/replace-all "\n" " " ($ :text)) :entry ($ :entryId)} (r :messages))
                            p (screens/picker
                                {:title "Fork from a message"
                                 :items items
                                 :on-pick (fn [app item]
                                            (put s :forked true)
                                            (screens/call app "session.fork" {:entryId (item :entry) :position "before"}
                                                          (fn [app ok r]
                                                            (if ok
                                                              (do (screens/count-use app :feature_fork_completed_count)
                                                                (after-move app (r :id) (r :selectedText)))
                                                              (do (screens/count-use app :feature_fork_failed_count)
                                                                (screens/notice app (string "error: " r) :error))))))})]
                        (put p :selected (dec (length items)))
                        (merge-into s p)))))
    (merge-into s
      {:render (fn [self app w h]
                 @[[["Fork from a message" :accent-bold]]
                   (if (self :error) [[(string "  " (self :error)) :error]] [["  loading…" :dim]])])
       :key (fn [self app k] (when (kb/bound? (app :keymap) "tui.select.cancel" k) :close))
       :on-close (fn [self app] (unless (self :forked) (screens/count-use app :feature_fork_canceled_count)))})))

(commands/define "tree" {:usage "/tree" :doc "move to another point of the session's tree"
                         :to (fn [_ _] {:screen "tree"})})
(commands/define "fork" {:usage "/fork" :doc "continue in a new session from before one of your messages"
                         :to (fn [_ _] {:screen "fork"})})

(put screens/actions "app.session.tree"
     (fn [app] (when (and (app :connected) (editor/empty-text? (app :editor))) (screens/open app "tree") true)))
(put screens/actions "app.session.fork"
     (fn [app] (when (and (app :connected) (editor/empty-text? (app :editor))) (screens/open app "fork") true)))
