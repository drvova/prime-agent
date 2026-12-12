# `sed [-n] [-E|-r] [-i[SUFFIX]] [-s] [-z] [-l N] [-e SCRIPT]... [-f FILE]... [FILE...]`
# (pa-shell util/sed.rs, with the rest of GNU sed 4.9's commands).
#
# Commands: s (flags g, p, N, i/I, m/M, e, w FILE; \U \L \u \l \E in the
# replacement), y, d, D, p, P, q [CODE], Q [CODE], =, l [N], a, i, c, n, N,
# h, H, g, G, x, z, F, v, r FILE, R FILE, w FILE, W FILE, e [COMMAND], #
# comments (#n on the first line is -n), {...}, :label and the branches b,
# t and T; GNU's numeric escapes \xHH, \oNNN and \dNNN in a regex, a
# replacement (as literal text), `y` and a/i/c text; addresses are a line, $, /regex/ (with I and M), \cregexc,
# first~step, 0,/regex/, addr,+N, addr,~N and ranges, each with !. A script
# GNU sed refuses is refused with its words (`sed: -e expression #1, char
# N: ...`, status 1). `e` and s///e run their command on the shell that runs
# sed. -z (--null-data) reads and writes lines ended by NUL bytes, as GNU
# sed does (`a`'s text still ends in a newline). --debug is the program's.

(import ../streams :as io)
(import ../regex :as re)
(import ./invocation :as inv)

(defn- bad
  "Refuse the script as GNU sed does: `msg` after `at` characters of it."
  [msg at]
  (error @{:sed/bad msg :at at}))

(defn- numeric-escape
  ```GNU sed's `\xHH`, `\oNNN` and `\dNNN` at `j` of `src` (just past the
  backslash): [byte next-j], or nil when no digit follows the letter.```
  [src j]
  (def [base width digits]
    (case (get src j) 120 [16 2 "0123456789abcdefABCDEF"] 111 [8 3 "01234567"] 100 [10 3 "0123456789"] [nil 0 ""]))
  (when base
    (var k (inc j))
    (while (and (< k (+ j 1 width)) (get src k) (string/find (string/from-bytes (src k)) digits)) (++ k))
    (when (> k (inc j))
      [(band 255 (scan-number (string/slice src (inc j) k) base)) k])))

(defn- with-numeric-escapes
  ```The text `src` with its numeric escapes replaced by the bytes they name (a
  regex or a `y` string: GNU sed reads the byte as if written there),
  other escapes kept as written.```
  [src]
  (def out @"")
  (var j 0)
  (while (< j (length src))
    (def c (src j))
    (if (and (= c 92) (< (inc j) (length src)))
      (if-let [[b next] (numeric-escape src (inc j))]
        (do (buffer/push-byte out b) (set j next))
        (do (buffer/push-byte out c (src (inc j))) (+= j 2)))
      (do (buffer/push-byte out c) (++ j))))
  (string out))

