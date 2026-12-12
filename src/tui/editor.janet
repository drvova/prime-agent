# The prompt editor (pa-tui `editor/`): multi-line text with a cursor, word
# motions, the kill ring, undo, prompt history and pastes. Pure: every
# function takes the editor table and changes it; the app decides which
# action a key is (src/tui/keybindings.janet) and calls `act`.
#
# Text is kept as lines of clusters, so the cursor (:row, :col) counts
# clusters and a wide or combined character is never split. A paste over 10
# lines or 1000 characters is kept as an atomic `[paste #N +L lines]` marker
# that the submitted text expands.

(import ./width :as width)

(def large-paste-lines "A paste over this many lines becomes a marker." 10)
(def large-paste-chars "A paste over this many characters becomes a marker." 1000)
(def history-limit "The most prompts the history keeps." 500)
(def undo-limit "The most undo steps kept." 200)
(def kill-ring-limit "The most kills the ring keeps." 30)

(defn- split-lines [text]
  (map |(map first (width/graphemes $)) (string/split "\n" text)))

(defn make "An empty editor." []
  @{:lines @[@[]] :row 0 :col 0 :goal nil
    :history @[] :hindex nil :draft nil
    :kills @[] :last nil :yanked nil
    :undo @[] :redo @[]
    :pastes @{} :paste-count 0})

(defn text "The editor's text, paste markers as they show." [ed]
  (string/join (map |(string/join $) (ed :lines)) "\n"))

(defn empty-text? "Whether the editor holds no text." [ed]
  (and (= 1 (length (ed :lines))) (empty? ((ed :lines) 0))))

(defn- marker-pattern [id] (string "[paste #" id " "))

(defn submit-text
  "The text a submit sends: every paste marker replaced by its paste."
  [ed]
  (var t (text ed))
  (eachp [id content] (ed :pastes)
    (def start (string/find (marker-pattern id) t))
    (when start
      (def end (inc (string/find "]" t start)))
      (set t (string (string/slice t 0 start) content (string/slice t end)))))
  t)

(defn- snapshot [ed] [(map array/slice (ed :lines)) (ed :row) (ed :col)])

(defn- restore [ed [lines row col]]
  (put ed :lines (map array/slice lines))
  (put ed :row row)
  (put ed :col col))

(defn- push-undo
  "Record the state before an edit; consecutive typing (`kind` :type) is one step, and :within records nothing (the edit is part of one already recorded)."
  [ed kind]
  (unless (or (= kind :within) (and (= kind :type) (= (ed :last) :type)))
    (array/push (ed :undo) (snapshot ed))
    (when (> (length (ed :undo)) undo-limit) (array/remove (ed :undo) 0))
    (array/clear (ed :redo))))

(defn set-text
  "Replace the text, cursor at its end."
  [ed t]
  (put ed :lines (split-lines t))
  (put ed :row (dec (length (ed :lines))))
  (put ed :col (length (last (ed :lines))))
  (put ed :goal nil)
  (put ed :anchor nil)
  ed)

(defn- line [ed] ((ed :lines) (ed :row)))

# ------------------------------------------------------------------
# The selection: from the anchor a select action left (:anchor [row col])
# to the cursor.

(defn selection
  "The selected range, ordered: [[row col] [row col]) (end exclusive), or nil."
  [ed]
  (when-let [a (ed :anchor)]
    (def b [(ed :row) (ed :col)])
    (unless (= a b) (if (< a b) [a b] [b a]))))

(defn selected-text
  "The selected text (lines joined by newlines), or nil."
  [ed]
  (when-let [[[r0 c0] [r1 c1]] (selection ed)]
    (def ls (ed :lines))
    (string/join (seq [r :range-to [r0 r1]]
                   (string/join (array/slice (ls r) (if (= r r0) c0 0) (if (= r r1) c1 (length (ls r))))))
                 "\n")))

(defn delete-selection
  "Delete the selected text, the cursor where it began; whether there was a selection."
  [ed]
  (def sel (selection ed))
  (put ed :anchor nil)
  (when-let [[[r0 c0] [r1 c1]] sel]
    (push-undo ed :delete)
    (def ls (ed :lines))
    (def joined (array/concat (array/slice (ls r0) 0 c0) (array/slice (ls r1) c1)))
    (for _ r0 (inc r1) (array/remove ls r0))
    (array/insert ls r0 joined)
    (put ed :row r0)
    (put ed :col c0)
    (put ed :last nil)
    true))

