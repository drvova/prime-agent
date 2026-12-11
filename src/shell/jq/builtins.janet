# jq's builtins that are functions of values (src/shell/jq/eval runs the
# rest): arithmetic, paths, strings, regular expressions, formats, dates
# and math, as jq 1.7 defines them. `functions` maps "name/arity" to
# (fn [input & args] result), called once per combination of its
# arguments' values.

(import ./value :as v)
(import ../regex :as regex)
(import ../timezone :as tz)

(def fail v/fail)

(defn- show
  "A value in an error message: its type and (shortened) JSON, as jq words it."
  [x]
  (def j (v/to-json x))
  (string (v/jtype x) " (" (if (> (length j) 11) (string (string/slice j 0 10) "...") j) ")"))

(defn- n [x] (v/num x))

(defn- int-of [x] (def m (n x)) (if (< m 0) (math/ceil m) (math/floor m)))

# ------------------------------------------------------------------
# UTF-8

(defn codepoints
  "The code points of string `s`."
  [s]
  (def out @[])
  (var i 0)
  (def len (length s))
  (while (< i len)
    (def c (s i))
    (def [cp w]
      (cond
        (< c 0x80) [c 1]
        (and (>= c 0xF0) (<= (+ i 3) (dec len) )) [(bor (blshift (band c 0x07) 18) (blshift (band (s (+ i 1)) 0x3F) 12)
                                                   (blshift (band (s (+ i 2)) 0x3F) 6) (band (s (+ i 3)) 0x3F)) 4]
        (and (>= c 0xE0) (<= (+ i 2) (dec len))) [(bor (blshift (band c 0x0F) 12) (blshift (band (s (+ i 1)) 0x3F) 6)
                                                  (band (s (+ i 2)) 0x3F)) 3]
        (and (>= c 0xC0) (<= (+ i 1) (dec len))) [(bor (blshift (band c 0x1F) 6) (band (s (+ i 1)) 0x3F)) 2]
        [0xFFFD 1]))
    (array/push out cp)
    (+= i w))
  out)

(defn char-starts
  "The byte offset of each code point of `s`, then its length."
  [s]
  (def out @[])
  (eachp [i c] s (when (not= 0x80 (band c 0xC0)) (array/push out i)))
  (array/push out (length s))
  out)

(defn- implode [cps] (string/join (map v/codepoint cps)))

(defn- byte->char
  "The code point index of byte offset `b` in `s`."
  [s b]
  (var k 0)
  (for i 0 (min b (length s)) (when (not= 0x80 (band (s i) 0xC0)) (++ k)))
  k)

# ------------------------------------------------------------------
# Arithmetic and order

(defn- deep-merge [a b]
  (reduce (fn [acc [k bv]]
            (def av (v/obj-get acc k))
            (v/obj-put acc k (if (and (v/obj? av) (v/obj? bv)) (deep-merge av bv) bv)))
          a (v/obj-pairs b)))

(defn arith
  "jq's binary operator `op` (+ - * / %) on `a` and `b`."
  [op a b]
  (def ta (v/jtype a))
  (def tb (v/jtype b))
  (defn nope [what] (fail (string (show a) " and " (show b) " cannot be " what)))
  (case op
    "+" (cond
          (= a :null) b
          (= b :null) a
          (and (= ta "number") (= tb "number")) (+ (n a) (n b))
          (and (= ta "string") (= tb "string")) (string a b)
          (and (= ta "array") (= tb "array")) (tuple ;a ;b)
          (and (= ta "object") (= tb "object")) (reduce (fn [acc [k x]] (v/obj-put acc k x)) a (v/obj-pairs b))
          (nope "added"))
    "-" (cond
          (and (= ta "number") (= tb "number")) (- (n a) (n b))
          (and (= ta "array") (= tb "array")) (tuple ;(filter (fn [x] (not (some |(v/equal? x $) b))) a))
          (nope "subtracted"))
    "*" (cond
          (and (= ta "number") (= tb "number")) (* (n a) (n b))
          (and (= ta "string") (= tb "number")) (if (<= (n b) 0) :null (string/repeat a (math/ceil (n b))))
          (and (= ta "number") (= tb "string")) (if (<= (n a) 0) :null (string/repeat b (math/ceil (n a))))
          (and (= ta "object") (= tb "object")) (deep-merge a b)
          (nope "multiplied"))
    "/" (cond
          (and (= ta "number") (= tb "number"))
          (if (= 0 (n b)) (fail (string (show a) " and " (show b) " cannot be divided because the divisor is zero"))
            (/ (n a) (n b)))
          (and (= ta "string") (= tb "string")) (tuple ;(if (= a "") [] (string/split b a)))
          (nope "divided"))
    "%" (cond
          (and (= ta "number") (= tb "number"))
          (let [x (int-of a) y (int-of b)]
            (if (= y 0) (fail (string (show a) " and " (show b) " cannot be divided because the divisor is zero"))
              (% x y)))
          (nope "divided"))
    (errorf "jq: unknown operator %s" op)))

