# A cell's numbered edit display (pa-core `tools/kernel_cell/diff/`): the
# rows of one file write or edit, with four lines of context, numbered as in
# the file, that a cell's result carries as `details.diffs` and the TUI's
# changes panel folds.
#
# What a cell's diffs hold is bounded: one edit keeps `edit-budget` and one
# cell `cell-budget`; a diff past either ends in a cut row (`… diff cut: N
# more lines (+A -R)`) counting the changed lines it left out, so a reader
# counting rows still has the true `+A -R`.
#
# The line diff is jsdiff v9's `diffLines` (Myers O(ND) with the diagonal
# bounds), as pa-core ports it; a search past 100,000 components falls back
# to replacing the whole block.

(def edit-budget "What one edit's diff keeps at most." {:rows 4000 :bytes (* 256 1024)})
(def cell-budget "What all of one cell's diffs keep at most." {:rows 8000 :bytes (* 512 1024)})

(def- max-components 100000)
(def- cut-prefix "… diff cut: ")

(defn- tokenize
  # jsdiff's line tokens: each line with its newline (`\n` or `\r\n`), the
  # empty ones dropped.
  [s]
  (def out @[])
  (var start 0)
  (def n (length s))
  (var i 0)
  (while (< i n)
    (when (= (s i) 10)
      (array/push out (string/slice s start (inc i)))
      (set start (inc i)))
    (++ i))
  (when (< start n) (array/push out (string/slice s start)))
  out)

(defn diff-lines
  ```The change parts of `old` to `new` by line, in order: [{:value :added
  :removed}] (jsdiff `diffLines`).```
  [old new]
  (def olds (tokenize old))
  (def news (tokenize new))
  (def old-len (length olds))
  (def new-len (length news))
  # Components: [count added removed previous].
  (def comps @[])
  (defn add-to-path [path added removed inc-old]
    (def last-idx (path :last))
    (def last-c (when last-idx (comps last-idx)))
    (if (and last-c (= (last-c 1) added) (= (last-c 2) removed))
      (array/push comps [(inc (last-c 0)) added removed (last-c 3)])
      (array/push comps [1 added removed last-idx]))
    @{:old (+ (path :old) inc-old) :last (dec (length comps))})
  (defn extract-common [path diagonal]
    (var o (path :old))
    (var nw (- o diagonal))
    (var common 0)
    (while (and (< (inc nw) new-len) (< (inc o) old-len) (= (olds (inc o)) (news (inc nw))))
      (++ nw) (++ o) (++ common))
    (when (pos? common)
      (array/push comps [common false false (path :last)])
      (put path :last (dec (length comps))))
    (put path :old o)
    nw)
  (defn build [last-idx]
    (def order @[])
    (var at last-idx)
    (while at (array/push order at) (set at ((comps at) 3)))
    (reverse! order)
    (var o 0)
    (var nw 0)
    (seq [idx :in order :let [[n added removed] (comps idx)]]
      (if removed
        (let [v (string/join (array/slice olds o (+ o n)))] (+= o n) {:value v :added added :removed removed})
        (let [v (string/join (array/slice news nw (+ nw n)))]
          (+= nw n)
          (unless added (+= o n))
          {:value v :added added :removed removed}))))
  (def best @{0 @{:old -1 :last nil}})
  (def base (best 0))
  (def first-new (extract-common base 0))
  (if (and (>= (inc (base :old)) old-len) (>= (inc first-new) new-len))
    (build (base :last))
    (do
      (var result nil)
      (var edit-length 1)
      (var min-diag math/int-min)
      (var max-diag math/int-max)
      (while (and (nil? result) (<= edit-length (+ old-len new-len)))
        (var diag (max min-diag (- edit-length)))
        (def diag-end (min max-diag edit-length))
        (while (and (nil? result) (<= diag diag-end))
          (if (>= (length comps) max-components)
            (set result (filter |(not (empty? ($ :value)))
                                [{:value (string/join olds) :added false :removed true}
                                 {:value (string/join news) :added true :removed false}]))
            (let [remove-path (best (dec diag))
                  add-path (best (inc diag))
                  can-add (and add-path (let [p (- (add-path :old) diag)] (and (<= 0 p) (< p new-len))))
                  can-remove (and remove-path (< (inc (remove-path :old)) old-len))]
              (if (not (or can-add can-remove))
                (do (put best diag nil) (+= diag 2))
                (let [path (if (or (not can-remove) (and can-add (< (remove-path :old) (add-path :old))))
                             (add-to-path add-path true false 0)
                             (add-to-path remove-path false true 1))
                      nw (extract-common path diag)]
                  (if (and (>= (inc (path :old)) old-len) (>= (inc nw) new-len))
                    (set result (build (path :last)))
                    (do
                      (put best diag path)
                      (when (>= (inc (path :old)) old-len) (set max-diag (min max-diag (dec diag))))
                      (when (>= (inc nw) new-len) (set min-diag (max min-diag (inc diag))))
                      (+= diag 2))))))))
        (++ edit-length))
      result)))

(defn cut-row
  "The row a cut diff ends in: the changed lines it left out."
  [added removed]
  (def n (+ added removed))
  (string cut-prefix n " more " (if (= n 1) "line" "lines") " (+" added " -" removed ")"))

