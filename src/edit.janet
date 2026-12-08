# The edit ladder: how `fs-edit` finds the one place `old` means.
#
# Ported from pa-core's `edit_replace.rs`. Steps are tried in order; the
# first step that finds `old` decides: exactly once applies it, more than
# once refuses (listing the lines), none goes to the next step. When no step
# finds it, an edit whose `new` is already in the file once reads as already
# applied; otherwise the refusal says where `old` stops matching.

(def split-context "Characters of each side shown where `old` diverges." 60)
(def already-applied-min-chars "Visible characters `new` needs to count as already applied." 20)
(def listed-lines "Lines an ambiguous refusal lists at most." 10)

(def- steps
  [[:exact "exact" "exactly"]
   [:line-ending "line-ending" "with CRLF and LF line endings read alike"]
   [:trailing-whitespace "trailing-whitespace" "ignoring trailing whitespace on each line"]
   [:indentation "indentation" "ignoring indentation (new-str re-indented to match)"]
   [:unicode-punctuation "unicode-punctuation" "with curly quotes, dashes and non-breaking spaces read as ASCII"]
   [:unescaped "unescaped" `with old-str's literal \n, \t, \" and \\ escapes unescaped (new-str too)`]])

(defn- find-all
  "Every non-overlapping occurrence of `needle` in `s`, by byte offset."
  [needle s]
  (def out @[])
  (when (pos? (length needle))
    (var at (string/find needle s))
    (while at
      (array/push out at)
      (set at (string/find needle s (+ at (length needle))))))
  out)

(defn- substring-matches [content old new]
  (map (fn [at] {:start at :end (+ at (length old)) :new new}) (find-all old content)))

(defn- fold-matches
  ```Matches of `needle` in `content` read through `fold-char`: each folded
  byte remembers the content byte it came from, so a match maps back.```
  [content needle fold-char new-for]
  (def folded @"")
  (def origin @[])
  (var i 0)
  (def n (length content))
  (while (< i n)
    (def [piece len] (fold-char content i))
    (each _ piece (array/push origin i))
    (buffer/push folded piece)
    (+= i len))
  (array/push origin n)
  (map (fn [at] (new-for (origin at) (origin (+ at (length needle)))))
       (find-all needle (string folded))))

(defn- line-ending-matches [content old new]
  (def needle (string/replace-all "\r\n" "\n" old))
  (def unified (string/replace-all "\r\n" "\n" new))
  (fold-matches content needle
                (fn [s i] (if (and (= (s i) 13) (= (get s (inc i)) 10)) ["" 1] [(string/slice s i (inc i)) 1]))
                (fn [start end]
                  (var start start)
                  (var end end)
                  # A match opening on a CRLF's LF takes its CR; one ending
                  # before a CRLF's LF leaves its CR.
                  (when (and (= (get content start) 10) (pos? start) (= (content (dec start)) 13)) (-- start))
                  (when (and (> end start) (= (get content end) 10) (= (content (dec end)) 13)) (-- end))
                  {:start start :end end
                   :new (if (string/find "\r\n" (string/slice content start end))
                          (string/replace-all "\n" "\r\n" unified) unified)})))

(defn- utf8-at
  "The code point at byte `i` and its length in bytes."
  [s i]
  (def b (s i))
  (cond
    (< b 0x80) [b 1]
    (and (>= b 0xE0) (< b 0xF0) (< (+ i 2) (length s)))
    [(+ (blshift (band b 0x0F) 12) (blshift (band (s (inc i)) 0x3F) 6) (band (s (+ i 2)) 0x3F)) 3]
    (and (>= b 0xC0) (< b 0xE0) (< (inc i) (length s)))
    [(+ (blshift (band b 0x1F) 6) (band (s (inc i)) 0x3F)) 2]
    (>= b 0xF0) [-1 (min 4 (- (length s) i))]
    [-1 1]))