(defn- parse-script
  ```The program in `text`: {:prog instructions :labels {name index}
  :quiet (a `#n` first line)}. An instruction is a table; `{` holds the
  index past its `}`, a branch its label.```
  [text ere]
  (def n (length text))
  (var i 0)
  (defn peek [] (get text i))
  (defn skip-blanks [] (while (index-of (peek) [32 9]) (++ i)))
  (defn number []
    (def m (peg/match ~(<- (some (range "09"))) text i))
    (when m (+= i (length (m 0))) (scan-number (m 0))))
  (defn delimited [d what]
    # The text up to the next unescaped `d`: escapes kept, but an escaped
    # delimiter is the delimiter itself and `\n` a newline's escape.
    (def buf @"")
    (var done false)
    (while (not done)
      (def c (peek))
      (++ i)
      (cond
        (nil? c) (bad (string "unterminated `" what "' command") n)
        (= c d) (set done true)
        (= c 92) (let [e (peek)]
                   (++ i)
                   (cond (= e d) (buffer/push-byte buf e)
                         (and (= e 110) (not= d 110)) (buffer/push buf "\\n")
                         (nil? e) (buffer/push-byte buf 92)
                         (buffer/push-byte buf 92 e)))
        (= c 10) (bad (string "unterminated `" what "' command") i)
        (buffer/push-byte buf c)))
    (string buf))
  (var seen-regex false)
  (defn compile [src icase multiline]
    # An empty regex is the last one used, found as the script runs.
    (when (and (empty? src) (not seen-regex)) (bad "no previous regular expression" 0))
    (set seen-regex true)
    (unless (empty? src)
      (try (re/compile (with-numeric-escapes src) :extended ere :icase icase :multiline multiline)
        ([e] (inv/unsupported (string "the expression (" e ")"))))))
  (defn regex-address [d]
    (def src (delimited d "address regex"))
    (var icase false) (var multiline false)
    (while (index-of (peek) [73 77])
      (if (= (peek) 73) (set icase true) (set multiline true))
      (++ i))
    [:re (compile src icase multiline)])
  (defn address []
    (def c (peek))
    (cond
      (= c 36) (do (++ i) [:last])
      (= c 47) (do (++ i) (regex-address 47))
      (= c 92) (do (++ i) (def d (peek)) (++ i) (regex-address d))
      (and c (<= 48 c 57))
      (let [first (number)]
        (if (= (peek) 126) (do (++ i) [:step first (or (number) 0)]) [:line first]))))
  (defn text-arg []
    # a, i, c: `a\` and the lines after it (a line that ends in `\` goes
    # on), or GNU's `a text` on the rest of this line.
    (skip-blanks)
    (when (= (peek) 92)
      (++ i)
      (when (= (peek) 10) (++ i)))
    (def buf @"")
    (while (and (peek) (not= (peek) 10))
      (if (= (peek) 92)
        (if-let [[b next] (numeric-escape text (inc i))]
          (do (buffer/push-byte buf b) (set i next))
          (do (when-let [e (get text (inc i))] (buffer/push-byte buf e)) (+= i 2)))
        (do (buffer/push-byte buf (peek)) (++ i))))
    (string buf))
  (defn label-arg [ends]
    # A label runs to the end of the line or one of the bytes `ends`: GNU
    # sed ends `:`'s at `;` and `}`, and a jump's at a blank too, so
    # `/x/{s//y/;b}` closes its block.
    (skip-blanks)
    (def start i)
    (while (and (peek) (not= (peek) 10) (not (index-of (peek) ends))) (++ i))
    (string/trimr (string/slice text start i)))
  (defn file-arg []
    (skip-blanks)
    (def start i)
    (while (and (peek) (not= (peek) 10)) (++ i))
    (def f (string/slice text start i))
    (when (empty? f) (bad "missing filename in r/R/w/W commands" i))
    f)
  (defn replacement [src]
    # The pieces of an `s` replacement: text, [:group n], [:case :upper /
    # :lower / :none] up to the next, [:next :upper / :lower] for one character.
    (def pieces @[])
    (def buf @"")
    (defn flush [] (unless (empty? buf) (array/push pieces (string buf)) (buffer/clear buf)))
    (var j 0)
    (while (< j (length src))
      (def r (src j))
      (cond
        (= r 38) (do (flush) (array/push pieces [:group 0]))
        # A numeric escape's byte is literal text, even `&` or `\`.
        (and (= r 92) (numeric-escape src (inc j)))
        (let [[b next] (numeric-escape src (inc j))]
          (buffer/push-byte buf b)
          (set j (dec next)))
        (and (= r 92) (< (inc j) (length src)))
        (let [d (src (inc j))]
          (++ j)
          (cond
            (<= 48 d 57) (do (flush) (array/push pieces [:group (- d 48)]))
            (index-of d [85 76 69]) (do (flush) (array/push pieces [:case (case d 85 :upper 76 :lower :none)]))
            (index-of d [117 108]) (do (flush) (array/push pieces [:next (if (= d 117) :upper :lower)]))
            (= d 110) (buffer/push buf "\n")
            (= d 116) (buffer/push buf "\t")
            (= d 114) (buffer/push buf "\r")
            (= d 102) (buffer/push buf "\f")
            (= d 118) (buffer/push buf "\v")
            (= d 97) (buffer/push buf "\a")
            (buffer/push-byte buf d)))
        (buffer/push-byte buf r))
      (++ j))
    (flush)
    pieces)
  (def out @[])
  (def blocks @[])
  (def labels @{})
  (def quiet (and (string/has-prefix? "#n" text) (or (= n 2) (= (get text 2) 10))))
  (defn end-command []
    (skip-blanks)
    (def c (peek))
    (cond
      (index-of c [59 10]) (++ i)
      (= c 35) nil
      (or (nil? c) (= c 125)) nil
      (bad "extra characters after command" (inc i))))
  (while (< i n)
    (while (index-of (peek) [32 9 10 59]) (++ i))
    (when (< i n)
      (def ins @{})
      (when-let [a (address)]
        (put ins :a1 a)
        (skip-blanks)
        (when (= (peek) 44)
          (++ i)
          (skip-blanks)
          (case (peek)
            43 (do (++ i) (put ins :a2 [:plus (or (number) (bad "expected newer version of sed" i))]))
            126 (do (++ i) (put ins :a2 [:mult (or (number) (bad "expected newer version of sed" i))]))
            (put ins :a2 (or (address) (bad "unexpected `,'" i))))))
      (when (and (= (ins :a1) [:line 0]) (not= (get-in ins [:a2 0]) :re))
        (bad "invalid usage of line address 0" i))
      (skip-blanks)
      (when (= (peek) 33) (put ins :negate true) (++ i) (skip-blanks))
      (def c (peek))
      (++ i)
      (case c
        nil (bad "missing command" i)
        35 (do (when (ins :a1) (bad "comments don't accept any addresses" i))
             (while (and (peek) (not= (peek) 10)) (++ i))
             (put ins :cmd :comment))
        58 (do (when (ins :a1) (bad ": doesn't want any addresses" i))
             (def name (label-arg [59 125]))
             (when (empty? name) (bad "\":\" lacks a label" i))
             (when (= (peek) 59) (++ i))
             (put labels name (length out))
             (put ins :cmd :comment))
        123 (do (put ins :cmd :block) (array/push blocks (length out)))
        125 (do (when (ins :a1) (bad "unexpected `}'" i))
              (put ins :cmd :end)
              (def open (or (array/pop blocks) (bad "unexpected `}'" i)))
              (put (out open) :end (inc (length out)))
              (end-command))
        115 (let [d (peek)]
              (++ i)
              (def src (delimited d "s"))
              (def rep (delimited d "s"))
              (var icase false) (var multiline false) (var going true)
              (while going
                (def f (peek))
                (cond
                  (= f 103) (do (when (ins :global) (bad "multiple `g' options to `s' command" (inc i))) (put ins :global true) (++ i))
                  (= f 112) (do (when (ins :print) (bad "multiple `p' options to `s' command" (inc i))) (put ins :print true) (++ i))
                  (index-of f [105 73]) (do (set icase true) (++ i))
                  (index-of f [109 77]) (do (set multiline true) (++ i))
                  (= f 101) (do (put ins :exec true) (++ i))
                  (and f (<= 48 f 57)) (do (when (ins :nth) (bad "multiple number options to `s' command" (inc i)))
                                         (def k (number))
                                         (when (= k 0) (bad "number option to `s' command may not be zero" i))
                                         (put ins :nth k))
                  (= f 119) (do (++ i) (put ins :wfile (file-arg)) (set going false))
                  (set going false)))
              (unless (or (nil? (peek)) (index-of (peek) [32 9 10 59 125 35]))
                (bad "unknown option to `s'" (inc i)))
              (put ins :cmd :s)
              (put ins :re (compile src icase multiline))
              (put ins :rep (replacement rep))
              (unless (ins :wfile) (end-command)))
        121 (let [d (peek)]
              (++ i)
              (defn unescape [s]
                (string/join (peg/match ~(any (+ (* "\\n" (constant "\n")) (* "\\t" (constant "\t"))
                                                 (* "\\\\" (constant "\\")) (<- 1))) s)))
              (def from (unescape (with-numeric-escapes (delimited d "y"))))
              (def to (unescape (with-numeric-escapes (delimited d "y"))))
              (unless (= (length from) (length to)) (bad "strings for `y' command are different lengths" i))
              (put ins :cmd :y)
              (put ins :map (tabseq [k :range [0 (length from)]] (from k) (to k)))
              (end-command))
        97 (do (put ins :cmd :a) (put ins :text (text-arg)))
        105 (do (put ins :cmd :i) (put ins :text (text-arg)))
        99 (do (put ins :cmd :c) (put ins :text (text-arg)))
        98 (do (put ins :cmd :b) (put ins :label (label-arg [59 125 32 9])) (end-command))
        116 (do (put ins :cmd :t) (put ins :label (label-arg [59 125 32 9])) (end-command))
        84 (do (put ins :cmd :T) (put ins :label (label-arg [59 125 32 9])) (end-command))
        114 (do (put ins :cmd :r) (put ins :file (file-arg)))
        82 (do (put ins :cmd :R) (put ins :file (file-arg)))
        119 (do (put ins :cmd :w) (put ins :file (file-arg)))
        87 (do (put ins :cmd :W) (put ins :file (file-arg)))
        101 (do (put ins :cmd :e) (skip-blanks)
              (def start i)
              (while (and (peek) (not= (peek) 10)) (++ i))
              (put ins :command (string/slice text start i)))
        108 (do (put ins :cmd :l) (skip-blanks) (put ins :width (number)) (end-command))
        113 (do (put ins :cmd :q) (skip-blanks) (put ins :code (number)) (end-command))
        81 (do (put ins :cmd :Q) (skip-blanks) (put ins :code (number)) (end-command))
        118 (do (put ins :cmd :comment) (label-arg [59]) (end-command))
        (let [cmd (get {100 :d 68 :D 112 :p 80 :P 61 := 110 :n 78 :N 104 :h 72 :H 103 :g 71 :G 120 :x 122 :z 70 :F} c)]
          (unless cmd (bad (string "unknown command: `" (string/from-bytes c) "'") i))
          (put ins :cmd cmd)
          (end-command)))
      (array/push out ins)))
  (unless (empty? blocks) (bad "unmatched `{'" 0))
  (each ins out
    (when-let [name (ins :label)]
      (unless (or (empty? name) (labels name))
        (error @{:sed/bad (string "can't find label for jump to `" name "'") :exit 4}))))
  {:prog out :labels labels :quiet quiet})

