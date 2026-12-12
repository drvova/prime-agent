# jq's values for the built-in `jq` (pa-shell util/jq.rs): how JSON is held,
# ordered, compared, read and printed as jq 1.7 prints it.
#
#   null    -> :null
#   boolean -> true / false
#   number  -> a Janet number, or {:num n :lit text} for a number read from
#              JSON or a filter whose spelling is not how jq would print it
#              (`1.0`, `1.50`, `100000000000000000000`): kept as written
#              until arithmetic makes a new number
#   string  -> a Janet string (UTF-8 bytes)
#   array   -> a tuple
#   object  -> {:keys [k ...] :map {k v}}: keys in insertion order
#
# Values are never changed in place: an update makes a new value.


(defn fail
  "Raise a jq error carrying `v` (a message string, or any value `error` gave)."
  [v]
  (error @{:jq/error v}))

(defn jq-error
  "The value a jq error carries, or nil for any other error."
  [e]
  (when (table? e) (get e :jq/error)))

(defn obj? [x] (and (struct? x) (not= nil (x :keys))))
(defn lit? [x] (and (struct? x) (not= nil (x :lit))))
(defn num? [x] (or (number? x) (lit? x)))
(defn num "The Janet number of a jq number." [x] (if (lit? x) (x :num) x))

(defn jtype
  "jq's name for the type of `x`."
  [x]
  (cond
    (= x :null) "null"
    (boolean? x) "boolean"
    (num? x) "number"
    (string? x) "string"
    (tuple? x) "array"
    (obj? x) "object"
    (errorf "jq: not a jq value: %q" x)))

(defn truthy "Whether `x` counts as true." [x] (not (or (= x :null) (= x false))))

(def empty-object {:keys [] :map {}})

(defn obj-get [o k] (get (o :map) k :null))
(defn obj-has? [o k] (not= nil (get (o :map) k)))

(defn obj-put
  "`o` with key `k` set to `v`: a new key goes last."
  [o k v]
  (if (obj-has? o k)
    {:keys (o :keys) :map (struct ;(kvs (merge (o :map) {k v})))}
    {:keys [;(o :keys) k] :map (struct ;(kvs (o :map)) k v)}))

(defn obj-del
  "`o` without key `k`."
  [o k]
  (if (obj-has? o k)
    (let [m (merge @{} (o :map))]
      (put m k nil)
      {:keys (tuple ;(filter |(not= $ k) (o :keys))) :map (table/to-struct m)})
    o))

(defn make-obj
  "An object of [key value] pairs in order; a repeated key keeps its first place and its last value."
  [pairs]
  (def ks @[])
  (def m @{})
  (each [k v] pairs
    (when (nil? (get m k)) (array/push ks k))
    (put m k v))
  {:keys (tuple ;ks) :map (table/to-struct m)})

(defn obj-pairs "The [key value] pairs of `o` in order." [o] (map |[$ ((o :map) $)] (o :keys)))

# ------------------------------------------------------------------
# Order

(def- type-rank {"null" 0 "boolean" 1 "number" 2 "string" 3 "array" 4 "object" 5})

(defn compare-values
  "jq's total order: -1, 0 or 1."
  [a b]
  (def ta (jtype a))
  (def tb (jtype b))
  (if (not= ta tb)
    (compare (type-rank ta) (type-rank tb))
    (case ta
      "null" 0
      "boolean" (compare (if a 1 0) (if b 1 0))
      "number" (let [x (num a) y (num b)]
                 # nan sorts below every number.
                 (cond (and (nan? x) (nan? y)) 0 (nan? x) -1 (nan? y) 1 (compare x y)))
      "string" (compare a b)
      "array" (do (var c 0) (var i 0)
                (while (and (= c 0) (< i (length a)) (< i (length b)))
                  (set c (compare-values (a i) (b i))) (++ i))
                (if (= c 0) (compare (length a) (length b)) c))
      "object" (let [ka (sorted (array ;(a :keys))) kb (sorted (array ;(b :keys)))
                     c (compare-values (tuple ;ka) (tuple ;kb))]
                 (if (not= c 0) c
                   (do (var c 0)
                     (each k ka (when (= c 0) (set c (compare-values (obj-get a k) (obj-get b k)))))
                     c))))))

(defn equal?
  "jq's ==: nan equals nothing."
  [a b]
  (and (not (and (num? a) (nan? (num a)))) (= 0 (compare-values a b))))