(def- cut-peg (peg/compile ~(* ,cut-prefix (some (range "09")) " more " (+ "lines" "line")
                                " (+" (number (some (range "09"))) " -" (number (some (range "09"))) ")" -1)))

(defn count-changes
  ```The added and removed rows of a cell's diff text, a cut row's counts
  included: [added removed] (pa-tui `tool_card/ipython/diffs`
  `count_changes`).```
  [diff]
  (var added 0)
  (var removed 0)
  (each row (string/split "\n" diff)
    (if-let [[a r] (peg/match cut-peg row)]
      (do (+= added a) (+= removed r))
      (case (get row 0)
        (chr "+") (++ added)
        (chr "-") (++ removed)
        nil)))
  [added removed])

(defn diff-string
  ```The numbered rows of `old` to `new` with `context` lines of context
  around each change, the file's first line of `old` being `start-line`;
  within what `budget` (a cell's, @{:rows :bytes}) still holds, which loses
  what the rows keep. Only the lines between the texts' common first and
  last lines are diffed.```
  [old new context start-line budget]
  (def old-lines (string/split "\n" old))
  (def new-lines (string/split "\n" new))
  (def width (length (string (+ (dec start-line) (max (length old-lines) (length new-lines))))))
  (def shorter (min (length old-lines) (length new-lines)))
  (var head 0)
  (while (and (< head (dec shorter)) (= (old-lines head) (new-lines head))) (++ head))
  (var tail 0)
  (while (and (< tail (- shorter head))
              (= (old-lines (- (length old-lines) 1 tail)) (new-lines (- (length new-lines) 1 tail))))
    (++ tail))
  (def head-bytes (sum (map |(inc (length $)) (array/slice old-lines 0 head))))
  (def tail-lines (array/slice old-lines (- (length old-lines) tail)))
  (def tail-bytes (+ (sum (map length tail-lines)) (max 0 (dec tail))))
  (def head-kept (min head (inc context)))
  (def parts @[])
  (when (pos? head-kept)
    (def kept (sum (map |(inc (length $)) (array/slice old-lines (- head head-kept) head))))
    (array/push parts {:value (string/slice old (- head-bytes kept) head-bytes)}))
  (array/concat parts (diff-lines (string/slice old head-bytes (- (length old) tail-bytes))
                                  (string/slice new head-bytes (- (length new) tail-bytes))))
  (def tail-kept (string/join (array/slice tail-lines 0 (min tail (inc context))) "\n"))
  (unless (empty? tail-kept) (array/push parts {:value tail-kept}))
  (def allowed {:rows (min (edit-budget :rows) (budget :rows)) :bytes (min (edit-budget :bytes) (budget :bytes))})
  (def text @"")
  (var rows-left (allowed :rows))
  (var bytes-left (allowed :bytes))
  (var cut nil)
  (defn push [kind number line]
    (unless cut
      (def sep (if (empty? text) 0 1))
      (def bytes (+ sep (if number (+ 2 width (length line)) (+ 1 width 4))))
      (if (and (pos? rows-left) (<= bytes bytes-left))
        (do
          (-- rows-left)
          (-= bytes-left bytes)
          (when (= sep 1) (buffer/push text "\n"))
          (def prefix (case kind :added "+" :removed "-" " "))
          (def n (if number (string number) ""))
          (buffer/push text prefix (string/repeat " " (- width (length n))) n
                       (if number (string " " line) " ...")))
        (set cut @{:added 0 :removed 0})))
    (when cut
      (case kind :added (update cut :added inc) :removed (update cut :removed inc) nil)))
  (var old-n (+ start-line (- head head-kept)))
  (var new-n old-n)
  (var last-change false)
  (eachp [i part] parts
    (def raw (string/split "\n" (part :value)))
    (when (= "" (last raw)) (array/pop raw))
    (if (or (part :added) (part :removed))
      (do
        (each line raw
          (if (part :added)
            (do (push :added new-n line) (++ new-n))
            (do (push :removed old-n line) (++ old-n))))
        (set last-change true))
      (let [next-change (when-let [p (get parts (inc i))] (or (p :added) (p :removed)))
            ctx (fn [lines] (each line lines (push :context old-n line) (++ old-n) (++ new-n)))
            skip (fn [n] (push :context nil "") (+= old-n n) (+= new-n n))]
        (cond
          (and last-change next-change)
          (if (<= (length raw) (* 2 context))
            (ctx raw)
            (do (ctx (array/slice raw 0 context))
              (skip (- (length raw) (* 2 context)))
              (ctx (array/slice raw (- (length raw) context)))))
          last-change
          (let [shown (array/slice raw 0 (min context (length raw)))]
            (ctx shown)
            (when (> (length raw) (length shown)) (skip (- (length raw) (length shown)))))
          next-change
          (let [skipped (max 0 (- (length raw) context))]
            (when (pos? skipped) (skip skipped))
            (ctx (array/slice raw skipped)))
          (do (+= old-n (length raw)) (+= new-n (length raw))))
        (set last-change false))))
  (put budget :rows (- (budget :rows) (- (allowed :rows) rows-left)))
  (put budget :bytes (- (budget :bytes) (- (allowed :bytes) bytes-left)))
  (when cut
    (unless (empty? text) (buffer/push text "\n"))
    (buffer/push text (cut-row (cut :added) (cut :removed))))
  (string text))
