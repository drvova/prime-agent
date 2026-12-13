# A cell card's edit diffs (pa-tui `tool_card/ipython/diffs.rs`): one
# `▸ <path> +N -M` summary line per edited file, in the order the cell first
# edited it, always shown; once the cell's diffs are expanded (`▾`), each of
# the file's edits as its numbered rows, a `⋮` row between two edits. A row
# is `{sign}{number} {text}` as the kernel writes it (src/cell_diff.janet),
# drawn full width as a ` {number} {sign} ` gutter and its text wrapped
# behind a blank gutter, on the row's tint (an added row's, a removed row's,
# else the tool panel's) with the text highlighted by the file's extension;
# a terminal without 24-bit color gets no tint and colors a changed row's
# text by its kind instead. What a changed row changes is always visible:
# its trailing whitespace is drawn (`·` a space, `→` a tab), and a carriage
# return (`␍`) where the changed rows disagree on line endings.
#
# The summary line carries the `fold-mark` span (zero-width): a click on a
# row holding it toggles that cell's diffs (src/tui/mouse.janet).

(import ./width :as width)
(import ./theme :as theme)
(import ./highlight :as highlight)
(import ../cell_diff :as cell-diff)

(def fold-mark "The zero-width span a diffs summary line starts with: a click on its row toggles the cell's diffs." ["" :fold-diffs])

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

(defn- rows
  # One edit's rows at `w` columns (the indent included), highlighted as
  # language `lang` (nil: plain code).
  [diff w lang]
  (def lines (filter |(not (empty? $)) (string/split "\n" diff)))
  (def split (map split-row lines))
  (def changed (filter |(not= :context ($ 0)) split))
  # Line endings are part of the change when the changed rows disagree on them.
  (def endings (distinct (map |(string/has-suffix? "\r" ($ 2)) changed)))
  (def endings-change (> (length endings) 1))
  (def truecolor (= :truecolor (theme/terminal :color-mode)))
  (mapcat
    (fn [[kind gutter text]]
      # The row's tint, its gutter's color, and (without 24-bit color) the
      # color its text takes instead of the syntax's.
      (def [bg tone] (case kind
                       :added [:diff-added-bg :diff-added]
                       :removed [:diff-removed-bg :diff-removed]
                       [:tool-panel-bg :diff-context]))
      (def bg (if (or truecolor (= kind :context)) bg :tool-panel-bg))
      (def flat (when (and (not truecolor) (not= kind :context)) tone))
      (def line (if (string/has-suffix? "\r" text) (string/slice text 0 -2) text))
      (def body (if (= kind :context) line (string/trimr line " \t")))
      (def marks (string (string/join (map |(if (= $ (chr "\t")) "→  " "·") (string/slice line (length body))))
                         (if (and (not= kind :context) endings-change (< (length line) (length text))) "␍" "")))
      (def code (width/clean (string/replace-all "\t" "   " body)))
      (def content [;(cond
                       (empty? code) []
                       flat [[code flat]]
                       lang (first (highlight/highlight code lang))
                       [[code :md-code-block]])
                    ;(if (empty? marks) [] [[marks tone]])])
      (def gw (width/str-width gutter))
      (def inner (max 1 (- w (length indent))))
      (seq [[i row] :pairs (width/wrap-line content (max 1 (- inner gw)))
            :let [lead [(if (zero? i) gutter (string/repeat " " gw)) [tone bg]]
                  cells (width/truncate-line [lead ;(map (fn [[t r]] [t [r bg]]) row)] inner "")]]
        @[[indent nil] ;cells [(string/repeat " " (- inner (width/line-width cells))) bg]]))
    split))

(defn lines
  ```A cell result's `diffs` ([{:path :diff}]) as card lines at `w` columns:
  the summaries (each led by `fold-mark`), and each edit's rows when
  `expanded`. None without diffs.```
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
      # The rows' language is the file's extension, when the highlighter knows it.
      (def ext (last (string/split "." (last (string/split "/" path)))))
      (def lang (when (and (string/find "." (last (string/split "/" path))) (highlight/family ext)) ext))
      (def sep-w (max 0 (- w (length indent) 2)))
      [@[fold-mark ;(width/truncate-line @[[prefix :dim] [(width/truncate (width/clean path) room) :muted] [" " :dim]
                                          [added :diff-added] [" " nil] [removed :diff-removed]]
                                        (max 1 w) "")]
       ;(if expanded
          (mapcat |(if (zero? $) (rows (edits $) w lang)
                     [@[[indent nil] [" ⋮" [:diff-context :tool-panel-bg]] [(string/repeat " " sep-w) :tool-panel-bg]]
                      ;(rows (edits $) w lang)])
                  (range (length edits)))
          [])])
    order))