(defn- fold-punctuation [cp]
  (cond
    (index-of cp [0x2018 0x2019 0x201A 0x201B 0x2032]) "'"
    (index-of cp [0x201C 0x201D 0x201E 0x201F 0x2033]) "\""
    (or (<= 0x2010 cp 0x2015) (= cp 0x2212)) "-"
    (or (= cp 0xA0) (<= 0x2002 cp 0x200A) (= cp 0x202F) (= cp 0x205F) (= cp 0x3000)) " "
    nil))

(defn- fold-text [s]
  (def out @"")
  (var i 0)
  (while (< i (length s))
    (def [cp len] (utf8-at s i))
    (buffer/push out (or (fold-punctuation cp) (string/slice s i (+ i len))))
    (+= i len))
  (string out))

(defn- punctuation-matches [content old new]
  (fold-matches content (fold-text old)
                (fn [s i] (def [cp len] (utf8-at s i)) [(or (fold-punctuation cp) (string/slice s i (+ i len))) len])
                (fn [start end] {:start start :end end :new new})))

(defn- unescape [text]
  (def out @"")
  (var i 0)
  (while (< i (length text))
    (def c (text i))
    (def nx (get text (inc i)))
    (if (and (= c 92) (index-of nx [110 116 34 92]))
      (do (buffer/push out (case nx 110 "\n" 116 "\t" 34 "\"" 92 "\\")) (+= i 2))
      (do (buffer/push-byte out c) (++ i))))
  (string out))

(defn- unescaped-matches [content old new]
  (def escapes [`\n` `\t` `\"` `\\`])
  # Only when old spells an escape the file never does: a file with `\n` in
  # it may be what old means.
  (if (and (some |(string/find $ old) escapes)
           (not (some |(and (string/find $ old) (string/find $ content)) escapes)))
    (substring-matches content (unescape old) (unescape new))
    @[]))

(defn- indentation-of [line] (- (length line) (length (string/triml line))))

(defn- line-matches [content old new normalize]
  (def ends-line (string/has-suffix? "\n" old))
  (def body (if ends-line (string/slice old 0 -2) old))
  (def wanted (string/split "\n" body))
  (def anchor (find-index |(not= "" (normalize $)) wanted))
  (if (nil? anchor)
    @[]
    (do
      (def lines @[])
      (var start 0)
      (each piece (string/split "\n" content)
        (array/push lines [start (+ start (length piece))])
        (+= start (inc (length piece))))
      (defn text-of [[a b]] (string/slice content a b))
      (def out @[])
      (for w 0 (inc (- (length lines) (length wanted)))
        (def window (slice lines w (+ w (length wanted))))
        (when (all |(= (normalize (text-of (window $))) (normalize (wanted $))) (range (length wanted)))
          (def last-line (text-of (last window)))
          (def end (if ends-line
                     (min (length content) (inc ((last window) 1)))
                     (- ((last window) 1) (if (string/has-suffix? "\r" last-line) 1 0))))
          (def file-line (text-of (window anchor)))
          (def file-indent (string/slice file-line 0 (indentation-of file-line)))
          (def old-indent (string/slice (wanted anchor) 0 (indentation-of (wanted anchor))))
          (var replacement
            (if (= file-indent old-indent)
              new
              (string/join (map |(if (and (string/has-prefix? old-indent $) (not= "" (string/trim $)))
                                   (string file-indent (string/slice $ (length old-indent)))
                                   $)
                                (string/split "\n" new))
                           "\n")))
          (when (and (string/has-suffix? "\r" (text-of (first window))) (not (string/find "\r" replacement)))
            (set replacement (string/replace-all "\n" "\r\n" replacement)))
          (array/push out {:start ((first window) 0) :end end :new replacement})))
      out)))

(defn- candidates [step content old new]
  (case step
    :exact (substring-matches content old new)
    :line-ending (line-ending-matches content old new)
    :trailing-whitespace (line-matches content old new string/trimr)
    :indentation (line-matches content old new string/trim)
    :unicode-punctuation (punctuation-matches content old new)
    :unescaped (unescaped-matches content old new)))

