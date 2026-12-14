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
# text and labels. A branch's first entry (or a root with entries under it)
# folds: Ctrl+Left folds it (its connector shows ⊞, a root a ⊞ marker), or,
# on an entry that does not fold, moves up to the start of its branch
# segment; Ctrl+Right unfolds it or moves down to the next branch point.
# Shift+L edits the selected entry's label in an input under the tree
# (Enter saves it with `session.label`, an empty one removes it, Esc
# leaves it); Shift+T shows each label's time. Enter asks what to restore
# (code and conversation, the conversation only, or the code only), then,
# when the conversation moves, whether to summarize the branch it leaves (no
# summary, a summary, or one with a focus typed in); Esc steps back a
# question. The session moves there (`session.navigate_tree` with
# restoreFiles, filesOnly, summarize and customInstructions): a user message
# is re-entered (the leaf goes to its parent and its text comes back to the
# editor), any other entry becomes the leaf, a summary entry under it when
# one was asked for; the chat is then read again from the session's
# snapshot, and the files the move put back, removed or left alone (changed
# outside the session) are told in a notice.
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
(import ./notices :as notices)

(kb/define "app.session.tree" [] "Open the session tree")
(kb/define "app.session.fork" [] "Fork the session at one of its messages")
(kb/define "app.tree.foldOrUp" ["ctrl+left" "alt+left"] "Fold tree branch or move up")
(kb/define "app.tree.unfoldOrDown" ["ctrl+right" "alt+right"] "Unfold tree branch or move down")
(kb/define "app.tree.editLabel" ["shift+l"] "Edit tree label")
(kb/define "app.tree.toggleLabelTimestamp" ["shift+t"] "Toggle tree label timestamps")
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
  ```The tree's display rows [{:node :prefix :active :parent :kids :foldable
  :folded}] for nodes `nodes` (file order) with leaf `leaf`, filter `mode`,
  search `query` and the ids in table `folded` folded (their descendants
  left out). :parent is the nearest shown ancestor's id, :kids the shown
  children's ids. Walks the tree with a stack of its own, so a long session
  never deepens the call stack.```
  [nodes leaf mode query &opt folded]
  (default folded {})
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
  (def parent-of @{})
  (each n nodes
    (when (shown (n :id))
      (def k (or (shown-parent n) :root))
      (put parent-of (n :id) k)
      (put children k (array/push (get children k @[]) n))))
  # A root with children, or a branch point's child with children, folds.
  (defn foldable? [id]
    (and (not (empty? (get children id [])))
         (let [p (parent-of id)] (or (= p :root) (> (length (children p)) 1)))))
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
    (def id (n :id))
    (def p (parent-of id))
    (def fold (foldable? id))
    (array/push out {:node n :prefix (string gutter connector) :active (truthy? (active id))
                     :parent (when (not= p :root) p) :kids (map |($ :id) (get children id []))
                     :foldable fold :folded (truthy? (and fold (folded id)))})
    (unless (and fold (folded id))
      (push-children (get children id @[])
                     (string gutter (case connector "├─ " "│  " "└─ " "   " "")))))
  out)

(defn make
  "A selector over tree answer `t` (session.tree)."
  [t]
  (def v @{:nodes (t :nodes) :leaf (t :leaf) :mode (if (index-of (t :filterMode) modes) (t :filterMode) "default")
           :query "" :selected 0 :folded @{} :label-times false :label-edit nil})
  (def rows (flatten (v :nodes) (v :leaf) (v :mode) ""))
  (put v :selected (or (find-index |(= (get-in $ [:node :id]) (v :leaf)) rows)
                       (last (keep |(when (($ 1) :active) ($ 0)) (pairs rows)))
                       (max 0 (dec (length rows)))))
  v)

(defn rows-of "Selector `v`'s display rows." [v] (flatten (v :nodes) (v :leaf) (v :mode) (v :query) (v :folded)))

(defn set-label
  "Show label `label` (nil: none) on entry `id` of selector `v`, set at ISO time `at`."
  [v id label at]
  (put v :nodes (map |(if (= ($ :id) id) (merge $ {:label label :labelTime (when label at)}) $) (v :nodes))))

