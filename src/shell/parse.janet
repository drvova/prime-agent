# The built-in shell's parser: bash-compatible source to a syntax tree.
#
# Ported in behaviour from pa-shell (whose interpreter is the vendored
# brush-core): words with quoting ('...', "...", \), parameter expansion
# ($x, ${x}, ${x:-word} and the other operators, ${#x}), command
# substitution ($(...) and `...`), arithmetic ($((...))), tildes, brace and
# glob text left for expansion; pipelines, && and ||, ; and &, redirections
# (n>, n>>, n<, &>, n>&m, <<, <<-, <<<), assignments before a command, and
# the compound commands if, while, until, for, case, { }, ( ) and function
# definitions. A script past `max-source-bytes` or nested deeper than
# `max-nesting` is refused before it runs.
#
# A word is a tuple of parts, each [kind value quoted?]:
#   [:text s false]  unquoted literal text (split, braces and globs apply)
#   [:lit s true]    quoted literal text
#   [:param name op arg quoted? sub indirect?]   arg is the source of a word,
#       or nil; sub the source of an array subscript, or nil; indirect? for ${!x}
#   [:cmdsub source quoted?]   [:arith source quoted?]   [:tilde user false]
#   [:procsub source direction false]   direction "<" or ">"

(def max-source-bytes "The largest script the shell runs." (* 1024 1024))
(def max-nesting "Brackets and compound commands nested deeper than this are refused." 3000)

(def- reserved ["if" "then" "elif" "else" "fi" "while" "until" "for" "in" "do" "done" "case" "esac"
                "{" "}" "!" "function" "[["])

(defn- line-of
  ```The line the parser is on, counted from the last position it was asked
  about; the newlines in `:uncounted` (blank lines a `$(...)` body loses
  when bash prints it back) are not counted.```
  [p]
  (def [from line] (p :line-at))
  (def to (min (p :pos) (length (p :src))))
  (defn newlines [a b]
    (- (length (string/find-all "\n" (string/slice (p :src) a b)))
       (count |(and (>= $ a) (< $ b)) (p :uncounted))))
  (def n (if (>= to from)
           (+ line (newlines from to))
           (+ (p :first-line) (newlines 0 to))))
  (put p :line-at [to n])
  n)

(defn- fail [p msg] (errorf "bash: syntax error: %s (line %d)" msg (line-of p)))

(defn- ch [p &opt off] (get (p :src) (+ (p :pos) (or off 0))))
(defn- at? [p s] (= s (string/slice (p :src) (p :pos) (min (length (p :src)) (+ (p :pos) (length s))))))
(defn- name-start? [c] (and c (or (<= 97 c 122) (<= 65 c 90) (= c 95))))
(defn- name-char? [c] (and c (or (name-start? c) (<= 48 c 57))))
(defn- meta? [c] (or (nil? c) (index-of c [32 9 10 59 38 124 40 41 60 62])))

(defn- skip-blanks [p]
  (var going true)
  (while going
    (def c (ch p))
    (cond
      (index-of c [32 9]) (++ (p :pos))
      (and (= c 92) (= (ch p 1) 10)) (+= (p :pos) 2)
      (= c 35) (while (and (ch p) (not= (ch p) 10)) (++ (p :pos)))
      (set going false))))

(defn- matching
  ```The position just past the bracket that closes the one opened before
  `pos` (`open`/`close` count; quotes and escapes skipped).```
  [p open close]
  (var depth 1)
  (def src (p :src))
  (var i (p :pos))
  (while (pos? depth)
    (def c (get src i))
    (cond
      (nil? c) (fail p (string "unexpected end of file looking for `" close "`"))
      (= c 92) (++ i)
      (= c 39) (set i (or (string/find "'" src (inc i)) (fail p "unterminated quote")))
      (= c 34) (do (++ i)
                 (while (not= (get src i) 34)
                   (when (nil? (get src i)) (fail p "unterminated quote"))
                   (when (= (get src i) 92) (++ i))
                   (++ i)))
      (and (= c 96) (not= open 96)) (set i (or (string/find "`" src (inc i)) (fail p "unterminated `")))
      (= c (get open 0)) (++ depth)
      (= c (get close 0)) (-- depth))
    (++ i))
  i)

(var- parse-word-text nil)
(var- parse-list nil)