(defn compare-op
  "jq's comparison `op` on `a` and `b`."
  [op a b]
  (def c (v/compare-values a b))
  (case op
    "==" (v/equal? a b)
    "!=" (not (v/equal? a b))
    "<" (< c 0) "<=" (<= c 0) ">" (> c 0) ">=" (>= c 0)))

# ------------------------------------------------------------------
# Indexing and paths

(defn- slice-bounds [len from to]
  (defn at [x dflt]
    (if (= x :null) dflt
      (let [k (n x) k (if (< k 0) (+ len k) k)] (max 0 (min len k)))))
  (def s (math/floor (at from 0)))
  (def e (math/ceil (at to len)))
  [s (max s e)])

(defn- slice-key? [k] (and (v/obj? k) (v/obj-has? k "start")))

(defn index-value
  "`t[k]` as jq gives it."
  [t k]
  (def tt (v/jtype t))
  (def tk (v/jtype k))
  (cond
    (and (= tt "null") (index-of tk ["string" "number" "null"])) :null
    (and (= tt "null") (slice-key? k)) :null
    (and (= tt "object") (= tk "string")) (v/obj-get t k)
    (and (= tt "array") (= tk "number"))
    (let [i (math/floor (n k)) i (if (< i 0) (+ (length t) i) i)]
      (if (and (>= i 0) (< i (length t))) (t i) :null))
    (and (= tt "array") (= tk "array"))
    (tuple ;(if (empty? k) [] (seq [i :range [0 (inc (- (length t) (length k)))]
                                    :when (all |(v/equal? (t (+ i $)) (k $)) (range (length k)))] i)))
    (and (index-of tt ["array" "string"]) (slice-key? k))
    (let [chars (when (= tt "string") (char-starts t))
          len (if chars (dec (length chars)) (length t))
          [s e] (slice-bounds len (v/obj-get k "start") (v/obj-get k "end"))]
      (if chars (string/slice t (chars s) (chars e)) (tuple ;(slice t s e))))
    (= tk "string") (fail (string "Cannot index " tt " with string \"" k "\""))
    (fail (string "Cannot index " tt " with " tk))))

(defn slice-key "The path key of `.[from:to]`." [from to] (v/make-obj [["start" from] ["end" to]]))

(defn getpath
  "The value at `path` in `t`, null where it runs out."
  [t path]
  (unless (tuple? path) (fail "Path must be specified as an array"))
  (reduce (fn [x k] (if (= x :null) :null (index-value x k))) t path))

(defn setpath
  "`t` with the value at `path` set to `x`."
  [t path x]
  (unless (tuple? path) (fail "Path must be specified as an array"))
  (if (empty? path) x
    (let [k (first path) rest (slice path 1) tt (v/jtype t) tk (v/jtype k)]
      (cond
        (and (index-of tt ["object" "null"]) (= tk "string"))
        (let [o (if (= t :null) v/empty-object t)] (v/obj-put o k (setpath (v/obj-get o k) rest x)))
        (and (index-of tt ["array" "null"]) (= tk "number"))
        (let [a (if (= t :null) [] t)
              i (math/floor (n k))
              i (if (< i 0) (+ (length a) i) i)]
          (when (< i 0) (fail "Out of bounds negative array index"))
          (def out (array ;a))
          (while (<= (length out) i) (array/push out :null))
          (put out i (setpath (out i) rest x))
          (tuple ;out))
        (and (index-of tt ["array" "null"]) (slice-key? k))
        (let [a (if (= t :null) [] t)
              [s e] (slice-bounds (length a) (v/obj-get k "start") (v/obj-get k "end"))
              new (setpath (tuple ;(slice a s e)) rest x)]
          (unless (tuple? new) (fail "A slice of an array can only be assigned another array"))
          (tuple ;(slice a 0 s) ;new ;(slice a e)))
        (= tk "string") (fail (string "Cannot index " tt " with string \"" k "\""))
        (fail (string "Cannot index " tt " with " tk))))))

