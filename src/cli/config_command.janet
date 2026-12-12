# `prime-agent config` (pa-cli `config_command.rs`, pa-core
# `packages/resource_config.rs`, pa-tui `config_selector.rs`): the resolved
# skills, prompts and themes, grouped by where they come from, in a
# filterable checkbox list on the terminal; Space (or Enter) flips one
# resource and writes the flip to its settings file at once, Esc closes
# (clearing a filter first), Ctrl+C exits.
#
# A top-level resource is flipped by a `+pattern`/`-pattern` entry in its
# scope's `skills`/`prompts`/`themes` array (the pattern relative to the
# scope's base directory: <agent dir>, or <project>/.prime/agent); a
# package's by the same entry in its package filter, a filter-less package
# collapsing back to its source string.

(import ../settings :as settings)
(import ../packages :as packages)
(import ../tui/keybindings :as kb)
(import ../tui/keys :as keys)
(import ../tui/screen :as screen)
(import ../tui/width :as width)
(import ../tui/screens :as screens)
(import ./report :as report)

(def- type-labels {:skills "Skills" :prompts "Prompts" :themes "Themes"})
(def- type-order {:skills 0 :prompts 1 :themes 2})
(def- max-visible "The most rows the list shows at once." 15)

# ------------------------------------------------------------------
# The groups

(defn- source-label [meta]
  (def s (meta :source))
  (if (keyword? s) (string s) s))

(defn- group-label [meta]
  (cond
    (= (meta :origin) :package) (string (meta :source) " (" (if (= (meta :scope) :project) "project" "user") ")")
    (= (meta :source) :auto) (if (= (meta :scope) :project)
                               (string "Project (" settings/config-dir ")")
                               (string "User (~/" settings/config-dir "/)"))
    (if (= (meta :scope) :project) "Project settings" "User settings")))

(defn- display-name [path type]
  (def parts (string/split "/" path))
  (if (and (= type :skills) (= (last parts) "SKILL.md") (> (length parts) 1))
    (get parts (- (length parts) 2))
    (last parts)))

(defn groups
  ```The grouped view of a resolution's :all (packages/resolve): groups by
  origin, scope and source (packages first, then user before project, then
  the source label), a subgroup per kind (skills, prompts, themes), items
  by display name. Each item: {:path :enabled :meta :type :name}.```
  [all]
  (def by-key @{})
  (def order @[])
  (each type [:skills :prompts :themes]
    (each r (get all type [])
      (def meta (r :meta))
      (def key [(if (= (meta :origin) :package) 0 1) (if (= (meta :scope) :project) 1 0) (source-label meta)])
      (unless (by-key key)
        (put by-key key @{:label (group-label meta) :key key :subgroups @{}})
        (array/push order key))
      (def subgroups ((by-key key) :subgroups))
      (unless (subgroups type) (put subgroups type @[]))
      (array/push (subgroups type)
                  {:path (r :path) :enabled (r :enabled) :meta meta :type type
                   :name (display-name (r :path) type)})))
  (seq [key :in (sort order)
        :let [g (by-key key)]]
    {:label (g :label)
     :subgroups (seq [type :in (sort-by type-order (keys (g :subgroups)))]
                  {:type type :label (type-labels type)
                   :items (sort-by |($ :name) (get-in g [:subgroups type]))})}))

(defn rows
  ```The selector's flat rows: [:group label], [:subgroup label] and
  [:item index], each item's index into the returned item list. Returns
  [rows items].```
  [grouped]
  (def rs @[])
  (def items @[])
  (each g grouped
    (array/push rs [:group (g :label)])
    (each sub (g :subgroups)
      (array/push rs [:subgroup (sub :label)])
      (each it (sub :items)
        (array/push rs [:item (length items)])
        (array/push items (merge @{} it)))))
  [rs items])

# ------------------------------------------------------------------
# The settings write

(defn- relative-path
  "`target` relative to `base` (`..` for each base part not shared); \".\" for the same path."
  [base target]
  (def b (filter |(not (empty? $)) (string/split "/" base)))
  (def t (filter |(not (empty? $)) (string/split "/" target)))
  (var shared 0)
  (while (and (< shared (length b)) (< shared (length t)) (= (b shared) (t shared))) (++ shared))
  (def parts [;(array/new-filled (- (length b) shared) "..") ;(slice t shared)])
  (if (empty? parts) "." (string/join parts "/")))

(defn- strip-marker [entry]
  (if (and (not (empty? entry)) (index-of (entry 0) [(chr "!") (chr "+") (chr "-")])) (string/slice entry 1) entry))