(defn cut-selection
  ```Take the selected text out of the editor onto the kill ring (a yank
  puts it back); the text, or nil with nothing selected.```
  [ed]
  (when-let [t (selected-text ed)]
    (delete-selection ed)
    (def ring (ed :kills))
    (array/push ring t)
    (when (> (length ring) kill-ring-limit) (array/remove ring 0))
    t))

(defn insert
  "Insert text (it may hold newlines) at the cursor, in place of a selection."
  [ed t &opt kind]
  # A selection replaced is one undo step with what replaces it.
  (unless (delete-selection ed) (push-undo ed (or kind :type)))
  (def parts (split-lines t))
  (def cur (line ed))
  (def before (array/slice cur 0 (ed :col)))
  (def after (array/slice cur (ed :col)))
  (def lines (ed :lines))
  (def row (ed :row))
  (def new (map array/slice parts))
  (put new 0 (array/concat before (new 0)))
  (def last-i (dec (length new)))
  (def col (length (new last-i)))
  (put new last-i (array/concat (new last-i) after))
  (array/remove lines row)
  (array/insert lines row ;new)
  (put ed :row (+ row last-i))
  (put ed :col col)
  (put ed :goal nil)
  (put ed :hindex nil)
  (put ed :last (or kind :type))
  ed)

(defn paste
  ```Insert pasted text: line breaks to LF, other controls and escape
  sequences dropped; a path pasted after a word character gets a space
  before it; a large paste becomes a `[paste #N ...]` marker. A paste that
  cleans to nothing changes nothing.```
  [ed raw]
  (var t (width/clean raw))
  (unless (empty? t)
    (def before (get (line ed) (dec (ed :col))))
    (when (and before (index-of (t 0) [47 126 46])
               (peg/match '(+ (range "az" "AZ" "09") "_") before))
      (set t (string " " t)))
    (def nlines (length (string/split "\n" t)))
    (def nchars (length (width/graphemes t)))
    (if (or (> nlines large-paste-lines) (> nchars large-paste-chars))
      (let [id (inc (ed :paste-count))]
        (put ed :paste-count id)
        (put (ed :pastes) id t)
        (insert ed (if (> nlines large-paste-lines)
                     (string "[paste #" id " +" nlines " lines]")
                     (string "[paste #" id " " nchars " chars]"))
                :paste))
      (insert ed t :paste)))
  ed)

(defn- class [g]
  (cond (or (= g " ") (= g "\t")) :space
        (and (= 1 (length g)) (peg/match '(set "!\"#$%&'()*+,-./:;<=>?@[\\]^`{|}~") g)) :punct
        :word))

(defn- marker-before
  "The length in clusters of the paste marker ending at column `col` of `ln`, or nil."
  [ed ln col]
  (when (and (pos? col) (= "]" (ln (dec col))))
    (def s (string/join (array/slice ln 0 col)))
    (var found nil)
    (eachk id (ed :pastes)
      (when-let [start (string/find (marker-pattern id) s)]
        (when (= (string/find "]" s start) (dec (length s)))
          (set found (length (width/graphemes (string/slice s start)))))))
    found))

(defn- word-left-col [ed]
  (def ln (line ed))
  (var c (ed :col))
  (while (and (pos? c) (= :space (class (ln (dec c))))) (-- c))
  (if-let [m (marker-before ed ln c)]
    (- c m)
    (do
      (when (pos? c)
        (def k (class (ln (dec c))))
        (while (and (pos? c) (= k (class (ln (dec c))))) (-- c)))
      c)))

(defn- word-right-col [ed]
  (def ln (line ed))
  (def n (length ln))
  (var c (ed :col))
  (while (and (< c n) (= :space (class (ln c)))) (++ c))
  (when (< c n)
    (def k (class (ln c)))
    (while (and (< c n) (= k (class (ln c)))) (++ c)))
  c)