(defn- convert-case
  "`s` with the case conversion of a replacement applied."
  [s mode]
  (case mode :upper (string/ascii-upper s) :lower (string/ascii-lower s) s))

(defn- search
  ```The first match of `rx` in `ps` at or after `at`. With -z (`delim` a
  NUL) an M regex is matched as GNU sed does, against each NUL-separated
  piece of the pattern space on its own: `^` and `$` hold at a piece's
  ends (not at a newline) and no match crosses a NUL.```
  [rx ps at delim]
  (if (and (= delim "\0") (rx :multiline))
    (do
      (def rx (merge rx {:multiline false}))
      (var found nil)
      (var start at)
      (var beg (if-let [nul (last (string/find-all "\0" (string/slice ps 0 (min at (length ps)))))] (inc nul) 0))
      (while (and (nil? found) start)
        (def end (or (string/find "\0" ps start) (length ps)))
        (when-let [m (re/find rx (string/slice ps beg end) (- start beg))]
          (set found {:start (+ beg (m :start)) :end (+ beg (m :end))
                      :groups (map |(when $ [(+ beg ($ 0)) (+ beg ($ 1))]) (m :groups))}))
        (set start (when (< end (length ps)) (inc end)))
        (set beg start))
      found)
    (re/find rx ps at)))

