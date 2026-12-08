# The edit ladder, ported from pa-core's edit_replace tests.
(use ./harness)
(import ../src/edit :as edit)

(defn ed [content old new] (edit/replace-once "f.txt" content old new))

(deftest exact-match-applies-once
  (is= {:content "a X c" :matched-by "exact" :how "exactly" :start-line 1 :old "b" :new "X"}
       (table/to-struct (merge (ed "a b c" "b" "X")))))

(deftest ambiguity-names-the-lines
  (throws (ed "x\ny\nx\n" "x" "z") "found 2 occurrences in f.txt (on lines 1, 3), need exactly 1")
  (throws (ed "x x\n" "x" "z") "(on line 1)"))

(deftest line-endings-are-read-alike
  (def r (ed "one\r\ntwo\r\nthree\r\n" "one\ntwo\n" "1\n2\n"))
  (is= ["line-ending" "1\r\n2\r\nthree\r\n"] [(r :matched-by) (r :content)]))

(deftest trailing-whitespace-is-ignored
  (def r (ed "a  \nb\t\nc\n" "a\nb\n" "A\nB\n"))
  (is= ["trailing-whitespace" "A\nB\nc\n"] [(r :matched-by) (r :content)]))

(deftest indentation-is-ignored-and-new-reindented
  (def r (ed "fn f() {\n        x = 1\n        y = 2\n}\n" "x = 1\ny = 2" "x = 10\n  y = 20"))
  (is= ["indentation" "fn f() {\n        x = 10\n          y = 20\n}\n"] [(r :matched-by) (r :content)]))

(deftest unicode-punctuation-is-folded
  (def r (ed "say “hi” — ok" `say "hi" - ok` "done"))
  (is= ["unicode-punctuation" "done"] [(r :matched-by) (r :content)]))

(deftest literal-escapes-are-unescaped-only-when-the-file-has-none
  (is= "unescaped" ((ed "a\nb" `a\nb` "c") :matched-by))
  (throws (ed `x\ny` `a\nb` "c") "string not found"))

(deftest already-applied-is-recognized
  (throws (ed "the new line that is long enough\n" "old line" "the new line that is long enough")
          "looks already applied"))

(deftest a-miss-says-where-old-diverges
  (def err (try (ed "hello world\nsecond line\n" "hello there" "x") ([e] e)))
  (is (string/find "matches its first 6 of 11 characters and diverges at line 1, column 7" err) err)
  (is (string/find `file continues    "world\nsecond line\n"` err) err)
  (is (string/find "does not contain even the first character" (try (ed "abc" "zzz" "y") ([e] e)))))

(report)