(defn- kill
  "Delete columns [from, to) of the current line into the kill ring; `dir` :back prepends to a run of kills."
  [ed from to dir]
  (def ln (line ed))
  (def killed (string/join (array/slice ln from to)))
  (push-undo ed :kill)
  (put ed :lines (let [ls (ed :lines)] (put ls (ed :row) (array/concat (array/slice ln 0 from) (array/slice ln to))) ls))
  (put ed :col from)
  (def ring (ed :kills))
  (if (and (= (ed :last) :kill) (not (empty? ring)))
    (put ring (dec (length ring)) (if (= dir :back) (string killed (last ring)) (string (last ring) killed)))
    (do (array/push ring killed) (when (> (length ring) kill-ring-limit) (array/remove ring 0))))
  (put ed :last :kill))

(defn- join-lines
  "Join line `row` with the one after it."
  [ed row]
  (def ls (ed :lines))
  (push-undo ed :join)
  (def col (length (ls row)))
  (array/concat (ls row) (ls (inc row)))
  (array/remove ls (inc row))
  (put ed :row row)
  (put ed :col col))

(defn- history-move
  "Step through the history: -1 older, 1 newer; past the newest, the draft returns."
  [ed step]
  (def h (ed :history))
  (unless (empty? h)
    (def at (ed :hindex))
    (def next (if at (+ at step) (if (neg? step) (dec (length h)) nil)))
    (cond
      (nil? next) nil
      (< next 0) nil
      (>= next (length h)) (do (set-text ed (or (ed :draft) "")) (put ed :hindex nil) (put ed :draft nil))
      (do (unless at (put ed :draft (text ed)))
        (set-text ed (h next))
        (put ed :hindex next)))))

(defn history-add
  "Remember a submitted prompt (a repeat of the newest is kept once)."
  [ed t]
  (def h (ed :history))
  (unless (or (empty? (string/trim t)) (= t (last h)))
    (array/push h t)
    (when (> (length h) history-limit) (array/remove h 0)))
  ed)

(defn clear
  "Empty the editor (its history, kills and undo kept)."
  [ed]
  (push-undo ed :clear)
  (put ed :lines @[@[]])
  (put ed :row 0)
  (put ed :col 0)
  (put ed :hindex nil)
  (put ed :draft nil)
  (put ed :last nil)
  (put ed :anchor nil)
  (table/clear (ed :pastes))
  ed)

(defn- blank-line? [ln] (all |(empty? (string/trim $)) ln))

(defn- paragraph-start [ls row]
  (var r row)
  (while (and (pos? r) (blank-line? (ls r))) (-- r))
  (while (and (pos? r) (not (blank-line? (ls (dec r))))) (-- r))
  r)

(defn- paragraph-end [ls row]
  (def last-row (dec (length ls)))
  (var r row)
  (while (and (< r last-row) (blank-line? (ls r))) (++ r))
  (while (and (< r last-row) (not (blank-line? (ls (inc r))))) (++ r))
  r)

(defn- page [ed dir]
  (def ls (ed :lines))
  (def size (max 5 (math/floor (* 0.3 (get ed :terminal-rows 24)))))
  (def goal (or (ed :goal) (ed :col)))
  (def target (max 0 (min (dec (length ls)) (+ (ed :row) (* dir size)))))
  (put ed :row target)
  (put ed :col (min goal (length (ls target))))
  (put ed :goal goal))

(defn jump
  ```The character typed after a jump key (Ctrl+] forward, Ctrl+Alt+]
  backward; pa-tui `jump_to_char`): the cursor goes to its next (or
  previous) occurrence, across lines; nothing moves when there is none.
  `dir` is the pending jump the key left on the editor (:jump).```
  [ed dir ch]
  (do
    (def ls (ed :lines))
    (def forward (= dir :forward))
    (var r (ed :row))
    (var found nil)
    (while (and (nil? found) (< -1 r (length ls)))
      (def ln (ls r))
      (def cols (if forward
                  (range (if (= r (ed :row)) (inc (ed :col)) 0) (length ln))
                  (reverse (range 0 (if (= r (ed :row)) (ed :col) (length ln))))))
      (when-let [c (find |(= (ln $) ch) cols)] (set found [r c]))
      (if forward (++ r) (-- r)))
    (when found (put ed :row (found 0)) (put ed :col (found 1)))))