(defn- delpath [t path]
  (cond
    (= t :null) :null
    (= 1 (length path))
    (let [k (first path) tt (v/jtype t) tk (v/jtype k)]
      (cond
        (and (= tt "object") (= tk "string")) (v/obj-del t k)
        (and (= tt "array") (= tk "number"))
        (let [i (math/floor (n k)) i (if (< i 0) (+ (length t) i) i)]
          (if (and (>= i 0) (< i (length t))) (tuple ;(slice t 0 i) ;(slice t (inc i))) t))
        (and (= tt "array") (slice-key? k))
        (let [[s e] (slice-bounds (length t) (v/obj-get k "start") (v/obj-get k "end"))]
          (tuple ;(slice t 0 s) ;(slice t e)))
        (fail (string "Cannot delete field at " tk " index of " tt))))
    (let [k (first path) child (index-value t k)]
      (if (= child :null) t (setpath t [k] (delpath child (slice path 1)))))))

(defn delpaths
  "`t` without the values at `paths` (deepest and last first)."
  [t paths]
  (unless (tuple? paths) (fail "Paths must be specified as an array"))
  (reduce (fn [x p] (if (empty? p) :null (delpath x p))) t (reverse (v/sort-values paths))))

# ------------------------------------------------------------------
# Regular expressions (Oniguruma's syntax as far as src/shell/regex's :perl goes)

(defn- compile-re [re flags]
  (unless (string? re) (fail (string (show re) " cannot be matched, as it is not a string")))
  (def flags (if (= flags :null) "" flags))
  (unless (string? flags) (fail (string (show flags) " is not a string")))
  (each c flags (unless (index-of c (string/bytes "gimnpslx")) (fail (string flags " is not a valid modifier string"))))
  (def pat (if (string/find "x" flags) (string/join (peg/match ~(any (+ (* "\\" (<- 1)) (set " \t\n") (<- 1))) re)) re))
  [(try (regex/compile pat :perl true :icase (truthy? (string/find "i" flags)))
     ([e] (fail (string re " (at offset 0) is not a valid regex: " e))))
   (truthy? (string/find "g" flags)) (truthy? (string/find "n" flags))])

(defn- match-object [s m names]
  (defn part [[st en] name]
    (v/make-obj [["offset" (if st (byte->char s st) -1)] ["length" (if st (byte->char (string/slice s st en) (- en st)) 0)]
                 ["string" (if st (string/slice s st en) :null)] ["name" (or name :null)]]))
  (v/make-obj [["offset" (byte->char s (m :start))]
               ["length" (byte->char (string/slice s (m :start) (m :end)) (- (m :end) (m :start)))]
               ["string" (string/slice s (m :start) (m :end))]
               ["captures" (tuple ;(seq [[i g] :pairs (m :groups)] (part (or g [nil nil]) (get names (inc i)))))]]))

(defn- matches [s re flags]
  (unless (string? s) (fail (string (show s) " cannot be matched, as it is not a string")))
  (def [c global skip-empty] (compile-re re flags))
  (def out @[])
  (var at 0)
  (var going true)
  (while (and going (<= at (length s)))
    (if-let [m (regex/find c s at)]
      (do (unless (and skip-empty (= (m :start) (m :end))) (array/push out m))
        (set at (if (= (m :end) (m :start)) (inc (m :end)) (m :end)))
        (unless global (set going false)))
      (set going false)))
  [out (or (c :names) {})])

# ------------------------------------------------------------------
# Formats

