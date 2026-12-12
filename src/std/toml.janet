# A TOML 1.0 reader: text in, plain Janet data out.
#
# Tables become structs with string keys, arrays tuples, strings strings,
# integers and floats numbers, booleans booleans. Dates and times are kept as
# their text (nothing in Prime Agent's TOML files reads one). Errors raise
# "toml: line N: <reason>". Writing TOML is not supported.

(defn- fail [st msg]
  (def text (st :text))
  (var line 1)
  (for i 0 (min (st :pos) (length text))
    (when (= (text i) (chr "\n")) (++ line)))
  (errorf "toml: line %d: %s" line msg))

(defn- peek [st &opt ahead] (get (st :text) (+ (st :pos) (or ahead 0))))
(defn- advance [st &opt n] (put st :pos (+ (st :pos) (or n 1))))
(defn- at? [st prefix] (= prefix (string/slice (st :text) (st :pos) (min (length (st :text)) (+ (st :pos) (length prefix))))))

(defn- skip-ws [st]
  (while (index-of (peek st) [(chr " ") (chr "\t")]) (advance st)))

(defn- skip-comment [st]
  (when (= (peek st) (chr "#"))
    (while (and (peek st) (not= (peek st) (chr "\n")))
      (def c (peek st))
      (when (and (< c 0x20) (not= c (chr "\t")) (not= c (chr "\r")))
        (fail st "control character in a comment"))
      (advance st))))

(defn- skip-blank
  "Whitespace, newlines and comments (inside arrays)."
  [st]
  (forever
    (skip-ws st)
    (skip-comment st)
    (cond
      (= (peek st) (chr "\n")) (advance st)
      (and (= (peek st) (chr "\r")) (= (peek st 1) (chr "\n"))) (advance st 2)
      (break))))

(defn- end-of-line [st]
  (skip-ws st)
  (skip-comment st)
  (cond
    (nil? (peek st)) nil
    (= (peek st) (chr "\n")) (advance st)
    (and (= (peek st) (chr "\r")) (= (peek st 1) (chr "\n"))) (advance st 2)
    (fail st (string/format "expected the end of the line, found %q" (string/from-bytes (peek st))))))

(def- escapes {(chr "b") "\b" (chr "t") "\t" (chr "n") "\n" (chr "f") "\f" (chr "r") "\r"
               (chr "\"") "\"" (chr "\\") "\\"})

(defn- escape [st buf]
  (advance st)
  (def c (peek st))
  (cond
    (escapes c) (do (buffer/push buf (escapes c)) (advance st))
    (or (= c (chr "u")) (= c (chr "U")))
    (let [n (if (= c (chr "u")) 4 8)
          digits (string/slice (st :text) (inc (st :pos)) (min (length (st :text)) (+ (st :pos) 1 n)))
          cp (and (= (length digits) n) (peg/match ~(some (range "09" "af" "AF")) digits) (scan-number digits 16))]
      (unless (and cp (or (< cp 0xD800) (< 0xDFFF cp 0x110000)))
        (fail st "invalid unicode escape"))
      # The code point's UTF-8 bytes.
      (buffer/push buf
                   (cond
                     (< cp 0x80) (string/from-bytes cp)
                     (< cp 0x800) (string/from-bytes (bor 0xC0 (brshift cp 6)) (bor 0x80 (band cp 0x3F)))
                     (< cp 0x10000) (string/from-bytes (bor 0xE0 (brshift cp 12)) (bor 0x80 (band (brshift cp 6) 0x3F))
                                                       (bor 0x80 (band cp 0x3F)))
                     (string/from-bytes (bor 0xF0 (brshift cp 18)) (bor 0x80 (band (brshift cp 12) 0x3F))
                                        (bor 0x80 (band (brshift cp 6) 0x3F)) (bor 0x80 (band cp 0x3F)))))
      (advance st (inc n)))
    (fail st "invalid escape in a string")))

(defn- check-char [st c]
  (when (or (and (< c 0x20) (not= c (chr "\t"))) (= c 0x7F))
    (fail st "control character in a string")))

(defn- basic-string [st]
  (advance st)
  (def buf @"")
  (forever
    (def c (peek st))
    (cond
      (or (nil? c) (= c (chr "\n"))) (fail st "unterminated string")
      (= c (chr "\"")) (do (advance st) (break))
      (= c (chr "\\")) (escape st buf)
      (do (check-char st c) (buffer/push-byte buf c) (advance st))))
  (string buf))