(defn sort-values
  "`xs` in jq's order, stably (a bottom-up merge sort: Janet's `sort` with a
  comparator is not n log n on every input)."
  [xs &opt before]
  (def before (or before |(< (compare-values $0 $1) 0)))
  (var src (array ;xs))
  (var dst (array/new-filled (length src)))
  (def n (length src))
  (var width 1)
  (while (< width n)
    (var lo 0)
    (while (< lo n)
      (def mid (min n (+ lo width)))
      (def hi (min n (+ lo width width)))
      (var i lo) (var j mid)
      (for k lo hi
        (if (and (< i mid) (or (>= j hi) (not (before (src j) (src i)))))
          (do (put dst k (src i)) (++ i))
          (do (put dst k (src j)) (++ j))))
      (set lo hi))
    (def t src) (set src dst) (set dst t)
    (*= width 2))
  src)

# ------------------------------------------------------------------
# Numbers as jq 1.7 prints them

(defn format-number
  ```The shortest text that reads back as `n`, laid out as jq 1.7 does: an
  exponent when the point is 4 or more places left of the digits or more
  than 15 places right of them; nan is null and the infinities the largest
  finite doubles.```
  [n]
  (cond
    (nan? n) "null"
    (= n math/inf) "1.7976931348623157e+308"
    (= n math/-inf) "-1.7976931348623157e+308"
    (= n 0) (if (< (/ 1 n) 0) "-0" "0")
    (do
      (var text nil)
      (var p 1)
      (while (nil? text)
        (def s (string/format (string "%." (dec p) "e") n))
        (when (or (= (scan-number s) n) (>= p 17)) (set text s))
        (++ p))
      (def neg (string/has-prefix? "-" text))
      (def body (if neg (string/slice text 1) text))
      (def e-at (string/find "e" body))
      (def exp (scan-number (string/slice body (inc e-at))))
      (def digits (string/trimr (string/replace "." "" (string/slice body 0 e-at)) "0"))
      (def digits (if (empty? digits) "0" digits))
      (def nd (length digits))
      (def decpt (inc exp))
      (def out
        (cond
          (or (<= decpt -4) (> decpt (+ nd 15)))
          (string (string/slice digits 0 1) (if (> nd 1) (string "." (string/slice digits 1)) "")
                  "e" (if (< exp 0) "-" "+") (if (< (math/abs exp) 10) "0" "") (math/abs exp))
          (<= decpt 0) (string "0." (string/repeat "0" (- decpt)) digits)
          (>= decpt nd) (string digits (string/repeat "0" (- decpt nd)))
          (string (string/slice digits 0 decpt) "." (string/slice digits decpt))))
      (if neg (string "-" out) out))))

# ------------------------------------------------------------------
# Printing

(defn- write-string [buf s]
  (buffer/push buf "\"")
  (each c s
    (case c
      34 (buffer/push buf "\\\"")
      92 (buffer/push buf "\\\\")
      10 (buffer/push buf "\\n")
      9 (buffer/push buf "\\t")
      13 (buffer/push buf "\\r")
      8 (buffer/push buf "\\b")
      12 (buffer/push buf "\\f")
      (if (or (< c 0x20) (= c 0x7f))
        (buffer/push buf (string/format "\\u%04x" c))
        (buffer/push-byte buf c))))
  (buffer/push buf "\""))

(defn write-value
  ```Append `v` to `buf` as JSON laid out as jq does: `indent` is what one
  level indents by (nil prints on one line), `sort-keys` orders object keys.```
  [buf v &opt indent sort-keys level]
  (def level (or level 0))
  (defn line [lvl] (when indent (buffer/push buf "\n" (string/repeat indent lvl))))
  (cond
    (= v :null) (buffer/push buf "null")
    (= v true) (buffer/push buf "true")
    (= v false) (buffer/push buf "false")
    (lit? v) (buffer/push buf (v :lit))
    (number? v) (buffer/push buf (format-number v))
    (string? v) (write-string buf v)
    (tuple? v)
    (if (empty? v) (buffer/push buf "[]")
      (do (buffer/push buf "[")
        (eachp [i x] v
          (when (> i 0) (buffer/push buf ","))
          (line (inc level))
          (write-value buf x indent sort-keys (inc level)))
        (line level)
        (buffer/push buf "]")))
    (obj? v)
    (if (empty? (v :keys)) (buffer/push buf "{}")
      (do (buffer/push buf "{")
        (eachp [i k] (if sort-keys (sorted (array ;(v :keys))) (v :keys))
          (when (> i 0) (buffer/push buf ","))
          (line (inc level))
          (write-string buf k)
          (buffer/push buf (if indent ": " ":"))
          (write-value buf ((v :map) k) indent sort-keys (inc level)))
        (line level)
        (buffer/push buf "}")))
    (errorf "jq: not a jq value: %q" v))
  buf)

