# The YAML subset front matter uses: block mappings and sequences by
# indentation, flow sequences [a, b], plain, single- and double-quoted
# scalars, `|` and `>` block scalars, comments, and the core schema's
# null/bool/int/float. Anchors, tags, flow mappings and multi-document
# streams are refused. Mappings decode to structs with string keys,
# sequences to tuples; YAML null is nil (so a mapping drops that key).

(defn- fail [line msg] (errorf "yaml: line %d: %s" line msg))

(defn- strip-comment
  "The line with a trailing ` # comment` removed, outside quotes."
  [text]
  (var quote nil)
  (var cut nil)
  (var i 0)
  (while (and (< i (length text)) (nil? cut))
    (def c (text i))
    (cond
      quote (when (= c quote) (set quote nil))
      (or (= c (chr `"`)) (= c (chr "'"))) (set quote c)
      (and (= c (chr "#")) (or (= i 0) (index-of (text (dec i)) [(chr " ") (chr "\t")]))) (set cut i))
    (++ i))
  (string/trimr (if cut (string/slice text 0 cut) text)))

(defn- unescape [s line]
  (def out @"")
  (var i 0)
  (while (< i (length s))
    (def c (s i))
    (if (= c (chr `\`))
      (let [n (get s (inc i))]
        (case n
          (chr "n") (buffer/push out "\n")
          (chr "t") (buffer/push out "\t")
          (chr "r") (buffer/push out "\r")
          (chr "0") (buffer/push out "\0")
          (chr `"`) (buffer/push out `"`)
          (chr `\`) (buffer/push out `\`)
          (chr "/") (buffer/push out "/")
          (chr " ") (buffer/push out " ")
          (fail line (string/format "unknown escape \\%s" (string/from-bytes (or n 32)))))
        (+= i 2))
      (do (buffer/push-byte out c) (++ i))))
  (string out))

(defn- scalar
  "A one-line scalar's value."
  [text line]
  (def t (string/trim text))
  (cond
    (and (string/has-prefix? `"` t) (string/has-suffix? `"` t) (> (length t) 1))
    (unescape (string/slice t 1 -2) line)
    (and (string/has-prefix? "'" t) (string/has-suffix? "'" t) (> (length t) 1))
    (string/replace-all "''" "'" (string/slice t 1 -2))
    (or (string/has-prefix? `"` t) (string/has-prefix? "'" t)) (fail line "unterminated quoted scalar")
    (and (string/has-prefix? "[" t) (string/has-suffix? "]" t))
    (let [inner (string/trim (string/slice t 1 -2))]
      (if (empty? inner) [] (tuple ;(map |(scalar $ line) (string/split "," inner)))))
    (or (index-of (get t 0) (map chr ["[" "{" "&" "*" "!" "%" "@" "`"])) (string/find ": " t) (string/has-suffix? ":" t))
    (fail line (string/format "unsupported YAML syntax %q" t))
    (index-of t ["" "~" "null" "Null" "NULL"]) nil
    (index-of t ["true" "True" "TRUE"]) true
    (index-of t ["false" "False" "FALSE"]) false
    (peg/match ~(* (? (set "+-")) (+ (* (some (range "09")) (? (* "." (any (range "09"))))) (* "." (some (range "09"))))
                   (? (* (set "eE") (? (set "+-")) (some (range "09")))) -1) t)
    (scan-number (string/replace "+" "" t))
    t))

(defn- lines-of [text]
  (def out @[])
  (eachp [i raw] (string/split "\n" text)
    (array/push out {:n (inc i) :raw raw
                     :indent (length (or (first (peg/match ~(<- (any " ")) raw)) ""))
                     :text (strip-comment raw)}))
  out)

(defn- blank? [l] (empty? (string/trim (l :text))))

(var- block nil)

(defn- block-scalar
  "A `|` or `>` scalar's text from the lines after `at`, deeper than `indent`."
  [ls at indent style]
  (var i at)
  (def body @[])
  (var own nil)
  (while (and (< i (length ls))
              (let [l (ls i)] (or (empty? (string/trim (l :raw))) (> (l :indent) indent))))
    (def l (ls i))
    (unless (or own (empty? (string/trim (l :raw)))) (set own (l :indent)))
    (array/push body (if (empty? (string/trim (l :raw))) "" (string/slice (l :raw) (min own (length (l :raw))))))
    (++ i))
  (while (and (not (empty? body)) (= "" (last body))) (array/pop body))
  (def keep (string/has-suffix? "+" style))
  (def strip (string/has-suffix? "-" style))
  (def joined
    (if (string/has-prefix? "|" style)
      (string/join body "\n")
      (string/join (map |(if (= "" $) "\n" $) body) " ")))
  [(string joined (cond strip "" (empty? body) "" "\n")) i])

(defn- value-after
  "The value that `rest` (the text after `key:` or `- `) starts at line `i`."
  [ls i indent rest]
  (def t (string/trim rest))
  (cond
    (peg/match ~(* (set "|>") (? (set "+-")) -1) t) (block-scalar ls (inc i) indent t)
    (empty? t)
    (let [j (do (var j (inc i)) (while (and (< j (length ls)) (blank? (ls j))) (++ j)) j)]
      (if (and (< j (length ls))
               (or (> ((ls j) :indent) indent)
                   (and (= ((ls j) :indent) indent) (string/has-prefix? "- " (string/triml ((ls j) :text))))))
        (block ls j ((ls j) :indent))
        [nil (inc i)]))
    [(scalar t ((ls i) :n)) (inc i)]))

(defn- key-split
  "[key rest] of a `key: value` line, or nil."
  [text]
  (when-let [m (peg/match ~(* (+ (* `"` (<- (any (if-not `"` 1))) `"`)
                                 (* "'" (<- (any (if-not "'" 1))) "'")
                                 (<- (some (if-not (+ (* ":" (+ " " -1)) "#") 1))))
                              ":" (+ (* " " (<- (any 1))) (* -1 (constant ""))))
                         text)]
    [(string/trim (m 0)) (m 1)]))

(set block
  (fn [ls at indent]
    (def first-text (string/triml ((ls at) :text)))
    (if (or (= first-text "-") (string/has-prefix? "- " first-text))
      (let [items @[]]
        (var i at)
        (while (and (< i (length ls)) (or (blank? (ls i)) (= ((ls i) :indent) indent)))
          (if (blank? (ls i)) (++ i)
            (let [t (string/triml ((ls i) :text))]
              (unless (or (= t "-") (string/has-prefix? "- " t))
                (fail ((ls i) :n) "expected a sequence item"))
              (def rest (if (= t "-") "" (string/slice t 2)))
              (if-let [[k v] (and (not (empty? rest)) (key-split rest))]
                # A mapping that starts on the item's line: re-read it at its own indent.
                (let [col (+ indent 2)
                      sub (array/slice ls i)]
                  (put sub 0 (merge (ls i) {:indent col :text (string (string/repeat " " col) rest)}))
                  (def [v next] (block sub 0 col))
                  (array/push items v)
                  (set i (+ i next)))
                (let [[v next] (value-after ls i indent rest)]
                  (array/push items v)
                  (set i next))))))
        (when (and (< i (length ls)) (> ((ls i) :indent) indent))
          (fail ((ls i) :n) "bad indentation"))
        [(tuple ;items) i])
      (let [pairs @{}]
        (var i at)
        (while (and (< i (length ls)) (or (blank? (ls i)) (= ((ls i) :indent) indent)))
          (if (blank? (ls i)) (++ i)
            (let [l (ls i)
                  kv (or (key-split (string/triml (l :text))) (fail (l :n) "expected `key: value`"))
                  [k rest] kv]
              (when (has-key? pairs k) (fail (l :n) (string/format "duplicate key %q" k)))
              (def [v next] (value-after ls i indent rest))
              (put pairs k (if (nil? v) :null v))
              (set i next))))
        (when (and (< i (length ls)) (> ((ls i) :indent) indent))
          (fail ((ls i) :n) "bad indentation"))
        [(table/to-struct (tabseq [[k v] :pairs pairs :when (not= v :null)] k v)) i]))))

(defn decode
  ```The value of YAML `text` (see the module's subset); nil for an empty
  document. Raises "yaml: line N: ..." on anything else.```
  [text]
  (def ls (filter |(not (string/has-prefix? "%" ($ :raw))) (lines-of text)))
  (var start 0)
  (while (and (< start (length ls)) (blank? (ls start))) (++ start))
  (if (= start (length ls))
    nil
    (do
      (when (string/has-prefix? "---" ((ls start) :text)) (fail ((ls start) :n) "multiple documents"))
      (def t (string/triml ((ls start) :text)))
      (if (or (= t "-") (string/has-prefix? "- " t) (key-split t))
        (let [[v next] (block ls start ((ls start) :indent))]
          (var j next)
          (while (and (< j (length ls)) (blank? (ls j))) (++ j))
          (when (< j (length ls)) (fail ((ls j) :n) "bad indentation"))
          v)
        (scalar (string/join (map |(string/trim ($ :text)) (filter |(not (blank? $)) ls)) " ") ((ls start) :n))))))
