# `sed [-n] [-E|-r] [-i[SUFFIX]] [-s] [-e SCRIPT]... [-f FILE]... [FILE...]`
# (pa-shell util/sed.rs).
#
# Commands: s (flags g, p, i/I, a number), y, d, D, p, P, q, Q, =, a, i, c,
# n, N, h, H, g, G, x, {...}, with line, $, /regex/, first~step, addr,+N and
# range addresses and !. Branches and labels, files read or written by the
# script, and \U-style case conversion are not implemented: such a script
# goes to the program.

(import ../streams :as io)
(import ../regex :as re)
(import ./invocation :as inv)

(defn- parse-script
  "The instructions of `text`: an array of tables, `{` holding the index past its `}`."
  [text ere]
  (def n (length text))
  (var i 0)
  (defn peek [] (get text i))
  (defn skip-blanks [] (while (index-of (peek) [32 9]) (++ i)))
  (defn number []
    (def m (peg/match ~(<- (some (range "09"))) text i))
    (when m (+= i (length (m 0))) (scan-number (m 0))))
  (defn delimited [d]
    (def buf @"")
    (var done false)
    (while (not done)
      (def c (peek))
      (++ i)
      (cond
        (nil? c) (inv/unsupported "an unterminated command")
        (= c d) (set done true)
        (= c 92) (let [e (peek)]
                   (++ i)
                   (cond (= e d) (buffer/push-byte buf e)
                         (and (= e 110) (not= d 110)) (buffer/push buf "\\n")
                         (nil? e) (buffer/push-byte buf 92)
                         (buffer/push-byte buf 92 e)))
        (= c 10) (if (= d 10) (set done true) (buffer/push-byte buf c))
        (buffer/push-byte buf c)))
    (string buf))
  (defn compile [src icase]
    (when (empty? src) (inv/unsupported "an empty regular expression"))
    (try (re/compile src :extended ere :icase icase)
      ([e] (inv/unsupported (string "the expression (" e ")")))))
  (defn regex [d]
    (def src (delimited d))
    (def icase (= (peek) 73))
    (when icase (++ i))
    (compile src icase))
  (defn address []
    (def c (peek))
    (cond
      (= c 36) (do (++ i) [:last])
      (= c 47) (do (++ i) [:re (regex 47)])
      (= c 92) (do (++ i) (def d (peek)) (++ i) [:re (regex d)])
      (and c (<= 48 c 57))
      (let [first (number)]
        (if (= (peek) 126) (do (++ i) [:step first (or (number) 0)]) [:line first]))))
  (defn text-arg []
    # a, i, c: `a\` then the next line, or (GNU) the rest of this line.
    (skip-blanks)
    (when (= (peek) 92) (++ i) (when (= (peek) 10) (++ i)))
    (def buf @"")
    (while (and (peek) (not= (peek) 10))
      (if (and (= (peek) 92) (get text (inc i)))
        (do (buffer/push-byte buf (get text (inc i))) (+= i 2))
        (do (buffer/push-byte buf (peek)) (++ i))))
    (string buf))
  (def out @[])
  (def blocks @[])
  (defn end-command []
    (skip-blanks)
    (def c (peek))
    (cond
      (index-of c [59 10]) (++ i)
      (or (nil? c) (= c 125)) nil
      (inv/unsupported (string "the text after a command: " (string/slice text i)))))
  (while (< i n)
    (while (index-of (peek) [32 9 10 59]) (++ i))
    (when (< i n)
      (def ins @{})
      (when-let [a (address)]
        (put ins :a1 a)
        (when (= (peek) 44)
          (++ i)
          (if (= (peek) 43)
            (do (++ i) (put ins :a2 [:plus (or (number) (inv/unsupported "an address +"))]))
            (put ins :a2 (or (address) (inv/unsupported "a range without its end"))))))
      (skip-blanks)
      (when (= (peek) 33) (put ins :negate true) (++ i) (skip-blanks))
      (def c (peek))
      (++ i)
      (case c
        123 (do (put ins :cmd :block) (array/push blocks (length out)))
        125 (do (put ins :cmd :end)
              (def open (or (array/pop blocks) (inv/unsupported "an unmatched }")))
              (put (out open) :end (inc (length out)))
              (end-command))
        115 (let [d (peek)]
              (++ i)
              (def src (delimited d))
              (def rep (delimited d))
              (def flags ((peg/match ~(<- (any (set "gpiI0123456789"))) text i) 0))
              (+= i (length flags))
              (put ins :cmd :s)
              (put ins :re (compile src (truthy? (or (string/find "i" flags) (string/find "I" flags)))))
              (put ins :rep rep)
              (put ins :global (truthy? (string/find "g" flags)))
              (put ins :nth (scan-number (string/join (map string/from-bytes (filter |(<= 48 $ 57) flags)))))
              (put ins :print (truthy? (string/find "p" flags)))
              (end-command))
        121 (let [d (peek)]
              (++ i)
              (def from (delimited d))
              (def to (delimited d))
              (unless (= (length from) (length to)) (inv/unsupported "y with sets of different lengths"))
              (put ins :cmd :y)
              (put ins :map (tabseq [k :range [0 (length from)]] (from k) (to k)))
              (end-command))
        97 (do (put ins :cmd :a) (put ins :text (text-arg)))
        105 (do (put ins :cmd :i) (put ins :text (text-arg)))
        99 (do (put ins :cmd :c) (put ins :text (text-arg)))
        (let [cmd (get {100 :d 68 :D 112 :p 80 :P 113 :q 81 :Q 61 := 110 :n 78 :N 104 :h 72 :H 103 :g 71 :G 120 :x} c)]
          (unless cmd (inv/unsupported (string "the command " (if c (string/from-bytes c) "(end)"))))
          (put ins :cmd cmd)
          (end-command)))
      (array/push out ins)))
  (unless (empty? blocks) (inv/unsupported "an unmatched {"))
  out)