(defn- edit
  ```Perform the editing action `id` (a tui.editor.* or tui.input.newLine
  keybinding id) other than a selection's. Returns true when `id` is one.```
  [ed id]
  (def ls (ed :lines))
  (def ln (line ed))
  (def row (ed :row))
  (def col (ed :col))
  (def last-row (dec (length ls)))
  (def was (ed :last))
  (put ed :last nil)
  (def handled
    (case id
      "tui.editor.cursorLeft" (do (cond (pos? col) (put ed :col (dec col))
                                        (pos? row) (do (put ed :row (dec row)) (put ed :col (length (ls (dec row))))))
                                true)
      "tui.editor.cursorRight" (do (cond (< col (length ln)) (put ed :col (inc col))
                                         (< row last-row) (do (put ed :row (inc row)) (put ed :col 0)))
                                 true)
      "tui.editor.cursorUp" (if (pos? row)
                              (do (def goal (or (ed :goal) col))
                                (put ed :row (dec row)) (put ed :col (min goal (length (ls (dec row)))))
                                (put ed :goal goal) true)
                              (do (history-move ed -1) true))
      "tui.editor.cursorDown" (if (< row last-row)
                                (do (def goal (or (ed :goal) col))
                                  (put ed :row (inc row)) (put ed :col (min goal (length (ls (inc row)))))
                                  (put ed :goal goal) true)
                                (do (history-move ed 1) true))
      "tui.editor.cursorWordLeft" (do (if (and (zero? col) (pos? row))
                                        (do (put ed :row (dec row)) (put ed :col (length (ls (dec row)))))
                                        (put ed :col (word-left-col ed)))
                                    true)
      "tui.editor.cursorWordRight" (do (if (and (= col (length ln)) (< row last-row))
                                         (do (put ed :row (inc row)) (put ed :col 0))
                                         (put ed :col (word-right-col ed)))
                                     true)
      "tui.editor.cursorLineStart" (do (put ed :col 0) true)
      "tui.editor.cursorLineEnd" (do (put ed :col (length ln)) true)
      "tui.editor.cursorDocStart" (do (put ed :row 0) (put ed :col 0) true)
      "tui.editor.cursorDocEnd" (do (put ed :row last-row) (put ed :col (length (ls last-row))) true)
      "tui.editor.deleteCharBackward"
      (do (cond
            (marker-before ed ln col) (let [m (marker-before ed ln col)]
                                        (push-undo ed :delete)
                                        (put ls row (array/concat (array/slice ln 0 (- col m)) (array/slice ln col)))
                                        (put ed :col (- col m)))
            (pos? col) (do (push-undo ed :delete) (array/remove ln (dec col)) (put ed :col (dec col)))
            (pos? row) (join-lines ed (dec row)))
        true)
      # At the very end there is nothing to delete: the key is left to the
      # next action bound to it (Ctrl+D exits on an empty prompt).
      "tui.editor.deleteCharForward"
      (cond (< col (length ln)) (do (push-undo ed :delete) (array/remove ln col) true)
            (< row last-row) (do (join-lines ed row) true)
            false)
      "tui.editor.deleteWordBackward" (do (if (and (zero? col) (pos? row))
                                            (join-lines ed (dec row))
                                            (do (put ed :last was) (kill ed (word-left-col ed) col :back)))
                                        true)
      "tui.editor.deleteWordForward" (do (if (and (= col (length ln)) (< row last-row))
                                           (join-lines ed row)
                                           (do (put ed :last was) (kill ed col (word-right-col ed) :forward)))
                                       true)
      "tui.editor.deleteToLineStart" (do (if (and (zero? col) (pos? row))
                                           (join-lines ed (dec row))
                                           (do (put ed :last was) (kill ed 0 col :back)))
                                       true)
      "tui.editor.deleteToLineEnd" (do (if (and (= col (length ln)) (< row last-row))
                                         (join-lines ed row)
                                         (do (put ed :last was) (kill ed col (length ln) :forward)))
                                     true)
      "tui.editor.yank" (do (when-let [k (last (ed :kills))]
                              (put ed :yank-before (snapshot ed))
                              (insert ed k :yank))
                          (put ed :last :yank)
                          true)
      "tui.editor.yankPop" (do (when (and (= was :yank) (> (length (ed :kills)) 1))
                                 # The text the last yank put in gives way to the kill before it.
                                 (def ring (ed :kills))
                                 (array/insert ring 0 (array/pop ring))
                                 (push-undo ed :yank)
                                 (restore ed (ed :yank-before))
                                 (insert ed (last ring) :within))
                               (put ed :last :yank)
                               true)
      "tui.editor.undo" (do (when-let [s (array/pop (ed :undo))]
                              (array/push (ed :redo) (snapshot ed))
                              (restore ed s))
                          true)
      "tui.editor.redo" (do (when-let [s (array/pop (ed :redo))]
                              (array/push (ed :undo) (snapshot ed))
                              (restore ed s))
                          true)
      "tui.editor.transposeChars" (do (when (and (pos? col) (>= (length ln) 2))
                                        (push-undo ed :transpose)
                                        (def c (if (= col (length ln)) (dec col) col))
                                        (def a (ln (dec c)))
                                        (put ln (dec c) (ln c))
                                        (put ln c a)
                                        (put ed :col (inc c)))
                                      true)
      # Paragraphs (pa-tui `motion.rs`): a blank line (whitespace only)
      # separates them. Up goes to the paragraph's first line, or from there
      # to the previous one's; Down to the end of its last line, or from
      # there to the next one's.
      "tui.editor.cursorParagraphUp"
      (do (def start (paragraph-start ls row))
        (def target (if (and (= row start) (pos? start)) (paragraph-start ls (dec start)) start))
        (put ed :row target) (put ed :col 0)
        true)
      "tui.editor.cursorParagraphDown"
      (do (def end (paragraph-end ls row))
        (def target (if (and (= row end) (< end last-row)) (paragraph-end ls (inc end)) end))
        (put ed :row target) (put ed :col (length (ls target)))
        true)
      # A page is 30% of the terminal's rows, at least 5 (pa-tui `page_scroll`),
      # keeping the column as Up and Down do.
      "tui.editor.pageUp" (do (page ed -1) true)
      "tui.editor.pageDown" (do (page ed 1) true)
      # The next typed character is the one to jump to (`jump` below).
      "tui.editor.jumpForward" (do (put ed :jump :forward) true)
      "tui.editor.jumpBackward" (do (put ed :jump :backward) true)
      "tui.input.newLine" (do (insert ed "\n" :newline) true)
      false))
  (unless (index-of id ["tui.editor.cursorUp" "tui.editor.cursorDown" "tui.editor.pageUp" "tui.editor.pageDown"])
    (put ed :goal nil))
  handled)