(defn- segment-start
  ```The row index fold-or-up (`dir` :up) or unfold-or-down (:down) moves to
  from row `at` of `rows`: up, the start of the branch segment above it
  (else the root); down, the first child of the next branch point (else the
  chain's end).```
  [rows at dir]
  (def pos (tabseq [[i r] :pairs rows] (get-in r [:node :id]) i))
  (def by-id (tabseq [r :in rows] (get-in r [:node :id]) r))
  (var cur (get-in rows [at :node :id]))
  (var result nil)
  (if (= dir :down)
    (while (nil? result)
      (def kids (get-in by-id [cur :kids] []))
      (cond
        (empty? kids) (set result (get pos cur at))
        (> (length kids) 1) (set result (get pos (kids 0) at))
        (set cur (kids 0))))
    (while (nil? result)
      (def p (get-in by-id [cur :parent]))
      (cond
        (nil? p) (set result (get pos cur at))
        (and (> (length (get-in by-id [p :kids] [])) 1) (< (get pos cur at) at)) (set result (pos cur))
        (set cur p))))
  result)

(def restore-choices "The rewind question's answers, in order." ["Restore code and conversation" "Restore conversation only" "Restore code only"])
(def summary-choices "The summary question's answers, in order." ["No summary" "Summarize" "Summarize with custom prompt"])

