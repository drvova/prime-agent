# A YAML reader for OMP's configuration files (config.yml, models.yml): block maps and
# sequences by indentation, plain/single/double-quoted scalars, literal (|) and folded (>)
# block scalars, flow collections ([..] and {..}, possibly over several lines), comments,
# document markers, anchors/aliases and the << merge key. Maps become tables with string
# keys; a null (~, null, an empty value) is nil, so a null-valued key is absent. Tags,
# complex keys (?) and multi-line plain or quoted scalars are not supported and are an
# error rather than a guess. Self-contained (core Janet only): the host evaluates it at
# startup, before the agent, to read models.yml for credential binding (omp_data.odin).

(defn- yaml-fail [line message]
  (error (string "yaml: line " (+ 1 line) ": " message)))

# The text of a line without its comment: a # at the start or after a space, outside quotes.
(defn- strip-comment [s]
  (var quote nil)
  (var end (length s))
  (var i 0)
  (while (< i (length s))
    (def c (s i))
    (cond
      quote (cond
              (and (= quote (chr "\"")) (= c (chr "\\"))) (++ i)
              (and (= quote (chr "'")) (= c (chr "'")) (< (+ i 1) (length s)) (= (s (+ i 1)) (chr "'"))) (++ i)
              (= c quote) (set quote nil))
      (and (= c (chr "#")) (or (= i 0) (has-value? " \t" (s (- i 1))))) (do (set end i) (break))
      (and (or (= c (chr "\"")) (= c (chr "'")))
           (or (= i 0) (has-value? " \t[{,:-" (s (- i 1))))) (set quote c))
    (++ i))
  (string/trimr (string/slice s 0 end)))

(defn- indent-of [s]
  (var n 0)
  (while (and (< n (length s)) (= (s n) (chr " "))) (++ n))
  n)

(defn- blank? [s] (empty? (string/trim (strip-comment s))))

# --- scalars -------------------------------------------------------------------------

(def- int-peg (peg/compile ~(* (? (set "+-")) (some :d) -1)))
(def- float-peg (peg/compile ~(* (? (set "+-")) (+ (* (some :d) (? (* "." (any :d)))) (* "." (some :d)))
                                 (? (* (set "eE") (? (set "+-")) (some :d))) -1)))

(defn- plain-scalar [s]
  (case s
    "" nil "~" nil "null" nil "Null" nil "NULL" nil
    "true" true "True" true "TRUE" true "false" false "False" false "FALSE" false
    ".inf" math/inf "+.inf" math/inf "-.inf" math/-inf ".nan" math/nan ".NaN" math/nan
    (cond
      (peg/match int-peg s) (scan-number (string/trim s "+"))
      (and (string/has-prefix? "0x" s) (scan-number (string/slice s 2) 16)) (scan-number (string/slice s 2) 16)
      (and (string/has-prefix? "0o" s) (scan-number (string/slice s 2) 8)) (scan-number (string/slice s 2) 8)
      (peg/match float-peg s) (scan-number (string/trim s "+"))
      s)))