(defn- multiline-basic [st]
  (advance st 3)
  (when (= (peek st) (chr "\n")) (advance st))
  (when (at? st "\r\n") (advance st 2))
  (def buf @"")
  (forever
    (def c (peek st))
    (cond
      (nil? c) (fail st "unterminated multi-line string")
      (at? st "\"\"\"")
      (do
        # Up to two quotes may close the string's content.
        (var extra 0)
        (while (and (< extra 2) (= (peek st (+ 3 extra)) (chr "\""))) (++ extra))
        (buffer/push buf (string/repeat "\"" extra))
        (advance st (+ 3 extra))
        (break))
      (= c (chr "\\"))
      (let [save (st :pos)]
        # A line-ending backslash trims the newline and the whitespace after it.
        (advance st)
        (skip-ws st)
        (if (or (= (peek st) (chr "\n")) (at? st "\r\n"))
          (while (index-of (peek st) [(chr " ") (chr "\t") (chr "\n") (chr "\r")]) (advance st))
          (do (put st :pos save) (escape st buf))))
      (= c (chr "\r")) (do (advance st) (unless (= (peek st) (chr "\n")) (fail st "bare carriage return")))
      (= c (chr "\n")) (do (buffer/push-byte buf c) (advance st))
      (do (check-char st c) (buffer/push-byte buf c) (advance st))))
  (string buf))

(defn- literal-string [st]
  (advance st)
  (def start (st :pos))
  (forever
    (def c (peek st))
    (cond
      (or (nil? c) (= c (chr "\n"))) (fail st "unterminated literal string")
      (= c (chr "'")) (break)
      (do (check-char st c) (advance st))))
  (def s (string/slice (st :text) start (st :pos)))
  (advance st)
  s)

(defn- multiline-literal [st]
  (advance st 3)
  (when (= (peek st) (chr "\n")) (advance st))
  (when (at? st "\r\n") (advance st 2))
  (def buf @"")
  (forever
    (def c (peek st))
    (cond
      (nil? c) (fail st "unterminated multi-line literal string")
      (at? st "'''")
      (do
        (var extra 0)
        (while (and (< extra 2) (= (peek st (+ 3 extra)) (chr "'"))) (++ extra))
        (buffer/push buf (string/repeat "'" extra))
        (advance st (+ 3 extra))
        (break))
      (= c (chr "\r")) (advance st)
      (= c (chr "\n")) (do (buffer/push-byte buf c) (advance st))
      (do (check-char st c) (buffer/push-byte buf c) (advance st))))
  (string buf))

(defn- bare-key? [c]
  (and c (or (<= (chr "a") c (chr "z")) (<= (chr "A") c (chr "Z")) (<= (chr "0") c (chr "9"))
             (= c (chr "_")) (= c (chr "-")))))

(defn- dotted-key [st]
  (def parts @[])
  (forever
    (skip-ws st)
    (def c (peek st))
    (array/push parts
      (cond
        (= c (chr "\"")) (if (at? st "\"\"\"") (fail st "a key cannot be a multi-line string") (basic-string st))
        (= c (chr "'")) (if (at? st "'''") (fail st "a key cannot be a multi-line string") (literal-string st))
        (bare-key? c) (let [start (st :pos)]
                        (while (bare-key? (peek st)) (advance st))
                        (string/slice (st :text) start (st :pos)))
        (fail st "expected a key")))
    (skip-ws st)
    (if (= (peek st) (chr "."))
      (advance st)
      (break)))
  parts)

(def- number-grammar
  (peg/compile
    ~{:dec (* (range "09") (any (+ (range "09") (* "_" (range "09")))))
      :int (* (? (set "+-")) (+ (* "0" (not (range "09"))) (* (range "19") (any (+ (range "09") (* "_" (range "09")))))))
      :hex (* "0x" (range "09" "af" "AF") (any (+ (range "09" "af" "AF") (* "_" (range "09" "af" "AF")))))
      :oct (* "0o" (range "07") (any (+ (range "07") (* "_" (range "07")))))
      :bin (* "0b" (range "01") (any (+ (range "01") (* "_" (range "01")))))
      :frac (* "." :dec)
      :exp (* (set "eE") (? (set "+-")) :dec)
      :float (+ (* :int (+ (* :frac (? :exp)) :exp))
                (* (? (set "+-")) (+ "inf" "nan")))
      :main (+ (* (constant :float) (<- :float) -1)
               (* (constant :radix) (<- (+ :hex :oct :bin)) -1)
               (* (constant :int) (<- :int) -1))}))

(def- datetime-grammar
  (peg/compile
    ~{:d2 (2 (range "09"))
      :date (* (4 (range "09")) "-" :d2 "-" :d2)
      :time (* :d2 ":" :d2 ":" :d2 (? (* "." (some (range "09")))))
      :offset (+ (set "zZ") (* (set "+-") :d2 ":" :d2))
      :main (* (+ (* :date (? (* (set "Tt ") :time (? :offset)))) :time) -1)}))

