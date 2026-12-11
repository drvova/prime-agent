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

(def data-depth "The deepest nesting of JSON read: jq's own limit." 10000)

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

(defn number-of-text
  "The jq number `text` (valid JSON number syntax) reads as: kept as written when jq would print it otherwise."
  [text]
  (def n (scan-number text))
  (unless n (fail (string "Invalid numeric literal " text)))
  (if (= (format-number n) text) n {:num n :lit text}))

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

(defn parse-json
  ```The one JSON value `text` holds (whitespace around it allowed), or a jq
  error saying where it is not JSON. Nesting past `data-depth` is refused.```
  [text]
  (var i 0)
  (def n (length text))
  (defn bad [what]
    (def before (string/slice text 0 (min i n)))
    (def line-start (if-let [nl (last (string/find-all "\n" before))] (inc nl) 0))
    (fail (string what " at line " (inc (length (string/find-all "\n" before))) ", column " (- (min i n) line-start))))
  (defn skip [] (while (and (< i n) (ws (text i))) (++ i)))
  (var value nil)
  (defn str []
    (++ i)
    (def buf @"")
    (while (not= (get text i) 34)
      (def c (get text i))
      (cond
        (nil? c) (bad "Unfinished string")
        (= c 92)
        (let [e (get text (inc i))]
          (+= i 2)
          (case e
            34 (buffer/push buf "\"") 92 (buffer/push buf "\\") 47 (buffer/push buf "/")
            98 (buffer/push buf "\b") 102 (buffer/push buf "\f") 110 (buffer/push buf "\n")
            114 (buffer/push buf "\r") 116 (buffer/push buf "\t")
            117 (let [h (scan-number (string/slice text i (min n (+ i 4))) 16)]
                  (unless (and h (<= (+ i 4) n)) (bad "Invalid escape"))
                  (+= i 4)
                  (if (and (<= 0xD800 h 0xDBFF) (= (get text i) 92) (= (get text (inc i)) 117))
                    (let [lo (scan-number (string/slice text (+ i 2) (min n (+ i 6))) 16)]
                      (if (and lo (<= 0xDC00 lo 0xDFFF))
                        (do (+= i 6) (buffer/push buf (utf8 (+ 0x10000 (blshift (- h 0xD800) 10) (- lo 0xDC00)))))
                        (buffer/push buf (utf8 0xFFFD))))
                    (buffer/push buf (utf8 (if (<= 0xD800 h 0xDFFF) 0xFFFD h)))))
            (bad "Invalid escape")))
        (< c 0x20) (bad "Invalid string: control characters from U+0000 through U+001F must be escaped")
        (do (buffer/push-byte buf c) (++ i))))
    (++ i)
    (string buf))
  (defn val [depth]
    (skip)
    (def c (get text i))
    (cond
      (nil? c) (bad "Unfinished JSON term")
      (= c 34) (str)
      (or (= c 91) (= c 123))
      (do
        (when (>= depth data-depth) (bad (string "Exceeds depth limit for parsing (" data-depth ")")))
        (++ i)
        (def close (if (= c 91) 93 125))
        (def items @[])
        (skip)
        (if (= (get text i) close)
          (++ i)
          (do
            (var going true)
            (while going
              (if (= c 91)
                (array/push items (val (inc depth)))
                (do (skip)
                  (unless (= (get text i) 34) (bad "Object keys must be strings"))
                  (def k (str))
                  (skip)
                  (unless (= (get text i) 58) (bad "Objects must consist of key:value pairs"))
                  (++ i)
                  (array/push items [k (val (inc depth))])))
              (skip)
              (case (get text i)
                44 (++ i)
                close (do (++ i) (set going false))
                (bad (if (= c 91) "Expected separator between values" "Expected separator between values"))))))
        (if (= c 91) (tuple ;items) (make-obj items)))
      (let [m (peg/match ~(* (<- (* (? "-") (+ "0" (* (range "19") (any (range "09"))))
                                     (? (* "." (some (range "09")))) (? (* (set "eE") (? (set "+-")) (some (range "09")))))))
                          text i)]
        (cond
          m (let [t (m 0)] (+= i (length t)) (number-of-text t))
          (= "true" (string/slice text i (min n (+ i 4)))) (do (+= i 4) true)
          (= "false" (string/slice text i (min n (+ i 5)))) (do (+= i 5) false)
          (= "null" (string/slice text i (min n (+ i 4)))) (do (+= i 4) :null)
          (= "nan" (string/slice text i (min n (+ i 3)))) (do (+= i 3) math/nan)
          (bad "Invalid literal")))))
  (def v (val 0))
  (skip)
  (when (< i n) (bad "Unexpected extra JSON values"))
  v)