(defn- replace-matches
  "Apply an `s` instruction with regex `rx` to `ps` (lines ended by `delim`): [new changed?]."
  [ins rx ps delim]
  (def out @"")
  (var at 0) (var count 0) (var changed false) (var going true)
  # Where the last non-empty match ended: an empty match there is not a
  # match (`s/b*/X/g` on abc is XaXcX).
  (var last-end nil)
  (while (and going (<= at (length ps)))
    (def m (search rx ps at delim))
    (cond
      (nil? m)
      (set going false)
      (and (= (m :start) (m :end) last-end))
      (do (when (< at (length ps)) (buffer/push-byte out (ps at)))
        (set last-end nil)
        (++ at))
      (do
        (++ count)
        (def take (if (ins :nth) (>= count (ins :nth)) true))
        (buffer/push out (string/slice ps at (m :start)))
        (if take
          (do
            (set changed true)
            (var mode :none)
            (var next-mode nil)
            (defn put-text [s]
              (def s (convert-case s mode))
              (if (and next-mode (not (empty? s)))
                (do (buffer/push out (convert-case (string/slice s 0 1) next-mode) (string/slice s 1))
                  (set next-mode nil))
                (buffer/push out s)))
            (each piece (ins :rep)
              (if (string? piece)
                (put-text piece)
                (case (piece 0)
                  :group (if (= 0 (piece 1))
                           (put-text (string/slice ps (m :start) (m :end)))
                           (when-let [g (get (m :groups) (dec (piece 1)))] (put-text (string/slice ps (g 0) (g 1)))))
                  :case (do (set mode (piece 1)) (set next-mode nil))
                  :next (set next-mode (piece 1))))))
          (buffer/push out (string/slice ps (m :start) (m :end))))
        (if (= (m :end) (m :start))
          (do (when (< (m :end) (length ps)) (buffer/push-byte out (ps (m :end)))) (set at (inc (m :end))))
          (do (set at (m :end)) (set last-end at)))
        (when (and take (not (ins :global))) (set going false)))))
  (when (< at (length ps)) (buffer/push out (string/slice ps at)))
  [(string out) changed])

