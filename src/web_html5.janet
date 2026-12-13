# The page parser spider's transformations read pages with: HTML's
# tokenizer and tree construction as html5ever 0.39 builds a document
# (its default options: scripting on, so `noscript` is raw text; not an
# iframe srcdoc). The insertion modes, element scopes, the adoption agency
# and the reconstruction of active formatting elements, foster parenting of
# a table's stray content, foreign (SVG and MathML) content with its name
# adjustments, quirks mode from the DOCTYPE (a table then stays inside an
# open paragraph), comments after `</html>` placed beside the document, the
# full named character reference table (./web_entities), and the new
# `select` parsing html5ever follows (a select's content parsed as body
# content). A template's contents are its :content, not its children, as
# html5ever keeps them apart.
#
# The document is @{:tag "#document" :children}; under it a DOCTYPE is
# @{:tag "#doctype" :name :public :system}, a comment @{:tag "#comment"
# :text}, an element @{:tag :ns :attrs :attr-order :children} (:ns nil for
# HTML, "svg" or "math"; :attr-ns names an adjusted foreign attribute's
# namespace, "xlink", "xml" or "xmlns") and text a string, its character
# references decoded. Elements nested deeper than `max-depth` keep their
# content in their parent: html5ever has no bound, but nothing that walks
# the tree recursively can follow one that deep.

(import ./web_entities :as entities)

(def max-depth "Elements nested deeper than this put their content in their parent." 2048)

# ------------------------------------------------------------------
# Character references