(defn- replace-once
  "Apply an `s` instruction to `ps`: [new changed?]."
  [ins ps]
  (def out @"")
  (var at 0) (var count 0) (var changed false) (var going true)
  (while (and going (<= at (length ps)))
    (def m (re/find (ins :re) ps at))
    (if (nil? m)
      (set going false)
      (do
        (++ count)
        (def take (if (ins :nth) (= count (ins :nth)) true))
        (buffer/push out (string/slice ps at (m :start)))
        (if take
          (do
            (set changed true)
            (def rep (ins :rep))
            (var j 0)
            (while (< j (length rep))
              (def r (rep j))
              (cond
                (= r 38) (buffer/push out (string/slice ps (m :start) (m :end)))
                (and (= r 92) (< (inc j) (length rep)))
                (let [d (rep (inc j))]
                  (++ j)
                  (cond
                    (<= 48 d 57) (if (= d 48) (buffer/push out (string/slice ps (m :start) (m :end)))
                                   (when-let [g (get (m :groups) (- d 49))] (buffer/push out (string/slice ps (g 0) (g 1)))))
                    (= d 110) (buffer/push out "\n")
                    (= d 116) (buffer/push out "\t")
                    (index-of d [85 76 117 108 69]) (inv/unsupported "case conversion in a replacement")
                    (buffer/push-byte out d)))
                (buffer/push-byte out r))
              (++ j)))
          (buffer/push out (string/slice ps (m :start) (m :end))))
        (if (= (m :end) (m :start))
          (do (when (< (m :end) (length ps)) (buffer/push-byte out (ps (m :end)))) (set at (inc (m :end))))
          (set at (m :end)))
        (when (and take (not (ins :global))) (set going false)))))
  (when (< at (length ps)) (buffer/push out (string/slice ps at)))
  [(string out) changed])

