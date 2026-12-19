# JSON codec shared by every wire protocol.
# Decoding: objects -> tables with keyword keys, arrays -> arrays, null -> nil (or :null).
# Encoding sorts object keys so identical requests produce identical bytes; :null encodes as
# null, so a document decoded with keep-null round-trips.

# The UTF-8 bytes of a code point (U+FFFD past U+10FFFF); also html.janet's entities.
(defn utf8-encode [cp]
  (def out @"")
  (cond
    (>= cp 0x110000) (buffer/push out "\xef\xbf\xbd")
    (< cp 0x80) (buffer/push-byte out cp)
    (< cp 0x800) (buffer/push-byte out (bor 0xC0 (brshift cp 6))
                                       (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (buffer/push-byte out (bor 0xE0 (brshift cp 12))
                                         (bor 0x80 (band (brshift cp 6) 0x3F))
                                         (bor 0x80 (band cp 0x3F)))
    (buffer/push-byte out (bor 0xF0 (brshift cp 18))
                          (bor 0x80 (band (brshift cp 12) 0x3F))
                          (bor 0x80 (band (brshift cp 6) 0x3F))
                          (bor 0x80 (band cp 0x3F))))
  (string out))

(defn- hex [s] (scan-number s 16))

(defn- json-object [& kvs]
  (def out @{})
  (loop [i :range [0 (length kvs) 2]]
    (put out (keyword (kvs i)) (kvs (+ i 1))))
  out)

(defn- json-grammar [null]
  (peg/compile
    ~{:ws (any (set " \t\r\n"))
      :escape (+ (* "\\u" (/ (* (<- (* (set "dD") (set "89abAB") (2 :h))) "\\u"
                                (<- (* (set "dD") (set "cdefCDEF") (2 :h))))
                             ,(fn [hi lo] (utf8-encode (+ 0x10000
                                                          (blshift (- (hex hi) 0xD800) 10)
                                                          (- (hex lo) 0xDC00))))))
                 (* "\\u" (/ (<- (4 :h))
                             ,(fn [h] (def cp (hex h))
                                (assert (not (<= 0xD800 cp 0xDFFF)) "unpaired surrogate")
                                (utf8-encode cp))))
                 (* "\\" (/ (<- (set "\"\\/bfnrt"))
                            ,{"\"" "\"" "\\" "\\" "/" "/" "b" "\b" "f" "\f"
                              "n" "\n" "r" "\r" "t" "\t"})))
      :string (* "\"" (% (any (+ (<- (some (if-not (+ (set "\"\\") (range "\0\x1f")) 1)))
                                 :escape))) "\"")
      :number (/ (<- (* (? "-") (+ "0" (* (range "19") (any :d)))
                        (? (* "." (some :d))) (? (* (set "eE") (? (set "+-")) (some :d)))))
                 ,scan-number)
      :array (/ (* "[" :ws (? (* :value (any (* :ws "," :ws :value)))) :ws "]") ,array)
      :pair (* :string :ws ":" :ws :value)
      :object (/ (* "{" :ws (? (* :pair (any (* :ws "," :ws :pair)))) :ws "}") ,json-object)
      :value (+ :object :array :string :number
                (* "true" (constant true)) (* "false" (constant false))
                (* "null" (constant ,null)))
      :main (* :ws :value :ws -1)}))

(def- json-peg (json-grammar nil))
(def- json-null-peg (json-grammar :null))

# keep-null: null decodes as :null instead of nil (which a table cannot hold as a value), for
# documents whose nulls mean something (Rust's thinkingLevelMap: a level the model lacks).
(defn json-decode [text &opt keep-null]
  (def captures (peg/match (if keep-null json-null-peg json-peg) text))
  (assert captures "invalid JSON")
  (first captures))

# Strings are escaped with native string operations; the PEG handles only strings with
# control bytes other than newline, return and tab.
(def- string-peg
  (peg/compile
    ~(% (any (+ (<- (some (if-not (+ (set "\"\\") (range "\0\x1f")) 1)))
                (/ "\"" "\\\"") (/ "\\" "\\\\") (/ "\n" "\\n") (/ "\r" "\\r") (/ "\t" "\\t")
                (/ (<- 1) ,|(string/format "\\u%04x" ($ 0))))))))
(def- plain-bytes (string/from-bytes ;(filter |(not (or (= $ 34) (= $ 92))) (range 32 256))))
(def- common-bytes (string plain-bytes "\"\\\n\r\t"))

# JSON text is UTF-8: a string that is not (a tool result with binary output, e.g. grep
# over .pyc files) has each maximal invalid subpart replaced by one U+FFFD, as Rust's
# String::from_utf8_lossy does (Unicode's "U+FFFD substitution of maximal subparts"),
# instead of being sent raw (which providers reject as an invalid request body).
# Distinct object keys that differ only in invalid bytes are both kept, so the object then
# has two members of the same name (JSON allows it; a reader keeps one); keys come from
# Janet code, which does not build such keys.
(def- ascii-bytes (string/from-bytes ;(range 0 128)))
(def- utf8-char
  ~(+ (range "\0\x7f")
      (* (range "\xc2\xdf") (range "\x80\xbf"))
      (* "\xe0" (range "\xa0\xbf") (range "\x80\xbf"))
      (* (+ (range "\xe1\xec") (range "\xee\xef")) (range "\x80\xbf") (range "\x80\xbf"))
      (* "\xed" (range "\x80\x9f") (range "\x80\xbf"))
      (* "\xf0" (range "\x90\xbf") (range "\x80\xbf") (range "\x80\xbf"))
      (* (range "\xf1\xf3") (range "\x80\xbf") (range "\x80\xbf") (range "\x80\xbf"))
      (* "\xf4" (range "\x80\x8f") (range "\x80\xbf") (range "\x80\xbf"))))
# Where no character starts: the longest prefix of one that the input breaks off (a lead
# byte and the continuation bytes valid after it), else one byte.
(def- maximal-subpart
  ~(+ (* "\xe0" (range "\xa0\xbf"))
      (* (+ (range "\xe1\xec") (range "\xee\xef")) (range "\x80\xbf"))
      (* "\xed" (range "\x80\x9f"))
      (* "\xf0" (range "\x90\xbf") (? (range "\x80\xbf")))
      (* (range "\xf1\xf3") (range "\x80\xbf") (? (range "\x80\xbf")))
      (* "\xf4" (range "\x80\x8f") (? (range "\x80\xbf")))
      1))
(def- valid-utf8-peg (peg/compile ~(* (any ,utf8-char) -1)))
(def- lossy-utf8-peg
  (peg/compile ~(% (any (+ (<- (some ,utf8-char)) (/ ,maximal-subpart "\xef\xbf\xbd"))))))

(defn- valid-utf8 [s]
  (if (or (string/check-set ascii-bytes s) (peg/match valid-utf8-peg s))
    s
    (first (peg/match lossy-utf8-peg s))))

(defn- string-literal [s]
  (def s (valid-utf8 s))
  (string
    "\""
    (cond
      (string/check-set plain-bytes s) s
      (string/check-set common-bytes s)
      (->> s (string/replace-all "\\" "\\\\") (string/replace-all "\"" "\\\"")
           (string/replace-all "\n" "\\n") (string/replace-all "\r" "\\r") (string/replace-all "\t" "\\t"))
      (first (peg/match string-peg s)))
    "\""))

# Strings are immutable and a turn's history encodes the same ones at every step, so the
# literal of a long one is kept, weakly: the entry goes with the string.
(def- literal-cache (table/weak-keys 64))
(def- cache-min 4096)

(defn- encode-string [out s]
  (buffer/push-string
    out
    (if (and (string? s) (>= (length s) cache-min))
      (or (get literal-cache s)
          (let [literal (string-literal s)] (put literal-cache s literal) literal))
      (string-literal s))))

(defn- encode-value [out value]
  (case (type value)
    :nil (buffer/push-string out "null")
    :boolean (buffer/push-string out (if value "true" "false"))
    :number
    (do
      (assert (and (= value value) (not= value math/inf) (not= value math/-inf))
              "JSON cannot encode non-finite numbers")
      (buffer/push-string out (if (and (= value (math/floor value)) (< (math/abs value) 9007199254740992))
                                (string/format "%d" value)
                                (string value))))
    :string (encode-string out value)
    :buffer (encode-string out value)
    :keyword (if (= :null value) (buffer/push-string out "null") (encode-string out value))
    :symbol (encode-string out value)
    :array (do (buffer/push-string out "[")
             (eachp [i v] value (when (> i 0) (buffer/push-string out ",")) (encode-value out v))
             (buffer/push-string out "]"))
    :tuple (encode-value out (array/slice value))
    :table (do (buffer/push-string out "{")
             (eachp [i k] (sort (map string (keys value)))
               (when (> i 0) (buffer/push-string out ","))
               (encode-string out k)
               (buffer/push-string out ":")
               (def v (get value (keyword k)))
               (encode-value out (if (nil? v) (get value k) v)))
             (buffer/push-string out "}"))
    :struct (encode-value out (struct/to-table value))
    (error (string "JSON cannot encode " (type value)))))

(defn json-encode [value]
  (def out @"")
  (encode-value out value)
  (string out))