(def- b64 "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

(defn- base64 [s]
  (def out @"")
  (var i 0)
  (while (< i (length s))
    (def chunk (string/slice s i (min (length s) (+ i 3))))
    (def bits (reduce (fn [acc k] (bor (blshift acc 8) (get chunk k 0))) 0 [0 1 2]))
    (for k 0 4
      (if (<= k (length chunk))
        (buffer/push-byte out (b64 (band (brshift bits (* 6 (- 3 k))) 63)))
        (buffer/push out "=")))
    (+= i 3))
  (string out))

(defn- base64d [s]
  (def out @"")
  (var acc 0) (var bits 0)
  (each c s
    (when-let [k (string/find (string/from-bytes c) b64)]
      (set acc (bor (blshift (band acc 0xFFFF) 6) k))
      (+= bits 6)
      (when (>= bits 8)
        (-= bits 8)
        (buffer/push-byte out (band (brshift acc bits) 255)))))
  (when (and (empty? out) (not (empty? s)) (not (string/find "=" s)) (< (length s) 2))
    (fail (string (show s) " is not valid base64 data")))
  (string out))

(defn- csv-tsv [x sep]
  (unless (tuple? x) (fail (string (show x) " cannot be " (if (= sep ",") "csv" "tsv") "-formatted, only an array can be")))
  (string/join
    (map (fn [e]
           (case (v/jtype e)
             "string" (if (= sep ",")
                        (string "\"" (string/replace-all "\"" "\"\"" e) "\"")
                        (->> e (string/replace-all "\\" "\\\\") (string/replace-all "\t" "\\t")
                             (string/replace-all "\n" "\\n") (string/replace-all "\r" "\\r")))
             "number" (v/to-json e)
             "boolean" (v/to-json e)
             "null" ""
             (fail (string (show e) " is not valid in a " (if (= sep ",") "csv" "tsv") " row"))))
         x)
    sep))

(defn- sh-quote [x]
  (case (v/jtype x)
    "string" (string "'" (string/replace-all "'" "'\\''" x) "'")
    "array" (fail (string (show x) " can not be escaped for shell"))
    "object" (fail (string (show x) " can not be escaped for shell"))
    (v/to-json x)))

(defn apply-format
  "`@name` applied to `x`."
  [name x]
  (case name
    "text" (v/to-text x)
    "json" (v/to-json x)
    "csv" (csv-tsv x ",")
    "tsv" (csv-tsv x "\t")
    "html" (->> (v/to-text x) (string/replace-all "&" "&amp;") (string/replace-all "<" "&lt;")
                (string/replace-all ">" "&gt;") (string/replace-all "'" "&#39;") (string/replace-all "\"" "&quot;"))
    "uri" (let [out @""]
            (each c (v/to-text x)
              (if (or (<= 65 c 90) (<= 97 c 122) (<= 48 c 57) (index-of c [45 95 46 126]))
                (buffer/push-byte out c)
                (buffer/push out (string/format "%%%02X" c))))
            (string out))
    "sh" (if (tuple? x) (string/join (map sh-quote x) " ") (sh-quote x))
    "base64" (base64 (v/to-text x))
    "base64d" (base64d (v/to-text x))
    (fail (string name " is not a valid format"))))

# ------------------------------------------------------------------
# Dates: UTC, and local time in the zone of the command's TZ (the shell's
# variable, never the process's; ../timezone).

(def- day-names ["Sunday" "Monday" "Tuesday" "Wednesday" "Thursday" "Friday" "Saturday"])
(def- month-names ["January" "February" "March" "April" "May" "June" "July" "August" "September"
                   "October" "November" "December"])

(def- days-from-civil tz/days-from-civil)

(defn- gmtime [t]
  (def secs (math/floor t))
  (def d (os/date secs))
  [(d :year) (d :month) (inc (d :month-day)) (d :hours) (d :minutes) (+ (d :seconds) (- t secs))
   (d :week-day) (d :year-day)])

(defn- broken-down [x]
  (cond
    (v/num? x) (gmtime (n x))
    (and (tuple? x) (>= (length x) 6) (all v/num? (slice x 0 6))) (map n x)
    (fail "strftime/1 requires parsed datetime inputs")))

(defn- mktime [bt]
  (def [y mo d h mi s] bt)
  (+ (* 86400 (days-from-civil y (inc mo) d)) (* 3600 h) (* 60 mi) (math/floor s)))

(defn- strftime
  "Format `x` (seconds or broken-down time) by `fmt`; `%Z` is `zone-name`, `%z` +0000 (as jq 1.7 prints them)."
  [x fmt zone-name]
  (unless (string? fmt) (fail "strftime/1 requires a string format"))
  (def bt (broken-down x))
  (def [y mo d h mi s wd yd] bt)
  (def wd (or wd (% (+ 4 (math/floor (/ (mktime bt) 86400))) 7)))
  (def yd (or yd (- (days-from-civil y (inc mo) d) (days-from-civil y 1 1))))
  (def out @"")
  (var i 0)
  (while (< i (length fmt))
    (def c (fmt i))
    (if (and (= c 37) (< (inc i) (length fmt)))
      (let [f (string/from-bytes (fmt (inc i)))
            two |(string/format "%02d" $)]
        (buffer/push out
                     (case f
                       "Y" (string y) "C" (two (math/floor (/ y 100))) "y" (two (% y 100))
                       "m" (two (inc mo)) "d" (two d) "e" (string/format "%2d" d)
                       "H" (two h) "I" (two (let [k (% h 12)] (if (= k 0) 12 k))) "M" (two mi)
                       "S" (two (math/floor s)) "j" (string/format "%03d" (inc yd))
                       "Z" zone-name "z" "+0000" "a" (string/slice (day-names wd) 0 3) "A" (day-names wd)
                       "b" (string/slice (month-names mo) 0 3) "h" (string/slice (month-names mo) 0 3)
                       "B" (month-names mo) "p" (if (< h 12) "AM" "PM") "u" (string (if (= wd 0) 7 wd))
                       "w" (string wd) "s" (string (mktime bt)) "T" (string/format "%02d:%02d:%02d" h mi (math/floor s))
                       "D" (string/format "%02d/%02d/%02d" (inc mo) d (% y 100))
                       "F" (string/format "%d-%02d-%02d" y (inc mo) d) "R" (string/format "%02d:%02d" h mi)
                       "c" (string/format "%s %s %2d %02d:%02d:%02d %d" (string/slice (day-names wd) 0 3)
                                          (string/slice (month-names mo) 0 3) d h mi (math/floor s) y)
                       "n" "\n" "t" "\t" "%" "%"
                       (string "%" f)))
        (+= i 2))
      (do (buffer/push-byte out c) (++ i))))
  (string out))

(defn- local-zone
  "The zone of the running command's TZ."
  []
  (tz/zone (get (dyn :jq/ctx) :tz)))

(defn- local-time
  "The broken-down time of second `t` in zone `z`."
  [t z]
  (gmtime (+ t ((tz/at z (math/floor t)) 0))))

(defn- strptime [s fmt]
  (unless (string? s) (fail (string "strptime/1 requires string inputs and arguments")))
  (def t @{:y 1900 :mo 0 :d 1 :h 0 :mi 0 :s 0})
  (var i 0) (var j 0)
  (defn bad [] (fail (string "date \"" s "\" does not match format \"" fmt "\"")))
  (defn digits [most]
    (def m (peg/match ~(<- (* (? (set "+-")) (between 1 ,most (range "09")))) s i))
    (unless m (bad))
    (+= i (length (m 0)))
    (scan-number (m 0)))
  (defn name-of [names]
    (def k (find-index |(let [full (string/ascii-lower $) at (string/ascii-lower (string/slice s i (min (length s) (+ i (length $)))))]
                          (or (= full at) (= (string/slice full 0 3) (string/slice at 0 3)))) names))
    (unless k (bad))
    (+= i (if (= (string/ascii-lower (names k)) (string/ascii-lower (string/slice s i (min (length s) (+ i (length (names k))))))) (length (names k)) 3))
    k)
  (while (< j (length fmt))
    (def c (fmt j))
    (cond
      (and (= c 37) (< (inc j) (length fmt)))
      (do (case (string/from-bytes (fmt (inc j)))
            "Y" (put t :y (digits 4)) "m" (put t :mo (dec (digits 2))) "d" (put t :d (digits 2))
            "e" (do (while (= (get s i) 32) (++ i)) (put t :d (digits 2)))
            "H" (put t :h (digits 2)) "M" (put t :mi (digits 2)) "S" (put t :s (digits 2))
            "j" (digits 3) "y" (put t :y (let [k (digits 2)] (+ k (if (< k 69) 2000 1900))))
            "b" (put t :mo (name-of month-names)) "B" (put t :mo (name-of month-names)) "h" (put t :mo (name-of month-names))
            "a" (name-of day-names) "A" (name-of day-names)
            "Z" (while (and (< i (length s)) (or (<= 65 (s i) 90) (<= 97 (s i) 122))) (++ i))
            "z" (do (unless (or (= (get s i) 90) (peg/match ~(* (set "+-") (4 (range "09"))) s i)) (bad))
                  (+= i (if (= (get s i) 90) 1 5)))
            "T" (do (put t :h (digits 2)) (unless (= (get s i) 58) (bad)) (++ i)
                  (put t :mi (digits 2)) (unless (= (get s i) 58) (bad)) (++ i) (put t :s (digits 2)))
            "F" (do (put t :y (digits 4)) (unless (= (get s i) 45) (bad)) (++ i)
                  (put t :mo (dec (digits 2))) (unless (= (get s i) 45) (bad)) (++ i) (put t :d (digits 2)))
            "%" (do (unless (= (get s i) 37) (bad)) (++ i))
            (fail (string "strptime/1: format %" (string/from-bytes (fmt (inc j))) " is not supported")))
        (+= j 2))
      (index-of c [32 9 10])
      (do (while (index-of (get s i) [32 9 10]) (++ i)) (++ j))
      (do (unless (= (get s i) c) (bad)) (++ i) (++ j))))
  (when (< i (length s)) (bad))
  (def bt [(t :y) (t :mo) (t :d) (t :h) (t :mi) (t :s)])
  (def days (days-from-civil (t :y) (inc (t :mo)) (t :d)))
  [;bt (% (+ 4 (% days 7) 7) 7) (- days (days-from-civil (t :y) 1 1))])

# ------------------------------------------------------------------
# The table

(defn- length-of [x]
  (case (v/jtype x)
    "null" 0
    "boolean" (fail (string (show x) " has no length"))
    "number" (math/abs (n x))
    "string" (length (codepoints x))
    "array" (length x)
    "object" (length (x :keys))))

(defn- keys-of [x sorted-keys]
  (case (v/jtype x)
    "object" (tuple ;(if sorted-keys (sorted (array ;(x :keys))) (x :keys)))
    "array" (tuple ;(range (length x)))
    (fail (string (show x) " has no keys"))))

(defn- contains? [a b]
  (def ta (v/jtype a))
  (unless (= ta (v/jtype b)) (fail (string (show a) " and " (show b) " cannot have their containment checked")))
  (case ta
    "object" (all (fn [[k bv]] (and (v/obj-has? a k) (contains? (v/obj-get a k) bv))) (v/obj-pairs b))
    "array" (all (fn [bv] (some |(and (= (v/jtype $) (v/jtype bv)) (contains? $ bv)) a)) b)
    "string" (truthy? (string/find b a))
    (v/equal? a b)))

(defn- flatten-to [x depth]
  (when (< depth 0) (fail "flatten depth must not be negative"))
  (unless (tuple? x) (fail (string "Cannot iterate over " (show x))))
  (def out @[])
  (defn go [xs d] (each e xs (if (and (tuple? e) (> d 0)) (go e (dec d)) (array/push out e))))
  (go x depth)
  (tuple ;out))

(defn- need-string [x what]
  (unless (string? x) (fail (string (show x) " cannot be " what))))

(defn- by-keys
  "The items of `xs` (an array) sorted by their `ks` (each item's key array), stably."
  [xs ks]
  (unless (and (tuple? xs) (tuple? ks)) (fail (string "Cannot index " (v/jtype xs) " with number")))
  (map |($ 1) (v/sort-values (map tuple ks xs) |(< (v/compare-values ($0 0) ($1 0)) 0))))

(defn- groups [xs ks]
  (def out @[])
  (var prev nil)
  (each [k x] (v/sort-values (map tuple ks xs) |(< (v/compare-values ($0 0) ($1 0)) 0))
    (if (and prev (v/equal? prev k)) (array/push (last out) x) (array/push out @[x]))
    (set prev k))
  (tuple ;(map |(tuple ;$) out)))

(defn- extreme [xs ks pick-max]
  (unless (tuple? xs) (fail (string "Cannot index " (v/jtype xs) " with number")))
  (if (empty? xs) :null
    (do (var best 0)
      (for i 1 (length xs)
        (def c (v/compare-values (ks i) (ks best)))
        (when (if pick-max (>= c 0) (< c 0)) (set best i)))
      (xs best))))

(defn- indices [x i]
  (cond
    (= x :null) :null
    (and (string? x) (string? i))
    (tuple ;(if (empty? i) [] (string/find-all i x)))
    (and (tuple? x) (tuple? i)) (index-value x i)
    (tuple? x) (index-value x [i])
    (fail (string "Cannot determine indices of " (show i) " in " (show x)))))

(defn- to-number [x]
  (cond
    (v/num? x) x
    (string? x) (if (peg/match ~(* (? "-") (+ (* (some (range "09")) (? (* "." (any (range "09"))))) (* "." (some (range "09"))))
                                  (? (* (set "eE") (? (set "+-")) (some (range "09")))) -1) x)
                  (v/number-of-text x)
                  (fail (string "Cannot parse '" x "' as JSON")))
    (fail (string (show x) " cannot be parsed as a number"))))

(defn- math1 [f] (fn [x] (unless (v/num? x) (fail (string (show x) " number required"))) (f (n x))))

(defn- trim-with [x f]
  (need-string x "trimmed")
  (f x))

(def functions
  "jq builtins of values: \"name/arity\" -> (fn [input & args] result)."
  @{"length/0" length-of
    "utf8bytelength/0" (fn [x] (need-string x "only strings have UTF-8 byte length") (length x))
    "not/0" (fn [x] (not (v/truthy x)))
    "keys/0" |(keys-of $ true)
    "keys_unsorted/0" |(keys-of $ false)
    "has/1" (fn [x k]
              (case (v/jtype x)
                "object" (if (string? k) (v/obj-has? x k) (fail (string "Cannot check whether object has a key of type " (v/jtype k))))
                "array" (if (v/num? k) (and (>= (n k) 0) (< (n k) (length x))) (fail (string "Cannot check whether array has a key of type " (v/jtype k))))
                (fail (string "Cannot check whether " (v/jtype x) " has a key"))))
    "contains/1" contains?
    "add/0" (fn [x]
              (case (v/jtype x)
                "array" (reduce |(arith "+" $0 $1) :null x)
                "object" (reduce |(arith "+" $0 $1) :null (map |((x :map) $) (x :keys)))
                "null" :null
                (fail (string "Cannot iterate over " (show x)))))
    "flatten/0" |(flatten-to $ 1e9)
    "flatten/1" (fn [x d] (flatten-to x (n d)))
    "sort/0" (fn [x] (unless (tuple? x) (fail (string (show x) " cannot be sorted, as it is not an array"))) (tuple ;(v/sort-values x)))
    "_sort_by/1" (fn [x ks] (tuple ;(by-keys x ks)))
    "_group_by/1" groups
    "_min_by/1" (fn [x ks] (extreme x ks false))
    "_max_by/1" (fn [x ks] (extreme x ks true))
    "unique/0" (fn [x] (unless (tuple? x) (fail (string (show x) " cannot be sorted, as it is not an array")))
                 (def out @[])
                 (each e (v/sort-values x) (unless (and (not (empty? out)) (v/equal? (last out) e)) (array/push out e)))
                 (tuple ;out))
    "min/0" (fn [x] (extreme x x false))
    "max/0" (fn [x] (extreme x x true))
    "reverse/0" (fn [x] (case (v/jtype x) "string" (implode (reverse (codepoints x))) "null" [] "array" (tuple ;(reverse x))
                          (fail (string "Cannot reverse " (show x)))))
    "tostring/0" v/to-text
    "tonumber/0" to-number
    "type/0" v/jtype
    "infinite/0" (fn [_] math/inf)
    "nan/0" (fn [_] math/nan)
    "isinfinite/0" (math1 |(or (= $ math/inf) (= $ math/-inf)))
    "isnan/0" (math1 nan?)
    "isnormal/0" (math1 |(and (not (nan? $)) (not= $ 0) (not= $ math/inf) (not= $ math/-inf) (>= (math/abs $) 2.2250738585072014e-308)))
    "floor/0" (math1 math/floor) "ceil/0" (math1 math/ceil) "round/0" (math1 math/round)
    "fabs/0" (math1 math/abs) "sqrt/0" (math1 math/sqrt) "exp/0" (math1 math/exp)
    "exp2/0" (math1 |(math/pow 2 $)) "exp10/0" (math1 |(math/pow 10 $))
    "log/0" (math1 math/log) "log10/0" (math1 math/log10) "log2/0" (math1 math/log2)
    "sin/0" (math1 math/sin) "cos/0" (math1 math/cos) "tan/0" (math1 math/tan)
    "asin/0" (math1 math/asin) "acos/0" (math1 math/acos) "atan/0" (math1 math/atan)
    "trunc/0" (math1 math/trunc) "cbrt/0" (math1 math/cbrt)
    "significand/0" (math1 |(if (= $ 0) 0 (/ $ (math/pow 2 (math/floor (math/log2 (math/abs $)))))))
    "pow/2" (fn [_ a b] (math/pow (n a) (n b)))
    "log/2" (fn [_ a b] (/ (math/log (n a)) (math/log (n b))))
    "atan2/2" (fn [_ a b] (math/atan2 (n a) (n b)))
    "ascii_downcase/0" (fn [x] (need-string x "lowercased") (string/ascii-lower x))
    "ascii_upcase/0" (fn [x] (need-string x "uppercased") (string/ascii-upper x))
    "explode/0" (fn [x] (need-string x "exploded") (tuple ;(codepoints x)))
    "implode/0" (fn [x] (unless (and (tuple? x) (all v/num? x)) (fail "Implode input must be an array of codepoints"))
                  (implode (map n x)))
    "split/1" (fn [x sep]
                (unless (and (string? x) (string? sep)) (fail "split input and separator must be strings"))
                (cond (= x "") [] (= sep "") (tuple ;(map v/codepoint (codepoints x))) (tuple ;(string/split sep x))))
    "_split_re/2" (fn [x re flags]
                    (def [ms] (matches x re (string (if (= flags :null) "" flags) "g")))
                    (def out @[])
                    (var at 0)
                    (each m ms (array/push out (string/slice x at (m :start))) (set at (m :end)))
                    (array/push out (string/slice x at))
                    (tuple ;out))
    "join/1" (fn [x sep]
               (unless (tuple? x) (fail (string "Cannot iterate over " (show x))))
               (if (empty? x) ""
                 (do (unless (string? sep) (fail (string (show sep) " is not a string")))
                   (string/join (map |(case (v/jtype $) "null" "" "string" $ "number" (v/to-json $) "boolean" (v/to-json $)
                                       (fail (string "Cannot join with " (v/jtype $)))) x) sep))))
    "ltrimstr/1" (fn [x p] (if (and (string? x) (string? p) (string/has-prefix? p x)) (string/slice x (length p)) x))
    "rtrimstr/1" (fn [x p] (if (and (string? x) (string? p) (string/has-suffix? p x) (not= p "")) (string/slice x 0 (- (length x) (length p))) x))
    "startswith/1" (fn [x p] (unless (and (string? x) (string? p)) (fail "startswith() requires string inputs")) (string/has-prefix? p x))
    "endswith/1" (fn [x p] (unless (and (string? x) (string? p)) (fail "endswith() requires string inputs")) (string/has-suffix? p x))
    "trim/0" (fn [x] (trim-with x string/trim))
    "ltrim/0" (fn [x] (trim-with x string/triml))
    "rtrim/0" (fn [x] (trim-with x string/trimr))
    "_indices/1" indices
    "tojson/0" v/to-json
    "fromjson/0" (fn [x] (need-string x "parsed as JSON")
                   (try (v/parse-json x)
                     ([e f] (if-let [m (v/jq-error e)] (fail (string m " (while parsing '" (if (> (length x) 40) (string (string/slice x 0 37) "...") x) "')")) (propagate e f)))))
    "_match_impl/3" (fn [x re flags test]
                      (def [ms names] (matches x re flags))
                      (if (v/truthy test) (not (empty? ms)) (tuple ;(map |(match-object x $ names) ms))))
    "getpath/1" getpath
    "setpath/2" (fn [x p y] (setpath x p y))
    "delpaths/1" delpaths
    "_format/1" (fn [x name] (apply-format name x))
    "gmtime/0" (fn [x] (unless (v/num? x) (fail "gmtime() requires a number")) (tuple ;(gmtime (n x))))
    "mktime/0" (fn [x] (unless (and (tuple? x) (>= (length x) 6) (all v/num? x)) (fail "mktime requires array of 6 numbers"))
                 (mktime (map n x)))
    # jq 1.7's %Z is the TZ's standard name whatever the time (C's
    # tzname[0]), in strftime as in strflocaltime.
    "strftime/1" (fn [x fmt] (strftime x fmt (tz/standard-name (local-zone))))
    "localtime/0" (fn [x] (unless (v/num? x) (fail "localtime() requires a number"))
                    (tuple ;(local-time (n x) (local-zone))))
    "strflocaltime/1" (fn [x fmt]
                        (def z (local-zone))
                        (strftime (if (v/num? x) (tuple ;(local-time (n x) z)) x) fmt (tz/standard-name z)))
    "strptime/1" (fn [x fmt] (tuple ;(strptime x fmt)))})