(defn- run-script
  ```Run instructions `prog` over the lines of `in`, writing with `write`
  (fn [s]); `quiet` is -n. Returns :quit when a q or Q ended the input.```
  [prog in write quiet state]
  (def lookahead @[(io/read-line-raw in)])
  (defn next-line []
    (def l (lookahead 0))
    (when l
      (put lookahead 0 (io/read-line-raw in))
      (put state :line (inc (state :line)))
      (put state :terminated (l 1)))
    l)
  (defn last? [] (nil? (lookahead 0)))
  (defn hit [a ps]
    (case (a 0)
      :line (= (state :line) (a 1))
      :last (last?)
      :re (truthy? (re/find (a 1) ps))
      :step (let [[_ first step] a ln (state :line)]
              (if (= step 0) (= ln first) (and (>= ln first) (= 0 (% (- ln first) step)))))))
  (defn selected? [ins ps]
    (def sel
      (cond
        (nil? (ins :a1)) true
        (nil? (ins :a2)) (hit (ins :a1) ps)
        (ins :active)
        (do (def a2 (ins :a2))
          (def ln (state :line))
          (when (case (a2 0)
                  :line (>= ln (a2 1))
                  :plus (>= ln (+ (ins :start) (a2 1)))
                  (hit a2 ps))
            (put ins :active false))
          true)
        (hit (ins :a1) ps)
        (do (put ins :active true) (put ins :start (state :line))
          (def a2 (ins :a2))
          (when (case (a2 0) :line (<= (a2 1) (state :line)) :plus (= 0 (a2 1)) false)
            (put ins :active false))
          true)
        false))
    (if (ins :negate) (not sel) sel))
  (var result nil)
  (var restart-with nil)
  (while (and (nil? result) (or restart-with (not (last?))))
    (var ps (or restart-with ((next-line) 0)))
    (set restart-with nil)
    (def appended @"")
    (var deleted false)
    (var pc 0)
    (var ended false)
    (defn emit [s nl] (write (if nl (string s "\n") s)))
    (while (and (not ended) (< pc (length prog)))
      (def ins (prog pc))
      (++ pc)
      (if (not (selected? ins ps))
        (when (= (ins :cmd) :block) (set pc (ins :end)))
        (case (ins :cmd)
          :block nil
          :end nil
          :s (let [[nps changed] (replace-once ins ps)]
               (set ps nps)
               (when changed (put state :replaced true))
               (when (and changed (ins :print)) (emit ps true)))
          :y (set ps (string/from-bytes ;(map |(get (ins :map) $ $) ps)))
          :p (emit ps true)
          :P (emit (string/slice ps 0 (or (string/find "\n" ps) (length ps))) true)
          := (emit (string (state :line)) true)
          :a (buffer/push appended (ins :text) "\n")
          :i (emit (ins :text) true)
          :c (do (when (or (nil? (ins :a2)) (not (ins :active))) (emit (ins :text) true))
               (set deleted true) (set ended true))
          :d (do (set deleted true) (set ended true))
          :D (if-let [nl (string/find "\n" ps)]
               (do (set restart-with (string/slice ps (inc nl))) (set deleted true) (set ended true))
               (do (set deleted true) (set ended true)))
          :h (put state :hold ps)
          :H (put state :hold (string (state :hold) "\n" ps))
          :g (set ps (state :hold))
          :G (set ps (string ps "\n" (state :hold)))
          :x (let [h (state :hold)] (put state :hold ps) (set ps h))
          :n (if (last?)
               (do (set ended true) (set result :quit-print))
               (do (unless quiet (emit ps true))
                 (write appended) (buffer/clear appended)
                 (set ps ((next-line) 0))))
          :N (if (last?)
               (do (set ended true) (set result :quit-print))
               (set ps (string ps "\n" ((next-line) 0))))
          :q (do (set ended true) (set result :quit-print))
          :Q (do (set ended true) (set deleted true) (set result :quit)))))
    (unless (or deleted quiet) (emit ps (state :terminated)))
    (write appended)
    (when (= result :quit-print) (set result :quit)))
  result)

(defn sed
  "`sed [-n] [-E|-r] [-i[SUFFIX]] [-s] [-e SCRIPT]... [-f FILE]... [FILE...]`"
  [u]
  (def args (u :args))
  (def scripts @[])
  (def files @[])
  (var quiet false) (var ere false) (var in-place nil) (var separate false)
  (var i 0)
  (var only-operands false)
  (while (< i (length args))
    (def a (args i))
    (cond
      (or only-operands (= a "-") (not (string/has-prefix? "-" a))) (array/push files a)
      (= a "--") (set only-operands true)
      (index-of a ["--quiet" "--silent"]) (set quiet true)
      (= a "--regexp-extended") (set ere true)
      (= a "--separate") (set separate true)
      (string/has-prefix? "--in-place" a) (set in-place (if (string/has-prefix? "--in-place=" a) (string/slice a 11) ""))
      (= a "--expression") (array/push scripts (or (get args (++ i)) (inv/unsupported "-e without a script")))
      (string/has-prefix? "--expression=" a) (array/push scripts (string/slice a 13))
      (string/has-prefix? "--" a) (inv/unsupported (string "option " a))
      (do (var j 1)
        (while (< j (length a))
          (case (a j)
            110 (set quiet true) 69 (set ere true) 114 (set ere true) 115 (set separate true)
            105 (do (set in-place (string/slice a (inc j))) (set j (length a)))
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
  (def prog (parse-script (string/join texts "\n") ere))
  (def state @{:line 0 :hold "" :terminated true})
  (var status 0)
  (defn missing [f] (inv/err u "sed: can't read " f ": No such file or directory\n") (set status 2))
  (if in-place
    (each f files
      (def p (inv/path u f))
      (if (= :file (os/stat p :mode))
        (let [text (slurp p) out @""]
          (put state :line 0)
          (each ins prog (put ins :active false))
          (run-script prog (io/input-of-string text) |(buffer/push out $) quiet state)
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
      # Without -s the files are one stream, `$` its last line.
      (def ins-list (if (empty? files) ["-"] files))
      (def inputs (keep (fn [f] (inv/open-input u f (fn [why] (missing f)))) ins-list))
      (def joined (if (and (not separate) (> (length inputs) 1))
                    [(io/input-of-string (string/join (map (fn [in] (def t (io/read-all in)) (if (or (= t "") (string/has-suffix? "\n" t)) t (string t "\n"))) inputs)))]
                    inputs))
      (var quit false)
      (each in joined
        (unless quit
          (set quit (= :quit (run-script prog in |(inv/out u $) quiet state)))))))
  status)