(defn reader
  ```A reader of the JSON values in a stream: `next-chunk` (fn [] string or
  nil) gives more text. Returns (fn [] value), nil at the end; a value that
  is not JSON raises a jq error, after which the reader gives nothing more.
  Each value's text is found first (brackets and strings counted as chunks
  arrive), then parsed whole, so a long stream is never held at once.
  `lines`, when given, is kept at the newlines read so far as jq counts
  them for `input_line_number`: through the end of the line a value ends
  on, as jq reads a line at a time.```
  [next-chunk &named lines]
  (def buf @"")
  (var pos 0)
  (var eof false)
  (var broken false)
  # Up to where in `buf` the newlines are counted.
  (var counted 0)
  (defn count-lines [to]
    (when lines
      (for k counted to (when (= (buf k) 10) (put lines :count (inc (lines :count)))))
      (set counted (max counted to))))
  (defn more []
    (if eof false
      (if-let [c (next-chunk)]
        (do (buffer/push buf c) true)
        (do (set eof true) false))))
  (fn []
    (unless broken
      # What was read before is dropped; a scan below only appends.
      (when (> pos 0)
        (def rest (buffer/slice buf pos))
        (buffer/clear buf) (buffer/push buf rest)
        (set counted (max 0 (- counted pos)))
        (set pos 0))
      (while (and (do (while (and (< pos (length buf)) (ws (buf pos))) (++ pos)) (>= pos (length buf))) (more)))
      (when (< pos (length buf))
        (def start pos)
        (var i pos)
        (var depth 0)
        (var in-str false)
        (var done false)
        (def scalar (not (index-of (buf start) [91 123 34])))
        (while (not done)
          (if (>= i (length buf))
            (unless (more) (set done true))
            (let [c (buf i)]
              (cond
                in-str (cond (= c 92) (++ i) (= c 34) (do (set in-str false) (when (= depth 0) (set done true))))
                scalar (if (or (ws c) (index-of c [91 123 34 93 125 44 58])) (do (set done true) (-- i)))
                (= c 34) (set in-str true)
                (or (= c 91) (= c 123)) (do (++ depth)
                                          (when (> depth data-depth)
                                            (set broken true)
                                            (fail (string "Exceeds depth limit for parsing (" data-depth ")"))))
                (or (= c 93) (= c 125)) (do (-- depth) (when (<= depth 0) (set done true)))
                (and (= depth 0) (index-of c [44 58])) (set done true))
              (++ i))))
        (def text (string/slice buf pos (min i (length buf))))
        (set pos (min i (length buf)))
        # jq reads a line at a time: the line the value ends on is counted whole.
        (def last-read (if scalar pos (dec pos)))
        (var nl (string/find "\n" buf last-read))
        (while (and (nil? nl) (more)) (set nl (string/find "\n" buf last-read)))
        (count-lines (if nl (inc nl) (length buf)))
        (try (parse-json text)
          ([e f] (set broken true) (propagate e f)))))))

