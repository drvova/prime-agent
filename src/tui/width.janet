# Terminal column widths (pa-tui `width.rs`): grapheme clusters, wide and
# zero-width characters, the clean-up text gets before it is painted,
# truncation and word wrapping of styled lines.
#
# A span is [text style] (style an SGR parameter string or nil); a line is an
# indexed list of spans. Text reaching these functions is already clean
# (`clean`): no escape sequences, no controls but "\n", tabs as three spaces.

(defn utf8-at
  ```The codepoint at byte `i` of `s` and its byte length: [cp len]. A byte
  that starts no valid sequence is U+FFFD, one byte long.```
  [s i]
  (def b (s i))
  (defn cont [k] (let [c (get s (+ i k))] (if (and c (= (band c 0xC0) 0x80)) (band c 0x3F) nil)))
  (cond
    (< b 0x80) [b 1]
    (and (>= b 0xC2) (< b 0xE0))
    (if-let [c1 (cont 1)] [(bor (blshift (band b 0x1F) 6) c1) 2] [0xFFFD 1])
    (and (>= b 0xE0) (< b 0xF0))
    (let [c1 (cont 1) c2 (cont 2)]
      (if (and c1 c2) [(bor (blshift (band b 0x0F) 12) (blshift c1 6) c2) 3] [0xFFFD 1]))
    (and (>= b 0xF0) (< b 0xF5))
    (let [c1 (cont 1) c2 (cont 2) c3 (cont 3)]
      (if (and c1 c2 c3) [(bor (blshift (band b 0x07) 18) (blshift c1 12) (blshift c2 6) c3) 4] [0xFFFD 1]))
    [0xFFFD 1]))

