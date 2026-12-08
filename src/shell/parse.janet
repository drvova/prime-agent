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
#   [:param name op arg quoted?]   arg is the source of a word, or nil
#   [:cmdsub source quoted?]   [:arith source quoted?]   [:tilde user false]

(def max-source-bytes "The largest script the shell runs." (* 1024 1024))
(def max-nesting "Brackets and compound commands nested deeper than this are refused." 3000)

(def- reserved ["if" "then" "elif" "else" "fi" "while" "until" "for" "in" "do" "done" "case" "esac"
                "{" "}" "!" "function"])

(defn- fail [p msg] (errorf "bash: syntax error: %s (line %d)" msg (inc (length (string/find-all "\n" (string/slice (p :src) 0 (min (p :pos) (length (p :src)))))))))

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
    (let [start (inc (p :pos))]
      (set (p :pos) start)
      (def end (matching p "(" ")"))
      (set (p :pos) end)
      [:cmdsub (string/slice (p :src) start (dec end)) quoted])
    (= c 123)
    (let [start (inc (p :pos))]
      (set (p :pos) start)
      (def end (matching p "{" "}"))
      (set (p :pos) end)
      (def inner (string/slice (p :src) start (dec end)))
      (cond
        (and (string/has-prefix? "#" inner) (> (length inner) 1))
        [:param (string/slice inner 1) :length nil quoted]
        (let [m (peg/match ~(* (<- (+ (* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__"))) (some (range "09")) (set "?#@*$!-")))
                               (<- (+ ":-" ":=" ":+" ":?" "##" "%%" "//" "-" "=" "+" "?" "#" "%" "/" ":" ""))
                               (<- (any 1)))
                           inner)]
          (unless m (fail p (string "bad substitution: ${" inner "}")))
          (def [name op arg] m)
          [:param name (if (= op "") nil op) (if (= op "") nil arg) quoted])))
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

(defn- read-word
  "The word at the position (a tuple of parts), or nil at an operator or the end."
  [p]
  (skip-blanks p)
  (when (meta? (ch p)) (break nil))
  (def parts @[])
  (def buf @"")
  (defn flush [] (unless (empty? buf) (array/push parts [:text (string buf) false]) (buffer/clear buf)))
  (when (and (= (ch p) 126) (let [n (ch p 1)] (or (meta? n) (= n 47))))
    (++ (p :pos))
    (array/push parts [:tilde "" false]))
  (while (not (meta? (ch p)))
    (def c (ch p))
    (cond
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
       (def p @{:src text :pos 0 :heredocs @[]})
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
  (when op [fd op (+ i (length op))]))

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
  (def p @{:src (string text "\"") :pos 0 :heredocs @[]})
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

(defn- skip-newlines [p]
  (while (= (peek-op p) "\n")
    (++ (p :pos))
    (unless (empty? (p :heredocs)) (read-heredocs p))))

(var- parse-list nil)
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
    "for" (do (read-word p)
            (def name (or (unquoted-literal (or (read-word p) [])) (fail p "expected a name after `for`")))
            (var words nil)
            (when (= (peek-op p) ";") (++ (p :pos)))
            (skip-newlines p)
            (when (= (peek-reserved p) "in")
              (read-word p)
              (set words @[])
              (while (and (not (peek-op p)) (not (peek-reserved p)))
                (array/push words (read-word p)))
              (when (= (peek-op p) ";") (++ (p :pos))))
            (skip-newlines p)
            (take-reserved p "do")
            (def body (parse-list p ["done"]))
            (take-reserved p "done")
            {:type :for :name name :words words :body body})
    "case" (do (read-word p)
             (def subject (or (read-word p) (fail p "expected a word after `case`")))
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
             {:type :case :word subject :items items})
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
          (cond
            (= (peek-op p) "(")
            (do (++ (p :pos))
              (def body (parse-list p [] false true))
              (unless (= (peek-op p) ")") (fail p "expected `)`"))
              (++ (p :pos))
              {:type :subshell :body body :redirs (parse-redirects p)})
            (and word (not (index-of word ["}" "then" "elif" "else" "fi" "do" "done" "esac" "in" "!"])))
            (let [c (parse-compound p word)]
              (if (= (c :type) :function) c (merge c {:redirs (parse-redirects p)})))
            (do
              (def assigns @[])
              (def words @[])
              (def redirs @[])
              (var func nil)
              (var going true)
              (while going
                (if-let [r (peek-redir p)]
                  (array/push redirs (parse-redirect p r))
                  (if-let [w (read-word p)]
                    (let [lead (get-in w [0 1])
                          eq (when (and (empty? words) (= (get-in w [0 0]) :text)) (string/find "=" lead))]
                      (cond
                        (and eq (pos? eq) (peg/match ~(* (range "az" "AZ" "__") (any (range "az" "AZ" "09" "__")) -1) (string/slice lead 0 eq)))
                        (array/push assigns [(string/slice lead 0 eq)
                                             (tuple [:text (string/slice lead (inc eq)) false] ;(slice w 1))])
                        # name() { ... } defines a function.
                        (and (empty? words) (empty? assigns) (at? p "()") (unquoted-literal w))
                        (do (+= (p :pos) 2) (skip-newlines p)
                          (set func {:type :function :name (unquoted-literal w) :body (parse-command p)})
                          (set going false))
                        (array/push words w)))
                    (set going false))))
              (when (and (not func) (empty? words) (empty? assigns) (empty? redirs))
                (fail p (string "unexpected " (if-let [op (peek-op p)] (string "`" (string/replace "\n" "newline" op) "`") "end of file"))))
              (or func {:type :simple :assigns assigns :words words :redirs redirs})))))))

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
  (def first-pipe (parse-pipeline p))
  (def rest @[])
  (while (index-of (peek-op p) ["&&" "||"])
    (def op (peek-op p))
    (+= (p :pos) 2)
    (skip-newlines p)
    (array/push rest [op (parse-pipeline p)]))
  {:type :and-or :first first-pipe :rest rest})

(set parse-list
     (fn [p ends &opt in-case in-subshell]
       (def items @[])
       (var going true)
       (while going
         (skip-newlines p)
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
  "Parse a script; raises `bash: syntax error: ...` naming the problem and its line."
  [src]
  (when (> (length src) max-source-bytes)
    (errorf "bash: the script is %d bytes, over the %d the shell runs" (length src) max-source-bytes))
  (def p @{:src src :pos 0 :heredocs @[] :depth 0})
  (def items (parse-list p []))
  (when (< (p :pos) (length src)) (fail p (string "unexpected `" (string/from-bytes (ch p)) "`")))
  items)