(defn seq-reader
  ```A reader of an RFC 7464 JSON text sequence (`jq --seq`), as jq 1.7's
  parser reads one: text before the first record separator (0x1e) is
  abandoned; a separator that cuts a value off abandons it, with `warn`
  (fn [message]) told "Truncated value at line L, column C" (or
  "Potentially truncated top-level numeric value") unless the cut text
  ended in whitespace, which is dropped silently (and, as jq's line reader
  has it, ends the input when no newline follows); text that is not JSON
  is reported "... (need RS to resync)" and skipped to the next separator;
  what is left unfinished at the end is reported "... at EOF at line L,
  column C". None of these fails the command. `next-chunk` and `lines`
  are as for `reader`, `lines` counting through the end of the line a value
  ends on (jq reads its input a line at a time). Returns (fn [] value), nil
  at the end.```
  [next-chunk warn &named lines]
  (def rs 0x1e)
  (def buf @"")
  (var eof false)
  (var waiting true)
  (var done false)
  # The line and column jq has counted at buf's start, and the newlines
  # counted for `lines` (as an offset into buf).
  (var line 1) (var column 0)
  (def queue @[])
  (defn more []
    (if eof false
      (if-let [c (next-chunk)] (do (buffer/push buf c) true) (do (set eof true) false))))
  (defn position
    "jq's line and column after the first `k` bytes of buf."
    [k]
    (def nls (string/find-all "\n" buf 0))
    (var l line) (var c column) (var last-nl nil)
    (each at nls (when (< at k) (++ l) (set last-nl at)))
    [l (if last-nl (- k last-nl 1) (+ c k))])
  (defn consume
    "Drop the first `k` bytes of buf, keeping its position."
    [k]
    (def [l c] (position k))
    (set line l) (set column c)
    (def rest (buffer/slice buf k))
    (buffer/clear buf) (buffer/push buf rest))
  (defn find-byte [b from]
    (var at nil)
    (while (and (nil? at) (do (set at (string/find (string/from-bytes b) buf from)) (nil? at)) (more)))
    at)
  (defn count-to-line-end
    "Count, for input_line_number, the newlines through the end of the line holding byte `k`."
    [k]
    (when lines
      (def nl (find-byte 10 k))
      (def upto (if nl (inc nl) (length buf)))
      (def [l _] (position upto))
      (put lines :count (dec l))))
  (defn at-eof [what]
    (def [l c] (position (length buf)))
    (array/push queue [:warn (string what " at EOF at line " l ", column " c)]))
  (defn rebase
    "A parse error's message with its position counted from byte `k` of buf."
    [msg k]
    (if-let [[what l c] (peg/match ~(* (<- (to " at line ")) " at line " (number (some (range "09"))) ", column " (number (some (range "09"))) -1) msg)]
      (let [[l0 c0] (position k)]
        (string what " at line " (+ l0 l -1) ", column " (if (= l 1) (+ c0 c) c)))
      msg))
  (defn segment
    "Read the values of the text up to the next separator (or the end) into the queue."
    []
    (def cut (find-byte rs 0))
    (def end (or cut (length buf)))
    (var i 0)
    (var going true)
    # How the record ended: nil (quietly), :said (a truncation reported) or
    # :resync (text that is not JSON).
    (var outcome nil)
    (while going
      (while (and (< i end) (ws (buf i))) (++ i))
      (if (>= i end)
        (set going false)
        (do
          (def start i)
          (var depth 0) (var in-str false) (var complete false)
          (def scalar (not (index-of (buf start) [91 123 34])))
          (while (and (not complete) (< i end))
            (def c (buf i))
            (cond
              in-str (cond (= c 92) (++ i) (= c 34) (do (set in-str false) (when (= depth 0) (set complete true))))
              scalar (when (or (ws c) (index-of c [91 123 34 93 125 44 58])) (set complete true) (-- i))
              (= c 34) (set in-str true)
              (index-of c [91 123]) (++ depth)
              (index-of c [93 125]) (do (-- depth) (when (<= depth 0) (set complete true)))
              (and (= depth 0) (index-of c [44 58])) (set complete true))
            (++ i))
          (def text (string/slice buf start (min i end)))
          (cond
            complete
            (let [parsed (try [:value (parse-json text)]
                           ([e f] (if-let [m (jq-error e)] [:bad (rebase m start)] (propagate e f))))]
              (if (= (parsed 0) :value)
                (do (count-to-line-end (dec i)) (array/push queue parsed))
                # Not JSON: what is left of the record is skipped.
                (do (array/push queue [:warn (string (parsed 1) " (need RS to resync)")])
                  (set outcome :resync) (set going false))))
            # Cut off by the separator: abandoned, and said unless it
            # ended in whitespace.
            cut
            (do (unless (ws (buf (dec cut)))
                  (def number (and scalar (truthy? (peg/match ~(* (? "-") (some (range "09")) (? (* "." (any (range "09")))) (? (* (set "eE") (? (set "+-")) (some (range "09")))) -1) text))))
                  (def [l c] (position (inc cut)))
                  (array/push queue [:warn (string (if number "Potentially truncated top-level numeric value" "Truncated value")
                                                   " at line " l ", column " c)])
                  (set outcome :said))
              (set going false))
            (do
              (cond
                in-str (at-eof "Unfinished string")
                (> depth 0) (at-eof "Unfinished JSON term")
                (try (do (parse-json text) (at-eof "Potentially truncated top-level numeric value"))
                  ([e f] (if-let [m (jq-error e)]
                           (at-eof (or (first (peg/match ~(<- (to " at line ")) m)) m))
                           (propagate e f)))))
              (set going false))))))
    (case outcome
      :resync (do (consume end) (set waiting true))
      :said (consume (inc cut))
      (if (nil? cut)
        (set done true)
        # A separator after whitespace or nothing: jq resets quietly, and
        # its line reader ends the input on a line without a newline.
        (do (unless (find-byte 10 (inc cut)) (set done true))
          (consume (inc cut))))))
  (defn fill []
    (cond
      waiting (if-let [at (find-byte rs 0)]
                (do (consume (inc at)) (set waiting false))
                (do (at-eof "Unfinished abandoned text") (set done true)))
      (segment)))
  (fn []
    (var out nil)
    (while (and (nil? out) (or (not (empty? queue)) (not done)))
      (if (empty? queue)
        (fill)
        (let [[kind x] (first queue)]
          (array/remove queue 0)
          (if (= kind :warn) (warn x) (set out x)))))
    out))