(defn utf8-encode "Codepoint `cp` as UTF-8 text." [cp]
  (cond
    (< cp 0x80) (string/from-bytes cp)
    (< cp 0x800) (string/from-bytes (bor 0xC0 (brshift cp 6)) (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (string/from-bytes (bor 0xE0 (brshift cp 12)) (bor 0x80 (band (brshift cp 6) 0x3F))
                                      (bor 0x80 (band cp 0x3F)))
    (string/from-bytes (bor 0xF0 (brshift cp 18)) (bor 0x80 (band (brshift cp 12) 0x3F))
                       (bor 0x80 (band (brshift cp 6) 0x3F)) (bor 0x80 (band cp 0x3F)))))

(def- zero-ranges
  "Codepoints that take no column of their own: combining marks, joiners, variation selectors."
  [[0x00AD 0x00AD] [0x0300 0x036F] [0x0483 0x0489] [0x0591 0x05BD] [0x05BF 0x05BF] [0x05C1 0x05C2]
   [0x05C4 0x05C5] [0x05C7 0x05C7] [0x0610 0x061A] [0x064B 0x065F] [0x0670 0x0670] [0x06D6 0x06DC]
   [0x06DF 0x06E4] [0x06E7 0x06E8] [0x06EA 0x06ED] [0x0900 0x0903] [0x093A 0x093C] [0x093E 0x094F]
   [0x0951 0x0957] [0x0962 0x0963] [0x0E31 0x0E31] [0x0E34 0x0E3A] [0x0E47 0x0E4E] [0x1AB0 0x1AFF]
   [0x1DC0 0x1DFF] [0x200B 0x200F] [0x2028 0x202E] [0x2060 0x2064] [0x20D0 0x20FF] [0xFE00 0xFE0F]
   [0xFE20 0xFE2F] [0xFEFF 0xFEFF] [0x1F3FB 0x1F3FF] [0xE0000 0xE0FFF]])

(def- wide-ranges
  "Codepoints two columns wide: East Asian wide and full-width forms, emoji presentation."
  [[0x1100 0x115F] [0x231A 0x231B] [0x2329 0x232A] [0x23E9 0x23EC] [0x23F0 0x23F0] [0x23F3 0x23F3]
   [0x25FD 0x25FE] [0x2614 0x2615] [0x2648 0x2653] [0x267F 0x267F] [0x2693 0x2693] [0x26A1 0x26A1]
   [0x26AA 0x26AB] [0x26BD 0x26BE] [0x26C4 0x26C5] [0x26CE 0x26CE] [0x26D4 0x26D4] [0x26EA 0x26EA]
   [0x26F2 0x26F3] [0x26F5 0x26F5] [0x26FA 0x26FA] [0x26FD 0x26FD] [0x2705 0x2705] [0x270A 0x270B]
   [0x2728 0x2728] [0x274C 0x274C] [0x274E 0x274E] [0x2753 0x2755] [0x2757 0x2757] [0x2795 0x2797]
   [0x27B0 0x27B0] [0x27BF 0x27BF] [0x2B1B 0x2B1C] [0x2B50 0x2B50] [0x2B55 0x2B55] [0x2E80 0x303E]
   [0x3041 0x33FF] [0x3400 0x4DBF] [0x4E00 0x9FFF] [0xA000 0xA4CF] [0xA960 0xA97F] [0xAC00 0xD7A3]
   [0xF900 0xFAFF] [0xFE10 0xFE19] [0xFE30 0xFE6F] [0xFF00 0xFF60] [0xFFE0 0xFFE6] [0x16FE0 0x16FE4]
   [0x17000 0x18AFF] [0x1B000 0x1B2FF] [0x1F004 0x1F004] [0x1F0CF 0x1F0CF] [0x1F18E 0x1F18E]
   [0x1F191 0x1F19A] [0x1F1E6 0x1F1FF] [0x1F200 0x1F202] [0x1F210 0x1F23B] [0x1F240 0x1F248]
   [0x1F250 0x1F251] [0x1F260 0x1F265] [0x1F300 0x1F320] [0x1F32D 0x1F335] [0x1F337 0x1F37C]
   [0x1F37E 0x1F393] [0x1F3A0 0x1F3CA] [0x1F3CF 0x1F3D3] [0x1F3E0 0x1F3F0] [0x1F3F4 0x1F3F4]
   [0x1F3F8 0x1F43E] [0x1F440 0x1F440] [0x1F442 0x1F4FC] [0x1F4FF 0x1F53D] [0x1F54B 0x1F54E]
   [0x1F550 0x1F567] [0x1F57A 0x1F57A] [0x1F595 0x1F596] [0x1F5A4 0x1F5A4] [0x1F5FB 0x1F64F]
   [0x1F680 0x1F6C5] [0x1F6CC 0x1F6CC] [0x1F6D0 0x1F6D2] [0x1F6D5 0x1F6D7] [0x1F6DC 0x1F6DF]
   [0x1F6EB 0x1F6EC] [0x1F6F4 0x1F6FC] [0x1F7E0 0x1F7EB] [0x1F7F0 0x1F7F0] [0x1F90C 0x1F93A]
   [0x1F93C 0x1F945] [0x1F947 0x1F9FF] [0x1FA70 0x1FAFF] [0x20000 0x2FFFD] [0x30000 0x3FFFD]])

(defn- in-ranges? [ranges cp]
  (var lo 0)
  (var hi (dec (length ranges)))
  (var found false)
  (while (and (not found) (<= lo hi))
    (def mid (div (+ lo hi) 2))
    (def [a b] (ranges mid))
    (cond (< cp a) (set hi (dec mid))
          (> cp b) (set lo (inc mid))
          (set found true)))
  found)

(defn zero-width? "Whether codepoint `cp` joins the cluster before it." [cp] (in-ranges? zero-ranges cp))

(defn codepoint-width
  "Columns codepoint `cp` takes on its own: 0, 1 or 2."
  [cp]
  (cond (< cp 0x20) 0
        (< cp 0x7F) 1
        (< cp 0xA0) 0
        (in-ranges? zero-ranges cp) 0
        (in-ranges? wide-ranges cp) 2
        1))

(defn- regional? [cp] (and (>= cp 0x1F1E6) (<= cp 0x1F1FF)))

(defn graphemes
  ```Split clean text into clusters: an array of [text width]. A cluster is a
  base codepoint with the zero-width ones after it; a zero-width joiner takes
  the next codepoint in too, two regional indicators make one flag, and a
  presentation selector (U+FE0F) widens an emoji base to two columns.```
  [s]
  (def out @[])
  (def n (length s))
  (var i 0)
  (while (< i n)
    (def start i)
    (def [cp len] (utf8-at s i))
    (+= i len)
    (var w (codepoint-width cp))
    (var flag (regional? cp))
    (var more true)
    (while (and more (< i n))
      (def [c2 l2] (utf8-at s i))
      (cond
        (= c2 0x200D) (do (+= i l2)
                        (when (< i n) (let [[_ l3] (utf8-at s i)] (+= i l3))))
        (and flag (regional? c2)) (do (+= i l2) (set flag false) (set w 2))
        (zero-width? c2) (do (+= i l2) (when (and (= c2 0xFE0F) (>= cp 0x203C) (= w 1)) (set w 2)))
        (set more false)))
    (array/push out [(string/slice s start i) w]))
  out)

(defn- ascii? [s]
  (var ok true)
  (each b s (when (or (< b 0x20) (>= b 0x7F)) (set ok false) (break)))
  ok)

(defn str-width
  "The columns clean text `s` takes."
  [s]
  (if (ascii? s) (length s)
    (do (var w 0) (each [_ cw] (graphemes s) (+= w cw)) w)))

(defn clean
  ```Text as it may be painted: escape sequences (CSI, OSC, other ESC
  pairs) and control characters dropped, CRLF and CR to LF, tabs as three
  spaces. Painted raw, they would move the cursor or erase cells the
  frame diff believes are drawn.```
  [s]
  (if (and (ascii? s) (not (string/find "\n" s))) s
    (let [out @"" n (length s)]
      (var i 0)
      (while (< i n)
        (def b (s i))
        (cond
          (= b 27)
          (let [nb (get s (inc i))]
            (cond
              (= nb 91) (do (+= i 2) (while (and (< i n) (not (<= 0x40 (s i) 0x7E))) (++ i)) (++ i))
              (or (= nb 93) (= nb 80) (= nb 95) (= nb 94))
              (do (+= i 2)
                (while (and (< i n) (not= (s i) 7) (not (and (= (s i) 27) (= (get s (inc i)) 92)))) (++ i))
                (+= i (if (= (get s i) 7) 1 2)))
              (+= i 2)))
          (= b 13) (do (unless (= (get s (inc i)) 10) (buffer/push out "\n")) (++ i))
          (= b 9) (do (buffer/push out "   ") (++ i))
          (= b 10) (do (buffer/push out "\n") (++ i))
          (or (< b 0x20) (= b 0x7F)) (++ i)
          # C1 controls (U+0080-U+009F) as UTF-8.
          (and (= b 0xC2) (let [c (get s (inc i))] (and c (<= 0x80 c 0x9F)))) (+= i 2)
          (do (buffer/push out (string/slice s i (inc i))) (++ i))))
      (string out))))

(defn line-width "The columns a line of spans takes." [line]
  (var w 0) (each [t _] line (+= w (str-width t))) w)

(defn truncate
  ```Cut clean text to at most `limit` columns, `ellipsis` (default "…")
  included when anything was cut.```
  [s limit &opt ellipsis]
  (default ellipsis "…")
  (if (<= (str-width s) limit) s
    (let [ew (str-width ellipsis)
          budget (- limit ew)
          out @""]
      (if (< budget 0) (truncate ellipsis limit "")
        (do
          (var w 0)
          (each [g gw] (graphemes s)
            (when (> (+ w gw) budget) (break))
            (buffer/push out g)
            (+= w gw))
          (string out ellipsis))))))

(defn truncate-line
  "Cut a line of spans to `limit` columns, appending `ellipsis` (default \"…\", in the last span's style) when cut."
  [line limit &opt ellipsis]
  (default ellipsis "…")
  (if (<= (line-width line) limit) line
    (let [ew (str-width ellipsis)
          budget (max 0 (- limit ew))
          out @[]]
      (var w 0)
      (var last-style nil)
      (each [t style] line
        (set last-style style)
        (def buf @"")
        (each [g gw] (graphemes t)
          (when (> (+ w gw) budget) (break))
          (buffer/push buf g)
          (+= w gw))
        (unless (empty? buf) (array/push out [(string buf) style]))
        (when (< (length buf) (length t)) (break)))
      (when (<= (+ w ew) limit) (array/push out [ellipsis last-style]))
      out)))

(defn pad-line "A line padded with plain spaces to `width` columns." [line width]
  (def w (line-width line))
  (if (>= w width) line [;line [(string/repeat " " (- width w)) nil]]))

(defn- tokens
  "A line's wrap tokens: [:gap text style] runs of spaces and [:word pieces] runs of non-spaces, pieces [text style]."
  [line]
  (def out @[])
  (each [t style] line
    (var i 0)
    (def n (length t))
    (while (< i n)
      (def space (= (t i) 32))
      (def start i)
      (while (and (< i n) (= space (= (t i) 32))) (++ i))
      (def piece (string/slice t start i))
      (def prev (last out))
      (cond
        space (array/push out [:gap piece style])
        (and prev (= (prev 0) :word)) (array/push (prev 1) [piece style])
        (array/push out [:word @[[piece style]]]))))
  out)

(defn wrap-line
  ```Wrap a line of spans to `width` columns at spaces: a word longer than a
  row breaks between clusters, and a wrapped row never starts with the
  spaces it broke at. Always at least one row.```
  [line width]
  (def width (max 1 width))
  (def rows @[])
  (var row @[])
  (var w 0)
  (defn push-piece [t style]
    (def prev (last row))
    (if (and prev (= (prev 1) style))
      (put row (dec (length row)) [(string (prev 0) t) style])
      (array/push row [t style])))
  (defn break-row []
    # A row ends at the word before the spaces it broke at.
    (when-let [[t style] (last row)]
      (def trimmed (string/trimr t " "))
      (if (empty? trimmed) (array/pop row) (put row (dec (length row)) [trimmed style])))
    (array/push rows row) (set row @[]) (set w 0))
  (each tok (tokens line)
    (case (tok 0)
      :gap (let [t (tok 1) tw (length t)]
             (if (> (+ w tw) width)
               (when (> w 0) (break-row))
               (when (> w 0) (push-piece t (tok 2)) (+= w tw))))
      :word (let [pieces (tok 1)
                  ww (sum (map |(str-width ($ 0)) pieces))]
              (when (and (> (+ w ww) width) (> w 0)) (break-row))
              (if (<= ww width)
                (do (each [t s] pieces (push-piece t s)) (+= w ww))
                (each [t s] pieces
                  (each [g gw] (graphemes t)
                    (when (> (+ w gw) width) (break-row))
                    (push-piece g s)
                    (+= w gw)))))))
  (array/push rows row)
  rows)

(defn wrap-text
  "Wrap clean text (it may hold newlines) in one style to `width`: an array of lines."
  [text width &opt style]
  (def out @[])
  (each l (string/split "\n" text)
    (array/concat out (wrap-line [[l style]] width)))
  out)