(defn to-json "`v` as compact JSON text." [v] (string (write-value @"" v)))

(defn to-text "`v` as `tostring` gives it: a string as itself, anything else as JSON." [v]
  (if (string? v) v (to-json v)))

# ------------------------------------------------------------------
# Reading

(defn- utf8 [cp]
  (cond
    (< cp 0x80) (string/from-bytes cp)
    (< cp 0x800) (string/from-bytes (bor 0xC0 (brshift cp 6)) (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (string/from-bytes (bor 0xE0 (brshift cp 12)) (bor 0x80 (band (brshift cp 6) 0x3F))
                                      (bor 0x80 (band cp 0x3F)))
    (string/from-bytes (bor 0xF0 (brshift cp 18)) (bor 0x80 (band (brshift cp 12) 0x3F))
                       (bor 0x80 (band (brshift cp 6) 0x3F)) (bor 0x80 (band cp 0x3F)))))

(def codepoint "UTF-8 for a code point." utf8)

(def- ws {32 true 9 true 10 true 13 true})

(def parse-depth "The deepest nesting jq 1.7 parses (its MAX_PARSING_DEPTH)." 256)

# What follows is jq 1.7's parser (src/jv_parse.c) without its streaming
# mode: a state machine fed one byte at a time, so a value is given the
# moment it completes and an error names the line and column where the
# byte that broke the text was read, in jq's words.

(def- bom "\xEF\xBB\xBF")

(defn- new-parser
  "A parser; `seq` reads an RFC 7464 text sequence (`jq --seq`)."
  [seq]
  @{:stack @[] :next nil :token @"" :line 1 :column 0 :st (if seq :wait :normal) :ws false
    :seq seq :bom 0 :buf nil :pos 0 :partial true :eof false})

(defn- reset-parser [p]
  (array/clear (p :stack))
  (put p :next nil)
  (buffer/clear (p :token))
  (put p :st :normal))

(defn- give
  "jq's value(): `v` becomes the parser's next value."
  [p v]
  (if (nil? (p :next)) (do (put p :next v) nil) "Expected separator between values"))

(defn- unhex4 [s i]
  (when (and (<= (+ i 4) (length s))
             (peg/match ~(* (4 (range "09" "af" "AF")) -1) (string/slice s i (+ i 4))))
    (scan-number (string/slice s i (+ i 4)) 16)))

(defn- found-string
  "jq's found_string(): the string the token's bytes spell, given as the next value."
  [p]
  (def t (p :token))
  (def end (length t))
  (def out @"")
  (var i 0)
  (var fault nil)
  (while (and (nil? fault) (< i end))
    (def c (t i))
    (++ i)
    (if (= c 92)
      (if (>= i end)
        (set fault "Expected escape character at end of string")
        (let [e (t i)]
          (++ i)
          (case e
            92 (buffer/push out "\\") 34 (buffer/push out "\"") 47 (buffer/push out "/")
            98 (buffer/push out "\b") 102 (buffer/push out "\f") 110 (buffer/push out "\n")
            114 (buffer/push out "\r") 116 (buffer/push out "\t")
            117 (cond
                  (> (+ i 4) end) (set fault "Invalid \\uXXXX escape")
                  (nil? (unhex4 t i)) (set fault "Invalid characters in \\uXXXX escape")
                  (let [h (unhex4 t i)]
                    (+= i 4)
                    (if (<= 0xD800 h 0xDBFF)
                      (let [lo (when (and (<= (+ i 6) end) (= (t i) 92) (= (t (inc i)) 117)) (unhex4 t (+ i 2)))]
                        (if (and lo (<= 0xDC00 lo 0xDFFF))
                          (do (+= i 6) (buffer/push out (utf8 (+ 0x10000 (blshift (- h 0xD800) 10) (- lo 0xDC00)))))
                          (set fault "Invalid \\uXXXX\\uXXXX surrogate pair escape")))
                      (buffer/push out (utf8 (if (<= 0xDC00 h 0xDFFF) 0xFFFD h))))))
            (set fault "Invalid escape"))))
      (if (< c 0x20)
        (set fault "Invalid string: control characters from U+0000 through U+001F must be escaped")
        (buffer/push-byte out c))))
  (buffer/clear t)
  (or fault (give p (string out))))

(def- decimal
  (peg/compile ~(* (<- (? (set "+-")))
                   (+ (* (<- (some (range "09"))) (+ (* "." (<- (any (range "09")))) (constant "")))
                      (* (constant "") "." (<- (some (range "09")))))
                   (+ (* (set "eE") (<- (* (? (set "+-")) (between 1 9 (range "09"))))) (constant "0"))
                   -1)))

(defn- decimal-number
  ```The number decNumber reads `text` as (jq 1.7 reads JSON numbers with
  it: a sign, leading zeros, a bare point side, Infinity and NaN in any
  case), kept as decNumber writes it back when jq would print it
  otherwise; nil when it is not a number.```
  [text]
  (def lower (string/ascii-lower text))
  (def unsigned (if (index-of (get lower 0) [43 45]) (string/slice lower 1) lower))
  (cond
    (index-of unsigned ["inf" "infinity"]) (if (= (get text 0) 45) math/-inf math/inf)
    (index-of unsigned ["nan" "snan"]) math/nan
    (when-let [[sign int frac exp] (peg/match decimal text)]
      (def e (- (scan-number exp) (length frac)))
      (def stripped (string/triml (string int frac) "0"))
      (def c (if (empty? stripped) "0" stripped))
      (def adj (+ e (dec (length c))))
      (def body
        (cond
          (zero? e) c
          (and (< e 0) (>= adj -6))
          (if (>= (- e) (length c))
            (string "0." (string/repeat "0" (- (- e) (length c))) c)
            (string (string/slice c 0 (+ (length c) e)) "." (string/slice c (+ (length c) e))))
          (string (string/slice c 0 1) (if (> (length c) 1) (string "." (string/slice c 1)) "")
                  "E" (if (< adj 0) "-" "+") (math/abs adj))))
      (def canonical (string (if (= sign "-") "-" "") body))
      (def n (scan-number (string sign (if (empty? int) "0" int) "." (if (empty? frac) "0" frac) "e" exp)))
      (if (= (format-number n) canonical) n {:num n :lit canonical}))))

(defn number-of-text
  "The jq number `text` reads as (see `decimal-number`); an error for text that is not a number."
  [text]
  (def v (decimal-number text))
  (when (nil? v) (fail (string "Invalid numeric literal " text)))
  v)

(defn- check-literal
  "jq's check_literal(): the literal token read so far, given as the next value."
  [p]
  (def t (p :token))
  (unless (empty? t)
    # A word starting `nu` must be null; `nan` and the rest are numbers.
    (def pattern (case (t 0) 116 ["true" true] 102 ["false" false] 110 (when (= (get t 1) 117) ["null" :null])))
    (def fault
      (cond
        pattern (if (= (string t) (pattern 0)) (give p (pattern 1)) "Invalid literal")
        (if-let [v (decimal-number (string t))] (give p v) "Invalid numeric literal")))
    (unless fault (buffer/clear t))
    fault))

(defn- token
  "jq's token(): a structural byte."
  [p ch]
  (def stack (p :stack))
  (def top (last stack))
  (def nxt (p :next))
  (defn close [] (put p :next (let [done (array/pop stack)] (if (array? done) (tuple ;done) (make-obj (done :pairs))))) nil)
  (case ch
    91 (cond (>= (length stack) parse-depth) "Exceeds depth limit for parsing"
             (not= nil nxt) "Expected separator between values"
             (do (array/push stack @[]) nil))
    123 (cond (>= (length stack) parse-depth) "Exceeds depth limit for parsing"
              (not= nil nxt) "Expected separator between values"
              (do (array/push stack @{:pairs @[]}) nil))
    58 (cond (nil? nxt) "Expected string key before ':'"
             (not (table? top)) "':' not as part of an object"
             (not (string? nxt)) "Object keys must be strings"
             (do (array/push stack nxt) (put p :next nil) nil))
    44 (cond (nil? nxt) "Expected value before ','"
             (empty? stack) "',' not as part of an object or array"
             (array? top) (do (array/push top nxt) (put p :next nil) nil)
             (string? top) (do (array/pop stack) (array/push ((last stack) :pairs) [top nxt]) (put p :next nil) nil)
             "Objects must consist of key:value pairs")
    93 (cond (not (array? top)) "Unmatched ']'"
             (not= nil nxt) (do (array/push top nxt) (close))
             (not (empty? top)) "Expected another array element"
             (close))
    125 (cond (empty? stack) "Unmatched '}'"
              (not= nil nxt) (if (string? top)
                               (do (array/pop stack) (array/push ((last stack) :pairs) [top nxt]) (close))
                               "Objects must consist of key:value pairs")
              (not (table? top)) "Unmatched '}'"
              (not (empty? (top :pairs))) "Expected another key-value pair"
              (close))))

(defn- take-done
  "jq's check_done(): the next value when it is a whole top-level one."
  [p]
  (when (and (empty? (p :stack)) (not= nil (p :next)))
    (def v (p :next))
    (put p :next nil)
    [:value v]))

(defn- number-value? [v] (or (number? v) (lit? v)))

(defn- scan
  "jq's scan(): one byte. A message, [:value v] for a value completed, or nil."
  [p ch]
  (++ (p :column))
  (when (= ch 10) (++ (p :line)) (put p :column 0))
  (if (and (= ch 0x1e) (p :seq))
    (if (and (not (p :ws))
             (or (not (empty? (p :stack))) (not (empty? (p :token))) (number-value? (p :next))))
      (if (and (nil? (check-literal p)) (empty? (p :stack)) (number-value? (p :next)))
        "Potentially truncated top-level numeric value"
        "Truncated value")
      (or (check-literal p)
          (and (= (p :st) :normal) (take-done p))
          (do (reset-parser p) :reset)))
    (do
      (put p :ws false)
      (if (= (p :st) :normal)
        (let [cls (cond (ws ch) :ws (= ch 34) :quote (index-of ch [91 44 93 123 58 125]) :structure :literal)]
          (when (= cls :ws) (put p :ws true))
          # A literal a structural byte ends is taken as a value before
          # the byte is read, and dropped if the byte is an error.
          (def literal-fault (when (not= cls :literal) (check-literal p)))
          (def ended (when (and (nil? literal-fault) (not= cls :literal)) (take-done p)))
          (or literal-fault
              (case cls
                :literal (do (buffer/push-byte (p :token) ch) nil)
                :quote (do (put p :st :string) nil)
                :ws nil
                :structure (token p ch))
              (take-done p)
              ended))
        (if (and (= ch 34) (= (p :st) :string))
          (or (found-string p) (do (put p :st :normal) (take-done p)))
          (do (buffer/push-byte (p :token) ch)
            (put p :st (if (and (= ch 92) (= (p :st) :string)) :escape :string))
            nil))))))

(defn- set-buf
  "jq's jv_parser_set_buf(): the next text to read, a UTF-8 byte order mark stripped from the first."
  [p text partial]
  (var text text)
  (while (and (> (length text) 0) (number? (p :bom)) (< (p :bom) 3))
    (if (= (text 0) (bom (p :bom)))
      (do (set text (string/slice text 1)) (put p :bom (inc (p :bom))))
      (do (put p :bom (if (zero? (p :bom)) 3 :malformed)) (break))))
  (put p :buf text)
  (put p :pos 0)
  (put p :partial partial))

(defn- remaining [p] (if (p :buf) (- (length (p :buf)) (p :pos)) 0))

(defn- parser-next
  ```jq's jv_parser_next(): [:value v], [:error message] or nil (more text
  needed, or nothing left).```
  [p]
  (defn at [what] (string what " at line " (p :line) ", column " (p :column)))
  (defn fail-at-eof [what]
    (def m (at (string what " at EOF")))
    (reset-parser p) (put p :st :wait)
    [:error m])
  (cond
    (p :eof) nil
    (nil? (p :buf)) nil
    (and (= (p :bom) :malformed) (not (p :seq))) [:error "Malformed BOM"]
    (do
      (when (= (p :bom) :malformed) (put p :bom 3) (reset-parser p))
      (def buf (p :buf))
      (var got nil)
      (var ch nil)
      (while (and (nil? got) (< (p :pos) (length buf)))
        (set ch (buf (p :pos)))
        (put p :pos (inc (p :pos)))
        (if (= (p :st) :wait)
          (do (if (= ch 10) (do (++ (p :line)) (put p :column 0)) (++ (p :column)))
            (when (= ch 0x1e) (put p :st :normal)))
          (set got (scan p ch))))
      (cond
        (= got :reset) nil
        (tuple? got) got
        (string? got)
        (if (and (not= ch 0x1e) (p :seq))
          # jq sets its parser to wait for the next separator and then
          # resets it, so reading goes on at the next byte.
          (let [m (at got)] (reset-parser p)
            [:error (string m " (need RS to resync)")])
          (let [m (at got)]
            (reset-parser p)
            (unless (p :seq) (put p :buf nil) (put p :pos 0))
            [:error m]))
        (p :partial) nil
        (do
          (put p :eof true)
          (def literal-fault (when (= (p :st) :normal) (check-literal p)))
          (cond
            (= (p :st) :wait) [:error (at "Unfinished abandoned text at EOF")]
            (not= (p :st) :normal) (fail-at-eof "Unfinished string")
            literal-fault (fail-at-eof literal-fault)
            (not (empty? (p :stack))) (fail-at-eof "Unfinished JSON term")
            (let [v (p :next)]
              (put p :next nil)
              (cond
                (and (p :seq) (not (p :ws)) (number-value? v))
                [:error (at "Potentially truncated top-level numeric value at EOF")]
                (not= nil v) [:value v]))))))))

(defn parse-json
  ```The one JSON value `text` holds (whitespace around it allowed), or a jq
  error in jq 1.7's words (jv_parse_sized) for anything else.```
  [text]
  (def p (new-parser false))
  (set-buf p text false)
  (match (parser-next p)
    [:value v] (match (parser-next p)
                 [:value _] (fail "Unexpected extra JSON values")
                 [:error m] (fail m)
                 _ v)
    [:error m] (fail m)
    _ (fail "Expected JSON value")))

(defn reader
  ```A reader of the JSON values in a stream, as jq 1.7 reads its input:
  `next-chunk` (fn [] string or nil) gives more text, handed to the parser
  a line at a time (at most 4095 bytes, as jq's fgets). Returns (fn []
  value), nil at the end. Text that is not JSON raises a jq error, after
  which the reader gives nothing more; with `seq` (an RFC 7464 text
  sequence, `jq --seq`) each such error goes to `warn` (fn [message])
  instead and reading goes on, as jq's "ignoring parse error". `lines`,
  when given, counts the newline-ended lines read so far for
  `input_line_number`.```
  [next-chunk &named lines seq warn]
  (def p (new-parser seq))
  (def pending @"")
  (var taken 0)
  (var source-done false)
  (var broken false)
  (defn read-more
    "jq_util_input_read_more(): the next line as [text last?]."
    []
    (when (> taken 65536)
      (def rest (buffer/slice pending taken))
      (buffer/clear pending) (buffer/push pending rest) (set taken 0))
    (var nl (string/find "\n" pending taken))
    (while (and (nil? nl) (< (- (length pending) taken) 4095) (not source-done))
      (if-let [c (next-chunk)]
        (do (buffer/push pending c) (set nl (string/find "\n" pending taken)))
        (set source-done true)))
    (def upto (min (+ taken 4095) (if nl (inc nl) (length pending))))
    (def text (string/slice pending taken upto))
    (set taken upto)
    (def ended (string/find "\n" text))
    (when (and lines ended) (put lines :count (inc (lines :count))))
    [text (and (nil? ended) (< (length text) 4095))])
  (defn next-input
    "jq_util_input_next_input(): the next value or error, nil at the end."
    []
    (var out nil)
    (var last-read false)
    (var going true)
    (while going
      (when (zero? (remaining p))
        (def [text last] (read-more))
        (set last-read last)
        (set-buf p text (not last)))
      (set out (parser-next p))
      (when (or out last-read) (set going false)))
    out)
  (fn []
    (var v nil)
    (var going (not broken))
    (while going
      (match (next-input)
        [:value x] (do (set v x) (set going false))
        [:error m] (if seq (warn m) (do (set broken true) (fail m)))
        _ (set going false)))
    v))
