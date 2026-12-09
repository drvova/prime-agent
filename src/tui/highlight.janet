# The plain code highlighter (pa-tui `code_preview/`, `tool_card/highlight`):
# a fenced block's or a cell's lines as styled spans, by a small lexer per
# language family: comments, strings, numbers, keywords and the rest. It
# never fails: a language it does not know is painted uniform.

(def- c-keywords
  (tuple ;(string/split " " (string "as async await break case catch class const continue def default del do elif else "
                                      "enum except export extends false finally fn for from func function go if impl import "
                                      "in interface let loop match mod module mut new nil None not null or package pass pub "
                                      "raise return self static struct super switch this throw trait true True False try type "
                                      "typeof use var void where while with yield echo then fi done esac local"))))

(def- lisp-keywords
  (tuple ;(string/split " " (string "def defn defn- defmacro defmacro- var set fn let if do cond case when unless while "
                                      "each eachp eachk loop seq for forever break match try defer edefer quote quasiquote "
                                      "unquote splice import use define lambda begin and or not true false nil else"))))

(def families
  "Language name -> lexer family."
  {"janet" :janet "scheme" :lisp "scm" :lisp "lisp" :lisp "clojure" :lisp "clj" :lisp "elisp" :lisp "racket" :lisp
   "rust" :c "rs" :c "c" :c "h" :c "cpp" :c "c++" :c "go" :c "java" :c "javascript" :c "js" :c "typescript" :c
   "ts" :c "tsx" :c "jsx" :c "swift" :c "kotlin" :c "zig" :c "json" :c "css" :c
   "python" :hash "py" :hash "bash" :hash "sh" :hash "shell" :hash "zsh" :hash "ruby" :hash "rb" :hash
   "toml" :hash "yaml" :hash "yml" :hash "make" :hash "makefile" :hash "perl" :hash "r" :hash})

(defn family "The lexer family of language `lang` (nil when it has none)." [lang]
  (when lang (families (string/ascii-lower lang))))

(defn- word-char? [b]
  (or (<= 97 b 122) (<= 65 b 90) (<= 48 b 57) (= b 95) (= b 45) (= b 33) (= b 63) (= b 42) (= b 47) (= b 60) (= b 62) (= b 61)))

(defn- c-word-char? [b] (or (<= 97 b 122) (<= 65 b 90) (<= 48 b 57) (= b 95)))

(defn highlight
  ```The spans of each line of `code` in language `lang`: an array of lines.
  A language without a lexer family paints every line as plain code. An
  open /* */ comment carries over to the next line.```
  [code lang]
  (def fam (family lang))
  (def state @{:block false})
  (def lisp (index-of fam [:janet :lisp]))
  (def comment-char (case fam :janet 35 :lisp 59 :hash 35 nil))
  (def word? (if lisp word-char? c-word-char?))
  (map
    (fn [src]
      (if (nil? fam) [[src :md-code-block]]
        (do
          (def out @[])
          (def n (length src))
          (var i 0)
          (defn emit [from to role]
            (when (< from to)
              (def t (string/slice src from to))
              (def prev (last out))
              (if (and prev (= (prev 1) role))
                (put out (dec (length out)) [(string (prev 0) t) role])
                (array/push out [t role]))))
          (while (< i n)
            (def b (src i))
            (cond
              (state :block)
              (let [end (string/find "*/" src i)]
                (if end (do (emit i (+ end 2) :syntax-comment) (put state :block false) (set i (+ end 2)))
                  (do (emit i n :syntax-comment) (set i n))))
              (and (= fam :c) (= b 47) (= (get src (inc i)) 47)) (do (emit i n :syntax-comment) (set i n))
              (and (= fam :c) (= b 47) (= (get src (inc i)) 42)) (do (put state :block true) (emit i (+ i 2) :syntax-comment) (+= i 2))
              (and comment-char (= b comment-char)) (do (emit i n :syntax-comment) (set i n))
              (or (= b 34) (and (not lisp) (or (= b 39) (= b 96))))
              (let [q b]
                (var j (inc i))
                (while (and (< j n) (not= (src j) q)) (when (= (src j) 92) (++ j)) (++ j))
                (emit i (min n (inc j)) :syntax-string)
                (set i (min n (inc j))))
              (and (<= 48 b 57) (or (zero? i) (not (word? (src (dec i))))))
              (let [start i]
                (while (and (< i n) (or (c-word-char? (src i)) (= (src i) 46))) (++ i))
                (emit start i :syntax-number))
              (and (= fam :janet) (= b 58) (< (inc i) n) (word-char? (src (inc i))))
              (let [start i]
                (++ i)
                (while (and (< i n) (word-char? (src i))) (++ i))
                (emit start i :syntax-builtin))
              (word? b)
              (let [start i]
                (while (and (< i n) (word? (src i))) (++ i))
                (def w (string/slice src start i))
                (emit start i (if (index-of w (if lisp lisp-keywords c-keywords)) :syntax-keyword :md-code-block)))
              (index-of b (string/bytes "()[]{};,.")) (do (emit i (inc i) :syntax-punct) (++ i))
              (do (emit i (inc i) :md-code-block) (++ i))))
          out)))
    (string/split "\n" code)))