(defn- unambiguous
  ```The pattern space as `l` shows it: C escapes, other unprintable bytes
  in octal, `$` at the end (the line's end is the caller's), and lines wrapped with `\` before `width`
  characters (0 or 1: no wrapping past each character).```
  [ps width]
  (def out @"")
  (var col 0)
  (each c ps
    (def piece (case c
                 92 "\\\\" 7 "\\a" 8 "\\b" 12 "\\f" 10 "\\n" 13 "\\r" 9 "\\t" 11 "\\v"
                 (if (<= 32 c 126) (string/from-bytes c) (string/format "\\%03o" c))))
    (when (and (> width 0) (> (+ col (length piece)) (dec width)))
      (buffer/push out "\\\n")
      (set col 0))
    (buffer/push out piece)
    (+= col (length piece)))
  (string out "$"))

(defn- run-script
  ```Run the parsed script `script` over the lines of `inputs` ([name input]
  pairs, read as one stream). `ctx` holds :write (fn [s]), :quiet, the
  `l` width, :delim (the byte that ends a line: a newline, or NUL with
  -z), :files (the w files' outputs by name), :run-command (fn [command]
  output) for `e`, and the state a run keeps (:line, :hold, :last-re).
  Returns the exit code when a q or Q ended the input, else nil.```
  [script inputs ctx]
  (def prog (script :prog))
  (def delim (ctx :delim))
  (def labels (script :labels))
  (def quiet (ctx :quiet))
  # Inputs read one line ahead, so `$` knows the last line.
  (var at 0)
  (var current nil)
  (defn fetch []
    (var got nil)
    (while (and (nil? got) (or current (< at (length inputs))))
      (unless current (set current (inputs at)) (++ at))
      (if-let [l (io/read-line-raw (current 1) delim)]
        (set got [;l (current 0)])
        (set current nil)))
    got)
  (var ahead (fetch))
  (var line-info nil)
  (defn next-line []
    (def l ahead)
    (when l
      (set ahead (fetch))
      (set line-info l)
      (put ctx :line (inc (ctx :line))))
    (when l (l 0)))
  (defn last? [] (nil? ahead))
  # GNU sed ends a line that had no newline only when more output follows.
  (var missing-newline false)
  (defn write [s]
    (when missing-newline ((ctx :write) delim) (set missing-newline false))
    ((ctx :write) s))
  (defn emit-ps [s]
    (write s)
    (if (or (line-info 1) (not (last?))) ((ctx :write) delim) (set missing-newline true)))
  (defn regex [rx]
    (def rx (or rx (ctx :last-re) (error @{:sed/bad "no previous regular expression" :at 0})))
    (put ctx :last-re rx)
    rx)
  (defn hit [a ps]
    (case (a 0)
      :line (= (ctx :line) (a 1))
      :last (last?)
      :re (truthy? (search (regex (a 1)) ps 0 delim))
      :step (let [[_ first step] a ln (ctx :line)]
              (if (= step 0) (= ln first) (and (>= ln first) (= 0 (% (- ln first) step)))))))
  (defn selected? [ins ps]
    (def sel
      (cond
        (nil? (ins :a1)) true
        (nil? (ins :a2)) (hit (ins :a1) ps)
        (ins :active)
        (do (def a2 (ins :a2))
          (def ln (ctx :line))
          (when (case (a2 0)
                  :line (>= ln (a2 1))
                  :plus (>= ln (+ (ins :start) (a2 1)))
                  :mult (= 0 (% ln (a2 1)))
                  (hit a2 ps))
            (put ins :active false))
          true)
        # 0,/re/: the range is open before the first line, so the regex
        # can end it on line 1.
        (and (= (ins :a1) [:line 0]) (not (ins :opened)))
        (do (put ins :opened true)
          (if (hit (ins :a2) ps) true (do (put ins :active true) true)))
        (hit (ins :a1) ps)
        (do (put ins :active true) (put ins :start (ctx :line))
          (def a2 (ins :a2))
          (def ln (ctx :line))
          (when (case (a2 0)
                  :line (<= (a2 1) ln)
                  :plus (= 0 (a2 1))
                  # GNU sed looks for the multiple from the next line on:
                  # 2,~2 is lines 2 to 4.
                  :mult (<= (a2 1) 0)
                  false)
            (put ins :active false))
          true)
        false))
    (if (ins :negate) (not sel) sel))
  (defn write-file [name s]
    ((((ctx :files) name) :write) s))
  (var result nil)
  (var restart-with nil)
  (def appended @[])
  (defn flush-appended []
    (each [kind x] appended
      (case kind
        :text (write x)
        :file (when-let [text (inv/read-text (ctx :u) (x 0) (fn [_] nil))]
                (write text)
                (unless (or (empty? text) (string/has-suffix? "\n" text)) (set missing-newline true)))))
    (array/clear appended))
  (while (and (nil? result) (or restart-with (not (last?))))
    (var ps (or restart-with (next-line)))
    (set restart-with nil)
    (put ctx :replaced false)
    (var deleted false)
    (var pc 0)
    (var ended false)
    (defn jump [label] (set pc (if (empty? label) (length prog) (labels label))))
    (defn read-next []
      (unless quiet (emit-ps ps))
      (flush-appended)
      (put ctx :replaced false)
      (next-line))
    (while (and (not ended) (< pc (length prog)))
      (def ins (prog pc))
      (++ pc)
      (if (not (selected? ins ps))
        (when (= (ins :cmd) :block) (set pc (ins :end)))
        (case (ins :cmd)
          :block nil
          :end nil
          :comment nil
          :s (let [[nps changed] (replace-matches ins (regex (ins :re)) ps delim)]
               (when changed
                 (set ps (if (ins :exec) (string/trimr ((ctx :run-command) nps) "\n") nps))
                 (put ctx :replaced true)
                 (when (ins :print) (emit-ps ps))
                 (when (ins :wfile) (write-file (ins :wfile) (string ps delim)))))
          :y (set ps (string/from-bytes ;(map |(get (ins :map) $ $) ps)))
          :p (emit-ps ps)
          :P (do (write (string/slice ps 0 (or (string/find delim ps) (length ps)))) ((ctx :write) delim))
          := (write (string (ctx :line) delim))
          :l (write (string (unambiguous ps (or (ins :width) (ctx :width))) delim))
          :F (write (string (if (= (line-info 2) :stdin) "-" (line-info 2)) delim))
          :z (set ps "")
          :a (array/push appended [:text (string (ins :text) "\n")])
          :r (array/push appended [:file [(ins :file)]])
          :R (when-let [l (io/read-line-raw ((ctx :readers) (ins :file)) delim)]
               (array/push appended [:text (string (l 0) delim)]))
          :w (write-file (ins :file) (string ps delim))
          :W (write-file (ins :file) (string (string/slice ps 0 (or (string/find delim ps) (length ps))) delim))
          :e (if (empty? (ins :command))
               (set ps (string/trimr ((ctx :run-command) ps) "\n"))
               (write ((ctx :run-command) (ins :command))))
          :i (write (string (ins :text) delim))
          :c (do (when (or (ins :negate) (nil? (ins :a2)) (not (ins :active))) (write (string (ins :text) delim)))
               (set deleted true) (set ended true))
          :d (do (set deleted true) (set ended true))
          :D (if-let [nl (string/find delim ps)]
               (do (set restart-with (string/slice ps (inc nl))) (set deleted true) (set ended true))
               (do (set deleted true) (set ended true)))
          :h (put ctx :hold ps)
          :H (put ctx :hold (string (ctx :hold) delim ps))
          :g (set ps (ctx :hold))
          :G (set ps (string ps delim (ctx :hold)))
          :x (let [h (ctx :hold)] (put ctx :hold ps) (set ps h))
          :b (jump (ins :label))
          :t (when (ctx :replaced) (put ctx :replaced false) (jump (ins :label)))
          :T (if (ctx :replaced) (put ctx :replaced false) (jump (ins :label)))
          :n (if (last?)
               (do (set ended true) (set result 0))
               (set ps (read-next)))
          :N (if (last?)
               (do (set ended true) (set result 0))
               (let [prev ps]
                 (flush-appended)
                 (put ctx :replaced false)
                 (set ps (string prev delim (next-line)))))
          :q (do (set ended true) (set result (or (ins :code) 0)))
          :Q (do (set ended true) (set deleted true) (set result (or (ins :code) 0))))))
    (unless (or deleted quiet) (emit-ps ps))
    (flush-appended))
  result)