(defn- utf8 [cp]
  (cond
    (< cp 0x80) (string/from-bytes cp)
    (< cp 0x800) (string/from-bytes (bor 0xC0 (brshift cp 6)) (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (string/from-bytes (bor 0xE0 (brshift cp 12)) (bor 0x80 (band (brshift cp 6) 0x3F))
                                      (bor 0x80 (band cp 0x3F)))
    (string/from-bytes (bor 0xF0 (brshift cp 18)) (bor 0x80 (band (brshift cp 12) 0x3F))
                       (bor 0x80 (band (brshift cp 6) 0x3F)) (bor 0x80 (band cp 0x3F)))))

# Numeric references to the C1 controls read as windows-1252 does.
(def- c1-replacements
  {0x80 0x20AC 0x82 0x201A 0x83 0x0192 0x84 0x201E 0x85 0x2026 0x86 0x2020 0x87 0x2021 0x88 0x02C6
   0x89 0x2030 0x8A 0x0160 0x8B 0x2039 0x8C 0x0152 0x8E 0x017D 0x91 0x2018 0x92 0x2019 0x93 0x201C
   0x94 0x201D 0x95 0x2022 0x96 0x2013 0x97 0x2014 0x98 0x02DC 0x99 0x2122 0x9A 0x0161 0x9B 0x203A
   0x9C 0x0153 0x9E 0x017E 0x9F 0x0178})

(defn- alnum? [c] (or (<= 48 c 57) (<= 65 c 90) (<= 97 c 122)))
(defn- hex? [c] (or (<= 48 c 57) (<= 65 c 70) (<= 97 c 102)))

(defn char-ref
  ```The character reference at `pos` of `s` (just past its `&`), read as
  HTML's tokenizer reads it: [text end], `text` what it stands for and
  `end` where the reading goes on; nil when there is none (the `&` stays
  as written). `in-attribute` keeps a legacy name without its `;` as
  written before `=` or an alphanumeric, as an attribute value does.```
  [s pos in-attribute]
  (def n (length s))
  (def c (get s pos))
  (cond
    (nil? c) nil
    (= c 35) # '#'
    (let [hexa (and (< (inc pos) n) (index-of (s (inc pos)) [120 88]))
          start (+ pos (if hexa 2 1))]
      (var i start)
      (var value 0)
      (while (and (< i n) (if hexa (hex? (s i)) (<= 48 (s i) 57)))
        (def d (s i))
        (set value (min 0x110000 (+ (* value (if hexa 16 10))
                                   (cond (<= 48 d 57) (- d 48) (<= 65 d 70) (- d 55) (- d 87)))))
        (++ i))
      (when (> i start)
        (def end (if (and (< i n) (= (s i) 59)) (inc i) i))
        (def cp (cond (or (zero? value) (> value 0x10FFFF) (<= 0xD800 value 0xDFFF)) 0xFFFD
                      (get c1-replacements value value)))
        [(utf8 cp) end]))
    (alnum? c)
    (do
      (var i pos)
      (while (and (< i n) (< (- i pos) entities/longest) (alnum? (s i))) (++ i))
      (def run (string/slice s pos (if (and (< i n) (= (s i) 59)) (inc i) i)))
      (var found nil)
      (var len (length run))
      (while (and (nil? found) (> len 0))
        (when-let [text (entities/named (string/slice run 0 len))] (set found [text len]))
        (-- len))
      (when found
        (def [text len] found)
        (def end (+ pos len))
        (def next (get s end))
        (unless (and in-attribute (not= 59 (s (dec end))) next (or (= next 61) (alnum? next)))
          [text end])))))

(defn decode
  "`s` with its character references decoded as HTML's tokenizer decodes them in text."
  [s]
  (if (nil? (string/find "&" s))
    s
    (do
      (def out @"")
      (var pos 0)
      (while (def at (string/find "&" s pos))
        (buffer/push out (string/slice s pos at))
        (if-let [[text end] (char-ref s (inc at) false)]
          (do (buffer/push out text) (set pos end))
          (do (buffer/push out "&") (set pos (inc at)))))
      (buffer/push out (string/slice s pos))
      (string out))))

# ------------------------------------------------------------------
# Tag sets

(defn- set-of [& xs] (tabseq [x :in xs] x true))

(def- special
  (set-of "address" "applet" "area" "article" "aside" "base" "basefont" "bgsound" "blockquote" "body"
          "br" "button" "caption" "center" "col" "colgroup" "dd" "details" "dir" "div" "dl" "dt" "embed"
          "fieldset" "figcaption" "figure" "footer" "form" "frame" "frameset" "h1" "h2" "h3" "h4" "h5"
          "h6" "head" "header" "hgroup" "hr" "html" "iframe" "img" "input" "isindex" "li" "link"
          "listing" "main" "marquee" "menu" "meta" "nav" "noembed" "noframes" "noscript"
          "object" "ol" "p" "param" "plaintext" "pre" "script" "section" "select" "source" "style"
          "summary" "table" "tbody" "td" "template" "textarea" "tfoot" "th" "thead" "title" "tr" "track"
          "ul" "wbr" "xmp"))
(def- default-scope (set-of "applet" "caption" "html" "table" "td" "th" "marquee" "object" "select" "template"))
(def- list-item-scope (merge default-scope (set-of "ol" "ul")))
(def- button-scope (merge default-scope (set-of "button")))
(def- table-scope (set-of "html" "table" "template"))
(def- table-body-context (set-of "tbody" "tfoot" "thead" "template" "html"))
(def- table-row-context (set-of "tr" "template" "html"))
(def- cursory-implied-end (set-of "dd" "dt" "li" "option" "optgroup" "p" "rb" "rp" "rt" "rtc"))
(def- thorough-implied-end
  (merge cursory-implied-end (set-of "caption" "colgroup" "tbody" "td" "tfoot" "th" "thead" "tr")))
(def- headings (set-of "h1" "h2" "h3" "h4" "h5" "h6"))
(def- formatting-tags (set-of "b" "big" "code" "em" "font" "i" "s" "small" "strike" "strong" "tt" "u"))
(def- foster-targets (set-of "table" "tbody" "tfoot" "thead" "tr"))
(def- whitespace (set-of 9 10 12 13 32))

(def- svg-tag-names
  (tabseq [n :in ["altGlyph" "altGlyphDef" "altGlyphItem" "animateColor" "animateMotion" "animateTransform"
                  "clipPath" "feBlend" "feColorMatrix" "feComponentTransfer" "feComposite" "feConvolveMatrix"
                  "feDiffuseLighting" "feDisplacementMap" "feDistantLight" "feDropShadow" "feFlood" "feFuncA"
                  "feFuncB" "feFuncG" "feFuncR" "feGaussianBlur" "feImage" "feMerge" "feMergeNode"
                  "feMorphology" "feOffset" "fePointLight" "feSpecularLighting" "feSpotLight" "feTile"
                  "feTurbulence" "foreignObject" "glyphRef" "linearGradient" "radialGradient" "textPath"]]
    (string/ascii-lower n) n))
(def- svg-attribute-names
  (tabseq [n :in ["attributeName" "attributeType" "baseFrequency" "baseProfile" "calcMode" "clipPathUnits"
                  "diffuseConstant" "edgeMode" "filterUnits" "glyphRef" "gradientTransform" "gradientUnits"
                  "kernelMatrix" "kernelUnitLength" "keyPoints" "keySplines" "keyTimes" "lengthAdjust"
                  "limitingConeAngle" "markerHeight" "markerUnits" "markerWidth" "maskContentUnits"
                  "maskUnits" "numOctaves" "pathLength" "patternContentUnits" "patternTransform"
                  "patternUnits" "pointsAtX" "pointsAtY" "pointsAtZ" "preserveAlpha" "preserveAspectRatio"
                  "primitiveUnits" "refX" "refY" "repeatCount" "repeatDur" "requiredExtensions"
                  "requiredFeatures" "specularConstant" "specularExponent" "spreadMethod" "startOffset"
                  "stdDeviation" "stitchTiles" "surfaceScale" "systemLanguage" "tableValues" "targetX"
                  "targetY" "textLength" "viewBox" "viewTarget" "xChannelSelector" "yChannelSelector"
                  "zoomAndPan"]]
    (string/ascii-lower n) n))
(def- foreign-attribute-namespaces
  {"xlink:actuate" "xlink" "xlink:arcrole" "xlink" "xlink:href" "xlink" "xlink:role" "xlink"
   "xlink:show" "xlink" "xlink:title" "xlink" "xlink:type" "xlink" "xml:lang" "xml" "xml:space" "xml"
   "xmlns" "xmlns" "xmlns:xlink" "xmlns"})
(def- breaks-foreign
  (set-of "b" "big" "blockquote" "body" "br" "center" "code" "dd" "div" "dl" "dt" "em" "embed" "h1" "h2"
          "h3" "h4" "h5" "h6" "head" "hr" "i" "img" "li" "listing" "menu" "meta" "nobr" "ol" "p" "pre"
          "ruby" "s" "small" "span" "strong" "strike" "sub" "sup" "table" "tt" "u" "ul" "var"))

# DOCTYPEs that put a page in quirks mode (HTML's list, lowercased).
(def- quirky-public-prefixes
  ["+//silmaril//dtd html pro v0r11 19970101//" "-//as//dtd html 3.0 aswedit + extensions//"
   "-//advasoft ltd//dtd html 3.0 aswedit + extensions//" "-//ietf//dtd html 2.0 level 1//"
   "-//ietf//dtd html 2.0 level 2//" "-//ietf//dtd html 2.0 strict level 1//"
   "-//ietf//dtd html 2.0 strict level 2//" "-//ietf//dtd html 2.0 strict//" "-//ietf//dtd html 2.0//"
   "-//ietf//dtd html 2.1e//" "-//ietf//dtd html 3.0//" "-//ietf//dtd html 3.2 final//"
   "-//ietf//dtd html 3.2//" "-//ietf//dtd html 3//" "-//ietf//dtd html level 0//"
   "-//ietf//dtd html level 1//" "-//ietf//dtd html level 2//" "-//ietf//dtd html level 3//"
   "-//ietf//dtd html strict level 0//" "-//ietf//dtd html strict level 1//"
   "-//ietf//dtd html strict level 2//" "-//ietf//dtd html strict level 3//" "-//ietf//dtd html strict//"
   "-//ietf//dtd html//" "-//metrius//dtd metrius presentational//"
   "-//microsoft//dtd internet explorer 2.0 html strict//" "-//microsoft//dtd internet explorer 2.0 html//"
   "-//microsoft//dtd internet explorer 2.0 tables//" "-//microsoft//dtd internet explorer 3.0 html strict//"
   "-//microsoft//dtd internet explorer 3.0 html//" "-//microsoft//dtd internet explorer 3.0 tables//"
   "-//netscape comm. corp.//dtd html//" "-//netscape comm. corp.//dtd strict html//"
   "-//o'reilly and associates//dtd html 2.0//" "-//o'reilly and associates//dtd html extended 1.0//"
   "-//o'reilly and associates//dtd html extended relaxed 1.0//"
   "-//sq//dtd html 2.0 hotmetal + extensions//"
   "-//softquad software//dtd hotmetal pro 6.0::19990601::extensions to html 4.0//"
   "-//softquad//dtd hotmetal pro 4.0::19971010::extensions to html 4.0//" "-//spyglass//dtd html 2.0 extended//"
   "-//sun microsystems corp.//dtd hotjava html//" "-//sun microsystems corp.//dtd hotjava strict html//"
   "-//w3c//dtd html 3 1995-03-24//" "-//w3c//dtd html 3.2 draft//" "-//w3c//dtd html 3.2 final//"
   "-//w3c//dtd html 3.2//" "-//w3c//dtd html 3.2s draft//" "-//w3c//dtd html 4.0 frameset//"
   "-//w3c//dtd html 4.0 transitional//" "-//w3c//dtd html experimental 19960712//"
   "-//w3c//dtd html experimental 970421//" "-//w3c//dtd w3 html//" "-//w3o//dtd w3 html 3.0//"
   "-//webtechs//dtd mozilla html 2.0//" "-//webtechs//dtd mozilla html//"])

# ------------------------------------------------------------------
# The tokenizer

(defn- lower-byte [c] (if (<= 65 c 90) (+ c 32) c))

(defn- tokenize
  ```Run HTML's tokenizer over `s` (line breaks already normalized), giving
  each token to `emit`: [:text s], [:null], [:comment s], [:doctype d],
  [:start name attrs self-closing] (attrs [[name value] ...] in order, a
  repeated name dropped), [:end name] or [:error] (a parse error that
  emits no token, which html5ever's tree builder still sees), then [:eof]. `emit` returns the
  tokenizer state the tree builder asks for after a start tag (:rcdata,
  :rawtext, :script, :plaintext) or nil; `foreign?` says whether the
  adjusted current node is foreign (CDATA sections are read there).```
  [s emit foreign?]
  (def n (length s))
  (var pos 0)
  (var state :data)
  (var last-start nil)
  (def text @"")
  (defn flush []
    (unless (empty? text)
      (emit [:text (string text)])
      (buffer/clear text)))
  (defn give [tok]
    (flush)
    (emit tok))
  (defn ws? [c] (and c (whitespace c)))
  # Read a tag at `pos` (just past `<` or `</`) whose name starts here:
  # [name attrs self-closing end-pos], or nil when the input ends inside it.
  (defn read-tag []
    (def name @"")
    (while (and (< pos n) (not (ws? (s pos))) (not= (s pos) 47) (not= (s pos) 62))
      (def c (s pos))
      (if (zero? c) (buffer/push name "\xEF\xBF\xBD") (buffer/push-byte name (lower-byte c)))
      (++ pos))
    (def attrs @[])
    (def seen @{})
    (var self-closing false)
    (var done false)
    (var eof false)
    (defn add [k v] (unless (seen k) (put seen k true) (array/push attrs [k v])))
    (while (not done)
      (while (ws? (get s pos)) (++ pos))
      (def c (get s pos))
      (cond
        (nil? c) (do (set eof true) (set done true))
        (= c 62) (do (++ pos) (set done true))
        (= c 47) (do (++ pos)
                   (if (= (get s pos) 62) (do (++ pos) (set self-closing true) (set done true))))
        (do
          # An attribute: its name (a leading `=` belongs to it), then its value.
          (def k @"")
          (buffer/push-byte k (lower-byte c))
          (++ pos)
          (while (and (< pos n) (not (ws? (s pos))) (not (index-of (s pos) [47 61 62])))
            (def c (s pos))
            (if (zero? c) (buffer/push k "\xEF\xBF\xBD") (buffer/push-byte k (lower-byte c)))
            (++ pos))
          (while (ws? (get s pos)) (++ pos))
          (if (not= (get s pos) 61)
            (add (string k) "")
            (do
              (++ pos)
              (while (ws? (get s pos)) (++ pos))
              (def q (get s pos))
              (def v @"")
              (defn value-char [stop?]
                (while (and (< pos n) (not (stop? (s pos))))
                  (def c (s pos))
                  (cond
                    (= c 38) (if-let [[t e] (char-ref s (inc pos) true)]
                               (do (buffer/push v t) (set pos e))
                               (do (buffer/push-byte v 38) (++ pos)))
                    (zero? c) (do (buffer/push v "\xEF\xBF\xBD") (++ pos))
                    (do (buffer/push-byte v c) (++ pos)))))
              (cond
                (or (= q 34) (= q 39))
                (do (++ pos) (value-char |(= $ q))
                  (if (< pos n) (++ pos) (set eof true)))
                (value-char |(or (ws? $) (= $ 62))))
              (add (string k) (string v)))))))
    (unless eof [(string name) attrs self-closing]))
  # An appropriate end tag (`</` and the last start tag's name, then a
  # delimiter) at `at`: whether raw text ends there.
  (defn end-tag-here? [at]
    (and last-start (= (get s (inc at)) 47)
         (let [m (length last-start) from (+ at 2)]
           (and (<= (+ from m) n)
                (= last-start (string/ascii-lower (string/slice s from (+ from m))))
                (let [d (get s (+ from m))] (or (ws? d) (= d 47) (= d 62)))))))
  (defn end-raw [at]
    (buffer/push text (string/replace-all "\0" "\xEF\xBF\xBD" (string/slice s pos at)))
    (set pos (+ at 2))
    (def tag (read-tag))
    (set state :data)
    (when tag (give [:end (tag 0)])))
  (defn comment-from [start]
    # `start` is just past `<!--`.
    (cond
      (= (get s start) 62) (do (set pos (inc start)) (give [:comment ""]))
      (and (= (get s start) 45) (= (get s (inc start)) 62)) (do (set pos (+ start 2)) (give [:comment ""]))
      (let [a (string/find "-->" s start)
            b (string/find "--!>" s start)
            end (if (and a b) (min a b) (or a b))]
        (if end
          (do (give [:comment (string/replace-all "\0" "\xEF\xBF\xBD" (string/slice s start end))])
            (set pos (+ end (if (= end a) 3 4))))
          (let [body (string/slice s start)
                body (cond (string/has-suffix? "--!" body) (string/slice body 0 -4)
                           (string/has-suffix? "--" body) (string/slice body 0 -3)
                           (string/has-suffix? "-" body) (string/slice body 0 -2)
                           body)]
            (give [:comment (string/replace-all "\0" "\xEF\xBF\xBD" body)])
            (set pos n))))))
  (defn bogus-comment [start]
    (def end (or (string/find ">" s start) n))
    (give [:comment (string/replace-all "\0" "\xEF\xBF\xBD" (string/slice s start end))])
    (set pos (min n (inc end))))
  (defn doctype [start]
    (var i start)
    (defn skip-ws [] (while (ws? (get s i)) (++ i)))
    (def d @{:force false})
    (skip-ws)
    (if (or (>= i n) (= (s i) 62))
      (do (put d :force true) (set pos (min n (inc i))))
      (do
        (def name @"")
        (while (and (< i n) (not (ws? (s i))) (not= (s i) 62))
          (buffer/push-byte name (lower-byte (s i))) (++ i))
        (put d :name (string/replace-all "\0" "\xEF\xBF\xBD" name))
        (skip-ws)
        (defn quoted [key]
          (skip-ws)
          (def q (get s i))
          (if (or (= q 34) (= q 39))
            (let [close (string/find (string/from-bytes q) s (inc i))
                  gt (string/find ">" s (inc i))
                  end (if (and gt (or (nil? close) (< gt close))) gt close)]
              (put d key (string/slice s (inc i) (or end n)))
              (if (and end (= end gt)) (do (put d :force true) (set i end)) (set i (if end (inc end) n)))
              true)
            (do (put d :force true) false)))
        (def kw (string/ascii-lower (string/slice s i (min n (+ i 6)))))
        (cond
          (or (>= i n) (= (s i) 62)) nil
          (= kw "public") (do (+= i 6) (when (quoted :public) (skip-ws)
                                         (when (index-of (get s i) [34 39]) (quoted :system))))
          (= kw "system") (do (+= i 6) (quoted :system))
          (put d :force true))
        (def end (or (string/find ">" s i) n))
        (when (>= end n) (put d :force true))
        (set pos (min n (inc end)))))
    (give [:doctype d]))
  (defn script-data []
    # Raw script text to its end tag, past `<!--` ... `-->` escapes as
    # HTML reads them (a `<script>` inside an escape hides `</script>`).
    (var mode :normal)
    (var at pos)
    (var done false)
    (while (not done)
      (def c (get s at))
      (cond
        (nil? c) (do (buffer/push text (string/replace-all "\0" "\xEF\xBF\xBD" (string/slice s pos n)))
                   (set pos n) (set done true))
        (= c 60)
        (cond
          (and (not= mode :double) (end-tag-here? at)) (do (end-raw at) (set done true))
          (and (= mode :normal) (= "<!--" (string/slice s at (min n (+ at 4)))))
          (do (set mode :escaped) (+= at 4)
            # `<!-->` and `<!--->` close the escape at once.
            (while (= (get s at) 45) (++ at))
            (when (= (get s at) 62) (set mode :normal) (++ at)))
          (and (not= mode :normal) (index-of (get s (inc at)) [47 115 83])
               (let [from (+ at (if (= (s (inc at)) 47) 2 1))]
                 (and (= "script" (string/ascii-lower (string/slice s from (min n (+ from 6)))))
                      (let [d (get s (+ from 6))] (or (ws? d) (= d 47) (= d 62))))))
          (do
            (set mode (if (= (s (inc at)) 47) :escaped :double))
            (+= at (if (= (s (inc at)) 47) 8 7)))
          (++ at))
        (and (= c 45) (not= mode :normal) (= "-->" (string/slice s at (min n (+ at 3)))))
        (do (set mode :normal) (+= at 3))
        (++ at))))
  (while (< pos n)
    (case state
      :data
      (let [at (or (peg/find '(set "<&\0") s pos) n)]
        (buffer/push text (string/slice s pos at))
        (set pos at)
        (when (< pos n)
          (def c (s pos))
          (cond
            (zero? c) (do (give [:null]) (++ pos))
            (= c 38) (if-let [[t e] (char-ref s (inc pos) false)]
                       (do (buffer/push text t) (set pos e))
                       (do (buffer/push-byte text 38) (++ pos)))
            # `<`
            (let [d (get s (inc pos))]
              (cond
                (nil? d) (do (buffer/push-byte text 60) (++ pos))
                (= d 33)
                (let [from (+ pos 2)]
                  (cond
                    (= "--" (string/slice s from (min n (+ from 2)))) (comment-from (+ from 2))
                    (= "doctype" (string/ascii-lower (string/slice s from (min n (+ from 7))))) (doctype (+ from 7))
                    (and (= "[CDATA[" (string/slice s from (min n (+ from 7)))) (foreign?))
                    (let [end (or (string/find "]]>" s (+ from 7)) n)]
                      (buffer/push text (string/slice s (+ from 7) end))
                      (set pos (min n (+ end 3))))
                    (bogus-comment from)))
                (= d 47)
                (let [e (get s (+ pos 2))]
                  (cond
                    (nil? e) (do (buffer/push text "</") (set pos n))
                    # `</>` is dropped; its parse error still ends a `pre`'s wait for a leading newline.
                    (= e 62) (do (+= pos 3) (give [:error]))
                    (or (<= 65 e 90) (<= 97 e 122))
                    (do (set pos (+ pos 2))
                      (when-let [tag (read-tag)] (give [:end (tag 0)])))
                    (bogus-comment (+ pos 2))))
                (or (<= 65 d 90) (<= 97 d 122))
                (do
                  (++ pos)
                  (when-let [[name attrs self-closing] (read-tag)]
                    (flush)
                    (set last-start name)
                    (when-let [next (emit [:start name attrs self-closing])] (set state next))))
                (= d 63) (bogus-comment (inc pos))
                (do (buffer/push-byte text 60) (++ pos)))))))
      :rcdata
      (let [at (or (peg/find '(set "<&\0") s pos) n)]
        (buffer/push text (string/slice s pos at))
        (set pos at)
        (when (< pos n)
          (def c (s pos))
          (cond
            (zero? c) (do (buffer/push text "\xEF\xBF\xBD") (++ pos))
            (= c 38) (if-let [[t e] (char-ref s (inc pos) false)]
                       (do (buffer/push text t) (set pos e))
                       (do (buffer/push-byte text 38) (++ pos)))
            (end-tag-here? pos) (end-raw pos)
            (do (buffer/push-byte text 60) (++ pos)))))
      :rawtext
      (let [at (or (peg/find '(set "<\0") s pos) n)]
        (buffer/push text (string/slice s pos at))
        (set pos at)
        (when (< pos n)
          (cond
            (zero? (s pos)) (do (buffer/push text "\xEF\xBF\xBD") (++ pos))
            (end-tag-here? pos) (end-raw pos)
            (do (buffer/push-byte text 60) (++ pos)))))
      :script (script-data)
      :plaintext (do (buffer/push text (string/replace-all "\0" "\xEF\xBF\xBD" (string/slice s pos))) (set pos n))))
  (give [:eof]))

# ------------------------------------------------------------------
# Tree construction

# Elements are numbered as they are created: the order of html5ever's
# node arena, which scraper's `Html::select` walks.
(var- created 0)

(defn- element [tag ns attrs]
  (++ created)
  (def el @{:tag tag :ns ns :attrs @{} :attr-order @[] :children @[] :created created})
  (each [k v] attrs (put (el :attrs) k v) (array/push (el :attr-order) k))
  (when (and (= tag "template") (nil? ns)) (put el :content @{:tag "#fragment" :children @[]}))
  el)

(defn- finish
  "Turn the text buffers under `node` into strings and drop the builder's links."
  [node]
  (put node :parent nil)
  (when-let [c (node :content)] (finish c))
  (when-let [kids (node :children)]
    (for i 0 (length kids)
      (def k (kids i))
      (if (buffer? k) (put kids i (string k)) (finish k))))
  node)

(defn parse
  ```The document html5ever builds from the HTML `html` (see the module's
  notes); with `fragment`, the fragment scraper's `Html::parse_fragment`
  builds: read in the context of a `body` element, one `html` element
  under the document holding what was read, and no comments (scraper's
  tree keeps none, so the text around one joins). Its html5ever (0.26)
  reads a `select` in the older select insertion modes, which ignore
  every tag but an option, an optgroup and what ends the select.```
  [html &named fragment]
  (def s (string/replace-all "\r" "\n" (string/replace-all "\r\n" "\n" html)))
  (def document @{:tag "#document" :children @[]})
  (def open @[])
  (def formatting @[])
  (def template-modes @[])
  (def pending-table-text @[])
  (var mode :initial)
  (var original-mode nil)
  (var head nil)
  (var form nil)
  (var quirks false)
  (var frameset-ok true)
  (var foster-parenting false)
  (var ignore-lf false)
  (var raw-state nil)

  (defn html? [el name] (and el (nil? (el :ns)) (= (el :tag) name)))
  (defn in-set? [el tags] (and el (nil? (el :ns)) (truthy? (tags (el :tag)))))
  (defn mathml-text-point? [el] (and (= (el :ns) "math") (index-of (el :tag) ["mi" "mo" "mn" "ms" "mtext"])))
  (defn svg-html-point? [el] (and (= (el :ns) "svg") (index-of (el :tag) ["foreignObject" "desc" "title"])))
  (defn current [] (last open))
  # html5ever's special elements are HTML's only (the spec adds MathML's
  # and SVG's integration points).
  (defn special? [el] (in-set? el special))
  (defn scope-boundary? [el scope]
    (or (in-set? el scope)
        (and (not= scope table-scope) (or (mathml-text-point? el) (svg-html-point? el)))))
  (defn in-scope? [pred scope]
    (var found nil)
    (var i (dec (length open)))
    (while (and (nil? found) (>= i 0))
      (def el (open i))
      (cond (pred el) (set found true)
            (scope-boundary? el scope) (set found false))
      (-- i))
    (truthy? found))
  (defn named-in-scope? [name scope] (in-scope? |(html? $ name) scope))
  # The fragment parse's select scope: every element but an option and an
  # optgroup bounds it.
  (defn select-in-scope? [] (html? (find |(not (in-set? $ (set-of "option" "optgroup"))) (reverse open)) "select"))
  (defn in-open? [name] (some |(html? $ name) open))

  # Inserting nodes
  (defn children-of [el] (if-let [c (el :content)] (c :children) (el :children)))
  (defn place
    "Where a node goes now: [parent index-or-nil] (nil: at the end)."
    [&opt target]
    (def target (or target (current)))
    (if (not (and foster-parenting (in-set? target foster-targets)))
      [(or (target :content) target) nil]
      (do
        (var at nil)
        (var i (dec (length open)))
        (while (and (nil? at) (>= i 0))
          (def el (open i))
          (cond
            (html? el "template") (set at [(el :content) nil])
            (html? el "table")
            (set at (if-let [p (el :parent)]
                      [p (index-of el (children-of p))]
                      [(open (dec i)) nil])))
          (-- i))
        (or at [(open 0) nil]))))
  (defn insert-node [node [parent index]]
    (def kids (children-of parent))
    (if (bytes? node)
      (let [before (if index (get kids (dec index)) (last kids))]
        (if (buffer? before)
          (buffer/push before node)
          (if index (array/insert kids index (buffer node)) (array/push kids (buffer node)))))
      (do
        (when (table? node) (put node :parent parent))
        (if index (array/insert kids index node) (array/push kids node)))))
  (defn detach [node]
    (when-let [p (node :parent)]
      (def kids (children-of p))
      (when-let [i (index-of node kids)] (array/remove kids i))
      (put node :parent nil)))
  (defn insert-element [tag attrs &named ns no-push]
    (def el (element tag ns attrs))
    (def at (place))
    # Past the depth bound an element's content goes to the open element
    # that holds it: the element is not kept open.
    (insert-node el at)
    (unless no-push (if (< (length open) max-depth) (array/push open el)))
    el)
  (defn pop-open [] (array/pop open))
  (defn insert-text [t] (unless (empty? t) (insert-node t (place))))
  (defn insert-comment [t &opt target]
    (def c @{:tag "#comment" :text t})
    (cond fragment nil
          target (insert-node c [target nil])
          (insert-node c (place))))

  # The stack and the active formatting elements
  (defn pop-until [pred]
    (var n 0)
    (var done false)
    (while (and (not done) (not (empty? open)))
      (++ n)
      (when (pred (pop-open)) (set done true)))
    n)
  (defn pop-until-named [name] (pop-until |(html? $ name)))
  (defn pop-until-current [tags] (while (not (in-set? (current) tags)) (pop-open)))
  (defn implied-ends [tags &opt except]
    (while (and (in-set? (current) tags) (not (html? (current) except))) (pop-open)))
  (defn remove-open [el] (when-let [i (find-index |(= $ el) (reverse open))] (array/remove open (- (length open) i 1))))
  (defn formatting-index [el] (find-index |(= (get $ :el) el) formatting))
  (defn clear-to-marker []
    (var done false)
    (while (and (not done) (not (empty? formatting)))
      (when (= :marker (array/pop formatting)) (set done true))))
  (defn reconstruct []
    (def lastf (last formatting))
    (unless (or (nil? lastf) (= lastf :marker) (index-of (lastf :el) open))
      (var i (dec (length formatting)))
      (while (and (> i 0)
                  (let [e (formatting (dec i))] (not (or (= e :marker) (index-of (e :el) open)))))
        (-- i))
      (while (< i (length formatting))
        (def entry (formatting i))
        (def el (insert-element (entry :tag) (entry :attrs)))
        (put formatting i @{:el el :tag (entry :tag) :attrs (entry :attrs)})
        (++ i))))
  (defn push-formatting [tag attrs]
    # Noah's Ark: at most three of the same element after the last marker.
    (def key [tag (sort (map |(string ($ 0) "=" ($ 1)) attrs))])
    (var first-match nil)
    (var matches 0)
    (var i (dec (length formatting)))
    (while (and (>= i 0) (not= (formatting i) :marker))
      (def e (formatting i))
      (when (deep= key [(e :tag) (sort (map |(string ($ 0) "=" ($ 1)) (e :attrs)))])
        (set first-match i) (++ matches))
      (-- i))
    (when (>= matches 3) (array/remove formatting first-match))
    (def el (insert-element tag attrs))
    (array/push formatting @{:el el :tag tag :attrs attrs})
    el)

  (var step nil)
  (var any-other-end-tag nil)
  (defn close-p []
    (implied-ends (tabseq [[k v] :pairs cursory-implied-end :when (not= k "p")] k v))
    (pop-until-named "p"))
  (defn close-p-in-button-scope [] (when (named-in-scope? "p" button-scope) (close-p)))
  (set any-other-end-tag
       (fn [name]
         (var i (dec (length open)))
         (var done false)
         (while (and (not done) (>= i 0))
           (def el (open i))
           (cond
             (html? el name) (do (implied-ends cursory-implied-end name) (array/remove open i (- (length open) i))
                               (set done true))
             (special? el) (set done true))
           (-- i))))
  (defn adoption-agency [subject]
    (if (and (html? (current) subject) (nil? (formatting-index (current))))
      (pop-open)
      (do
        (var outer 0)
        (var done false)
        (while (and (not done) (< outer 8))
          (++ outer)
          # The last formatting element named `subject` after the last marker.
          (var fi nil)
          (var i (dec (length formatting)))
          (while (and (nil? fi) (>= i 0) (not= (formatting i) :marker))
            (when (= ((formatting i) :tag) subject) (set fi i))
            (-- i))
          (cond
            (nil? fi) (do (any-other-end-tag subject) (set done true))
            (nil? (index-of ((formatting fi) :el) open)) (do (array/remove formatting fi) (set done true))
            (not (in-scope? |(= $ ((formatting fi) :el)) default-scope)) (set done true)
            (let [entry (formatting fi)
                  fmt (entry :el)
                  si (index-of fmt open)
                  fb-index (find-index special? (slice open si))]
              (if (nil? fb-index)
                (do (array/remove open si (- (length open) si)) (array/remove formatting fi) (set done true))
                (let [fb-index (+ si fb-index)
                      furthest (open fb-index)
                      common (open (dec si))]
                  (var bookmark [:replace fmt])
                  (var node-index fb-index)
                  (var last-node furthest)
                  (var inner 0)
                  (var inner-done false)
                  (while (not inner-done)
                    (++ inner)
                    (-- node-index)
                    (def node (open node-index))
                    (cond
                      (= node fmt) (set inner-done true)
                      (> inner 3)
                      (do (when-let [p (formatting-index node)] (array/remove formatting p))
                        (array/remove open node-index))
                      (nil? (formatting-index node)) (array/remove open node-index)
                      (let [p (formatting-index node)
                            e (formatting p)
                            new (element (e :tag) nil (e :attrs))]
                        (put open node-index new)
                        (put formatting p @{:el new :tag (e :tag) :attrs (e :attrs)})
                        (when (= last-node furthest) (set bookmark [:after new]))
                        (detach last-node)
                        (insert-node last-node [new nil])
                        (set last-node new))))
                  (detach last-node)
                  (insert-node last-node (place common))
                  (def new (element (entry :tag) nil (entry :attrs)))
                  (each c (furthest :children) (when (table? c) (put c :parent new)))
                  (put new :children (furthest :children))
                  (put furthest :children @[])
                  (insert-node new [furthest nil])
                  (def new-entry @{:el new :tag (entry :tag) :attrs (entry :attrs)})
                  (case (bookmark 0)
                    :replace (put formatting (formatting-index (bookmark 1)) new-entry)
                    :after (do (array/insert formatting (inc (formatting-index (bookmark 1))) new-entry)
                             (array/remove formatting (formatting-index fmt))))
                  (remove-open fmt)
                  (array/insert open (inc (index-of furthest open)) new)))))))))

  (defn reset-mode []
    (var result nil)
    (var i (dec (length open)))
    (while (and (nil? result) (>= i 0))
      (def el (open i))
      (def last? (zero? i))
      (when (nil? (el :ns))
        (set result
             (case (if (and last? fragment) "body" (el :tag))
               "select" (when fragment
                          (var m nil)
                          (loop [j :down-to [(dec i) 0] :while (nil? m)]
                            (cond (html? (open j) "template") (set m :in-select)
                                  (html? (open j) "table") (set m :in-select-in-table)))
                          (or m :in-select))
               "td" (unless last? :in-cell) "th" (unless last? :in-cell)
               "tr" :in-row "tbody" :in-table-body "thead" :in-table-body "tfoot" :in-table-body
               "caption" :in-caption "colgroup" :in-column-group "table" :in-table
               "template" (last template-modes)
               "head" (unless last? :in-head)
               "body" :in-body "frameset" :in-frameset
               "html" (if head :after-head :before-head)
               nil)))
      (-- i))
    (or result :in-body))
  (defn raw [tag attrs kind]
    (insert-element tag attrs)
    (set original-mode mode)
    (set mode :text)
    (set raw-state kind))
  (defn close-cell []
    (implied-ends cursory-implied-end)
    (pop-until |(in-set? $ (set-of "td" "th")))
    (clear-to-marker))
  (defn hidden-input? [attrs] (some |(and (= ($ 0) "type") (= (string/ascii-lower ($ 1)) "hidden")) attrs))
  (defn add-missing-attrs [el attrs]
    (when el
      (each [k v] attrs
        (unless (get-in el [:attrs k]) (put (el :attrs) k v) (array/push (el :attr-order) k)))))
  (defn split-ws
    "Text `t` as [leading whitespace, the rest]."
    [t]
    (var i 0)
    (while (and (< i (length t)) (whitespace (t i))) (++ i))
    [(string/slice t 0 i) (string/slice t i)])
  (defn blank? [t] (all whitespace t))
  (defn foster [tok]
    (set foster-parenting true)
    (def r (step :in-body tok))
    (set foster-parenting false)
    r)

  (defn in-body [tok]
    (def [kind name attrs self-closing] tok)
    (case kind
      :null nil
      :text (do (reconstruct) (unless (blank? name) (set frameset-ok false)) (insert-text name))
      :comment (insert-comment name)
      :eof (if (empty? template-modes) :stop (step :in-template tok))
      :start
      (cond
        (= name "html") (unless (in-open? "template") (add-missing-attrs (open 0) attrs))
        (index-of name ["base" "basefont" "bgsound" "link" "meta" "noframes" "script" "style" "template" "title"])
        (step :in-head tok)
        (= name "body")
        (let [body (get open 1)]
          (when (and (html? body "body") (not= 1 (length open)) (not (in-open? "template")))
            (set frameset-ok false)
            (add-missing-attrs body attrs)))
        (= name "frameset")
        (let [body (get open 1)]
          (when (and frameset-ok (html? body "body"))
            (detach body)
            (array/remove open 1 (dec (length open)))
            (insert-element name attrs)
            (set mode :in-frameset)))
        (index-of name ["address" "article" "aside" "blockquote" "center" "details" "dialog" "dir" "div" "dl"
                        "fieldset" "figcaption" "figure" "footer" "header" "hgroup" "main" "nav" "ol" "p"
                        "search" "section" "summary" "ul" "menu"])
        (do (close-p-in-button-scope) (insert-element name attrs))
        (headings name)
        (do (close-p-in-button-scope) (when (in-set? (current) headings) (pop-open)) (insert-element name attrs))
        (index-of name ["pre" "listing"])
        (do (close-p-in-button-scope) (insert-element name attrs) (set ignore-lf true) (set frameset-ok false))
        (= name "form")
        (unless (and form (not (in-open? "template")))
          (close-p-in-button-scope)
          (def el (insert-element name attrs))
          (unless (in-open? "template") (set form el)))
        (index-of name ["li" "dd" "dt"])
        (do
          (set frameset-ok false)
          (def closes (if (= name "li") ["li"] ["dd" "dt"]))
          (var to-close nil)
          (var i (dec (length open)))
          (while (and (nil? to-close) (>= i 0))
            (def el (open i))
            (cond
              (and (nil? (el :ns)) (index-of (el :tag) closes)) (set to-close (el :tag))
              (and (special? el) (not (in-set? el (set-of "address" "div" "p")))) (set i -1))
            (-- i))
          (when to-close (implied-ends cursory-implied-end to-close) (pop-until-named to-close))
          (close-p-in-button-scope)
          (insert-element name attrs))
        (= name "plaintext")
        (do (close-p-in-button-scope) (insert-element name attrs) :plaintext)
        (= name "button")
        (do
          (when (named-in-scope? "button" default-scope)
            (implied-ends cursory-implied-end)
            (pop-until-named "button"))
          (reconstruct) (insert-element name attrs) (set frameset-ok false))
        (= name "a")
        (do
          (var a nil)
          (var i (dec (length formatting)))
          (while (and (nil? a) (>= i 0) (not= (formatting i) :marker))
            (when (= ((formatting i) :tag) "a") (set a ((formatting i) :el)))
            (-- i))
          (when a
            (adoption-agency "a")
            (when-let [p (formatting-index a)] (array/remove formatting p))
            (remove-open a))
          (reconstruct) (push-formatting name attrs))
        (formatting-tags name) (do (reconstruct) (push-formatting name attrs))
        (= name "nobr")
        (do (reconstruct)
          (when (named-in-scope? "nobr" default-scope) (adoption-agency "nobr") (reconstruct))
          (push-formatting name attrs))
        (index-of name ["applet" "marquee" "object"])
        (do (reconstruct) (insert-element name attrs) (array/push formatting :marker) (set frameset-ok false))
        (= name "table")
        (do (unless quirks (close-p-in-button-scope))
          (insert-element name attrs) (set frameset-ok false) (set mode :in-table))
        (index-of name ["area" "br" "embed" "img" "keygen" "wbr"])
        (do (reconstruct) (insert-element name attrs :no-push true) (set frameset-ok false))
        (= name "input")
        (do
          (when (and (not fragment) (named-in-scope? "select" default-scope)) (pop-until-named "select"))
          (reconstruct) (insert-element name attrs :no-push true)
          (unless (hidden-input? attrs) (set frameset-ok false)))
        (index-of name ["param" "source" "track"]) (insert-element name attrs :no-push true)
        (= name "hr")
        (do (close-p-in-button-scope)
          (when (and (not fragment) (named-in-scope? "select" default-scope)) (implied-ends cursory-implied-end))
          (insert-element name attrs :no-push true) (set frameset-ok false))
        (= name "image") (in-body [:start "img" attrs self-closing])
        (= name "textarea") (do (set ignore-lf true) (set frameset-ok false) (raw name attrs :rcdata) :rcdata)
        (= name "xmp")
        (do (close-p-in-button-scope) (reconstruct) (set frameset-ok false) (raw name attrs :rawtext) :rawtext)
        (= name "iframe") (do (set frameset-ok false) (raw name attrs :rawtext) :rawtext)
        (index-of name ["noembed" "noscript"]) (do (raw name attrs :rawtext) :rawtext)
        (and fragment (= name "select"))
        (do (reconstruct) (insert-element name attrs) (set frameset-ok false)
          (set mode (if (index-of mode [:in-table :in-caption :in-table-body :in-row :in-cell])
                      :in-select-in-table :in-select)))
        (= name "select")
        (if (named-in-scope? "select" default-scope)
          (pop-until-named "select")
          (do (reconstruct) (insert-element name attrs) (set frameset-ok false)))
        (index-of name ["option" "optgroup"])
        (do
          (if (and (not fragment) (named-in-scope? "select" default-scope))
            (if (= name "option") (implied-ends cursory-implied-end "optgroup") (implied-ends cursory-implied-end))
            (when (html? (current) "option") (pop-open)))
          (reconstruct) (insert-element name attrs))
        (index-of name ["rb" "rtc"])
        (do (when (named-in-scope? "ruby" default-scope) (implied-ends cursory-implied-end))
          (insert-element name attrs))
        (index-of name ["rp" "rt"])
        (do (when (named-in-scope? "ruby" default-scope) (implied-ends cursory-implied-end "rtc"))
          (insert-element name attrs))
        (index-of name ["math" "svg"])
        (let [ns name]
          (reconstruct)
          (def attrs (map (fn [[k v]] [(if (= ns "svg") (get svg-attribute-names k k) (if (= k "definitionurl") "definitionURL" k)) v]) attrs))
          (def el (insert-element name attrs :ns ns :no-push self-closing))
          (each [k] attrs (when-let [a (foreign-attribute-namespaces k)] (put-in el [:attr-ns k] a))))
        (index-of name ["caption" "col" "colgroup" "frame" "head" "tbody" "td" "tfoot" "th" "thead" "tr"]) nil
        (do (reconstruct) (insert-element name attrs)))
      :end
      (cond
        (= name "template") (step :in-head tok)
        (= name "body") (when (named-in-scope? "body" default-scope) (set mode :after-body))
        (= name "html") (when (named-in-scope? "body" default-scope) [:reprocess :after-body])
        (index-of name ["address" "article" "aside" "blockquote" "button" "center" "details" "dialog" "dir"
                        "div" "dl" "fieldset" "figcaption" "figure" "footer" "header" "hgroup" "listing"
                        "main" "menu" "nav" "ol" "pre" "search" "section" "select" "summary" "ul"])
        (when (named-in-scope? name default-scope)
          (implied-ends cursory-implied-end) (pop-until-named name))
        (= name "form")
        (if (not (in-open? "template"))
          (let [node form]
            (set form nil)
            (when (and node (in-scope? |(= $ node) default-scope))
              (implied-ends cursory-implied-end)
              (remove-open node)))
          (when (named-in-scope? "form" default-scope)
            (implied-ends cursory-implied-end) (pop-until-named "form")))
        (= name "p")
        (do (unless (named-in-scope? "p" button-scope) (insert-element "p" [])) (close-p))
        (= name "li")
        (when (named-in-scope? "li" list-item-scope) (implied-ends cursory-implied-end name) (pop-until-named name))
        (index-of name ["dd" "dt"])
        (when (named-in-scope? name default-scope) (implied-ends cursory-implied-end name) (pop-until-named name))
        (headings name)
        (when (in-scope? |(in-set? $ headings) default-scope)
          (implied-ends cursory-implied-end) (pop-until |(in-set? $ headings)))
        (or (= name "a") (formatting-tags name) (= name "nobr")) (adoption-agency name)
        (index-of name ["applet" "marquee" "object"])
        (when (named-in-scope? name default-scope)
          (implied-ends cursory-implied-end) (pop-until-named name) (clear-to-marker))
        (= name "br") (in-body [:start "br" [] false])
        (any-other-end-tag name))))

  (defn in-head [tok]
    (def [kind name attrs] tok)
    (defn otherwise [] (pop-open) [:reprocess :after-head])
    (case kind
      :text (let [[ws rest] (split-ws name)]
              (insert-text ws)
              (unless (empty? rest) (pop-open) [:reprocess :after-head [:text rest]]))
      :comment (insert-comment name)
      :start
      (cond
        (= name "html") (in-body tok)
        (index-of name ["base" "basefont" "bgsound" "link" "meta"]) (insert-element name attrs :no-push true)
        (= name "title") (do (raw name attrs :rcdata) :rcdata)
        (index-of name ["noframes" "style" "noscript"]) (do (raw name attrs :rawtext) :rawtext)
        (= name "script") (do (raw name attrs :script) :script)
        (= name "template")
        (do (insert-element name attrs) (array/push formatting :marker) (set frameset-ok false)
          (set mode :in-template) (array/push template-modes :in-template))
        (= name "head") nil
        (otherwise))
      :end
      (cond
        (= name "head") (do (pop-open) (set mode :after-head))
        (index-of name ["body" "html" "br"]) (otherwise)
        (= name "template")
        (when (in-open? "template")
          (implied-ends thorough-implied-end)
          (pop-until-named "template")
          (clear-to-marker)
          (array/pop template-modes)
          (set mode (reset-mode))))
      (otherwise)))

  (defn in-table [tok]
    (def [kind name attrs] tok)
    (case kind
      :null (if (in-set? (current) foster-targets) (do (set original-mode mode) [:reprocess :in-table-text]) (foster tok))
      :text (if (in-set? (current) foster-targets) (do (set original-mode mode) [:reprocess :in-table-text]) (foster tok))
      :comment (insert-comment name)
      :eof (in-body tok)
      :start
      (cond
        (= name "caption")
        (do (pop-until-current table-scope) (array/push formatting :marker) (insert-element name attrs)
          (set mode :in-caption))
        (= name "colgroup") (do (pop-until-current table-scope) (insert-element name attrs) (set mode :in-column-group))
        (= name "col") (do (pop-until-current table-scope) (insert-element "colgroup" []) [:reprocess :in-column-group])
        (index-of name ["tbody" "tfoot" "thead"])
        (do (pop-until-current table-scope) (insert-element name attrs) (set mode :in-table-body))
        (index-of name ["td" "th" "tr"])
        (do (pop-until-current table-scope) (insert-element "tbody" []) [:reprocess :in-table-body])
        (= name "table")
        (when (named-in-scope? "table" table-scope) (pop-until-named "table") [:reprocess (reset-mode)])
        (index-of name ["style" "script" "template"]) (in-head tok)
        (= name "input") (if (hidden-input? attrs) (insert-element name attrs :no-push true) (foster tok))
        (= name "form")
        (unless (or (in-open? "template") form) (set form (insert-element name attrs :no-push true)))
        (foster tok))
      :end
      (cond
        (= name "table") (when (named-in-scope? "table" table-scope) (pop-until-named "table") (set mode (reset-mode)))
        (index-of name ["body" "caption" "col" "colgroup" "html" "tbody" "td" "tfoot" "th" "thead" "tr"]) nil
        (= name "template") (in-head tok)
        (foster tok))))

  (set step
       (fn [m tok]
         (def [kind name attrs self-closing] tok)
         (case m
           :initial
           (case kind
             :text (let [[_ rest] (split-ws name)] (unless (empty? rest) (set quirks true) [:reprocess :before-html [:text rest]]))
             :comment (insert-comment name document)
             (do (set quirks true) [:reprocess :before-html]))
           :before-html
           (do
             (defn root [attrs]
               (def el (element "html" nil attrs))
               (insert-node el [document nil])
               (array/push open el))
             (case kind
               :comment (insert-comment name document)
               :text (let [[_ rest] (split-ws name)] (unless (empty? rest) (root []) [:reprocess :before-head [:text rest]]))
               :start (if (= name "html") (do (root attrs) (set mode :before-head)) (do (root []) [:reprocess :before-head]))
               :end (when (index-of name ["head" "body" "html" "br"]) (root []) [:reprocess :before-head])
               (do (root []) [:reprocess :before-head])))
           :before-head
           (do
             (defn otherwise [] (set head (insert-element "head" [])) [:reprocess :in-head])
             (case kind
               :text (let [[_ rest] (split-ws name)] (unless (empty? rest) (set head (insert-element "head" [])) [:reprocess :in-head [:text rest]]))
               :comment (insert-comment name)
               :start (cond (= name "html") (in-body tok)
                            (= name "head") (do (set head (insert-element name attrs)) (set mode :in-head))
                            (otherwise))
               :end (when (index-of name ["head" "body" "html" "br"]) (otherwise))
               (otherwise)))
           :in-head (in-head tok)
           :after-head
           (do
             (defn otherwise [] (insert-element "body" []) [:reprocess :in-body])
             (case kind
               :text (let [[ws rest] (split-ws name)]
                       (insert-text ws)
                       (unless (empty? rest) (insert-element "body" []) [:reprocess :in-body [:text rest]]))
               :comment (insert-comment name)
               :start
               (cond
                 (= name "html") (in-body tok)
                 (= name "body") (do (insert-element name attrs) (set frameset-ok false) (set mode :in-body))
                 (= name "frameset") (do (insert-element name attrs) (set mode :in-frameset))
                 (index-of name ["base" "basefont" "bgsound" "link" "meta" "noframes" "script" "style" "template" "title"])
                 (do (array/push open head)
                   (def r (in-head tok))
                   (remove-open head)
                   r)
                 (= name "head") nil
                 (otherwise))
               :end (cond (= name "template") (in-head tok)
                          (index-of name ["body" "html" "br"]) (otherwise))
               (otherwise)))
           :in-body (in-body tok)
           :text
           (case kind
             :text (insert-text name)
             :eof (do (pop-open) [:reprocess original-mode])
             :end (do (pop-open) (set mode original-mode) nil))
           :in-table (in-table tok)
           # The select modes of the fragment parse (html5ever 0.26).
           :in-select-in-table
           (cond
             (and (= kind :start) (index-of name ["caption" "table" "tbody" "tfoot" "thead" "tr" "td" "th"]))
             (do (pop-until-named "select") [:reprocess (reset-mode)])
             (and (= kind :end) (index-of name ["caption" "table" "tbody" "tfoot" "thead" "tr" "td" "th"]))
             (when (named-in-scope? name table-scope) (pop-until-named "select") [:reprocess (reset-mode)])
             [:reprocess :in-select])
           :in-select
           (case kind
             :text (insert-text name)
             :comment (insert-comment name)
             :eof (in-body tok)
             :start
             (cond
               (= name "html") (in-body tok)
               (= name "option") (do (when (html? (current) "option") (pop-open)) (insert-element name attrs) nil)
               (= name "optgroup")
               (do (when (html? (current) "option") (pop-open))
                 (when (html? (current) "optgroup") (pop-open))
                 (insert-element name attrs) nil)
               (= name "select")
               (when (select-in-scope?) (pop-until-named "select") (set mode (reset-mode)) nil)
               (index-of name ["input" "keygen" "textarea"])
               (when (select-in-scope?) (pop-until-named "select") [:reprocess (reset-mode)])
               (index-of name ["script" "template"]) (in-head tok))
             :end
             (cond
               (= name "optgroup")
               (do (when (and (html? (current) "option") (html? (get open (- (length open) 2)) "optgroup")) (pop-open))
                 (when (html? (current) "optgroup") (pop-open)) nil)
               (= name "option") (do (when (html? (current) "option") (pop-open)) nil)
               (= name "select")
               (when (select-in-scope?) (pop-until-named "select") (set mode (reset-mode)) nil)
               (= name "template") (in-head tok)))
           :in-table-text
           (case kind
             :null nil
             :text (array/push pending-table-text name)
             (do
               (def text (string/join pending-table-text))
               (array/clear pending-table-text)
               (if (blank? text) (insert-text text) (foster [:text text]))
               [:reprocess original-mode]))
           :in-caption
           (cond
             (or (and (= kind :start) (index-of name ["caption" "col" "colgroup" "tbody" "td" "tfoot" "th" "thead" "tr"]))
                 (and (= kind :end) (index-of name ["table" "caption"])))
             (when (named-in-scope? "caption" table-scope)
               (implied-ends cursory-implied-end) (pop-until-named "caption") (clear-to-marker)
               (if (and (= kind :end) (= name "caption")) (set mode :in-table) [:reprocess :in-table]))
             (and (= kind :end) (index-of name ["body" "col" "colgroup" "html" "tbody" "td" "tfoot" "th" "thead" "tr"])) nil
             (in-body tok))
           :in-column-group
           (case kind
             :text (let [[ws rest] (split-ws name)]
                     (insert-text ws)
                     (unless (empty? rest)
                       (if (html? (current) "colgroup")
                         (do (pop-open) [:reprocess :in-table [:text rest]])
                         # Each character apart: the rest's whitespace stays.
                         (insert-text (string/join (map string/from-bytes (filter whitespace rest)))))))
             :comment (insert-comment name)
             :eof (in-body tok)
             (cond
               (and (= kind :start) (= name "html")) (in-body tok)
               (and (= kind :start) (= name "col")) (insert-element name attrs :no-push true)
               (and (= kind :end) (= name "colgroup")) (when (html? (current) "colgroup") (pop-open) (set mode :in-table))
               (and (= kind :end) (= name "col")) nil
               (= name "template") (in-head tok)
               (when (html? (current) "colgroup") (pop-open) [:reprocess :in-table])))
           :in-table-body
           (cond
             (and (= kind :start) (= name "tr"))
             (do (pop-until-current table-body-context) (insert-element name attrs) (set mode :in-row))
             (and (= kind :start) (index-of name ["th" "td"]))
             (do (pop-until-current table-body-context) (insert-element "tr" []) [:reprocess :in-row])
             (and (= kind :end) (index-of name ["tbody" "tfoot" "thead"]))
             (when (named-in-scope? name table-scope)
               (pop-until-current table-body-context) (pop-open) (set mode :in-table))
             (or (and (= kind :start) (index-of name ["caption" "col" "colgroup" "tbody" "tfoot" "thead"]))
                 (and (= kind :end) (= name "table")))
             (when (in-scope? |(in-set? $ (set-of "table" "tbody" "tfoot")) table-scope)
               (pop-until-current table-body-context) (pop-open) [:reprocess :in-table])
             (and (= kind :end) (index-of name ["body" "caption" "col" "colgroup" "html" "td" "th" "tr"])) nil
             (in-table tok))
           :in-row
           (cond
             (and (= kind :start) (index-of name ["th" "td"]))
             (do (pop-until-current table-row-context) (insert-element name attrs) (set mode :in-cell)
               (array/push formatting :marker))
             (and (= kind :end) (= name "tr"))
             (when (named-in-scope? "tr" table-scope)
               (pop-until-current table-row-context) (pop-open) (set mode :in-table-body))
             (or (and (= kind :start) (index-of name ["caption" "col" "colgroup" "tbody" "tfoot" "thead" "tr"]))
                 (and (= kind :end) (= name "table")))
             (when (named-in-scope? "tr" table-scope)
               (pop-until-current table-row-context) (pop-open) [:reprocess :in-table-body])
             (and (= kind :end) (index-of name ["tbody" "tfoot" "thead"]))
             (when (and (named-in-scope? name table-scope) (named-in-scope? "tr" table-scope))
               (pop-until-current table-row-context) (pop-open) [:reprocess :in-table-body])
             (and (= kind :end) (index-of name ["body" "caption" "col" "colgroup" "html" "td" "th"])) nil
             (in-table tok))
           :in-cell
           (cond
             (and (= kind :end) (index-of name ["td" "th"]))
             (when (named-in-scope? name table-scope)
               (implied-ends cursory-implied-end) (pop-until-named name) (clear-to-marker) (set mode :in-row))
             (and (= kind :start) (index-of name ["caption" "col" "colgroup" "tbody" "td" "tfoot" "th" "thead" "tr"]))
             (when (in-scope? |(in-set? $ (set-of "td" "th")) table-scope) (close-cell) [:reprocess :in-row])
             (and (= kind :end) (index-of name ["body" "caption" "col" "colgroup" "html"])) nil
             (and (= kind :end) (index-of name ["table" "tbody" "tfoot" "thead" "tr"]))
             (when (named-in-scope? name table-scope) (close-cell) [:reprocess :in-row])
             (in-body tok))
           :in-template
           (case kind
             :text (in-body tok)
             :null (in-body tok)
             :comment (in-body tok)
             :eof (if (not (in-open? "template"))
                    :stop
                    (do (pop-until-named "template") (clear-to-marker) (array/pop template-modes)
                      (set mode (reset-mode)) [:reprocess (reset-mode)]))
             :start
             (do
               (defn switch [m] (array/pop template-modes) (array/push template-modes m) [:reprocess m])
               (cond
                 (index-of name ["base" "basefont" "bgsound" "link" "meta" "noframes" "script" "style" "template" "title"])
                 (in-head tok)
                 (index-of name ["caption" "colgroup" "tbody" "tfoot" "thead"]) (switch :in-table)
                 (= name "col") (switch :in-column-group)
                 (= name "tr") (switch :in-table-body)
                 (index-of name ["td" "th"]) (switch :in-row)
                 (switch :in-body)))
             :end (when (= name "template") (in-head tok)))
           :after-body
           (case kind
             :text (let [[ws rest] (split-ws name)]
                     (in-body [:text ws])
                     (unless (empty? rest) [:reprocess :in-body [:text rest]]))
             :comment (insert-comment name (open 0))
             :eof :stop
             (cond
               (and (= kind :start) (= name "html")) (in-body tok)
               (and (= kind :end) (= name "html")) (set mode :after-after-body)
               [:reprocess :in-body]))
           :in-frameset
           (case kind
             :text (insert-text (string/join (map string/from-bytes (filter whitespace name))))
             :comment (insert-comment name)
             :eof :stop
             (cond
               (and (= kind :start) (= name "html")) (in-body tok)
               (and (= kind :start) (= name "frameset")) (insert-element name attrs)
               (and (= kind :end) (= name "frameset"))
               (when (> (length open) 1)
                 (pop-open)
                 (unless (html? (current) "frameset") (set mode :after-frameset)))
               (and (= kind :start) (= name "frame")) (insert-element name attrs :no-push true)
               (and (= kind :start) (= name "noframes")) (in-head tok)))
           :after-frameset
           (case kind
             :text (insert-text (string/join (map string/from-bytes (filter whitespace name))))
             :comment (insert-comment name)
             :eof :stop
             (cond
               (and (= kind :start) (= name "html")) (in-body tok)
               (and (= kind :end) (= name "html")) (set mode :after-after-frameset)
               (and (= kind :start) (= name "noframes")) (in-head tok)))
           :after-after-body
           (case kind
             :text (let [[ws rest] (split-ws name)]
                     (in-body [:text ws])
                     (unless (empty? rest) [:reprocess :in-body [:text rest]]))
             :comment (insert-comment name document)
             :eof :stop
             (if (and (= kind :start) (= name "html")) (in-body tok) [:reprocess :in-body]))
           :after-after-frameset
           (case kind
             :text (in-body [:text (string/join (map string/from-bytes (filter whitespace name)))])
             :comment (insert-comment name document)
             :eof :stop
             (cond
               (and (= kind :start) (= name "html")) (in-body tok)
               (and (= kind :start) (= name "noframes")) (in-head tok))))))

  (defn adjusted-current [] (current))
  (defn foreign-token?
    "Whether `tok` goes to the rules for foreign content."
    [tok]
    (def [kind name attrs] tok)
    (def el (adjusted-current))
    (cond
      (or (= kind :eof) (nil? el) (nil? (el :ns))) false
      (and (mathml-text-point? el)
           (or (index-of kind [:text :null])
               (and (= kind :start) (not (index-of name ["mglyph" "malignmark"])))))
      false
      (and (svg-html-point? el) (index-of kind [:text :null :start])) false
      (and (= (el :ns) "math") (= (el :tag) "annotation-xml"))
      (cond
        (and (= kind :start) (= name "svg")) false
        (index-of kind [:text :null :start])
        (not (index-of (string/ascii-lower (get-in el [:attrs "encoding"] "")) ["text/html" "application/xhtml+xml"]))
        true)
      true))
  (defn break-out
    "Leave foreign content for a token HTML takes back: close the foreign elements, then process it."
    [tok]
    (while (not (let [c (current)] (or (nil? (c :ns)) (mathml-text-point? c) (svg-html-point? c))))
      (pop-open))
    (step mode tok))
  (defn foreign [tok]
    (def [kind name attrs self-closing] tok)
    (case kind
      :null (insert-text "\xEF\xBF\xBD")
      :text (do (unless (blank? name) (set frameset-ok false)) (insert-text name))
      :comment (insert-comment name)
      :start
      (if (or (breaks-foreign name)
              (and (= name "font") (some |(index-of ($ 0) ["color" "face" "size"]) attrs)))
        (break-out tok)
        (let [ns ((adjusted-current) :ns)
              name (if (= ns "svg") (get svg-tag-names name name) name)
              attrs (map (fn [[k v]] [(cond (= ns "svg") (get svg-attribute-names k k)
                                             (and (= ns "math") (= k "definitionurl")) "definitionURL"
                                             k) v])
                         attrs)
              el (insert-element name attrs :ns ns :no-push self-closing)]
          (each [k] attrs (when-let [a (foreign-attribute-namespaces k)] (put-in el [:attr-ns k] a)))
          nil))
      :end
      (if (index-of name ["br" "p"])
        (break-out tok)
        (do
        (var i (dec (length open)))
        (var result nil)
        (var top true)
        (while (> i 0)
          (def el (open i))
          (cond
            (and (not top) (nil? (el :ns))) (do (set result (step mode tok)) (set i 0))
            (= (string/ascii-lower (el :tag)) name) (do (array/remove open i (- (length open) i)) (set i 0))
            (do (set top false) (-- i))))
        result))))

  (defn process [tok]
    (var tok tok)
    (var go true)
    (var result nil)
    (when (and ignore-lf (= (tok 0) :text))
      (when (string/has-prefix? "\n" (tok 1)) (set tok [:text (string/slice (tok 1) 1)])))
    (when (or (= (tok 0) :error) (and (= (tok 0) :text) (empty? (tok 1)))) (set go false))
    (set ignore-lf false)
    (while go
      (set raw-state nil)
      (def r (if (and (not (empty? open)) (foreign-token? tok)) (foreign tok) (step mode tok)))
      (if (and (indexed? r) (= (r 0) :reprocess))
        (do (set mode (r 1)) (when-let [t (get r 2)] (set tok t)))
        (do (set go false)
          (set result (cond (= r :plaintext) :plaintext raw-state raw-state)))))
    result)
  (when fragment
    (def root (element "html" nil []))
    (insert-node root [document nil])
    (array/push open root)
    (set mode :in-body))
  (tokenize s
            (fn [tok]
              (case (tok 0)
                :doctype (when (= mode :initial)
                           (def d (tok 1))
                           (insert-node @{:tag "#doctype" :name (or (d :name) "") :public (or (d :public) "")
                                          :system (or (d :system) "")}
                                        [document nil])
                           # Whether the DOCTYPE puts the page in quirks mode.
                           (set quirks
                                (do
                                  (def public (when (d :public) (string/ascii-lower (d :public))))
                                  (def system (when (d :system) (string/ascii-lower (d :system))))
                                  (truthy?
                                    (or (d :force) (not= (d :name) "html")
                                        (index-of public ["-//w3o//dtd w3 html strict 3.0//en//" "-/w3c/dtd html 4.0 transitional/en" "html"])
                                        (= system "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd")
                                        (and public (some |(string/has-prefix? $ public) quirky-public-prefixes))
                                        (and public (nil? system)
                                             (some |(string/has-prefix? $ public)
                                                   ["-//w3c//dtd html 4.01 frameset//" "-//w3c//dtd html 4.01 transitional//"]))))))
                           (set mode :before-html)
                           nil)
                (process tok)))
            |(let [el (adjusted-current)] (and el (el :ns) true)))
  (finish document))

# ------------------------------------------------------------------
# Serializing

(def- void-elements
  (set-of "area" "base" "basefont" "bgsound" "br" "col" "embed" "frame" "hr" "img" "input" "keygen" "link"
          "meta" "param" "source" "track" "wbr"))
(def- raw-text-elements (set-of "style" "script" "xmp" "iframe" "noembed" "noframes" "plaintext" "noscript"))

(defn serialize
  ```The children of `node` (a document's or an element's) as html5ever's
  serializer writes them: text escaped (`&`, `<`, `>`, a no-break space as
  `&nbsp;`) but under a raw-text element, attribute values escaped with
  their `"` too, a void element without its end tag or children, comments
  and DOCTYPEs as written; with `scraper`, as scraper serializes its tree:
  a template's contents inside it, and a noscript's text escaped (its
  serializer runs without scripting).```
  [node &named scraper]
  (def out @"")
  (defn escaped [text attribute]
    (def t (->> text (string/replace-all "&" "&amp;") (string/replace-all "\xC2\xA0" "&nbsp;")
                (string/replace-all "<" "&lt;") (string/replace-all ">" "&gt;")))
    (buffer/push out (if attribute (string/replace-all "\"" "&quot;" t) t)))
  (defn children-of [n]
    (def raw (and (nil? (n :ns)) (raw-text-elements (n :tag)) (not (and scraper (= (n :tag) "noscript")))))
    (each c (n :children)
      (cond
        (string? c) (if raw (buffer/push out c) (escaped c false))
        (= (c :tag) "#comment") (buffer/push out "<!--" (c :text) "-->")
        (= (c :tag) "#doctype") (buffer/push out "<!DOCTYPE " (c :name) ">")
        (do
          (buffer/push out "<" (c :tag))
          (each k (c :attr-order)
            (buffer/push out " " k "=\"")
            (escaped ((c :attrs) k) true)
            (buffer/push out "\""))
          (buffer/push out ">")
          (unless (and (nil? (c :ns)) (void-elements (c :tag)))
            (children-of (or (and scraper (c :content)) c))
            (buffer/push out "</" (c :tag) ">"))))))
  (children-of node)
  (string out))