(defn apply-key
  ```One key on selector `v`: :close, [:navigate entry-id params] (the
  navigation's restoreFiles, filesOnly, summarize and customInstructions),
  [:label entry-id label], or nil.```
  [v km k]
  (def rows (rows-of v))
  (def n (length rows))
  # A filter change keeps the selected entry when it still shows.
  (defn set-mode [m]
    (def id (get-in rows [(v :selected) :node :id]))
    (put v :mode m)
    (table/clear (v :folded))
    (def now (rows-of v))
    (put v :selected (or (find-index |(= (get-in $ [:node :id]) id) now) (max 0 (min (v :selected) (dec (length now))))))
    nil)
  (def filter-id (find |(kb/bound? km $ k) (keys mode-keys)))
  (def sel (get rows (v :selected)))
  (def edit (v :label-edit))
  (def ask (v :ask))
  # A key typed into a one-line field (a label, a summary's focus).
  (defn type-into [field]
    (cond
      (and (dictionary? k) (k :paste)) (editor/paste field (k :paste))
      (and (string? k) (= 1 (length (width/graphemes k)))) (editor/insert field k)
      (string? k) (each id (get-in km [:by-key k] [])
                    (when (and (string/has-prefix? "tui.editor." id) (editor/act field id)) (break))))
    nil)
  (cond
    edit
    (cond
      (kb/bound? km "tui.select.confirm" k)
      (let [t (string/trim (editor/text (edit :field)))]
        (put v :label-edit nil)
        [:label (edit :id) (when (not (empty? t)) t)])
      (kb/bound? km "tui.select.cancel" k) (do (put v :label-edit nil) nil)
      (type-into (edit :field)))
    ask
    (let [stage (ask :stage)
          moves {:restoreFiles (= 0 (ask :scope)) :summarize false}
          r (cond
        (= stage :custom)
        (cond
          (kb/bound? km "tui.select.confirm" k)
          (let [t (string/trim (editor/text (ask :field)))]
            [:navigate (ask :id) (struct ;(kvs moves) :summarize true :customInstructions (when (not (empty? t)) t))])
          (kb/bound? km "tui.select.cancel" k) (do (put ask :stage :summarize) nil)
          (type-into (ask :field)))
        (kb/bound? km "tui.select.up" k) (do (put ask :choice (mod (dec (ask :choice)) 3)) nil)
        (kb/bound? km "tui.select.down" k) (do (put ask :choice (mod (inc (ask :choice)) 3)) nil)
        # Esc on the summary question goes back to the rewind question's answer.
        (kb/bound? km "tui.select.cancel" k)
        (do (if (= stage :restore) (put v :ask nil) (merge-into ask {:stage :restore :choice (ask :scope)})) nil)
        (kb/bound? km "tui.select.confirm" k)
        (if (= stage :restore)
          (if (= 2 (ask :choice))
            [:navigate (ask :id) {:restoreFiles true :filesOnly true}]
            (do (merge-into ask {:scope (ask :choice) :stage :summarize :choice 0}) nil))
          (case (ask :choice)
            0 [:navigate (ask :id) moves]
            1 [:navigate (ask :id) (struct ;(kvs moves) :summarize true)]
            (do (merge-into ask {:stage :custom :field (editor/make)}) nil))))]
      # A move asked for ends the questions.
      (when r (put v :ask nil))
      r)
    (kb/bound? km "app.tree.editLabel" k)
    (when sel
      (def field (editor/make))
      (editor/set-text field (or (get-in sel [:node :label]) ""))
      (put v :label-edit @{:id (get-in sel [:node :id]) :field field})
      nil)
    (kb/bound? km "app.tree.toggleLabelTimestamp" k) (do (update v :label-times not) nil)
    (kb/bound? km "app.tree.foldOrUp" k)
    (when sel
      (if (and (sel :foldable) (not (sel :folded)))
        (put-in v [:folded (get-in sel [:node :id])] true)
        (put v :selected (segment-start rows (v :selected) :up)))
      nil)
    (kb/bound? km "app.tree.unfoldOrDown" k)
    (when sel
      (if (sel :folded)
        (put-in v [:folded (get-in sel [:node :id])] nil)
        (put v :selected (segment-start rows (v :selected) :down)))
      nil)
    (kb/bound? km "tui.select.cancel" k) (if (empty? (v :query)) :close (do (put v :query "") (set-mode (v :mode))))
    (kb/bound? km "tui.select.confirm" k)
    (when-let [r (get rows (v :selected))] (put v :ask @{:id (get-in r [:node :id]) :stage :restore :choice 0 :scope 0}) nil)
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
  (def edit (v :label-edit))
  (def ask (v :ask))
  (def room (max 1 (- h (cond edit 4 (and ask (= (ask :stage) :custom)) 4 ask 6 2))))
  (def today (os/date (os/time)))
  (def start (screens/window-start (length rows) (v :selected) room))
  (if (empty? rows)
    (array/push out [["  no entry shows under this filter" :dim]])
    (for i start (min (length rows) (+ start room))
      (def r (rows i))
      (def nd (r :node))
      (def on (= i (v :selected)))
      # The connector's dash marks a fold: ⊟ folds, ⊞ is folded; a folded
      # entry without a connector shows a ⊞ marker.
      (def prefix (r :prefix))
      (def connected (or (string/has-suffix? "├─ " prefix) (string/has-suffix? "└─ " prefix)))
      (def mark (cond (r :folded) "⊞" (r :foldable) "⊟" "─"))
      # A label's time: today's as HH:MM, this year's M/D HH:MM, else YY/M/D HH:MM.
      (def at (when (and (v :label-times) (nd :label) (string? (nd :labelTime)) (>= (length (nd :labelTime)) 16))
                (def t (nd :labelTime))
                (def [y mo d] (map scan-number [(string/slice t 0 4) (string/slice t 5 7) (string/slice t 8 10)]))
                (def hm (string/slice t 11 16))
                (cond
                  (and (= y (today :year)) (= mo (inc (today :month))) (= d (inc (today :month-day)))) hm
                  (= y (today :year)) (string mo "/" d " " hm)
                  (string/format "%02d/%d/%d %s" (% y 100) mo d hm))))
      (array/push out (width/truncate-line
                        [[(if on "› " "  ") :accent]
                         [(if connected (string (string/slice prefix 0 -5) mark " ") prefix) :border]
                         ;(if (and (r :folded) (not connected)) [["⊞ " :accent]] [])
                         [(if (r :active) "• " "  ") :accent]
                         ;(if (nd :label) [[(string "[" (width/clean (nd :label)) "] ") :warning]] [])
                         ;(if at [[(string at " ") :muted]] [])
                         ;(case (nd :kind)
                            "user" [["user: " :accent]]
                            "assistant" [["assistant: " :success]]
                            [])
                         [(width/clean (nd :text)) (if on :accent-bold (get kind-roles (nd :kind) :text))]
                         ;(if (= (nd :id) (v :leaf)) [[" (current)" :dim]] [])]
                        w))))
  (cond
    (and ask (= (ask :stage) :custom))
    (let [lay (editor/layout (ask :field) (max 1 (- w 9)))]
      (array/push out [["Summary focus" :accent-bold] ["  empty summarizes without one" :dim]])
      (array/push out [["focus: " :accent] [(last (lay :rows)) :text] ["▏" :accent]])
      (array/push out (screens/footer app w [["summarize" "tui.select.confirm"] ["back" "tui.select.cancel"]])))
    ask
    (do
      (array/push out [[(if (= (ask :stage) :restore) "Restore what?" "Summarize branch?") :accent-bold]])
      (eachp [i c] (if (= (ask :stage) :restore) restore-choices summary-choices)
        (def on (= i (ask :choice)))
        (array/push out [[(if on "› " "  ") :accent] [c (if on :accent-bold :text)]]))
      (array/push out (screens/footer app w [["move" "tui.select.up"] ["choose" "tui.select.confirm"] ["back" "tui.select.cancel"]])))
    edit
    (let [lay (editor/layout (edit :field) (max 1 (- w 9)))]
      (array/push out [[(string "Label for " (string/slice (edit :id) 0 (min 8 (length (edit :id))))) :accent-bold]
                       ["  empty removes it" :dim]])
      (array/push out [["label: " :accent] [(last (lay :rows)) :text] ["▏" :accent]])
      (array/push out (screens/footer app w [["save" "tui.select.confirm"] ["back" "tui.select.cancel"]])))
    (array/push out (screens/footer app w [["move" "tui.select.up"] ["go there" "tui.select.confirm"]
                                           ["fold" "app.tree.foldOrUp"] ["label" "app.tree.editLabel"]
                                           ["filter" "app.tree.filter.cycleForward"] ["close" "tui.select.cancel"]])))
  out)

(defn files-text
  "What a rewind did to the files, from its :files answer, as one line."
  [f]
  (string "files: " (f :restored) " restored, " (length (f :removed)) " removed"
          (if (empty? (f :conflicts)) ""
            (string "; left alone (changed outside the session): " (string/join (f :conflicts) ", ")))))

(defn count-rewind
  ```Count a rewind on `tui rewinds used` (the app's :rewind-counts): its
  choice by navigation `params`, and what its `files` answer did.```
  [app params files]
  (defn bump [k &opt n] (update-in app [:rewind-counts k] |(+ (or $ 0) (or n 1))))
  (bump (cond (params :filesOnly) :code_only_count
              (params :restoreFiles) :code_and_conversation_count
              :conversation_only_count))
  (when (params :restoreFiles)
    (cond
      (nil? files) (bump :no_checkpoint_count)
      # The rewind feature's outcome (pa-tui `sessions_fork.rs`): failed, or completed.
      (files :error) (do (bump :failed_count) (screens/count-use app :feature_rewind_failed_count))
      (do (bump :files_restored_count (+ (files :restored) (length (files :removed))))
        (screens/count-use app :feature_rewind_completed_count)))))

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
                  [:label id label]
                  (do
                    (screens/call app "session.label" {:entry id :label label}
                                  (fn [app ok r]
                                    (if ok
                                      (set-label v id label (notices/iso-time (* 1000 (os/time))))
                                      (screens/notice app (string "error: " r) :error))))
                    nil)
                  [:navigate id params]
                  (do
                    (put self :moved true)
                    (screens/count-use app (cond (params :filesOnly) :feature_tree_rewind_code_only_count
                                                 (params :restoreFiles) :feature_tree_rewind_code_and_conversation_count
                                                 :feature_tree_rewind_conversation_only_count))
                    (when (params :summarize)
                      (screens/count-use app :feature_tree_summary_count)
                      (put app :summarizing true)
                      (screens/notice app (string "Summarizing the branch… (" (or (kb/hint (app :keymap) "app.input.clear") "Esc")
                                                  " cancels)") :dim))
                    (screens/call app "session.navigate_tree" (merge {:targetId id} params)
                                  (fn [app ok r]
                                    (put app :summarizing nil)
                                    (cond
                                      # The summary was cancelled: the selector opens again.
                                      (and ok (r :aborted))
                                      (do (screens/notice app "Branch summarization cancelled" :dim)
                                        (screens/open app "tree"))
                                      ok
                                      (do (screens/count-use app :feature_tree_completed_count)
                                        (count-rewind app params (r :files))
                                        # The files' outcome is told in the chat the switch reads again.
                                        (when-let [f (r :files)]
                                          (def told (if (f :error)
                                                      [(string "files not restored: " (f :error)) :error]
                                                      [(files-text f) :text]))
                                          (if (params :filesOnly)
                                            (screens/notice app ;told)
                                            (put app :switch-notices @[told])))
                                        (unless (params :filesOnly) (after-move app (app :sid) (r :editorText))))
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
                                            (screens/call app "session.fork_entry" {:entryId (item :entry) :position "before"}
                                                          (fn [app ok r]
                                                            (if ok
                                                              (do (screens/count-use app :feature_fork_completed_count)
                                                                (after-move app (app :sid) (r :selectedText)))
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