(defn toggle
  ```Write item `it`'s enablement `enabled` through settings manager `m`
  (settings/open). Returns the entry written ("" for a package no longer
  configured).```
  [m it enabled]
  (def meta (it :meta))
  (def scope (if (= (meta :scope) :project) :project :global))
  (def raw (or (m (if (= scope :project) :project-raw :global-raw)) {}))
  (def field (it :type))
  (defn persist [f v]
    (def before (length (m :errors)))
    (settings/persist-field m scope f v)
    (when-let [e (get (m :errors) before)] (error (e :message))))
  (if (= (meta :origin) :package)
    (let [source (meta :source)
          packages (or (get raw :packages) [])
          index (find-index |(= source (if (dictionary? $) ($ :source) $)) packages)]
      (if (nil? index)
        ""
        (let [entry (if (dictionary? (packages index)) (merge @{} (packages index)) @{:source source})
              pattern (relative-path (or (meta :base-dir) (string/join (slice (string/split "/" (it :path)) 0 -2) "/"))
                                     (it :path))
              written (string (if enabled "+" "-") pattern)]
          (put entry field [;(filter |(or (not (string? $)) (not= (strip-marker $) pattern)) (get entry field []))
                            written])
          (persist :packages (put (array/slice packages) index
                                  (if (some |(get entry $) [:skills :prompts :themes]) entry source)))
          written)))
    (let [base (if (= scope :project) (string (m :cwd) "/" settings/config-dir) (m :dir))
          pattern (relative-path base (it :path))
          written (string (if enabled "+" "-") pattern)]
      (persist field [;(filter |(not= (strip-marker $) pattern) (filter string? (get raw field []))) written])
      written)))

# ------------------------------------------------------------------
# The selector

(defn selector
  "A selector over `rows` and `items` (rows's): its query, filtered view and selection."
  [rs items]
  (def s @{:rows rs :items items :query "" :filtered (range (length rs)) :selected 0})
  (put s :selected (or (find-index |(= :item ((rs $) 0)) (s :filtered)) 0))
  s)

(defn- item-at [s position]
  (when-let [i (get (s :filtered) position)
             row ((s :rows) i)]
    (when (= :item (row 0)) ((s :items) (row 1)))))

(defn- select-first [s]
  (put s :selected (or (find-index |(item-at s $) (range (length (s :filtered)))) 0)))

(defn- apply-filter
  "Keep the items matching the query (name, kind or path) and the headers above them."
  [s]
  (def q (string/ascii-lower (string/trim (s :query))))
  (def rs (s :rows))
  (if (empty? q)
    (put s :filtered (range (length rs)))
    (let [kept @{}]
      (var group nil)
      (var subgroup nil)
      (eachp [i [kind v]] rs
        (case kind
          :group (do (set group i) (set subgroup nil))
          :subgroup (set subgroup i)
          :item (let [it ((s :items) v)]
                  (when (some |(string/find q (string/ascii-lower $)) [(it :name) (type-labels (it :type)) (it :path)])
                    (put kept i true)
                    (when group (put kept group true))
                    (when subgroup (put kept subgroup true))))))
      (put s :filtered (filter kept (range (length rs))))))
  (select-first s))

(defn- step [s from direction]
  (var i (+ from direction))
  (while (and (>= i 0) (< i (length (s :filtered))) (not (item-at s i))) (+= i direction))
  (if (and (>= i 0) (< i (length (s :filtered)))) i from))

(defn handle-key
  ```Key `k` (src/tui/keys) in selector `s` under keymap `km`: :close,
  :exit, [:toggle item enabled] (the row already flipped), or nil.```
  [s km k]
  (def n (length (s :filtered)))
  (cond
    (kb/bound? km "tui.select.up" k) (do (put s :selected (step s (s :selected) -1)) nil)
    (kb/bound? km "tui.select.down" k) (do (put s :selected (step s (s :selected) 1)) nil)
    (kb/bound? km "tui.select.pageUp" k)
    (do (var i (max 0 (- (s :selected) max-visible)))
      (while (and (< i n) (not (item-at s i))) (++ i))
      (when (< i n) (put s :selected i))
      nil)
    (kb/bound? km "tui.select.pageDown" k)
    (do (var i (min (+ (s :selected) max-visible) (max 0 (dec n))))
      (while (and (>= i 0) (not (item-at s i))) (-- i))
      (when (>= i 0) (put s :selected i))
      nil)
    (kb/bound? km "tui.select.cancel" k)
    (if (empty? (s :query)) :close (do (put s :query "") (apply-filter s) nil))
    (kb/bound? km "app.clear" k) :exit
    (or (= k " ") (kb/bound? km "tui.select.confirm" k))
    (when-let [it (item-at s (s :selected))]
      (put it :enabled (not (it :enabled)))
      [:toggle it (it :enabled)])
    (= k "backspace")
    (do (unless (empty? (s :query))
          (put s :query (string/join (slice (map first (width/graphemes (s :query))) 0 -2)))
          (apply-filter s))
      nil)
    (dictionary? k) (do (when-let [text (k :paste)]
                          (put s :query (string (s :query) (string/replace-all "\n" " " text)))
                          (apply-filter s))
                      nil)
    (and (string? k) (= 1 (length (width/graphemes k))))
    (do (put s :query (string (s :query) k)) (apply-filter s) nil)
    nil))

