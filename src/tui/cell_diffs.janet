# A cell card's edit diffs (pa-tui `tool_card/ipython/diffs.rs`): one
# `▸ <path> +N -M` summary line per edited file, in the order the cell first
# edited it, always shown; once the view's diffs are expanded (`▾`), each of
# the file's edits as its numbered rows, a `⋮` row between two edits. A row
# is `{sign}{number} {text}` as the kernel writes it (src/cell_diff.janet),
# drawn as a ` {number} {sign} ` gutter and its text wrapped behind a blank
# gutter. What a changed row changes is always visible: its trailing
# whitespace is drawn (`·` a space, `→` a tab), and a carriage return (`␍`)
# where the changed rows disagree on line endings.

(import ./width :as width)
(import ../cell_diff :as cell-diff)

(def- indent " ")

(defn- split-row
  # A row's [kind gutter text]: kind :added, :removed or :context; a row in
  # no numbered form is context behind a blank gutter.
  [line]
  (def kind (case (get line 0) (chr "+") :added (chr "-") :removed (chr " ") :context))
  (or (when kind
        (def rest (string/slice line 1))
        (def pad (- (length rest) (length (string/triml rest " "))))
        (def digits (length (or (first (peg/match '(<- (any (range "09"))) rest pad)) "")))
        (def split (if (zero? digits) (dec pad) (+ pad digits)))
        (when (and (>= split 0) (= (chr " ") (get rest split)))
          [kind (string " " (string/slice rest 0 split) " " (string/slice line 0 1) " ")
           (string/slice rest (inc split))]))
      [:context " " line]))

(defn- tone [kind] (case kind :added :diff-added :removed :diff-removed :diff-context))

(defn- rows
  # One edit's rows at `w` columns (the indent included).
  [diff w]
  (def lines (filter |(not (empty? $)) (string/split "\n" diff)))
  (def split (map split-row lines))
  (def changed (filter |(not= :context ($ 0)) split))
  # Line endings are part of the change when the changed rows disagree on them.
  (def endings (distinct (map |(string/has-suffix? "\r" ($ 2)) changed)))
  (def endings-change (> (length endings) 1))
  (mapcat
    (fn [[kind gutter text]]
      (def line (if (string/has-suffix? "\r" text) (string/slice text 0 -2) text))
      (def body (if (= kind :context) line (string/trimr line " \t")))
      (def marks (string (string/join (map |(if (= $ (chr "\t")) "→  " "·") (string/slice line (length body))))
                         (if (and (not= kind :context) endings-change (< (length line) (length text))) "␍" "")))
      (def gw (width/str-width gutter))
      (def content [[(width/clean (string/replace-all "\t" "   " body)) (if (= kind :context) :text (tone kind))]
                    ;(if (empty? marks) [] [[marks (tone kind)]])])
      (def wrapped (width/wrap-line content (max 1 (- w (length indent) gw))))
      (seq [[i row] :pairs wrapped]
        @[[indent nil] [(if (zero? i) gutter (string/repeat " " gw)) (tone kind)] ;row]))
    split))

(defn lines
  ```A cell result's `diffs` ([{:path :diff}]) as card lines at `w` columns:
  the summaries, and each edit's rows when `expanded`. None without diffs.```
  [diffs w expanded]
  (def order @[])
  (def by-path @{})
  (each d (or diffs [])
    (when (and (string? (d :path)) (string? (d :diff)))
      (unless (by-path (d :path)) (array/push order (d :path)) (put by-path (d :path) @[]))
      (array/push (by-path (d :path)) (d :diff))))
  (mapcat
    (fn [path]
      (def edits (by-path path))
      (def counts (map cell-diff/count-changes edits))
      (def added (string "+" (sum (map first counts))))
      (def removed (string "-" (sum (map last counts))))
      (def prefix (string "    " (if expanded "▾" "▸") " "))
      (def room (max 1 (- w (width/str-width prefix) 2 (length added) (length removed))))
      [(width/truncate-line @[[prefix :dim] [(width/truncate (width/clean path) room) :muted] [" " :dim]
                              [added :diff-added] [" " nil] [removed :diff-removed]]
                            (max 1 w) "")
       ;(if expanded
          (mapcat |(if (zero? $) (rows (edits $) w) [@[[indent nil] [" ⋮" :diff-context]] ;(rows (edits $) w)])
                  (range (length edits)))
          [])])
    order))