(defn- line-at [content offset]
  (inc (length (find-all "\n" (string/slice content 0 offset)))))

(defn- quoted [s] (string/format "%j" s))

(defn- chars-of
  "Byte offsets where each UTF-8 character of `s` starts."
  [s]
  (def out @[])
  (var i 0)
  (while (< i (length s)) (array/push out i) (+= i ((utf8-at s i) 1)))
  out)

(defn- take-chars [s n]
  (def starts (chars-of s))
  (if (> (length starts) n) (string/slice s 0 (starts n)) s))

(defn miss-diagnostic
  "Where `old` stops matching `content`: the longest leading piece found and both sides at the split."
  [path content old]
  (def starts (chars-of old))
  (var low 0)
  (var high (max 0 (dec (length starts))))
  # Containment is monotonic in the prefix: binary-search the longest one.
  (while (< low high)
    (def mid (math/ceil (/ (+ low high) 2)))
    (if (string/find (string/slice old 0 (starts mid)) content) (set low mid) (set high (dec mid))))
  (if (zero? low)
    (string "string not found in " path ": the file does not contain even the first character of old-str")
    (let [matched (string/slice old 0 (starts low))
          point (+ (string/find matched content) (length matched))
          before (string/slice content 0 point)
          line (line-at content point)
          column (inc (length (chars-of (last (string/split "\n" before)))))
          file-next (take-chars (string/slice content point) split-context)
          old-next (take-chars (string/slice old (starts low)) split-context)]
      (string "string not found in " path ": old-str matches its first " low " of " (length starts)
              " characters and diverges at line " line ", column " column ":\n"
              "  file continues    " (quoted file-next) "\n"
              "  old-str continues " (quoted old-next)
              (cond
                (and (string/has-prefix? "\r\n" file-next) (string/has-prefix? "\n" old-next))
                "\nhint: the file has CRLF (\\r\\n) line endings; write them as \\r\\n in old-str"
                (and (string/has-prefix? "\r\n" old-next) (string/has-prefix? "\n" file-next))
                "\nhint: old-str has CRLF (\\r\\n) line endings; the file has \\n"
                (some |(and (pos? (length $)) (index-of ($ 0) [32 9 10 13])) [file-next old-next])
                "\nhint: whitespace differs at the split (indentation, tabs vs spaces, or trailing spaces)"
                "")))))

(defn replace-once
  ```Replace the one place `old` means in `content`. Returns {:content
  :matched-by :start-line :how :old :new}; raises the refusal otherwise.
  `path` names the file in messages.```
  [path content old new]
  (var found nil)
  (each [step word how] steps
    (def cs (candidates step content old new))
    (case (length cs)
      0 nil
      1 (do (set found [(first cs) word how]) (break))
      (let [lines (distinct (map |(line-at content ($ :start)) cs))
            listed (string/join (map string (take listed-lines lines)) ", ")
            more (if (> (length lines) listed-lines) (string ", " (- (length lines) listed-lines) " more") "")]
        (errorf "found %d occurrences in %s (on %s %s%s)%s, need exactly 1 — widen the snippet to make it unique"
                (length cs) path (if (= 1 (length lines)) "line" "lines") listed more
                (if (= step :exact) "" (string " " how))))))
  (unless found
    (def applied (and (>= (length (chars-of (string/trim new))) already-applied-min-chars)
                      (= 1 (length (find-all new content)))
                      (string/find new content)))
    (if applied
      (errorf "string not found in %s, but new-str is, once, at line %d: this edit looks already applied; read the file before editing it again"
              path (line-at content applied))
      (error (miss-diagnostic path content old))))
  (def [c word how] found)
  {:content (string (string/slice content 0 (c :start)) (c :new) (string/slice content (c :end)))
   :matched-by word :how how :start-line (line-at content (c :start))
   :old (string/slice content (c :start) (c :end)) :new (c :new)})