(defn render
  ```The selector's frame as lines of [text style] spans, `w` columns wide,
  in pa-tui's menu-panel grammar: the title, the search field between two
  rules, the grouped rows (`›` marking the selected one, its kind flush
  right), the (n/total) row of a list that scrolls, and the key hints of
  keymap `km`.```
  [s km w]
  (def rule @[[(string/repeat "─" (max 1 w)) :border]])
  (def out @[@[] @[["  Resource Configuration" :accent]] @[] rule
             (if (empty? (s :query))
               @[[" > " nil] [" " :selected] ["Type to filter resources" :dim]]
               (width/truncate-line @[[" > " nil] [(s :query) :text] ["▏" :accent]] w))
             rule])
  (def f (s :filtered))
  (def n (length f))
  (def items-shown (count |(item-at s $) (range n)))
  (def cancel-key (kb/hint km "tui.select.cancel"))
  (if (zero? items-shown)
    (array/push out @[[(string "  " (if (empty? (s :query))
                                      "No resources found"
                                      (string "no match for “" (s :query) "”"
                                              (if cancel-key (string " · " (string/ascii-lower cancel-key) " clears") ""))))
                       :muted]])
    (let [start (max 0 (min (- (s :selected) (div max-visible 2)) (- n max-visible)))
          end (min n (+ start max-visible))]
      (for p start end
        (def [kind v] ((s :rows) (f p)))
        (array/push out
          (case kind
            :group (width/truncate-line @[["  " nil] [v :accent]] w)
            :subgroup (width/truncate-line @[["    " nil] [v :dim]] w)
            # One menu row: the marker, the checkbox and name, and the kind
            # flush with the right edge two columns after them.
            (let [it ((s :items) v)
                  on (= p (s :selected))
                  kind-label (type-labels (it :type))
                  inner (max 1 (- w 2))
                  trailing (width/truncate kind-label (max 1 (- inner 5)))
                  primary (width/truncate-line @[[(if (it :enabled) "[x]" "[ ]") (if (it :enabled) :success :dim)]
                                                 [" " nil] [(width/clean (it :name)) (if on :accent-bold :text)]]
                                               (max 1 (- inner (width/str-width trailing) 2)))]
              @[[(if on "›" " ") :accent] [" " nil] ;primary
                [(string/repeat " " (max 0 (- inner (width/line-width primary) (width/str-width trailing)))) nil]
                [trailing :muted]]))))
      (when (or (> start 0) (< end n))
        (array/push out @[[(string "  (" (count |(item-at s $) (range (inc (s :selected)))) "/" items-shown ")") :muted]]))))
  (array/push out @[])
  (array/push out (screens/footer {:keymap km} w [["move" "tui.select.up"] "Space toggle" ["close" "tui.select.cancel"]]))
  out)

# ------------------------------------------------------------------
# The command

(defn run
  ```Run `config` for agent dir `dir` in `cwd` (`home` for ~/.agents):
  report settings errors, resolve the resources, run the selector on the
  terminal through `tty-lib` until Esc or Ctrl+C. Returns the exit code.```
  [args dir cwd home tty-lib]
  (unless (empty? args) (break (report/fail "Usage: prime-agent config")))
  (def m (settings/open dir :cwd cwd))
  (each e (m :errors)
    (eprint "Warning (config command, " (if (= (e :scope) :global) "global" "project") " settings): " (e :message)))
  (def [ok resolved] (protect (packages/resolve m :home home)))
  (unless ok (break (report/fail resolved)))
  (def [rs items] (rows (groups (resolved :all))))
  (def s (selector rs items))
  (def km (kb/keymap ((kb/load-user dir) :overrides)))
  (unless (and tty-lib ((tty-lib "isatty") 0) ((tty-lib "isatty") 1))
    (break (report/fail "prime-agent config needs a terminal")))
  (defn write [text] (file/write stdout text) (file/flush stdout))
  (var shown nil)
  (defn paint []
    (def [cols lines] ((tty-lib "size") 1))
    (def next (screen/make cols lines))
    (eachp [r line] (render s km cols) (screen/put-line next r line))
    (write (screen/diff shown next))
    (set shown next))
  ((tty-lib "raw") 0)
  (write "\e[?1049h\e[?2004h")
  (defer (do (write "\e[?2004l\e[?25h\e[?1049l") ((tty-lib "restore") 0))
    (def input (os/open "/dev/stdin" :r))
    (def d (keys/decoder))
    (var result nil)
    (var failure nil)
    (paint)
    (while (and (nil? result) (nil? failure))
      (def bytes (ev/read input 4096))
      (unless bytes (set result 0) (break))
      (each k (keys/decode d bytes)
        (when (or result failure) (break))
        (match (handle-key s km k)
          :close (set result 0)
          :exit (set result 0)
          [:toggle it enabled] (let [[ok r] (protect (toggle m it enabled))] (unless ok (set failure r)))))
      (paint))
    (if failure (report/fail failure) result)))