(def- select-moves
  "Each selection action's cursor move (pa-tui's tui.editor.select* ids)."
  {"tui.editor.selectLeft" "tui.editor.cursorLeft" "tui.editor.selectRight" "tui.editor.cursorRight"
   "tui.editor.selectUp" "tui.editor.cursorUp" "tui.editor.selectDown" "tui.editor.cursorDown"
   "tui.editor.selectWordLeft" "tui.editor.cursorWordLeft" "tui.editor.selectWordRight" "tui.editor.cursorWordRight"
   "tui.editor.selectLineStart" "tui.editor.cursorLineStart" "tui.editor.selectLineEnd" "tui.editor.cursorLineEnd"
   "tui.editor.selectDocStart" "tui.editor.cursorDocStart" "tui.editor.selectDocEnd" "tui.editor.cursorDocEnd"
   "tui.editor.selectParagraphUp" "tui.editor.cursorParagraphUp"
   "tui.editor.selectParagraphDown" "tui.editor.cursorParagraphDown"})

(def- deletions
  "The actions that delete the selection instead of what they delete otherwise."
  ["tui.editor.deleteCharBackward" "tui.editor.deleteCharForward" "tui.editor.deleteWordBackward"
   "tui.editor.deleteWordForward" "tui.editor.deleteToLineStart" "tui.editor.deleteToLineEnd"])

(defn act
  ```Perform the editing action `id` (a tui.editor.* or tui.input.newLine
  keybinding id). A select action moves the cursor and keeps the anchor
  where the selection began (Up on the first line, Down on the last, go to
  its start or end rather than through the history); a deletion with a
  selection deletes it, and a newline replaces it; any other action ends
  the selection. Returns true
  when `id` is an editor action.```
  [ed id]
  (def move (select-moves id))
  (cond
    (= id "tui.editor.selectAll")
    (do (put ed :anchor [0 0])
      (put ed :row (dec (length (ed :lines))))
      (put ed :col (length (last (ed :lines))))
      true)
    move
    (let [anchor (or (ed :anchor) [(ed :row) (ed :col)])]
      (cond
        (and (= move "tui.editor.cursorUp") (zero? (ed :row))) (put ed :col 0)
        (and (= move "tui.editor.cursorDown") (= (ed :row) (dec (length (ed :lines)))))
        (put ed :col (length (line ed)))
        (edit ed move))
      (put ed :anchor anchor)
      true)
    (and (index-of id deletions) (selection ed)) (delete-selection ed)
    # A newline, as typing does, replaces a selection (its insert takes it out).
    (do (unless (= id "tui.input.newLine") (put ed :anchor nil)) (edit ed id))))