(defn- utf8 [cp]
  (def out @"")
  (cond
    (< cp 0x80) (buffer/push-byte out cp)
    (< cp 0x800) (buffer/push-byte out (bor 0xC0 (brshift cp 6)) (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (buffer/push-byte out (bor 0xE0 (brshift cp 12)) (bor 0x80 (band (brshift cp 6) 0x3F))
                                     (bor 0x80 (band cp 0x3F)))
    (buffer/push-byte out (bor 0xF0 (brshift cp 18)) (bor 0x80 (band (brshift cp 12) 0x3F))
                      (bor 0x80 (band (brshift cp 6) 0x3F)) (bor 0x80 (band cp 0x3F))))
  out)

(def- escapes {"n" "\n" "t" "\t" "r" "\r" "0" "\0" "\"" "\"" "\\" "\\" "/" "/" "a" "\a"
               "b" "\b" "e" "\e" "f" "\f" "v" "\v" " " " " "_" "\xC2\xA0" "N" "\xC2\x85"})

# A quoted scalar starting at s[i]: [value next-index].
(defn- quoted [s i line]
  (def q (s i))
  (def out @"")
  (var j (+ i 1))
  (var done false)
  (while (and (not done) (< j (length s)))
    (def c (s j))
    (cond
      (and (= q (chr "'")) (= c (chr "'")))
      (if (and (< (+ j 1) (length s)) (= (s (+ j 1)) (chr "'")))
        (do (buffer/push-byte out c) (+= j 2))
        (do (set done true) (++ j)))
      (and (= q (chr "\"")) (= c (chr "\""))) (do (set done true) (++ j))
      (and (= q (chr "\"")) (= c (chr "\\")))
      (let [e (string/slice s (+ j 1) (+ j 2))
            width (case e "x" 2 "u" 4 "U" 8 nil)]
        (if width
          (let [hex (string/slice s (+ j 2) (min (length s) (+ j 2 width)))
                cp (and (= width (length hex)) (scan-number hex 16))]
            (unless cp (yaml-fail line "invalid escape in a double-quoted string"))
            (buffer/push out (utf8 cp))
            (+= j (+ 2 width)))
          (do (buffer/push out (or (escapes e) (yaml-fail line (string "unknown escape \\" e))))
            (+= j 2))))
      (do (buffer/push-byte out c) (++ j))))
  (unless done (yaml-fail line "unterminated quoted string (multi-line quoted scalars are not supported)"))
  [(string out) j])

# --- flow collections ----------------------------------------------------------------

(defn- skip-space [s i]
  (var j i)
  (while (and (< j (length s)) (has-value? " \t\n" (s j))) (++ j))
  j)

(var- flow-value nil)

# A plain scalar inside a flow collection ends at , ] } or ": ".
(defn- flow-plain [s i key?]
  (var j i)
  (while (and (< j (length s))
              (not (has-value? ",]}\n" (s j)))
              (not (and key? (= (s j) (chr ":")) (or (= (+ j 1) (length s)) (has-value? " ,]}\n" (s (+ j 1)))))))
    (++ j))
  [(plain-scalar (string/trim (string/slice s i j))) j])

(defn- flow-scalar [s i line key?]
  (when (>= i (length s)) (yaml-fail line "unterminated flow collection"))
  (if (has-value? "\"'" (s i)) (quoted s i line) (flow-plain s i key?)))

(set flow-value
  (fn [s i line anchors]
    (def i (skip-space s i))
    (when (>= i (length s)) (yaml-fail line "unterminated flow collection"))
    (case (s i)
      (chr "[")
      (do
        (def out @[])
        (var j (skip-space s (+ i 1)))
        (while (not= (get s j) (chr "]"))
          (def [v next] (flow-value s j line anchors))
          (array/push out v)
          (set j (skip-space s next))
          (case (get s j)
            (chr ",") (set j (skip-space s (+ j 1)))
            (chr "]") nil
            (yaml-fail line "expected , or ] in a flow sequence")))
        [out (+ j 1)])
      (chr "{")
      (do
        (def out @{})
        (var j (skip-space s (+ i 1)))
        (while (not= (get s j) (chr "}"))
          (def [k after-key] (flow-scalar s j line true))
          (var after (skip-space s after-key))
          (var v nil)
          (if (= (get s after) (chr ":"))
            (let [[value next] (flow-value s (+ after 1) line anchors)]
              (set v value)
              (set after next))
            nil)
          (put out (string k) v)
          (set j (skip-space s after))
          (case (get s j)
            (chr ",") (set j (skip-space s (+ j 1)))
            (chr "}") nil
            (yaml-fail line "expected , or } in a flow mapping")))
        [out (+ j 1)])
      (chr "*")
      (let [[_ end] (flow-plain s (+ i 1) false)
            name (string/trim (string/slice s (+ i 1) end))]
        (unless (has-key? anchors name) (yaml-fail line (string "unknown alias *" name)))
        [(anchors name) end])
      (flow-scalar s i line false))))

# --- block structure -----------------------------------------------------------------

# Where a mapping key ends on a line: the index of its ":" (followed by space or end),
# outside quotes and flow brackets, or nil.
(defn- key-colon [s]
  (var quote nil)
  (var found nil)
  (var i 0)
  (while (< i (length s))
    (def c (s i))
    (cond
      quote (cond
              (and (= quote (chr "\"")) (= c (chr "\\"))) (++ i)
              (= c quote) (set quote nil))
      (and (or (= c (chr "\"")) (= c (chr "'"))) (= i 0)) (set quote c)
      (has-value? "[{" c) (when (= i 0) (break))
      (and (= c (chr ":")) (or (= (+ i 1) (length s)) (has-value? " \t" (s (+ i 1)))))
      (do (set found i) (break)))
    (++ i))
  found)

(defn- parse-key [text line]
  (def t (string/trim text))
  (if (and (> (length t) 0) (has-value? "\"'" (t 0)))
    (let [[k end] (quoted t 0 line)]
      (unless (= end (length t)) (yaml-fail line "text after a quoted key"))
      k)
    (do (when (string/has-prefix? "?" t) (yaml-fail line "complex keys (?) are not supported"))
      t)))

(defn- new-parser [text]
  (def lines (string/split "\n" (string/replace-all "\r\n" "\n" text)))
  @{:lines (array/slice lines) :i 0 :anchors @{}})

(defn- next-content [p]
  (def lines (p :lines))
  (while (and (< (p :i) (length lines)) (blank? (lines (p :i)))) (put p :i (+ 1 (p :i))))
  (when (< (p :i) (length lines))
    (def raw (lines (p :i)))
    (when (or (string/has-prefix? "---" raw) (string/has-prefix? "..." raw))
      (def rest (string/trim (string/slice raw 3)))
      (when (or (empty? rest) (string/has-prefix? "#" rest))
        (if (string/has-prefix? "..." raw)
          (put p :i (length lines))
          (put p :i (+ 1 (p :i))))
        (break (next-content p))))
    raw))

(var- parse-block nil)

# A block scalar (| or >) whose header is on line `line` with the given header text.
(defn- block-scalar [p header parent-indent line]
  (def literal (= (header 0) (chr "|")))
  (def chomp (cond (string/find "-" header) :strip (string/find "+" header) :keep :clip))
  (def explicit (when-let [d (peg/match ~(* 1 (any (set "+-")) (<- :d)) header)] (scan-number (d 0))))
  (def lines (p :lines))
  (def body @[])
  (var block-indent (when explicit (+ parent-indent explicit)))
  (while (< (p :i) (length lines))
    (def raw (lines (p :i)))
    (def n (indent-of raw))
    (cond
      (empty? (string/trim raw)) (do (array/push body "") (put p :i (+ 1 (p :i))))
      (and (nil? block-indent) (> n parent-indent)) (set block-indent n)
      (and block-indent (>= n block-indent))
      (do (array/push body (string/slice raw block-indent)) (put p :i (+ 1 (p :i))))
      (break)))
  (var trailing 0)
  (while (and (> (length body) trailing) (= "" (body (- (length body) trailing 1)))) (++ trailing))
  (def content (array/slice body 0 (- (length body) trailing)))
  (def joined
    (if literal
      (string/join content "\n")
      (do
        (def out @"")
        (eachp [k l] content
          (when (> k 0)
            (def prev (content (- k 1)))
            (buffer/push out (cond (or (= l "") (= prev "")) (if (= l "") "" "\n")
                                   (or (string/has-prefix? " " l) (string/has-prefix? " " prev)) "\n"
                                   " ")))
          (buffer/push out l))
        (string out))))
  (case chomp
    :strip joined
    :clip (if (empty? content) "" (string joined "\n"))
    :keep (string joined (string/repeat "\n" (if (empty? content) trailing (+ 1 trailing))))))

# Strips a leading &anchor from a value text: [name rest].
(defn- anchor-of [text]
  (if (string/has-prefix? "&" text)
    (let [end (or (string/find " " text) (length text))]
      [(string/slice text 1 end) (string/trim (string/slice text end))])
    [nil text]))

# The value following "key:" or "- " on line `line`: inline text, or the block below.
(defn- value-after [p text indent line seq-allowed]
  (def [anchor text] (anchor-of (string/trim text)))
  (when (string/has-prefix? "!" text) (yaml-fail line "tags are not supported"))
  (def value
    (cond
      (empty? text)
      (let [raw (next-content p)
            n (when raw (indent-of raw))]
        (cond
          (nil? raw) nil
          (> n indent) (parse-block p n)
          # A sequence may sit at its key's own indentation.
          (and seq-allowed (= n indent) (string/has-prefix? "-" (string/triml raw))
               (let [t (string/triml raw)] (or (= t "-") (string/has-prefix? "- " t))))
          (parse-block p n)
          nil))
      (or (string/has-prefix? "|" text) (string/has-prefix? ">" text))
      (block-scalar p text indent line)
      (has-value? "[{" (text 0))
      (do
        # A flow collection may continue on the following lines.
        (var source text)
        (var parsed nil)
        (while (nil? parsed)
          (def attempt (try [(flow-value source 0 line (p :anchors))] ([err] err)))
          (cond
            (indexed? attempt)
            (let [[v end] (first attempt)]
              (unless (empty? (string/trim (string/slice source end)))
                (yaml-fail line "text after a flow collection"))
              (set parsed [v]))
            (and (string/find "unterminated" attempt) (< (p :i) (length (p :lines))))
            (do (set source (string source "\n" (strip-comment ((p :lines) (p :i)))))
              (put p :i (+ 1 (p :i))))
            (error attempt)))
        (first parsed))
      (has-value? "\"'" (text 0))
      (let [[v end] (quoted text 0 line)]
        (unless (empty? (string/trim (string/slice text end))) (yaml-fail line "text after a quoted scalar"))
        v)
      (string/has-prefix? "*" text)
      (let [name (string/slice text 1)]
        (unless (has-key? (p :anchors) name) (yaml-fail line (string "unknown alias *" name)))
        ((p :anchors) name))
      (plain-scalar text)))
  (when anchor (put (p :anchors) anchor value))
  value)

(defn- parse-sequence [p indent]
  (def out @[])
  (def lines (p :lines))
  (while true
    (def raw (next-content p))
    (unless (and raw (= indent (indent-of raw))) (break))
    (def t (string/slice (strip-comment raw) indent))
    (unless (or (= t "-") (string/has-prefix? "- " t)) (break))
    (def line (p :i))
    (def rest (string/trim (string/slice t 1)))
    (cond
      (empty? rest) (do (put p :i (+ 1 line)) (array/push out (value-after p "" indent line false)))
      # An item that is itself a block (a map or a nested sequence) continues at the
      # column of its content: re-read the line with the dash blanked.
      (or (key-colon rest) (string/has-prefix? "- " rest) (= rest "-"))
      (let [column (+ indent 1 (indent-of (string/slice t 1)))]
        (put lines line (string (string/repeat " " column) (string/slice raw column)))
        (array/push out (parse-block p column)))
      (do (put p :i (+ 1 line)) (array/push out (value-after p rest indent line false)))))
  out)

(defn- parse-mapping [p indent]
  (def out @{})
  (def explicit @{})
  (while true
    (def raw (next-content p))
    (unless (and raw (= indent (indent-of raw))) (break))
    (def t (string/slice (strip-comment raw) indent))
    (when (string/has-prefix? "- " t) (break))
    (def line (p :i))
    (def colon (key-colon t))
    (unless colon (yaml-fail line "expected a mapping key"))
    (def key (parse-key (string/slice t 0 colon) line))
    (put p :i (+ 1 line))
    (def value (value-after p (string/slice t (+ colon 1)) indent line true))
    # Keys written in the map win over merged (<<) ones, wherever they appear.
    (if (= key "<<")
      (each source (if (indexed? value) value [value])
        (when (dictionary? source)
          (eachp [k v] source (unless (explicit k) (put out k v)))))
      (do (when (explicit key) (yaml-fail line (string "duplicate key " key)))
        (put explicit key true)
        (put out key value))))
  out)

(set parse-block
  (fn [p indent]
    (def raw (next-content p))
    (def t (string/slice (strip-comment raw) indent))
    (cond
      (or (= t "-") (string/has-prefix? "- " t)) (parse-sequence p indent)
      (key-colon t) (parse-mapping p indent)
      (let [line (p :i)]
        (put p :i (+ 1 line))
        (def v (value-after p t (- indent 1) line false))
        (def after (next-content p))
        (when (and after (>= (indent-of after) indent))
          (yaml-fail (p :i) "multi-line plain scalars are not supported"))
        v))))

(defn yaml-parse
  "The first document of a YAML text as Janet data (nil for an empty document)."
  [text]
  (def p (new-parser text))
  (def first-line (next-content p))
  (when (nil? first-line) (break nil))
  (def v (parse-block p (indent-of first-line)))
  (def rest (next-content p))
  (when rest (yaml-fail (p :i) "unexpected text (bad indentation?)"))
  v)