(def- param-name
  "A parameter's name, its subscript's source (or nil) and where it ends."
  (peg/compile ~(* (<- (+ (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__"))) (some (range "09")) (set "?#@*$!-")))
                   (+ (* "[" (<- (any (if-not "]" 1))) "]") (constant nil))
                   ($))))

(defn- ansi-c
  "The text of a $'...' string's body: C escapes decoded."
  [body]
  (def out @"")
  (var i 0)
  (while (< i (length body))
    (def c (body i))
    (if (and (= c 92) (< (inc i) (length body)))
      (let [e (body (inc i))]
        (+= i 2)
        (case e
          110 (buffer/push out "\n") 116 (buffer/push out "\t") 114 (buffer/push out "\r")
          97 (buffer/push out "\a") 98 (buffer/push out "\b") 101 (buffer/push out "\e") 69 (buffer/push out "\e")
          102 (buffer/push out "\f") 118 (buffer/push out "\v") 92 (buffer/push out "\\")
          39 (buffer/push out "'") 34 (buffer/push out "\"") 63 (buffer/push out "?")
          120 (let [m (peg/match ~(<- (between 1 2 (range "09" "af" "AF"))) body i)]
                (if m (do (buffer/push-byte out (scan-number (m 0) 16)) (+= i (length (m 0)))) (buffer/push out "\\x")))
          99 (when (< i (length body)) (buffer/push-byte out (band (body i) 31)) (++ i))
          (if (<= 48 e 55)
            (let [m ((peg/match ~(<- (between 0 2 (range "07"))) body i) 0)]
              (buffer/push-byte out (band 255 (scan-number (string (string/from-bytes e) m) 8)))
              (+= i (length m)))
            (buffer/push out "\\" (string/from-bytes e)))))
      (do (buffer/push-byte out c) (++ i))))
  (string out))

(defn- parse-dollar
  "Parse after a `$`: a part, or [:lit \"$\"] when nothing follows that it starts."
  [p quoted]
  (def c (ch p))
  (cond
    (and (= c 40) (= (ch p 1) 40))
    (let [start (+ (p :pos) 2)]
      (set (p :pos) start)
      (def end (matching p "(" ")"))
      (unless (= (get (p :src) end) 41) (fail p "unterminated $(("))
      (set (p :pos) (inc end))
      [:arith (string/slice (p :src) start (dec end)) quoted])
    (= c 40)
    # The body is parsed to find its end, as bash 5.2 does, so a `)` that
    # ends a case pattern or sits in a comment or a here-document does
    # not end it.
    (let [start (inc (p :pos))]
      (set (p :pos) start)
      (def body @{:src (p :src) :pos start :heredocs @[] :depth (p :depth) :line-at [start (line-of p)]
                  :first-line (p :first-line) :uncounted @[]})
      (parse-list body [] false true)
      (unless (= (ch body) 41) (fail body "unexpected end of file looking for `)`"))
      (set (p :pos) (inc (body :pos)))
      [:cmdsub (string/slice (p :src) start (body :pos)) quoted])
    (= c 123)
    (let [start (inc (p :pos))]
      (set (p :pos) start)
      (def end (matching p "{" "}"))
      (set (p :pos) end)
      (def inner (string/slice (p :src) start (dec end)))
      (cond
        (and (string/has-prefix? "#" inner) (> (length inner) 1))
        (let [m (or (peg/match param-name (string/slice inner 1)) (fail p (string "bad substitution: ${" inner "}")))]
          (unless (= (m 2) (- (length inner) 1)) (fail p (string "bad substitution: ${" inner "}")))
          [:param (m 0) :length nil quoted (m 1) false])
        (let [indirect (and (string/has-prefix? "!" inner) (> (length inner) 1))
              body (if indirect (string/slice inner 1) inner)
              m (or (peg/match param-name body) (fail p (string "bad substitution: ${" inner "}")))
              [name sub at] m
              rest (string/slice body at)
              opm (peg/match ~(* (<- (+ ":-" ":=" ":+" ":?" "##" "%%" "//" "/#" "/%" "^^" ",," "-" "=" "+" "?" "#" "%" "/" ":" "^" "," "")) (<- (any 1))) rest)
              [op arg] opm]
          (when (and (= op "") (not= arg "")) (fail p (string "bad substitution: ${" inner "}")))
          (def [op arg] (case op "/#" ["/" (string "#" arg)] "/%" ["/" (string "%" arg)] [op arg]))
          [:param name (if (= op "") nil op) (if (= op "") nil arg) quoted sub indirect])))
    (name-start? c)
    (let [start (p :pos)]
      (while (name-char? (ch p)) (++ (p :pos)))
      [:param (string/slice (p :src) start (p :pos)) nil nil quoted])
    (and c (or (<= 48 c 57) (index-of c (string/bytes "?#@*$!-"))))
    (do (++ (p :pos)) [:param (string/from-bytes c) nil nil quoted])
    [(if quoted :lit :text) "$" quoted]))

(defn- parse-backtick [p quoted]
  (def start (p :pos))
  (def end (or (string/find "`" (p :src) start) (fail p "unterminated `")))
  (set (p :pos) (inc end))
  [:cmdsub (string/replace-all "\\`" "`" (string/slice (p :src) start end)) quoted])

(defn- parse-double-quoted
  "Parts of a double-quoted string, the opening quote consumed."
  [p parts]
  (def buf @"")
  (defn flush [] (unless (empty? buf) (array/push parts [:lit (string buf) true]) (buffer/clear buf)))
  (var going true)
  (while going
    (def c (ch p))
    (cond
      (nil? c) (fail p "unterminated \"")
      (= c 34) (do (++ (p :pos)) (set going false))
      (= c 92) (let [n (ch p 1)]
                 (cond
                   (= n 10) (+= (p :pos) 2)
                   (index-of n [36 96 34 92]) (do (buffer/push-byte buf n) (+= (p :pos) 2))
                   (do (buffer/push-byte buf 92) (++ (p :pos)))))
      (= c 36) (do (++ (p :pos)) (def part (parse-dollar p true))
                 (if (= (part 0) :lit) (buffer/push buf (part 1)) (do (flush) (array/push parts part))))
      (= c 96) (do (++ (p :pos)) (flush) (array/push parts (parse-backtick p true)))
      (do (buffer/push-byte buf c) (++ (p :pos)))))
  (flush))

(defn- procsub-at? [p] (and (index-of (ch p) [60 62]) (= (ch p 1) 40)))

(defn- parse-procsub [p]
  (def dir (string/from-bytes (ch p)))
  (def start (+= (p :pos) 2))
  (def end (matching p "(" ")"))
  (set (p :pos) end)
  [:procsub (string/slice (p :src) start (dec end)) dir false])

(defn- read-word
  "The word at the position (a tuple of parts), or nil at an operator or the end."
  [p]
  (skip-blanks p)
  (when (and (meta? (ch p)) (not (procsub-at? p))) (break nil))
  (def parts @[])
  (def buf @"")
  (defn flush [] (unless (empty? buf) (array/push parts [:text (string buf) false]) (buffer/clear buf)))
  (when (and (= (ch p) 126) (let [n (ch p 1)] (or (meta? n) (= n 47))))
    (++ (p :pos))
    (array/push parts [:tilde "" false]))
  (while (or (not (meta? (ch p))) (procsub-at? p))
    (def c (ch p))
    (cond
      (procsub-at? p) (do (flush) (array/push parts (parse-procsub p)))
      (and (= c 36) (= (ch p 1) 39))
      (let [end (do (var j (+ (p :pos) 2))
                  (while (and (get (p :src) j) (not= (get (p :src) j) 39))
                    (when (= (get (p :src) j) 92) (++ j))
                    (++ j))
                  (if (get (p :src) j) j (fail p "unterminated $'")))]
        (flush)
        (array/push parts [:lit (ansi-c (string/slice (p :src) (+ (p :pos) 2) end)) true])
        (set (p :pos) (inc end)))
      (= c 39) (let [end (or (string/find "'" (p :src) (inc (p :pos))) (fail p "unterminated '"))]
                 (flush)
                 (array/push parts [:lit (string/slice (p :src) (inc (p :pos)) end) true])
                 (set (p :pos) (inc end)))
      (= c 34) (do (flush) (++ (p :pos)) (parse-double-quoted p parts)
                 # "" is a word of its own: an empty quoted part.
                 (array/push parts [:lit "" true]))
      (= c 92) (do (if (= (ch p 1) 10) (+= (p :pos) 2)
                     (do (flush) (array/push parts [:lit (string/from-bytes (or (ch p 1) 92)) true]) (+= (p :pos) 2))))
      (= c 36) (do (++ (p :pos)) (def part (parse-dollar p false))
                 (if (= (part 0) :text) (buffer/push buf (part 1)) (do (flush) (array/push parts part))))
      (= c 96) (do (flush) (++ (p :pos)) (array/push parts (parse-backtick p false)))
      (do (buffer/push-byte buf c) (++ (p :pos)))))
  (flush)
  (tuple/slice parts))

(set parse-word-text
     (fn [text]
       # Its own parser state, whole: a `$(...)` in the text parses its body.
       (def p @{:src text :pos 0 :heredocs @[] :depth 0 :line-at [0 1] :first-line 1 :uncounted @[]})
       (def parts @[])
       (while (< (p :pos) (length text))
         (def c (ch p))
         (if (index-of c [32 9 10 59 38 124 40 41 60 62])
           (do (array/push parts [:text (string/from-bytes c) false]) (++ (p :pos)))
           (array/concat parts (read-word p))))
       (tuple/slice parts)))

(defn word-of-text
  "Parse `text` as one word's source (the argument of ${x:-word}, say)."
  [text]
  (parse-word-text text))

(defn literal
  "A word's text when it is all literal (no expansion), else nil."
  [word]
  (when (all |(index-of ($ 0) [:text :lit]) word) (string/join (map |($ 1) word))))

(defn- unquoted-literal [word]
  (when (all |(= ($ 0) :text) word) (string/join (map |($ 1) word))))

(defn- assignment
  ```The assignment word `w` makes, or nil: {:name :sub (a word, or nil)
  :append (for +=) :value (a word)}. A subscript may hold expansions
  (`a[$i]=x`).```
  [w]
  (def lead (get w 0))
  (when (and lead (= (lead 0) :text))
    (if-let [m (peg/match ~(* (<- (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__"))))
                              (+ (* "[" (<- (any (if-not "]" 1))) "]") (constant nil))
                              (<- (? "+")) "=" ($)) (lead 1))]
      (let [[name sub plus at] m]
        {:name name :sub (when sub (parse-word-text sub)) :append (= plus "+")
         :value (tuple ;(if (< at (length (lead 1))) [[:text (string/slice (lead 1) at) false]] []) ;(slice w 1))})
      # name[ ...expansions... ]=value
      (when-let [m (peg/match ~(* (<- (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__")))) "[" (<- (any (if-not "]" 1))) -1) (lead 1))]
        (def [name sub0] m)
        (def k (find-index |(and (= ($ 0) :text) (peg/match ~(* (any (if-not "]" 1)) "]" (? "+") "=") ($ 1))) w))
        (when k
          (def t ((w k) 1))
          (def close (string/find "]" t))
          (def plus (= (get t (inc close)) 43))
          (def after (+ close (if plus 3 2)))
          {:name name :append plus
           :sub (tuple ;(if (= sub0 "") [] [[:text sub0 false]]) ;(slice w 1 k) ;(if (pos? close) [[:text (string/slice t 0 close) false]] []))
           :value (tuple ;(if (< after (length t)) [[:text (string/slice t after) false]] []) ;(slice w (inc k)))})))))

(def- operators ["&&" "||" ";;" ";" "&" "|" "(" ")" "\n"])
(def- redir-ops ["<<<" "<<-" "&>>" "<<" ">>" ">&" "<&" "&>" ">|" "<>" ">" "<"])

(defn- peek-op [p]
  (skip-blanks p)
  (find |(at? p $) operators))

(defn- peek-redir [p]
  (skip-blanks p)
  (def start (p :pos))
  (var i start)
  (while (and (get (p :src) i) (<= 48 (get (p :src) i) 57)) (++ i))
  (def fd (when (> i start) (scan-number (string/slice (p :src) start i))))
  (def saved (p :pos))
  (set (p :pos) i)
  (def op (find |(at? p $) redir-ops))
  (set (p :pos) saved)
  (when (and op (not (and (index-of op ["<" ">"]) (nil? fd) (= (get (p :src) (+ i 1)) 40))))
    [fd op (+ i (length op))]))

(defn- peek-reserved [p]
  (skip-blanks p)
  (def saved (p :pos))
  (def w (read-word p))
  (set (p :pos) saved)
  (when-let [t (and w (unquoted-literal w))]
    (when (index-of t reserved) t)))

(defn- take-reserved [p word]
  (unless (= (peek-reserved p) word) (fail p (string "expected `" word "`")))
  (read-word p))

(defn parse-word-text-heredoc
  "A here-document body's parts: $ and ` expand, nothing splits."
  [text]
  (def p @{:src (string text "\"") :pos 0 :heredocs @[] :depth 0 :line-at [0 1] :first-line 1 :uncounted @[]})
  (def parts @[])
  (def src (p :src))
  # Read it as a double-quoted string whose quotes are literal.
  (def buf @"")
  (defn flush [] (unless (empty? buf) (array/push parts [:lit (string buf) true]) (buffer/clear buf)))
  (while (< (p :pos) (dec (length src)))
    (def c (ch p))
    (cond
      (and (= c 92) (index-of (ch p 1) [36 96 92])) (do (buffer/push-byte buf (ch p 1)) (+= (p :pos) 2))
      (= c 36) (do (++ (p :pos)) (def part (parse-dollar p true))
                 (if (= (part 0) :lit) (buffer/push buf (part 1)) (do (flush) (array/push parts part))))
      (= c 96) (do (++ (p :pos)) (flush) (array/push parts (parse-backtick p true)))
      (do (buffer/push-byte buf c) (++ (p :pos)))))
  (flush)
  (tuple/slice parts))

(defn- read-heredocs
  "Read the bodies of the here-documents the line just ended named."
  [p]
  (each hd (p :heredocs)
    (def src (p :src))
    (def buf @"")
    (var done false)
    (while (not done)
      (def eol (or (string/find "\n" src (p :pos)) (length src)))
      (var line (string/slice src (p :pos) eol))
      (set (p :pos) (min (length src) (inc eol)))
      (when (hd :strip) (set line (string/triml line "\t")))
      (cond
        (= line (hd :delim)) (set done true)
        (>= eol (length src)) (do (buffer/push buf line (if (= line "") "" "\n")) (set done true))
        (buffer/push buf line "\n")))
    (put hd :body (if (hd :quoted) [[:lit (string buf) true]] (parse-word-text-heredoc (string buf)))))
  (array/clear (p :heredocs)))

(defn- skip-newlines [p &opt blank-lines]
  (while (= (peek-op p) "\n")
    # Blank lines between a `$(...)` body's commands, which bash drops
    # when it prints the body back to run it.
    (when (and blank-lines (p :squeeze)) (array/push (p :uncounted) (p :pos)))
    (++ (p :pos))
    (unless (empty? (p :heredocs)) (read-heredocs p))))

(var- parse-command nil)

(defn- parse-redirect [p r]
  (def [fd op end] r)
  (set (p :pos) end)
  (def target (or (read-word p) (fail p (string "expected a word after " op))))
  (if (index-of op ["<<" "<<-"])
    (let [hd @{:delim (literal target) :quoted (truthy? (find |(get $ 2) target)) :strip (= op "<<-")}]
      (unless (hd :delim) (fail p "a here-document delimiter must be literal"))
      (array/push (p :heredocs) hd)
      {:fd (or fd 0) :op "<<" :heredoc hd})
    {:fd fd :op op :target target}))

(defn- parse-redirects [p]
  (def out @[])
  (while (def r (peek-redir p)) (array/push out (parse-redirect p r)))
  out)

(defn- nest [p f]
  (when (> (++ (p :depth)) max-nesting) (fail p "nested too deeply"))
  (def r (f))
  (-- (p :depth))
  r)

(defn- arith-text
  "The text of `((...))` from just past its `((`, the position moved past `))`."
  [p]
  (def src (p :src))
  (var depth 0)
  (var i (p :pos))
  (var end nil)
  (while (nil? end)
    (def c (get src i))
    (cond
      (nil? c) (fail p "unexpected end of file looking for `))`")
      (= c 40) (++ depth)
      (and (= c 41) (= depth 0) (= (get src (inc i)) 41)) (set end i)
      (= c 41) (-- depth))
    (++ i))
  (def text (string/slice src (p :pos) end))
  (set (p :pos) (+ end 2))
  text)

(def- cond-unary ["-a" "-b" "-c" "-d" "-e" "-f" "-g" "-h" "-k" "-p" "-r" "-s" "-t" "-u" "-w" "-x" "-G" "-L"
                  "-N" "-O" "-S" "-z" "-n" "-o" "-v" "-R"])
(def- cond-binary ["==" "=" "!=" "=~" "<" ">" "-eq" "-ne" "-lt" "-le" "-gt" "-ge" "-nt" "-ot" "-ef"])

(defn- parse-cond
  ```The expression of `[[ ... ]]`, its `[[` consumed, and its text as
  bash's BASH_COMMAND shows it (one blank between words, a lone word as
  `-n word`): the expression is a tree of [:and l r], [:or l r], [:not e],
  [:unary op word], [:binary op word word] and [:word word]. The right
  side of `=~` is read as written, parentheses and all; its quoted parts
  match literally.```
  [p]
  # Each token: [kind value text-as-written].
  (def toks @[])
  (var going true)
  (while going
    (skip-blanks p)
    (while (= (ch p) 10) (++ (p :pos)) (skip-blanks p))
    (def start (p :pos))
    (defn written [] (string/slice (p :src) start (p :pos)))
    (cond
      (and (at? p "]]") (meta? (ch p 2))) (do (+= (p :pos) 2) (set going false))
      (nil? (ch p)) (fail p "unexpected end of file looking for `]]`")
      (find |(at? p $) ["&&" "||"]) (let [o (find |(at? p $) ["&&" "||"])] (array/push toks [:op o o]) (+= (p :pos) 2))
      (index-of (ch p) [40 41]) (let [o (string/from-bytes (ch p))] (array/push toks [:op o o]) (++ (p :pos)))
      (and (index-of (ch p) [60 62]) (not (procsub-at? p)))
      (let [o (string/from-bytes (ch p))] (array/push toks [:word [[:text o false]] o]) (++ (p :pos)))
      (let [prev (last toks)]
        (if (and prev (= (prev 0) :word) (= (literal (prev 1)) "=~"))
          (do
            (var depth 0)
            (while (let [c (ch p)] (and c (or (pos? depth) (not (index-of c [32 9 10])))
                                        (not (and (= depth 0) (at? p "]]") (meta? (ch p 2))))))
              (case (ch p)
                40 (++ depth) 41 (-- depth)
                92 (++ (p :pos))
                39 (set (p :pos) (or (string/find "'" (p :src) (inc (p :pos))) (fail p "unterminated '")))
                34 (do (++ (p :pos)) (while (and (ch p) (not= (ch p) 34)) (when (= (ch p) 92) (++ (p :pos))) (++ (p :pos)))))
              (++ (p :pos)))
            (array/push toks [:regex (parse-word-text (written)) (written)]))
          (let [w (or (read-word p) (fail p "unexpected token in conditional expression"))]
            (array/push toks [:word w (written)]))))))
  (var pos 0)
  (defn peek [&opt k] (get toks (+ pos (or k 0))))
  (defn op? [o &opt k] (let [t (peek k)] (and t (= (t 0) :op) (= (t 1) o))))
  (defn word-lit [k] (let [t (peek k)] (when (and t (= (t 0) :word)) (literal (t 1)))))
  (var parse-or nil)
  # Each returns [tree text].
  (defn primary []
    (cond
      (= (word-lit 0) "!") (do (++ pos) (let [[e t] (primary)] [[:not e] (string "! " t)]))
      (op? "(") (do (++ pos) (def [e t] (parse-or)) (unless (op? ")") (fail p "expected `)` in a conditional")) (++ pos)
                  [e (string "( " t " )")])
      (and (index-of (word-lit 1) cond-binary) (peek 2))
      (let [l (peek) o (word-lit 1) r (peek 2)] (+= pos 3) [[:binary o (l 1) (r 1)] (string (l 2) " " o " " (r 2))])
      (and (index-of (word-lit 0) cond-unary) (peek 1) (not (index-of (word-lit 2) cond-binary)) (= ((peek 1) 0) :word))
      (let [o (word-lit 0) w (peek 1)] (+= pos 2) [[:unary o (w 1)] (string o " " (w 2))])
      (and (peek) (= ((peek) 0) :word)) (let [w (peek)] (++ pos) [[:word (w 1)] (string "-n " (w 2))])
      (fail p "unexpected token in conditional expression")))
  (defn parse-and []
    (var [e t] (primary))
    (while (op? "&&") (++ pos) (def [r rt] (primary)) (set e [:and e r]) (set t (string t " && " rt)))
    [e t])
  (set parse-or (fn [] (var [e t] (parse-and))
                  (while (op? "||") (++ pos) (def [r rt] (parse-and)) (set e [:or e r]) (set t (string t " || " rt)))
                  [e t]))
  (def tree (parse-or))
  (when (peek) (fail p "unexpected token in conditional expression"))
  tree)

(defn- parse-compound [p word]
  (case word
    "{" (do (read-word p)
          (def body (parse-list p ["}"]))
          (take-reserved p "}")
          {:type :group :body body})
    "if" (do (read-word p)
           (def clauses @[])
           (var else-body nil)
           (var going true)
           (def c (parse-list p ["then"]))
           (take-reserved p "then")
           (array/push clauses [c (parse-list p ["elif" "else" "fi"])])
           (while going
             (case (peek-reserved p)
               "elif" (do (read-word p)
                        (def c (parse-list p ["then"]))
                        (take-reserved p "then")
                        (array/push clauses [c (parse-list p ["elif" "else" "fi"])]))
               "else" (do (read-word p) (set else-body (parse-list p ["fi"])))
               "fi" (do (read-word p) (set going false))
               (fail p "expected `fi`")))
           {:type :if :clauses clauses :else else-body})
    "while" (do (read-word p)
              (def c (parse-list p ["do"]))
              (take-reserved p "do")
              (def body (parse-list p ["done"]))
              (take-reserved p "done")
              {:type :while :cond c :body body})
    "until" (do (read-word p)
              (def c (parse-list p ["do"]))
              (take-reserved p "do")
              (def body (parse-list p ["done"]))
              (take-reserved p "done")
              {:type :until :cond c :body body})
    "[[" (do (read-word p) (let [[expr text] (parse-cond p)] {:type :cond :expr expr :text (string "[[ " text " ]]")}))
    "for" (do (read-word p)
            (skip-blanks p)
            (if (at? p "((")
              (do
                (+= (p :pos) 2)
                (def parts (map string/triml (string/split ";" (arith-text p))))
                (unless (= 3 (length parts)) (fail p "expected `((init; condition; step))`"))
                (skip-blanks p)
                (when (= (peek-op p) ";") (++ (p :pos)))
                (skip-newlines p)
                (take-reserved p "do")
                (def body (parse-list p ["done"]))
                (take-reserved p "done")
                {:type :arith-for :init (parts 0) :cond (parts 1) :step (parts 2) :body body})
              (do
            (def name (or (unquoted-literal (or (read-word p) [])) (fail p "expected a name after `for`")))
            (var words nil)
            (var text (string "for " name))
            (when (= (peek-op p) ";") (++ (p :pos)))
            (skip-newlines p)
            (when (= (peek-reserved p) "in")
              (read-word p)
              (set words @[])
              (def start (p :pos))
              (while (and (not (peek-op p)) (not (peek-reserved p)))
                (array/push words (read-word p)))
              (set text (string/trimr (string text " in " (string/trim (string/slice (p :src) start (p :pos))))))
              (when (= (peek-op p) ";") (++ (p :pos))))
            (skip-newlines p)
            (take-reserved p "do")
            (def body (parse-list p ["done"]))
            (take-reserved p "done")
            {:type :for :name name :words words :body body :text text})))
    "case" (do (read-word p)
             (skip-blanks p)
             (def subject-start (p :pos))
             (def subject (or (read-word p) (fail p "expected a word after `case`")))
             (def text (string "case " (string/slice (p :src) subject-start (p :pos)) " in "))
             (skip-newlines p)
             (take-reserved p "in")
             (def items @[])
             (skip-newlines p)
             (while (not= (peek-reserved p) "esac")
               (when (= (peek-op p) "(") (++ (p :pos)))
               (def patterns @[(or (read-word p) (fail p "expected a pattern"))])
               (while (= (peek-op p) "|") (++ (p :pos)) (array/push patterns (read-word p)))
               (unless (= (peek-op p) ")") (fail p "expected `)` after a case pattern"))
               (++ (p :pos))
               (def body (parse-list p ["esac"] true))
               (array/push items [patterns body])
               (when (= (peek-op p) ";;") (+= (p :pos) 2))
               (skip-newlines p))
             (read-word p)
             {:type :case :word subject :items items :text text})
    "function" (do (read-word p)
                 (def name (unquoted-literal (read-word p)))
                 (skip-blanks p)
                 (when (at? p "()") (+= (p :pos) 2))
                 (skip-newlines p)
                 {:type :function :name name :body (parse-command p)})
    nil))

(set parse-command
  (fn parse-command [p]
  (nest p
        (fn []
          (def word (peek-reserved p))
          # Every command keeps the line it starts on, for $LINENO.
          (def line (line-of p))
          (cond
            (and (= (peek-op p) "(") (at? p "(("))
            (do (+= (p :pos) 2)
              (def text (arith-text p))
              {:type :arith :src text :redirs (parse-redirects p) :line line})
            (= (peek-op p) "(")
            (do (++ (p :pos))
              (def body (parse-list p [] false true))
              (unless (= (peek-op p) ")") (fail p "expected `)`"))
              (++ (p :pos))
              {:type :subshell :body body :redirs (parse-redirects p) :line line})
            (and word (not (index-of word ["}" "then" "elif" "else" "fi" "do" "done" "esac" "in" "!"])))
            (let [c (parse-compound p word)]
              (if (= (c :type) :function) c (merge c {:redirs (parse-redirects p) :line line})))
            (do
              (def start (p :pos))
              (def assigns @[])
              (def words @[])
              (def redirs @[])
              (var func nil)
              (var going true)
              # The line bash gives the command ($LINENO, and where an
              # `eval` or `$(...)` in it starts): where its first element
              # ends when that is an assignment, else where its second
              # ends (bash has read that far when it makes the command).
              (var bash-line nil)
              (var elements 0)
              (defn element-read []
                (++ elements)
                (when (and (nil? bash-line) (or (= elements 2) (and (= elements 1) (not (empty? assigns)))))
                  (set bash-line (line-of p))))
              (while going
                (if-let [r (peek-redir p)]
                  (do (array/push redirs (parse-redirect p r)) (element-read))
                  (if-let [w (read-word p)]
                    (if-let [a (and (empty? words) (assignment w))]
                      (do
                       (if (and (= (get a :value) []) (= (ch p) 40))
                        # name=( words ... )
                        (do (++ (p :pos))
                          (def items @[])
                          (skip-newlines p)
                          (while (not= (peek-op p) ")")
                            (array/push items (or (read-word p) (fail p "expected `)` to end an array")))
                            (skip-newlines p))
                          (++ (p :pos))
                          (array/push assigns (merge a {:array items})))
                        (array/push assigns a))
                       (element-read))
                      (cond
                        # name() { ... } defines a function.
                        (and (empty? words) (empty? assigns) (at? p "()") (unquoted-literal w))
                        (do (+= (p :pos) 2) (skip-newlines p)
                          (set func {:type :function :name (unquoted-literal w) :body (parse-command p)})
                          (set going false))
                        (do (array/push words w) (element-read))))
                    (set going false))))
              (when (= elements 1) (set bash-line (line-of p)))
              (when (and (not func) (empty? words) (empty? assigns) (empty? redirs))
                (fail p (string "unexpected " (if-let [op (peek-op p)] (string "`" (string/replace "\n" "newline" op) "`") "end of file"))))
              (or func {:type :simple :assigns assigns :words words :redirs redirs :line (or bash-line line)
                        :text (string/trim (string/slice (p :src) start (p :pos)))})))))))

(defn- parse-pipeline [p]
  (var bang false)
  (when (= (peek-reserved p) "!") (read-word p) (set bang true))
  (def cmds @[(parse-command p)])
  (while (and (= (peek-op p) "|") (not (at? p "||")))
    (++ (p :pos))
    (skip-newlines p)
    (array/push cmds (parse-command p)))
  {:type :pipeline :bang bang :cmds cmds})

(defn- parse-and-or [p]
  (skip-blanks p)
  (def line (line-of p))
  (def first-pipe (parse-pipeline p))
  (def rest @[])
  (while (index-of (peek-op p) ["&&" "||"])
    (def op (peek-op p))
    (+= (p :pos) 2)
    (skip-newlines p)
    (array/push rest [op (parse-pipeline p)]))
  {:type :and-or :first first-pipe :rest rest :line line})

(set parse-list
     (fn [p ends &opt in-case in-subshell]
       (def items @[])
       (var going true)
       (while going
         (skip-newlines p true)
         (def op (peek-op p))
         (def word (peek-reserved p))
         (cond
           (>= (p :pos) (length (p :src))) (set going false)
           (and word (index-of word ends)) (set going false)
           (and in-case (= op ";;")) (set going false)
           (and in-subshell (= op ")")) (set going false)
           (index-of op [";" "&" "|" "&&" "||" ")" ";;"]) (fail p (string "unexpected `" op "`"))
           (do
             (def node (parse-and-or p))
             (def term (peek-op p))
             (array/push items (merge node {:background (= term "&")}))
             (when (index-of term [";" "&"]) (++ (p :pos)))
             (when (= term "\n") (++ (p :pos)) (unless (empty? (p :heredocs)) (read-heredocs p))))))
       (unless (empty? (p :heredocs))
         (when (>= (p :pos) (length (p :src))) (read-heredocs p)))
       (when (and (empty? items) (not (empty? ends)) (not in-case))
         (fail p (string "expected a command before `" (or (peek-reserved p) "end of file") "`")))
       items))

(defn parse
  ```Parse a script whose first line is line `first-line` (1 when not
  given: `eval`, a trap's action and `$(...)` go on from their command's);
  `squeeze` counts lines as bash does for a `$(...)` body, which it prints
  back without its blank lines before running it;
  raises `bash: syntax error: ...` naming the problem and its line.```
  [src &opt first-line squeeze]
  (default first-line 1)
  (when (> (length src) max-source-bytes)
    (errorf "bash: the script is %d bytes, over the %d the shell runs" (length src) max-source-bytes))
  (def p @{:src src :pos 0 :heredocs @[] :depth 0 :line-at [0 first-line] :first-line first-line
           :squeeze squeeze :uncounted @[]})
  (def items (parse-list p []))
  (when (< (p :pos) (length src)) (fail p (string "unexpected `" (string/from-bytes (ch p)) "`")))
  items)