(defn layout
  ```The editor's visual rows at `width` columns: {:rows [text ...] :spans
  [[[text role] ...] ...] :cursor [row col]}, each logical line wrapped
  between clusters, the cursor at its visual row and column; :spans are the
  rows again with the selected text in role :selected.```
  [ed width]
  (def width (max 1 width))
  (def sel (selection ed))
  (def rows @[])
  (def spans @[])
  (var cursor [0 0])
  (eachp [r ln] (ed :lines)
    (var buf @"")
    (var row-spans @[])
    (var w 0)
    (defn push-cluster [g c]
      (def role (if (and sel (>= (compare [r c] (sel 0)) 0) (< (compare [r c] (sel 1)) 0)) :selected :text))
      (if (= role (get (last row-spans) 1))
        (put row-spans (dec (length row-spans)) [(string ((last row-spans) 0) g) role])
        (array/push row-spans [g role]))
      (buffer/push buf g))
    (defn end-row []
      (array/push rows (string buf))
      (array/push spans row-spans)
      (set buf @"")
      (set row-spans @[])
      (set w 0))
    (eachp [c g] ln
      (when (and (= r (ed :row)) (= c (ed :col)))
        (if (>= w width)
          (set cursor [(inc (length rows)) 0])
          (set cursor [(length rows) w])))
      (def gw (width/str-width g))
      (when (> (+ w gw) width)
        (end-row)
        (when (and (= r (ed :row)) (= c (ed :col))) (set cursor [(length rows) 0])))
      (push-cluster g c)
      (+= w gw))
    (when (and (= r (ed :row)) (= (ed :col) (length ln)))
      (if (>= w width)
        (do (end-row) (set cursor [(length rows) 0]))
        (set cursor [(length rows) w])))
    (end-row))
  {:rows rows :spans spans :cursor cursor})

(defn place
  ```Put the cursor at visual row `vrow` and column `vcol` of the editor's
  layout at `width` columns (a click): on the cluster under that column, or
  at the end of that visual row; a row past the last is the text's end.```
  [ed vrow vcol width]
  (def width (max 1 width))
  (var vr 0)
  (var placed false)
  (eachp [r ln] (ed :lines)
    (unless placed
      (var w 0)
      (var c 0)
      (while (and (not placed) (< c (length ln)))
        (def gw (width/str-width (ln c)))
        (when (> (+ w gw) width)
          # The visual row ends before this cluster.
          (when (= vr vrow) (put ed :row r) (put ed :col c) (set placed true))
          (++ vr)
          (set w 0))
        (unless placed
          (when (and (= vr vrow) (< vcol (+ w gw))) (put ed :row r) (put ed :col c) (set placed true))
          (+= w gw)
          (++ c)))
      (unless placed
        (when (= vr vrow) (put ed :row r) (put ed :col (length ln)) (set placed true))
        (++ vr))))
  (unless placed
    (put ed :row (dec (length (ed :lines))))
    (put ed :col (length (last (ed :lines)))))
  (put ed :goal nil)
  (put ed :last nil)
  ed)

(defn token-at-cursor
  ```The text before the cursor on its line back to the last space: the token
  autocomplete completes, with its start column.```
  [ed]
  (def ln (line ed))
  (var c (ed :col))
  (while (and (pos? c) (not= " " (ln (dec c)))) (-- c))
  [(string/join (array/slice ln c (ed :col))) c])

(defn replace-token
  "Replace columns [start, cursor) of the current line with `t` (a completion)."
  [ed start t]
  (push-undo ed :complete)
  (def ln (line ed))
  (put (ed :lines) (ed :row) (array/concat (array/slice ln 0 start) (map first (width/graphemes t)) (array/slice ln (ed :col))))
  (put ed :col (+ start (length (width/graphemes t))))
  (put ed :last nil)
  ed)