(defn- scalar [st]
  (def start (st :pos))
  (while (let [c (peek st)]
           (and c (not (index-of c (map chr [" " "\t" "\n" "\r" "," "]" "}" "#"])))))
    (advance st))
  # A local datetime may carry one space between its date and time.
  (when (and (= (peek st) (chr " ")) (peg/match ~(* (4 (range "09")) "-" (2 (range "09")) "-" (2 (range "09")) -1)
                                                (string/slice (st :text) start (st :pos)))
             (peg/match ~(* (2 (range "09")) ":") (st :text) (inc (st :pos))))
    (advance st)
    (while (let [c (peek st)] (and c (not (index-of c (map chr [" " "\t" "\n" "\r" "," "]" "}" "#"])))))
      (advance st)))
  (def word (string/slice (st :text) start (st :pos)))
  (case word
    "true" true
    "false" false
    "" (fail st "expected a value")
    (if-let [[kind text] (peg/match number-grammar word)]
      (let [clean (string/replace-all "_" "" text)
            unsigned (if (string/has-prefix? "+" clean) (string/slice clean 1) clean)]
        (case kind
          :radix (scan-number (string/slice clean 2) (case (clean 1) (chr "x") 16 (chr "o") 8 2))
          (case (string/triml unsigned "-")
            "inf" (if (string/has-prefix? "-" unsigned) math/-inf math/inf)
            "nan" math/nan
            (scan-number unsigned))))
      (if (peg/match datetime-grammar word)
        word
        (fail st (string/format "invalid value %q" word))))))

(var- value nil)

(defn- freeze [v]
  (cond
    (table? v) (table/to-struct (tabseq [[k x] :pairs v :when (string? k)] k (freeze x)))
    (array? v) (tuple/slice (map freeze v))
    v))

(defn- array-value [st]
  (advance st)
  (def items @[])
  (forever
    (skip-blank st)
    (when (= (peek st) (chr "]")) (advance st) (break))
    (array/push items (value st))
    (skip-blank st)
    (cond
      (= (peek st) (chr ",")) (advance st)
      (= (peek st) (chr "]")) (do (advance st) (break))
      (fail st "expected ',' or ']' in an array")))
  (tuple/slice (map freeze items)))

(var- assign nil)

(defn- inline-table [st]
  (advance st)
  (def t @{:inline true})
  (skip-ws st)
  (if (= (peek st) (chr "}"))
    (advance st)
    (forever
      (assign st t)
      (skip-ws st)
      (cond
        (= (peek st) (chr ",")) (advance st)
        (= (peek st) (chr "}")) (do (advance st) (break))
        (fail st "expected ',' or '}' in an inline table"))))
  (freeze t))

(set value
  (fn [st]
    (def c (peek st))
    (cond
      (at? st "\"\"\"") (multiline-basic st)
      (= c (chr "\"")) (basic-string st)
      (at? st "'''") (multiline-literal st)
      (= c (chr "'")) (literal-string st)
      (= c (chr "[")) (array-value st)
      (= c (chr "{")) (inline-table st)
      (scalar st))))

(defn- sub-table
  "The table at `key` under `t`, made implicitly when missing."
  [st t key]
  (def existing (get t key))
  (cond
    (nil? existing) (let [n @{:implicit true}] (put t key n) n)
    (array? existing) (last existing)
    (and (table? existing) (not (existing :inline)) (not (existing :value))) existing
    (fail st (string/format "key %q is already a value" key))))

(set assign
  (fn [st t]
    (def path (dotted-key st))
    (unless (= (peek st) (chr "=")) (fail st "expected '=' after a key"))
    (advance st)
    (skip-ws st)
    (def v (value st))
    (var target t)
    (each k (slice path 0 -2)
      (def next (sub-table st target k))
      (when (next :defined-by-header) (fail st (string/format "table %q is already defined" k)))
      (put next :dotted true)
      (set target next))
    (def k (last path))
    (when (has-key? target k) (fail st (string/format "duplicate key %q" k)))
    # A dotted or inline value is a table that cannot be extended later.
    (put target k (if (struct? v) (merge @{:value true} v) v))))

(defn decode
  "Parse TOML `text` into a struct with string keys."
  [text]
  (def st @{:text text :pos 0})
  (def root @{})
  (var current root)
  (forever
    (skip-blank st)
    (when (nil? (peek st)) (break))
    (if (= (peek st) (chr "["))
      (let [many (at? st "[[")]
        (advance st (if many 2 1))
        (def path (dotted-key st))
        (unless (at? st (if many "]]" "]")) (fail st "expected the end of a table header"))
        (advance st (if many 2 1))
        (end-of-line st)
        (var t root)
        (each k (slice path 0 -2) (set t (sub-table st t k)))
        (def k (last path))
        (def existing (get t k))
        (if many
          (let [new @{}]
            (cond
              (nil? existing) (put t k @[new])
              (array? existing) (array/push existing new)
              (fail st (string/format "%q is not an array of tables" k)))
            (set current new))
          (do
            (cond
              (nil? existing) (put t k @{:defined-by-header true})
              (and (table? existing) (existing :implicit) (not (existing :defined-by-header))
                   (not (existing :dotted)))
              (put existing :defined-by-header true)
              (fail st (string/format "table %q is already defined" k)))
            (set current (get t k)))))
      (do (assign st current) (end-of-line st))))
  (freeze root))
