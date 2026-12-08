# JSON for Prime Agent: a PEG decoder, an encoder, and a small schema
# language whose specs are plain Janet data.
#
# Data model (host and kernel share it; there is no serialization boundary):
#   object  -> struct (keys keywords by default, or strings with :keys :string)
#   array   -> tuple
#   string  -> string
#   number  -> number
#   true/false -> true/false
#   null    -> :null   (nil cannot live inside a struct or tuple)
#
# Encoding accepts any of: struct/table (object), tuple/array (array),
# string/buffer/symbol/keyword (string), number, boolean, nil and :null (null).

(def max-depth
  "Deepest nesting the decoder and encoder accept."
  512)

# ------------------------------------------------------------------
# Decoding

(defn- utf8-encode
  "Encode a code point as a UTF-8 string."
  [cp]
  (cond
    (< cp 0x80) (string/from-bytes cp)
    (< cp 0x800) (string/from-bytes (bor 0xC0 (brshift cp 6))
                                    (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (string/from-bytes (bor 0xE0 (brshift cp 12))
                                      (bor 0x80 (band (brshift cp 6) 0x3F))
                                      (bor 0x80 (band cp 0x3F)))
    (string/from-bytes (bor 0xF0 (brshift cp 18))
                       (bor 0x80 (band (brshift cp 12) 0x3F))
                       (bor 0x80 (band (brshift cp 6) 0x3F))
                       (bor 0x80 (band cp 0x3F)))))

(defn- hex [s] (scan-number s 16))

(defn- surrogate-pair [hi lo]
  (utf8-encode (+ 0x10000 (blshift (- (hex hi) 0xD800) 10) (- (hex lo) 0xDC00))))

(defn- lone-unit [h]
  (def cp (hex h))
  # A lone surrogate has no UTF-8 form; it becomes U+FFFD.
  (if (and (>= cp 0xD800) (<= cp 0xDFFF)) "\xEF\xBF\xBD" (utf8-encode cp)))

(def- escapes {"\"" "\"" "\\" "\\" "/" "/" "b" "\b" "f" "\f" "n" "\n" "r" "\r" "t" "\t"})

(defn- build-grammar [key-fn]
  ~{:ws (any (set " \t\r\n"))
    :hex4 (capture (4 (range "09" "af" "AF")))
    :hi (* "\\u" (capture (* (set "dD") (set "89abAB") (2 (range "09" "af" "AF")))))
    :lo (* "\\u" (capture (* (set "dD") (set "cdefCDEF") (2 (range "09" "af" "AF")))))
    :escape (+ (/ (* :hi :lo) ,surrogate-pair)
               (/ (* "\\u" :hex4) ,lone-unit)
               (/ (* "\\" (capture (set "\"\\/bfnrt"))) ,escapes)
               (error (* "\\" (constant "invalid escape"))))
    :char (+ :escape
             (capture (some (if-not (+ (set "\"\\") (range "\x00\x1f")) 1)))
             (error (* (range "\x00\x1f") (constant "control character in string"))))
    :string (* "\"" (/ (accumulate (any :char)) ,string) (+ "\"" (error (constant "unterminated string"))))
    :number (/ (capture (* (? "-") (+ "0" (* (range "19") (any (range "09"))))
                           (? (* "." (some (range "09"))))
                           (? (* (set "eE") (? (set "+-")) (some (range "09"))))))
               ,scan-number)
    :value (* :ws (+ :object :array :string :number
                     (* "true" (constant true))
                     (* "false" (constant false))
                     (* "null" (constant :null))
                     (error (constant "expected a JSON value")))
              :ws)
    :member (* :ws (+ (/ :string ,key-fn) (error (constant "expected a string key")))
               :ws (+ ":" (error (constant "expected ':'"))) :value)
    :object (/ (* "{" :ws (+ "}" (* :member (any (* "," :member))
                                    (+ "}" (error (constant "expected ',' or '}'"))))))
               ,struct)
    :array (/ (* "[" :ws (+ "]" (* :value (any (* "," :value))
                                   (+ "]" (error (constant "expected ',' or ']'"))))))
              ,tuple)
    :main (* :value (+ -1 (error (constant "trailing characters after JSON value"))))})

(def- grammar-keyword (peg/compile (build-grammar keyword)))
(def- grammar-string (peg/compile (build-grammar identity)))

(defn decode
  ```Parse JSON text. Objects become structs with keyword keys, or string keys
  when `keys` is :string. Raises "json: <reason> at byte N" on bad input.```
  [text &opt keys]
  (def g (case keys
           nil grammar-keyword
           :keyword grammar-keyword
           :string grammar-string
           (errorf "json: keys must be :keyword or :string, got %v" keys)))
  (def res
    (try (peg/match g text)
      ([err] (errorf "json: %s" err))))
  (unless res (error "json: expected a JSON value"))
  (first res))

# ------------------------------------------------------------------
# Encoding

(def- hexdigits "0123456789abcdef")

(defn- write-string [buf s]
  (buffer/push buf "\"")
  (each b s
    (case b
      34 (buffer/push buf "\\\"")
      92 (buffer/push buf "\\\\")
      10 (buffer/push buf "\\n")
      13 (buffer/push buf "\\r")
      9 (buffer/push buf "\\t")
      8 (buffer/push buf "\\b")
      12 (buffer/push buf "\\f")
      (if (< b 0x20)
        (buffer/push buf "\\u00" (hexdigits (brshift b 4)) (hexdigits (band b 0xF)))
        (buffer/push-byte buf b))))
  (buffer/push buf "\""))

(defn- write-number [buf x]
  (when (or (nan? x) (= x math/inf) (= x math/-inf))
    (errorf "json: %v has no JSON form" x))
  (if (and (= x (math/floor x)) (< (math/abs x) 9007199254740992))
    (buffer/push buf (string/format "%d" x))
    (buffer/push buf (string/format "%.17g" x))))

(defn- key-string [k]
  (case (type k)
    :keyword (string k)
    :string k
    :symbol (string k)
    :buffer (string k)
    :number (string/format "%j" k)
    (errorf "json: object key %v has no JSON form" k)))

(defn- write-value [buf x depth]
  (when (> depth max-depth) (error "json: value nested too deeply"))
  (case (type x)
    :nil (buffer/push buf "null")
    :boolean (buffer/push buf (if x "true" "false"))
    :number (write-number buf x)
    :string (write-string buf x)
    :buffer (write-string buf x)
    :symbol (write-string buf x)
    :keyword (if (= x :null) (buffer/push buf "null") (write-string buf x))
    :tuple (do
             (buffer/push buf "[")
             (var first? true)
             (each v x
               (unless first? (buffer/push buf ","))
               (set first? false)
               (write-value buf v (inc depth)))
             (buffer/push buf "]"))
    :array (write-value buf (tuple/slice x) depth)
    :struct (do
              (buffer/push buf "{")
              (var first? true)
              (each k (sort (keys x) (fn [a b] (< (key-string a) (key-string b))))
                (unless first? (buffer/push buf ","))
                (set first? false)
                (write-string buf (key-string k))
                (buffer/push buf ":")
                (write-value buf (x k) (inc depth)))
              (buffer/push buf "}"))
    :table (write-value buf (table/to-struct x) depth)
    (errorf "json: %v (%s) has no JSON form" x (type x))))

(defn encode
  ```Encode a value as compact JSON. Object keys are written in sorted order,
  so equal values always encode to equal text. Appends to `buf` when given.```
  [x &opt buf]
  (default buf @"")
  (write-value buf x 0)
  buf)

(defn encode-string
  "Encode a value as JSON and return an immutable string."
  [x]
  (string (encode x)))

# ------------------------------------------------------------------
# Field access with errors that name the missing key.

(defn field
  ```Get `k` from a decoded object, raising "missing field <k>" when absent.
  `k` may be a keyword or string; both key styles are tried.```
  [obj k]
  (def v (or (get obj k)
             (get obj (if (keyword? k) (string k) (keyword k)))))
  (if (nil? v) (errorf "json: missing field %s" (string k)) v))

(defmacro with-fields
  ```Bind fields of a decoded object by name, failing with the missing key.

      (with-fields msg [role content] ...)```
  [obj names & body]
  (def o (gensym))
  ~(let [,o ,obj
         ,;(mapcat (fn [n] [n ~(,field ,o ,(keyword n))]) names)]
     ,;body))

# ------------------------------------------------------------------
# Schemas: plain data describing a value.
#
#   :any :string :number :integer :boolean :null :keyword :function
#   [:array spec]            [:tuple spec ...]
#   [:enum v ...]            [:or spec ...]          [:maybe spec]   (nil or :null allowed)
#   {:key spec ...}          object; optional keys via [:opt spec]
#   [:object {:key spec} :closed]   reject keys the spec does not list
#   [:map spec]              object with any keys, values matching spec
#   [:pred f "description"]  predicate escape hatch

(defn- spec-kind [spec]
  (cond
    (keyword? spec) spec
    (dictionary? spec) :object
    (indexed? spec) (first spec)
    (errorf "schema: invalid spec %v" spec)))

(defn- opt? [spec] (and (indexed? spec) (= (first spec) :opt)))

(defn- check [spec v path errs]
  (defn fail [what] (array/push errs (string (if (= path "") "value" path) ": " what)))
  (defn sub [p] (string path (if (= path "") "" ".") p))
  (case (spec-kind spec)
    :any nil
    :string (unless (or (string? v) (buffer? v)) (fail (string/format "expected string, got %s" (type v))))
    :number (unless (number? v) (fail (string/format "expected number, got %s" (type v))))
    :integer (unless (int? v) (fail (string/format "expected integer, got %v" v)))
    :boolean (unless (boolean? v) (fail (string/format "expected boolean, got %s" (type v))))
    :null (unless (or (nil? v) (= v :null)) (fail "expected null"))
    :keyword (unless (keyword? v) (fail (string/format "expected keyword, got %s" (type v))))
    :function (unless (or (function? v) (cfunction? v)) (fail "expected function"))
    :opt (check (spec 1) v path errs)
    :maybe (unless (or (nil? v) (= v :null)) (check (spec 1) v path errs))
    :enum (unless (index-of v (slice spec 1))
            (fail (string/format "expected one of %s, got %v"
                                 (string/join (map |(string/format "%j" $) (slice spec 1)) " ") v)))
    :or (unless (some |(empty? (check $ v path @[])) (slice spec 1))
          (fail (string/format "%v matches none of the alternatives" v)))
    :array (if (indexed? v)
             (eachp [i x] v (check (spec 1) x (sub i) errs))
             (fail (string/format "expected array, got %s" (type v))))
    :tuple (if (and (indexed? v) (= (length v) (dec (length spec))))
             (eachp [i x] v (check (spec (inc i)) x (sub i) errs))
             (fail (string/format "expected array of %d items" (dec (length spec)))))
    :map (if (dictionary? v)
           (eachp [k x] v (check (spec 1) x (sub k) errs))
           (fail (string/format "expected object, got %s" (type v))))
    :pred (unless ((spec 1) v) (fail (string "expected " (spec 2))))
    :object (let [fields (if (dictionary? spec) spec (spec 1))
                  closed (and (indexed? spec) (= (get spec 2) :closed))]
              (if (dictionary? v)
                (do
                  (eachp [k s] fields
                    (def x (get v k))
                    (if (nil? x)
                      (unless (or (opt? s) (and (indexed? s) (= (first s) :maybe)))
                        (fail (string/format "missing field %s" k)))
                      (check s x (sub k) errs)))
                  (when closed
                    (eachk k v
                      (unless (has-key? fields k)
                        (fail (string/format "unknown field %v" k))))))
                (fail (string/format "expected object, got %s" (type v)))))
    (errorf "schema: unknown spec kind %v" (spec-kind spec)))
  errs)

(defn validate
  "Check `v` against `spec`. Returns nil when valid, else an array of messages."
  [spec v]
  (def errs (check spec v "" @[]))
  (if (empty? errs) nil errs))

(defn conform
  "Return `v` when it matches `spec`; raise `who: <messages>` otherwise."
  [spec v &opt who]
  (when-let [errs (validate spec v)]
    (errorf "%s: %s" (or who "schema") (string/join errs "; ")))
  v)

(defn json-schema
  "Translate a spec into a JSON Schema object (for LLM tool definitions)."
  [spec]
  (case (spec-kind spec)
    :any {}
    :string {:type "string"}
    :number {:type "number"}
    :integer {:type "integer"}
    :boolean {:type "boolean"}
    :null {:type "null"}
    :keyword {:type "string"}
    :function (error "schema: a function has no JSON Schema")
    :opt (json-schema (spec 1))
    :maybe {:anyOf [(json-schema (spec 1)) {:type "null"}]}
    :enum {:enum (tuple/slice (map |(if (keyword? $) (string $) $) (slice spec 1)))}
    :or {:anyOf (tuple/slice (map json-schema (slice spec 1)))}
    :array {:type "array" :items (json-schema (spec 1))}
    :tuple {:type "array" :prefixItems (tuple/slice (map json-schema (slice spec 1)))
            :minItems (dec (length spec)) :maxItems (dec (length spec))}
    :map {:type "object" :additionalProperties (json-schema (spec 1))}
    :pred {:description (spec 2)}
    :object (let [fields (if (dictionary? spec) spec (spec 1))
                  closed (and (indexed? spec) (= (get spec 2) :closed))
                  ks (sort (map string (keys fields)))
                  req (filter |(let [s (fields (keyword $))]
                                 (not (or (opt? s) (and (indexed? s) (= (first s) :maybe)))))
                              ks)]
              (table/to-struct (merge {:type "object"
                      :properties (struct ;(mapcat |[$ (json-schema (fields (keyword $)))] ks))}
                     (if (empty? req) {} {:required (tuple/slice req)})
                     (if closed {:additionalProperties false} {}))))
    (errorf "schema: unknown spec kind %v" (spec-kind spec))))

(defmacro defschema
  ```Define a named spec plus a checker `<name>!` that conforms a value.

      (defschema message {:role [:enum "user" "assistant"] :content :string})
      (message! {:role "user" :content "hi"})```
  [name spec]
  (def checker (symbol name "!"))
  ~(upscope
     (def ,name ,spec)
     (defn ,checker
       ,(string "Conform a value to the `" name "` schema.")
       [v]
       (,conform ,name v ,(string name)))))