(defn sed
  "`sed [-n] [-E|-r] [-i[SUFFIX]] [-s] [-z] [-l N] [-e SCRIPT]... [-f FILE]... [FILE...]`"
  [u]
  (def args (u :args))
  (def scripts @[])
  (def files @[])
  (var quiet false) (var ere false) (var in-place nil) (var separate false) (var width 70) (var delim "\n")
  (var i 0)
  (var only-operands false)
  (defn width-arg [v]
    (or (when-let [k (and v (scan-number v))] (when (and (int? k) (>= k 0)) k))
        (inv/unsupported (string "the line length " v))))
  (while (< i (length args))
    (def a (args i))
    (cond
      (or only-operands (= a "-") (not (string/has-prefix? "-" a))) (array/push files a)
      (= a "--") (set only-operands true)
      (index-of a ["--quiet" "--silent"]) (set quiet true)
      (= a "--regexp-extended") (set ere true)
      (= a "--separate") (set separate true)
      (index-of a ["--null-data" "--zero-terminated"]) (set delim "\0")
      (string/has-prefix? "--in-place" a) (set in-place (if (string/has-prefix? "--in-place=" a) (string/slice a 11) ""))
      (= a "--expression") (array/push scripts (or (get args (++ i)) (inv/unsupported "-e without a script")))
      (string/has-prefix? "--expression=" a) (array/push scripts (string/slice a 13))
      (string/has-prefix? "--line-length=" a) (set width (width-arg (string/slice a 14)))
      (string/has-prefix? "--" a) (inv/unsupported (string "option " a))
      (do (var j 1)
        (while (< j (length a))
          (case (a j)
            110 (set quiet true) 69 (set ere true) 114 (set ere true) 115 (set separate true) 122 (set delim "\0")
            105 (do (set in-place (string/slice a (inc j))) (set j (length a)))
            108 (do (set width (width-arg (if (< (inc j) (length a)) (string/slice a (inc j)) (get args (++ i)))))
                  (set j (length a)))
            101 (do (array/push scripts (if (< (inc j) (length a)) (string/slice a (inc j)) (or (get args (++ i)) (inv/unsupported "-e without a script"))))
                  (set j (length a)))
            102 (let [f (if (< (inc j) (length a)) (string/slice a (inc j)) (or (get args (++ i)) (inv/unsupported "-f without a file")))]
                  (array/push scripts [:file f]) (set j (length a)))
            (inv/unsupported (string "option -" (string/from-bytes (a j)))))
          (++ j))))
    (++ i))
  (when (empty? scripts)
    (if (empty? files)
      (do (inv/err u "Usage: sed [OPTION]... {script-only-if-no-other-script} [input-file]...\n") (break 1))
      (do (array/push scripts (first files)) (array/remove files 0))))
  (var unreadable nil)
  (def texts (seq [s :in scripts]
               (if (tuple? s)
                 (or (inv/read-text u (s 1) (fn [why] (set unreadable (string "sed: couldn't open file " (s 1) ": " why)))) "")
                 s)))
  (when unreadable (inv/err u unreadable "\n") (break 1))
  (def parsed (try (parse-script (string/join texts "\n") ere)
                ([e f] (if (and (table? e) (e :sed/bad)) e (propagate e f)))))
  (when (parsed :sed/bad)
    # GNU sed numbers a fault in one -e script by its character; one in a
    # script of several, or of a file, is the program's to word.
    (cond
      (parsed :exit) (inv/err u "sed: " (parsed :sed/bad) "\n")
      (and (= 1 (length scripts)) (string? (first scripts)))
      (inv/err u "sed: -e expression #1, char " (parsed :at) ": " (parsed :sed/bad) "\n")
      (inv/unsupported "this script"))
    (break (or (parsed :exit) 1)))
  # The w files are opened, and emptied, before any line is read.
  (def outputs @{})
  (def readers @{})
  (each ins (parsed :prog)
    (when-let [name (or (ins :wfile) (when (index-of (ins :cmd) [:w :W]) (ins :file)))]
      (unless (outputs name)
        (put outputs name (or (inv/descriptor u name)
                              (if (= name "/dev/null") (io/null-output)
                                (let [f (file/open (inv/path u name) :wb)]
                                  (unless f (inv/err u "sed: couldn't open file " name ": Permission denied\n") (break 4))
                                  (io/file-output f)))))))
    (when (= (ins :cmd) :R)
      (put readers (ins :file) (or (inv/open-input u (ins :file) (fn [_] nil)) (io/no-input)))))
  (def state @{:u u :line 0 :hold "" :quiet (or quiet (parsed :quiet)) :width width :delim delim :files outputs :readers readers
               :run-command (fn [command]
                              (def captured (io/buffer-output (* 32 1024 1024)))
                              ((u :run) ["eval" command] {0 (io/no-input) 1 captured 2 (u :err)})
                              (string (captured :buf)))})
  (var status 0)
  (defn missing [f] (inv/err u "sed: can't read " f ": No such file or directory\n") (set status 2))
  (defn reset [] (put state :line 0) (each ins (parsed :prog) (put ins :active false) (put ins :opened false)))
  (defer (eachp [name o] outputs (unless (inv/descriptor u name) ((o :close))))
    (if in-place
      (each f files
        (def p (inv/path u f))
        (if (= :file (os/stat p :mode))
          (let [text (slurp p) out @""]
            (reset)
            (run-script parsed [[f (io/input-of-string text)]] (put state :write |(buffer/push out $)))
            (unless (= in-place "") (spit (string p in-place) text))
            # The edited text replaces the file whole, as GNU sed does: a
            # symbolic link stays one and a hard link keeps the old text.
            (def target (os/realpath p))
            (def fresh (string target ".sed-" (string/join (map |(string/format "%02x" $) (os/cryptorand 6)))))
            (spit fresh out)
            (os/chmod fresh (os/stat target :int-permissions))
            (os/rename fresh target))
          (missing f)))
      (do
        (put state :write |(inv/out u $))
        # Without -s the files are one stream, `$` its last line.
        (def inputs (keep (fn [f] (when-let [in (inv/open-input u f (fn [why] (missing f)))]
                                    [(if (= f "-") :stdin f) in]))
                          (if (empty? files) ["-"] files)))
        (if separate
          (do (var code nil)
            (each input inputs
              (unless code (reset) (set code (run-script parsed [input] state))))
            (when code (set status code)))
          (when-let [code (run-script parsed inputs state)] (set status code))))))
  status)
