# The `commonmark` format of `web-read` and `web-crawl`: the page as
# fast_html2md 0.0.66 writes CommonMark (`rewrite_html_custom_with_url`,
# commonmark on, the page's URL given), the markdown spider returns.
#
# fast_html2md does not build a tree: it streams the page through lol_html
# 2.9's rewriter, whose handlers write markdown around each tag, and sifts
# the output's whitespace. So does this module, in three parts.
#
# The lexer is lol_html's: text split at each `<` (and at each `]` of a
# CDATA section), tags with their raw bytes, comments, doctypes, raw text,
# RCDATA and script data ended only by their own end tag, and the tree
# builder simulator's namespaces (svg and math entered, left by their end
# tag, a `p` or `br` end tag, an HTML-only start tag or a `font` with
# color, size or face) and integration points. A text-switching tag in a
# select, a select's template or a frameset is ambiguous: lol_html refuses
# the page, and the markdown is empty.
#
# The rewriter is lol_html's stack and dispatch: an element is open until
# an end tag of its name closes it and every element opened after it (a
# void HTML element and a self-closing foreign one never open); text
# handlers run while an element their selector matches is open; an
# element's end handlers run innermost first when its end tag comes, each
# end tag taking the mutations of the outermost element it closes; content
# a removed element holds is not written, though its handlers still run;
# an end tag that closes nothing is written as it is.
#
# The handlers are fast_html2md's: cookie banners, scripts, styles, nav,
# noscript and footers dropped, the head's tags dropped and its text kept;
# headings, paragraphs, breaks, emphasis, links (a heading permalink
# dropped, a target starting with `/` joined to the page's URL), images,
# YouTube, Instagram and VK embeds, lists, quotes, pipe tables (a
# delimiter row under a first row of single `th` cells), code spans and
# fenced code; `sub` and `sup` kept as tags; text escaped for markdown with
# a few character references decoded. The sift then collapses whitespace,
# folds link labels onto one line and writes the code fences.
#
# Not as Rust's: the embeds' `\w` and `\d` read ASCII word characters and
# digits and any non-ASCII byte as a word character.

(import ./web_url :as web-url)

# ------------------------------------------------------------------
# Text pieces (fast_html2md's lib.rs)

(def- label-open 2)
(def- label-close 3)
(def- code-open 0x0E)
(def- code-close 0x0F)

(defn- marker? [b] (or (= b label-open) (= b label-close) (= b code-open) (= b code-close)))
(defn- escaped-byte? [b] (or (= b 60) (= b 62) (= b 42) (= b 92) (= b 95) (= b 126)))

(defn- strip-markers [s]
  (if (some marker? s) (string/from-bytes ;(filter |(not (marker? $)) s)) s))

(defn- ascii-ws-only? [s]
  (all |(or (= $ 32) (= $ 10) (= $ 13) (= $ 9) (= $ 12)) s))

(defn- parse-digits
  "The value of `digits` in `radix`, nil when one is no digit or it passes u32."
  [digits radix]
  (var v 0)
  (var ok (not (empty? digits)))
  (each b digits
    (def d (cond (<= 48 b 57) (- b 48)
                 (and (= radix 16) (<= 97 b 102)) (- b 87)
                 (and (= radix 16) (<= 65 b 70)) (- b 55)))
    (if (and ok d) (set v (+ (* v radix) d)) (set ok false))
    (when (> v 0xFFFFFFFF) (set ok false)))
  (when ok v))

(defn- entity-at
  "The entity at `i` of `s` (a `&`): [name consumed] with the text between
  `&` and the first `;` within `limit` bytes, or nil."
  [s i limit]
  (def end (min (length s) (+ i limit)))
  (def semi (string/find ";" (string/slice s (inc i) end)))
  (when semi [(string/slice s (inc i) (+ i 1 semi)) (+ semi 2)]))

(defn- numeric [name]
  (when (string/has-prefix? "#" name)
    (if (index-of (get name 1) [120 88])
      (parse-digits (string/slice name 2) 16)
      (parse-digits (string/slice name 1) 10))))

(defn- text-entity
  "replace_markdown_chars_opt's decode_html_entity at `i`: [text consumed] or nil."
  [s i]
  (when-let [[name consumed] (entity-at s i 12)]
    (def text
      (case name
        "amp" "&" "lt" "\\<" "gt" "\\>" "quot" "\"" "apos" "'" "nbsp" " "
        (case (numeric name)
          0x26 "&" 0x3C "\\<" 0x3E "\\>" 0x22 "\"" 0x27 "'" 0xA0 " "
          0x2014 "—" 0x2013 "–" 0x2018 "‘" 0x2019 "’" 0x201C "“" 0x201D "”"
          nil)))
    (when text [text consumed])))

(defn- utf8 [cp]
  (cond
    (< cp 0x80) (string/from-bytes cp)
    (< cp 0x800) (string/from-bytes (bor 0xC0 (brshift cp 6)) (bor 0x80 (band cp 0x3F)))
    (< cp 0x10000) (string/from-bytes (bor 0xE0 (brshift cp 12)) (bor 0x80 (band (brshift cp 6) 0x3F)) (bor 0x80 (band cp 0x3F)))
    (string/from-bytes (bor 0xF0 (brshift cp 18)) (bor 0x80 (band (brshift cp 12) 0x3F))
                       (bor 0x80 (band (brshift cp 6) 0x3F)) (bor 0x80 (band cp 0x3F)))))

(defn- code-entity
  "code_text_opt's decode_code_entity at `i`: [text consumed] or nil."
  [s i]
  (when-let [[name consumed] (entity-at s i 10)]
    (def text
      (case name
        "amp" "&" "lt" "<" "gt" ">" "quot" "\"" "apos" "'" "nbsp" " "
        (when-let [v (numeric name)]
          (cond
            (or (> v 0x10FFFF) (<= 0xD800 v 0xDFFF)) nil
            (= v 0xA0) " "
            (index-of v [0 2 3 0x0E 0x0F]) nil
            (utf8 v)))))
    (when text [text consumed])))

(defn- rewrite-text
  "`s` escaped for markdown (replace_markdown_chars_opt, `code` false) or
  as code (code_text_opt): nil when it is already what is written."
  [s code]
  (def stop? (if code |(or (= $ 38) (marker? $)) |(or (= $ 38) (marker? $) (escaped-byte? $))))
  (when (some stop? s)
    (def out @"")
    (var i 0)
    (def n (length s))
    (while (< i n)
      (def b (s i))
      (cond
        (and (not code) (escaped-byte? b)) (do (buffer/push out "\\") (buffer/push-byte out b) (++ i))
        (marker? b) (++ i)
        (= b 38) (if-let [[text consumed] ((if code code-entity text-entity) s i)]
                   (do (buffer/push out text) (+= i consumed))
                   (do (buffer/push out "&") (++ i)))
        (do (buffer/push-byte out b) (++ i))))
    (string out)))

(defn- cut-entity-len
  "The bytes of an entity the end of `s` cuts short (cut_entity_len)."
  [s]
  (def n (length s))
  (var found 0)
  (var at (dec n))
  (while (>= at (max 0 (- n 9)))
    (def b (s at))
    (cond
      (= b 38) (do (set found (- n at)) (break))
      (or (= b 35) (<= 48 b 57) (<= 97 b 122) (<= 65 b 90)) (-- at)
      (break)))
  found)

# ------------------------------------------------------------------
# The sift (fast_html2md's SiftSink over the whole output)

(def- label-max "fast_html2md's LINK_LABEL_MAX." 4096)
(def- fence-grow-max "fast_html2md's CODE_FENCE_GROW_MAX." 65536)
(def- fence-ticks-max "fast_html2md's CODE_FENCE_TICKS_MAX." 32)

(defn- ascii-space? [b] (or (= b 32) (= b 9) (= b 10) (= b 12) (= b 13)))
(defn- regular? [b] (and (> b 0x20) (< b 0x7F)))
(defn- label-marker? [b] (or (= b label-open) (= b label-close)))
(defn- sequence-len [b] (cond (< b 0x80) 1 (< b 0xE0) 2 (< b 0xF0) 3 4))

(defn- sift
  ```fast_html2md's SiftSink over the rewriter's output `bytes`: each
  line's leading whitespace and label markers dropped (which folds runs of
  newlines), each run of spaces, tabs and form feeds one space and none
  before a newline or at the end, U+00A0, U+202F and U+2009 a space, a
  link label's whitespace folded onto one line and trimmed, a code block
  between its markers copied as it is between fences, and one trailing
  newline dropped.```
  [bytes]
  (def len (length bytes))
  (def out @"")
  (var line-start true)
  (var last-ws false)
  (var last-cr false)
  (var label-depth 0)
  (var label-start 0)
  (var label-trim false)
  (var in-code false)
  (var code-start 0)
  (var code-first false)
  (var code-kept 0)
  (var tick-run 0)
  (var tick-max 0)
  (var cut false)
  (defn pop-out [] (buffer/popn out 1))
  (defn open-code []
    (unless line-start
      (when last-ws (pop-out))
      (buffer/push out "\n"))
    (buffer/push out "```\n")
    (set label-depth 0)
    (set label-trim false)
    (set last-ws false)
    (set last-cr false)
    (set in-code true)
    (set code-first true)
    (set code-start (length out))
    (set code-kept code-start)
    (set tick-run 0)
    (set tick-max 0))
  (defn close-code []
    (def kept (min (max code-kept code-start) (length out)))
    (buffer/popn out (- (length out) kept))
    (def code-len (- (length out) code-start))
    (def extra (if (and (<= 3 tick-max fence-ticks-max) (<= code-len fence-grow-max)) (- tick-max 2) 0))
    (def ticks (string/repeat "`" extra))
    (unless (zero? extra)
      (def code (string/slice out (dec code-start)))
      (buffer/popn out (length code))
      (buffer/push out ticks code))
    (unless (zero? code-len) (buffer/push out "\n"))
    (buffer/push out "```" ticks "\n")
    (set in-code false)
    (set code-first false)
    (set line-start true)
    (set last-ws false)
    (set last-cr false))
  (defn code-run [ind]
    (var start ind)
    (var skip-cr false)
    (when code-first
      (case (get bytes start)
        13 (set skip-cr true)
        10 (++ start))
      (unless skip-cr (set code-first false)))
    (if skip-cr
      (inc start)
      (do
        (var close nil)
        (var dropped false)
        (var text-end 0)
        (var at start)
        (while (< at len)
          (def b (bytes at))
          (cond
            (= b code-close) (do (set close at) (break))
            (or (label-marker? b) (= b code-open)) (do (set close at) (set dropped true) (break)))
          (if (= b 96)
            (do (++ tick-run) (when (> tick-run tick-max) (set tick-max tick-run)))
            (set tick-run 0))
          (unless (ascii-space? b) (set text-end (- (inc at) start)))
          (++ at))
        (def stop (or close len))
        (def before (length out))
        (buffer/push out (string/slice bytes start stop))
        (unless (zero? text-end) (set code-kept (+ before text-end)))
        (cond
          dropped (inc stop)
          close (do (close-code) (inc stop))
          len))))
  (defn code-runs [ind]
    (var i ind)
    (while (and in-code (< i len)) (set i (code-run i)))
    i)
  (defn sequence [from to]
    (def was-last-ws last-ws)
    (def slice (string/slice bytes from to))
    (def was-ws (truthy? (index-of slice [" " " " " "])))
    (buffer/push out (cond was-ws " " (= slice "﻿") "" slice))
    (if line-start
      (set line-start false)
      (do
        (if (and was-ws (pos? label-depth) (or label-trim was-last-ws))
          (do (pop-out) (set last-ws was-last-ws))
          (do (set last-ws was-ws) (set label-trim false)))
        (set last-cr false))))
  (defn whitespace [b]
    (var done false)
    (when (pos? label-depth)
      (if (<= (- (length out) label-start) label-max)
        (do (set last-cr false)
          (unless (or label-trim last-ws)
            (set last-ws true)
            (buffer/push out " "))
          (set done true))
        (do (set label-depth 0) (set label-trim false))))
    (unless done
      (if (or (= b 10) (= b 13))
        (do (when last-ws (pop-out))
          (when last-cr (buffer/push out "\r"))
          (buffer/push out "\n")
          (set line-start true)
          (set last-ws false)
          (set last-cr false))
        (do (set last-cr (= b 13))
          (unless last-ws
            (set last-ws true)
            (buffer/push out " "))))))
  (var ind 0)
  (while (< ind len)
    (def b (bytes ind))
    (cond
      (>= b 0x80)
      (let [end (+ ind (sequence-len b))]
        (cond
          (> end len) (do (set cut true) (set ind len))
          (index-of b [0xC2 0xE2 0xEF]) (do (sequence ind end) (set ind end))
          (do
            # A run of multibyte characters up to a checked lead or ASCII.
            (var stop end)
            (while (and (< stop len) (>= (bytes stop) 0x80) (not (index-of (bytes stop) [0xC2 0xE2 0xEF]))
                        (<= (+ stop (sequence-len (bytes stop))) len))
              (+= stop (sequence-len (bytes stop))))
            (buffer/push out (string/slice bytes ind stop))
            (set line-start false)
            (set last-ws false)
            (set last-cr false)
            (set label-trim false)
            (set ind stop))))
      (and line-start (or (ascii-space? b) (label-marker? b) (= b code-close))) (++ ind)
      (and line-start (= b code-open)) (do (open-code) (set ind (code-runs (inc ind))))
      (do
        (set line-start false)
        (if (regular? b)
          (do
            (var stop (inc ind))
            (while true
              (while (and (< stop len) (regular? (bytes stop))) (++ stop))
              (if (and (zero? label-depth) (< (inc stop) len) (= (bytes stop) 32) (regular? (bytes (inc stop))))
                (+= stop 2)
                (break)))
            (buffer/push out (string/slice bytes ind stop))
            (set last-ws false)
            (set last-cr false)
            (set label-trim false)
            (set ind stop))
          (do
            (++ ind)
            (cond
              (ascii-space? b) (whitespace b)
              (= b label-open) (do (set label-start (length out))
                                 (set label-depth 1)
                                 (set label-trim true)
                                 (set last-ws false)
                                 (set last-cr false))
              (= b label-close) (do (when (pos? label-depth)
                                      (when last-ws (pop-out) (set last-ws false))
                                      (-- label-depth))
                                  (set label-trim false)
                                  (set last-cr false))
              (= b code-open) (do (open-code) (set ind (code-runs ind)))
              (= b code-close) nil
              (do (set last-ws false)
                (set last-cr false)
                (set label-trim false)
                (buffer/push-byte out b))))))))
  (when in-code (set cut false) (close-code))
  (when (and cut (not line-start)) (set last-ws false))
  (when last-ws (pop-out))
  (cond
    (string/has-suffix? "\r\n" out) (buffer/popn out 2)
    (string/has-suffix? "\n" out) (buffer/popn out 1))
  (string out))

# ------------------------------------------------------------------
# Mutations (lol_html's): content before, a replacement when removed, and
# content after; each chunk [text content-type], :text escaped as HTML
# body text when written.

(defn- mutations [] @{:before @[] :replacement @[] :after @[] :removed false})

(defn- write-chunks [out chunks]
  (each [text kind] chunks
    (if (= kind :html)
      (buffer/push out text)
      (each b text
        (case b
          38 (buffer/push out "&amp;")
          60 (buffer/push out "&lt;")
          62 (buffer/push out "&gt;")
          (buffer/push-byte out b))))))

(defn- write-token
  "Write a token with mutations `m` (nil for none) whose own bytes `self` writes."
  [out m self]
  (if (nil? m)
    (self)
    (do
      (write-chunks out (m :before))
      (if (m :removed) (write-chunks out (m :replacement)) (self))
      (write-chunks out (m :after)))))

# Elements (lol_html's Element over a start tag): `can-content` when the
# element opens (it holds content and has an end tag).

(defn- end-mutations [el] (or (el :end) ((put el :end (mutations)) :end)))

(defn- before [el text kind] (array/push ((el :start) :before) [text kind]))

(defn- after [el text kind]
  (array/insert (if (el :can-content) ((end-mutations el) :after) ((el :start) :after)) 0 [text kind]))

(defn- remove-content [el]
  (array/clear ((el :start) :after))
  (when-let [m (el :end)] (array/clear (m :before)))
  (put el :remove-content true))

(defn- replace-element [el text kind]
  (def m (el :start))
  (put m :removed true)
  (array/clear (m :replacement))
  (array/push (m :replacement) [text kind])
  (when (el :can-content)
    (remove-content el)
    (put (end-mutations el) :removed true)))

(defn- remove-element [el]
  (put (el :start) :removed true)
  (when (el :can-content)
    (remove-content el)
    (put (end-mutations el) :removed true)))

(defn- remove-keep-content [el]
  (put (el :start) :removed true)
  (when (el :can-content) (put (end-mutations el) :removed true)))

(defn- on-end-tag [el handler]
  (when (el :can-content) (array/push (el :end-handlers) handler)))

(defn- attr
  "The first `name` attribute of `el` (its raw value; \"\" when it has none), or nil."
  [el name]
  (some |(when (= (first $) name) (last $)) (el :attrs)))

# ------------------------------------------------------------------
# fast_html2md's handlers

(def- t-rows 3)
(def- t-has-th 4)
(def- t-has-td 8)
(def- t-done 16)
(def- t-cells-shift 8)
(def- t-cells-max 256)

(defn- table-cell [state th]
  (if (not= (band state t-rows) 1)
    state
    (let [cells (min (inc (brshift state t-cells-shift)) (inc t-cells-max))]
      (bor (band state 255) (if th t-has-th t-has-td) (blshift cells t-cells-shift)))))

(defn- table-delimiter [state]
  (def cells (brshift state t-cells-shift))
  (when (and (= (band state (bor t-rows t-has-th t-has-td t-done)) (bor 1 t-has-th))
             (pos? cells) (<= cells t-cells-max))
    (string "|" (string/repeat "---|" cells) "\n")))

(defn- rust-trim
  "`s` without its leading and trailing Unicode white space."
  [s]
  (def ws ~(+ (set " \t\n\r\f\v") "\u0085" " " " " (* "\xE2\x80" (range "\x80\x8A")) " " " " " " " " "　"))
  (first (peg/match ~(* (any ,ws) (<- (any (* (not (* (any ,ws) -1)) 1)))) s)))

(defn- word-byte? [b] (or (<= 48 b 57) (<= 65 b 90) (<= 97 b 122) (= b 95) (= b 45) (>= b 0x80)))

(defn- search
  "The captures of `patt`'s first match in `s`, or nil."
  [patt s]
  (peg/match ~(* (any (if-not ,patt 1)) ,patt) s))

(def- embed-word ~(some (+ (range "09" "az" "AZ") (set "_-") (range "\x80\xFF"))))

(defn- embed
  "The markdown of an iframe whose `src` is a YouTube, Instagram or VK embed, or nil."
  [src]
  (if-let [[id] (search ~(* "www.youtube" (? "-nocookie") ".com/embed/" (<- ,embed-word)) src)]
    (string "[![Embedded YouTube video](https://img.youtube.com/vi/" id "/0.jpg)](https://www.youtube.com/watch?v=" id ")")
    (if-let [[post] (search ~(* "www.instagram.com/p/" (<- ,embed-word) "/embed") src)]
      (string "[![Embedded Instagram post](https://www.instagram.com/p/" post "/media/?size=m)](https://www.instagram.com/p/" post "/embed/)")
      (when-let [[oid vid] (search '(* "vk.com/video_ext.php?oid=" (<- (* (? "-") (some (range "09")))) "&id=" (<- (some (range "09"))) "&hash=") src)]
        (string "[![Embedded VK video](https://st.vk.com/images/icons/video_empty_2x.png)](https://vk.com/video" oid "_" vid ")")))))

(defn- percent-decode-lossy
  "`s` with its %XX escapes decoded, a byte sequence that is no UTF-8 written U+FFFD."
  [s]
  (def out @"")
  (var i 0)
  (while (< i (length s))
    (def hex (when (and (= (s i) 37) (< (+ i 2) (length s)))
               (parse-digits (string/slice s (inc i) (+ i 3)) 16)))
    (if hex
      (do (buffer/push-byte out hex) (+= i 3))
      (do (buffer/push-byte out (s i)) (++ i))))
  (def fixed @"")
  (var j 0)
  (while (< j (length out))
    (def b (out j))
    (def n (cond (< b 0x80) 1 (<= 0xC2 b 0xDF) 2 (<= 0xE0 b 0xEF) 3 (<= 0xF0 b 0xF4) 4 0))
    (def lo (case b 0xE0 0xA0 0xED 0x80 0xF0 0x90 0x80))
    (def hi (case b 0xED 0x9F 0xF4 0x8F 0xBF))
    (var good (if (zero? n) 0 1))
    (when (> n 1)
      (for k 1 n
        (def c (get out (+ j k)))
        (when (= good k)
          (when (and c (if (= k 1) (<= lo c hi) (<= 0x80 c 0xBF))) (++ good)))))
    (if (and (pos? n) (= good n))
      (do (buffer/push fixed (buffer/slice out j (+ j n))) (+= j n))
      (do (buffer/push fixed "�") (+= j (max 1 good)))))
  (string fixed))

(defn- fragment-encode
  "`s` percent-encoded with the url crate's FRAGMENT set."
  [s]
  (def out @"")
  (each b s
    (if (or (< b 0x21) (> b 0x7E) (index-of b [34 60 62 96]))
      (buffer/push out (string/format "%%%02X" b))
      (buffer/push-byte out b)))
  (string out))

(defn- converter
  "fast_html2md's rewriter settings: {:element (fn [el]) :text (fn [chunk quote? escape?])}
  for the page at `url`."
  [url]
  (var list-type nil)
  (var order-counter 0)
  (var quote-depth 0)
  (var repaired-head false)
  (var list-item-start-flag false)
  (var in-table-flag false)
  (var in-code false)
  (var in-pre false)
  (var text-seen false)
  (var table-head 0)
  (var in-table false)
  (var table-row-start false)
  (var list-item-start false)
  (var carry @"")
  (defn join-url [ref] (or (web-url/join url ref) ref))
  (defn handle-tag [el tag]
    (if (index-of tag ["sub" "sup"])
      (each [name] (array/slice (el :attrs))
        (when (attr el name)
          (put el :attrs (filter |(not= (first $) name) (el :attrs)))
          (put el :modified true)))
      (remove-keep-content el))
    (case tag
      "h1" (do (before el "# " :html) (after el "\n" :text))
      "h2" (do (before el "## " :text) (after el "\n" :text))
      "h3" (do (before el "### " :text) (after el "\n" :text))
      "h4" (do (before el "#### " :text) (after el "\n" :text))
      "h5" (do (before el "##### " :text) (after el "\n" :text))
      "h6" (do (before el "###### " :text) (after el "\n" :text))
      "p" (do (unless list-item-start (before el "\n" :text)) (after el "\n" :text))
      "hr" (do (before el "\n" :text)
             (when (el :can-content) (array/push ((end-mutations el) :before) ["---" :text]))
             (after el "\n" :text))
      "br" (after el "\n" :text)
      "a" (let [href (attr el "href")]
            (if (and (or (nil? href) (string/find "#" href))
                     (> (length (el :attrs)) (if href 1 0))
                     (when-let [class (attr el "class")]
                       (some |(index-of $ ["headerlink" "hash-link"]) (peg/match '(any (+ (some (set " \t\n\f\r")) (<- (some (if-not (set " \t\n\f\r") 1))))) class))))
              (remove-element el)
              (when href
                (def decoded (percent-decode-lossy href))
                (def resolved (if (string/has-prefix? "/" decoded) (join-url decoded) decoded))
                (before el "[\x02" :html)
                (after el (if (some |(or (< $ 0x20) (= $ 0x7F) (= $ 32)) resolved)
                            (string "\x03](<" (strip-markers resolved) ">)")
                            (string "\x03](" resolved ")"))
                       :html))))
      "img" (let [src (or (attr el "src") "")
                  alt (or (attr el "alt") "")
                  title (or (attr el "title") "")]
              # With a size or an alignment the image is an <img> set as the
              # element's content, which a void element does not take.
              (unless (or (attr el "height") (attr el "width") (attr el "align"))
                (def target (cond
                              (string/find " " src) (fragment-encode src)
                              (string/has-prefix? "/" src) (join-url src)
                              src))
                (replace-element el (string "![" (strip-markers alt) "](" (strip-markers target)
                                            (if (empty? title) ")" (string " \"" (strip-markers title) "\")")))
                                 :html)))
      "table" (do (set in-table true) (set table-row-start false))
      "tr" (do (when in-table (set table-row-start true)) (after el "\n" :text))
      "th" (do (when (and in-table table-row-start) (before el "|" :html) (set table-row-start false))
             (before el "** " :html) (after el "**|" :html))
      "td" (do (when (and in-table table-row-start) (before el "|" :html) (set table-row-start false))
             (after el "|" :html))
      "iframe" (when-let [src (attr el "src") md (embed src)] (replace-element el md :text))
      "b" (do (before el "**" :text) (after el "**" :text))
      "strong" (do (before el "**" :text) (after el "**" :text))
      "i" (do (before el "*" :text) (after el "*" :text))
      "em" (do (before el "*" :text) (after el "*" :text))
      "s" (do (before el "~~" :text) (after el "~~" :text))
      "del" (do (before el "~~" :text) (after el "~~" :text))
      "ul" (do (set list-type :ul) (set order-counter 0))
      "menu" (do (set list-type :ul) (set order-counter 0))
      "ol" (do (set list-type :ol) (set order-counter 0))
      "li" (do (set list-item-start true)
             (if (= list-type :ol)
               (do (++ order-counter) (before el (string "\n" order-counter ". ") :text))
               (before el "\n* " :text)))
      "q" (do (++ quote-depth) (on-end-tag el (fn [_] (-- quote-depth))))
      "cite" (do (++ quote-depth) (on-end-tag el (fn [_] (-- quote-depth))))
      "blockquote" (do (++ quote-depth) (on-end-tag el (fn [_] (-- quote-depth))))
      "div" (do (before el "\n" :text) (after el "\n" :text))
      "section" (do (before el "\n" :text) (after el "\n" :text))
      "header" (do (before el "\n" :text) (after el "\n" :text))
      "footer" (do (before el "\n" :text) (after el "\n" :text))
      "pre" (do (before el "\x0E" :html) (after el "\x0F" :html))
      "code" (do (before el "`" :html) (after el "`" :html))
      "samp" (do (before el "`" :html) (after el "`" :html))))
  (defn element [el parent]
    (def tag (el :name))
    (def id (attr el "id"))
    # The cookie banners.
    (when (or (and (= id "onetrust-banner-sdk") (= parent "body"))
              (index-of id ["didomi-host" "qc-cmp2-container" "cookie-banner" "__rptl-cookiebanner"]))
      (remove-element el))
    (when (index-of tag ["head" "nav" "footer" "script" "noscript" "style"])
      (if (and (= tag "head") (not repaired-head))
        (on-end-tag el (fn [end]
                         (if (and (= (end :name) "html") (not repaired-head))
                           (do (set repaired-head true) (array/insert ((end-mutations end) :after) 0 ["</head>" :html]))
                           (put (end-mutations end) :removed true))))
        (remove-element el)))
    (if in-pre
      (do (remove-keep-content el)
        (when (= tag "br") (after el "\n" :text)))
      (do
        (def is-pre (= tag "pre"))
        (when (and (or is-pre (and (index-of tag ["code" "samp"]) (not in-code))) (el :can-content))
          (set in-code true)
          (set in-pre is-pre)
          (on-end-tag el (fn [_] (set in-code false) (set in-pre false))))
        (cond
          (= tag "table")
          (do (set in-table-flag true)
            (set table-head 0)
            (on-end-tag el (fn [end]
                             (set in-table-flag false)
                             (when-let [row (table-delimiter table-head)]
                               (array/push ((end-mutations end) :before) [row :html]))
                             (set table-head 0))))
          in-table-flag
          (cond
            (= tag "tr") (let [row (table-delimiter table-head)
                               rows (min 2 (inc (band table-head t-rows)))]
                           (set table-head (bor (band (if row (bor table-head t-done) table-head) (bnot t-rows)) rows))
                           (when row (before el row :html)))
            (and (index-of tag ["th" "td"]) (= (band table-head t-rows) 1))
            (let [spans |(if-let [v (attr el $)] (not= (rust-trim v) "1") false)]
              (set table-head (table-cell table-head (and (= tag "th") (not (spans "colspan")) (not (spans "rowspan"))))))))
        (set in-table in-table-flag)
        (set list-item-start list-item-start-flag)
        (handle-tag el tag)
        (set list-item-start-flag list-item-start))))
  (defn piece
    "fast_html2md's text_piece: the chunk text rewritten, an entity its end cuts held back."
    [text last code]
    (if (empty? carry)
      (let [cut (if last 0 (cut-entity-len text))]
        (if (zero? cut)
          (rewrite-text text code)
          (let [head (string/slice text 0 (- (length text) cut))]
            (buffer/push carry (string/slice text (- (length text) cut)))
            (or (rewrite-text head code) head))))
      (let [joined (string carry text)
            cut (if last 0 (cut-entity-len joined))
            kept (string/slice joined 0 (- (length joined) cut))]
        (buffer/clear carry)
        (buffer/push carry (string/slice joined (- (length joined) cut)))
        (or (rewrite-text kept code) kept))))
  (defn text [chunk quoting escaping]
    (when (and quoting (not in-code) (pos? quote-depth))
      (def prefix (string/repeat "> " quote-depth))
      (def raw (strip-markers (chunk :text)))
      # Rust's `lines`: a line ends at `\n` or `\r\n`, the last one's end optional.
      (def parts (string/split "\n" raw))
      (def ended (dec (length parts)))
      (def lines (seq [[i line] :pairs parts :when (< i ended)]
                   (if (string/has-suffix? "\r" line) (string/slice line 0 -2) line)))
      (unless (empty? (last parts)) (array/push lines (last parts)))
      (def joined @"")
      (eachp [i line] lines
        (if (and (>= i 1) (= i (dec (length lines))))
          (buffer/push joined line)
          (buffer/push joined prefix line)))
      (def m (or (chunk :mut) ((put chunk :mut (mutations)) :mut)))
      (put m :removed true)
      (array/clear (m :replacement))
      (array/push (m :replacement) [(string joined) :html])
      (when (chunk :last) (array/insert (m :after) 0 ["\n" :text])))
    (when escaping
      (set text-seen true)
      (def s (chunk :text))
      (def held (not (empty? carry)))
      (cond
        in-code
        (do (when (and list-item-start-flag (not (ascii-ws-only? s))) (set list-item-start-flag false))
          (when-let [code (piece s (chunk :last) true)] (put chunk :text code)))
        (and in-table-flag (not held) (ascii-ws-only? s)) (put chunk :text "")
        (and list-item-start-flag (not held) (ascii-ws-only? s)) (put chunk :text "")
        (do (set list-item-start-flag false)
          (when-let [escaped (piece s (chunk :last) false)] (put chunk :text escaped)))))
    (if text-seen
      (set text-seen false)
      (put chunk :text (strip-markers (chunk :text)))))
  {:element element :text text})

# ------------------------------------------------------------------
# lol_html's lexer, tree builder simulator and dispatch

(def- void-elements
  (tabseq [t :in ["area" "base" "basefont" "bgsound" "br" "col" "embed" "hr" "img" "input" "keygen"
                  "link" "meta" "param" "source" "track" "wbr"]] t true))

(def- foreign-exits
  (tabseq [t :in ["b" "big" "blockquote" "body" "br" "center" "code" "dd" "div" "dl" "dt" "em" "embed"
                  "h1" "h2" "h3" "h4" "h5" "h6" "head" "hr" "i" "img" "li" "listing" "menu" "meta" "nobr"
                  "ol" "p" "pre" "ruby" "s" "small" "span" "strong" "strike" "sub" "sup" "table" "tt"
                  "u" "ul" "var"]] t true))

(def- text-types
  {"textarea" :rawtext "title" :rawtext "plaintext" :plaintext "script" :script "style" :rawtext
   "iframe" :rawtext "xmp" :rawtext "noembed" :rawtext "noframes" :rawtext "noscript" :rawtext})

(defn- ws? [b] (or (= b 32) (= b 9) (= b 10) (= b 13) (= b 12)))
(defn- alpha? [b] (and b (or (<= 65 b 90) (<= 97 b 122))))

(defn- name-key
  "The tag name `lower` as lol_html's name hash tells names apart: itself,
  or :bytes for a name the hash cannot hold (a character outside the letters
  and 1 to 6, or too long)."
  [lower]
  (if (and (peg/match '(* (some (+ (range "az") (range "16"))) -1) lower)
           (or (<= (length lower) 12)
               (and (= (length lower) 13) (< (+ (band (lower 0) 0x1F) 5) 16))))
    lower
    :bytes))

(defn convert
  ```The CommonMark fast_html2md 0.0.66 writes for the page `html` read from
  `url`: "" when lol_html refuses the page (an ambiguous text tag in a
  select or frameset).```
  [html url]
  (def s html)
  (def n (length s))
  (def handlers (converter url))
  (def out @"")
  # The rewriter: the open elements, the text handlers they activate,
  # those removing their content, and whether output is written.
  (def stack @[])
  (var quote-open 0)
  (var escape-open 0)
  (var removing 0)
  (var emitting true)
  (var text-pending false)
  (defn text-chunk [text last]
    (def chunk @{:text text :last last})
    ((handlers :text) chunk (pos? quote-open) (pos? escape-open))
    (when emitting (write-token out (chunk :mut) |(buffer/push out (chunk :text)))))
  (defn flush-text []
    (when text-pending
      (set text-pending false)
      (text-chunk "" true)))
  (defn start-tag [tag ns]
    (flush-text)
    (def name (tag :name))
    (def opens (if (= ns :html) (not (void-elements name)) (not (tag :self-closing))))
    (def parent (when-let [top (last stack)] (top :name)))
    (def item @{:name name})
    (when opens
      (array/push stack item)
      (when (index-of name ["blockquote" "q" "cite"]) (++ quote-open) (put item :quote true))
      (unless (index-of name ["script" "head" "style" "svg"]) (++ escape-open) (put item :escape true)))
    (def el @{:name name :attrs (tag :attrs) :can-content opens :start (mutations) :end-handlers @[]})
    (when (pos? removing) (put (el :start) :removed true))
    ((handlers :element) el parent)
    (when opens
      (when (el :remove-content) (put item :remove true) (++ removing))
      (when (or (el :end) (not (empty? (el :end-handlers))))
        (put item :handler (fn [end]
                             (when (el :end) (put end :end (el :end)))
                             (each h (el :end-handlers) (h end))))))
    (when emitting
      (write-token out (el :start)
                   |(if (el :modified)
                      (buffer/push out "<" (tag :raw-name) (if (tag :self-closing) "/>" ">"))
                      (buffer/push out (tag :raw)))))
    (set emitting (zero? removing)))
  (defn end-tag [tag]
    (flush-text)
    (def name (tag :name))
    (var at nil)
    (loop [i :down-to [(dec (length stack)) 0] :until at]
      (when (= ((stack i) :name) name) (set at i)))
    (def popped (if at (array/slice stack at) @[]))
    (when at (array/remove stack at (length popped)))
    (each item popped
      (when (item :quote) (-- quote-open))
      (when (item :escape) (-- escape-open))
      (when (item :remove) (-- removing)))
    (when (and (not emitting) (zero? removing)) (set emitting true))
    (def active (filter |($ :handler) popped))
    (def token @{:name name})
    (each item (reverse active) ((item :handler) token))
    (when emitting (write-token out (token :end) |(buffer/push out (tag :raw))))
    (set emitting (zero? removing)))
  # The lexer.
  (var pos 0)
  (var lexeme-start 0)
  (var state :data)
  (var text-type :data)
  (var last-start-key nil)
  (var cdata-allowed false)
  (def ns-stack @[:html])
  (var guard :default)
  (var template-depth 0)
  (var refused false)
  (var done false)
  (var tag nil)
  (var name-start 0)
  (var attr-start 0)
  (var attr-name nil)
  (var value-start 0)
  (defn emit-text [end]
    (when (> end lexeme-start)
      (text-chunk (string/slice s lexeme-start end) false)
      (set text-pending true)
      (set lexeme-start end)))
  (defn eof [] (flush-text) (set done true))
  (defn text-eof [] (emit-text n) (eof))
  (defn raw [end]
    (flush-text)
    (when emitting (buffer/push out (string/slice s lexeme-start end)))
    (set lexeme-start end))
  (defn raw-eof [] (raw n) (eof))
  (defn dropped [end] (flush-text) (set lexeme-start end))
  (defn at? [text &opt fold]
    (def got (string/slice s pos (min n (+ pos (length text)))))
    (= text (if fold (string/ascii-lower got) got)))
  (defn lower-slice [from to] (string/ascii-lower (string/slice s from to)))
  (defn finish-attr [value]
    (array/push (tag :attrs) [attr-name value]))
  (defn current-ns [] (last ns-stack))
  (defn enter-ns [ns] (array/push ns-stack ns) (set cdata-allowed (not= ns :html)))
  (defn leave-ns []
    (when (> (length ns-stack) 1) (array/pop ns-stack))
    (set cdata-allowed (not= (current-ns) :html)))
  (defn ambiguous [name]
    (when (and (text-types name) (not (and (= guard :in-select) (= name "script"))))
      (set refused true)))
  (defn track-start [name]
    (case guard
      :default (cond (= name "select") (set guard :in-select)
                     (= name "frameset") (set guard :frameset))
      :in-select (cond (index-of name ["select" "textarea" "input" "keygen"]) (set guard :default)
                       (= name "template") (do (set guard :in-template) (set template-depth 1))
                       (ambiguous name))
      :in-template (if (= name "template") (++ template-depth) (ambiguous name))
      :frameset (unless (= name "noframes") (ambiguous name))))
  (defn track-end [name]
    (cond
      (and (= guard :in-select) (= name "select")) (set guard :default)
      (and (= guard :in-template) (= name "template"))
      (if (= template-depth 1) (set guard :in-select) (-- template-depth))))
  (defn emit-tag
    "The tag lexeme ending at `p`; lexing goes on in `next` (the text state when nil)."
    [p &opt next]
    (def name (tag :name))
    (def key (name-key name))
    (set text-type :data)
    (if (= (tag :kind) :start)
      (do
        (track-start name)
        (cond
          (= name "svg") (enter-ns :svg)
          (= name "math") (enter-ns :math)
          (not= (current-ns) :html)
          (cond
            (foreign-exits name) (leave-ns)
            (or (and (= (current-ns) :svg) (index-of name ["desc" "title" "foreignobject"]))
                (and (= (current-ns) :math) (index-of name ["mi" "mo" "mn" "ms" "mtext"])))
            (unless (tag :self-closing) (enter-ns :html))
            (= name "font")
            (when (some |(index-of (first $) ["color" "size" "face"]) (tag :attrs)) (leave-ns))
            (and (= key :bytes) (= (current-ns) :math) (not (tag :self-closing)) (= name "annotation-xml")
                 (some |(and (= (first $) "encoding")
                             (index-of (string/ascii-lower (last $)) ["text/html" "application/xhtml+xml"]))
                       (tag :attrs)))
            (enter-ns :html))
          (when-let [t (text-types name)] (set text-type t)))
        (set last-start-key key))
      (do
        (track-end name)
        (def len (length ns-stack))
        (if (= (current-ns) :html)
          (when (>= len 2)
            (def prev (ns-stack (- len 2)))
            (when (or (and (= prev :math) (index-of name ["mi" "mo" "mn" "ms" "mtext"]))
                      (and (= prev :svg) (index-of name ["desc" "title" "foreignobject"]))
                      (and (= key :bytes) (= prev :math) (= name "annotation-xml")))
              (leave-ns)))
          (when (or (and (= (current-ns) :svg) (= name "svg"))
                    (and (= (current-ns) :math) (= name "math"))
                    (index-of name ["p" "br"]))
            (leave-ns)))))
    (unless refused
      (put tag :raw (string/slice s lexeme-start (inc p)))
      (if (= (tag :kind) :start) (start-tag tag (current-ns)) (end-tag tag))
      (set lexeme-start (inc p))
      (set pos (inc p))
      (set state (or next (case text-type :data :data :rawtext :rawtext :script :script
                            :plaintext :plaintext :cdata :cdata)))))
  (defn new-tag [kind]
    (set tag @{:kind kind :attrs @[] :self-closing false})
    (set name-start pos)
    (++ pos))
  (defn finish-name [] (put tag :raw-name (string/slice s name-start pos)) (put tag :name (lower-slice name-start pos)))
  (defn appropriate? [] (= (name-key (lower-slice name-start pos)) last-start-key))
  (defn end-tag-name
    "An end tag's name in raw text, script data or its escape: back to `text` when it is not the open element's."
    [c text]
    (cond
      (nil? c) (text-eof)
      (or (ws? c) (= c 47) (= c 62))
      (if (appropriate?)
        (do (finish-name)
          (cond (= c 62) (emit-tag pos)
                (= c 47) (do (set state :self-closing) (++ pos))
                (do (set state :before-attr) (++ pos))))
        (do (emit-text pos) (set state text)))
      (alpha? c) (++ pos)
      (do (emit-text pos) (set state text))))
  (while (not (or done refused))
    (def c (get s pos))
    (case state
      :data (if-let [i (string/find "<" s pos)]
              (do (emit-text i) (set pos (inc i)) (set state :tag-open))
              (text-eof))
      :tag-open (cond (nil? c) (text-eof)
                      (alpha? c) (do (new-tag :start) (set state :tag-name))
                      (= c 33) (do (++ pos) (set state :markup))
                      (= c 47) (do (++ pos) (set state :end-tag-open))
                      (= c 63) (do (++ pos) (set state :bogus))
                      (do (emit-text pos) (set state :data)))
      :end-tag-open (cond (nil? c) (text-eof)
                          (alpha? c) (do (new-tag :end) (set state :tag-name))
                          (= c 62) (do (raw (inc pos)) (++ pos) (set state :data))
                          (set state :bogus))
      :markup (cond (at? "--") (do (+= pos 2) (set state :comment-start))
                    (at? "doctype" true) (do (+= pos 7) (set state :doctype))
                    (at? "[CDATA[")
                    (if cdata-allowed
                      (do (raw (+ pos 7)) (+= pos 7) (set text-type :cdata) (set state :cdata))
                      (do (+= pos 7) (set state :bogus)))
                    (set state :bogus))
      :bogus (if-let [i (string/find ">" s pos)]
               (do (dropped (inc i)) (set pos (inc i)) (set state :data))
               (do (dropped n) (eof)))
      :doctype (if-let [i (string/find ">" s pos)]
                 (do (dropped (inc i)) (set pos (inc i)) (set state :data))
                 (do (dropped n) (eof)))
      :comment-start (case c
                       45 (do (++ pos) (set state :comment-start-dash))
                       62 (do (dropped (inc pos)) (++ pos) (set state :data))
                       (set state :comment))
      :comment (case c
                 nil (do (dropped n) (eof))
                 45 (do (++ pos) (set state :comment-end-dash))
                 60 (do (++ pos) (set state :comment-lt))
                 (++ pos))
      :comment-start-dash (case c
                            nil (do (dropped n) (eof))
                            45 (do (++ pos) (set state :comment-end))
                            62 (do (dropped (inc pos)) (++ pos) (set state :data))
                            (set state :comment))
      :comment-end-dash (case c
                          nil (do (dropped n) (eof))
                          45 (do (++ pos) (set state :comment-end))
                          (set state :comment))
      :comment-end (case c
                     nil (do (dropped n) (eof))
                     62 (do (dropped (inc pos)) (++ pos) (set state :data))
                     33 (do (++ pos) (set state :comment-end-bang))
                     45 (++ pos)
                     (set state :comment))
      :comment-lt (case c
                    33 (do (++ pos) (set state :comment-lt-bang))
                    60 (++ pos)
                    (set state :comment))
      :comment-lt-bang (if (= c 45) (do (++ pos) (set state :comment-lt-bang-dash)) (set state :comment))
      :comment-lt-bang-dash (if (= c 45) (do (++ pos) (set state :comment-end)) (set state :comment-end-dash))
      :comment-end-bang (case c
                          nil (do (dropped n) (eof))
                          45 (do (++ pos) (set state :comment-end-dash))
                          62 (do (dropped (inc pos)) (++ pos) (set state :data))
                          (set state :comment))
      :cdata (if-let [i (string/find "]" s pos)]
               (do (emit-text i) (set pos (inc i)) (set state :cdata-bracket))
               (text-eof))
      :cdata-bracket (cond (at? "]>") (do (raw (+ pos 2)) (+= pos 2) (set text-type :data) (set state :data))
                           (nil? c) (text-eof)
                           (do (emit-text pos) (set state :cdata)))
      :tag-name (cond (nil? c) (raw-eof)
                      (ws? c) (do (finish-name) (++ pos) (set state :before-attr))
                      (= c 62) (do (finish-name) (emit-tag pos))
                      (= c 47) (do (finish-name) (++ pos) (set state :self-closing))
                      (++ pos))
      :self-closing (cond (nil? c) (raw-eof)
                          (= c 62) (do (put tag :self-closing true) (emit-tag pos))
                          (set state :before-attr))
      :before-attr (cond (nil? c) (raw-eof)
                         (ws? c) (++ pos)
                         (= c 47) (do (++ pos) (set state :self-closing))
                         (= c 62) (emit-tag pos)
                         (do (set attr-start pos) (++ pos) (set state :attr-name)))
      :attr-name (cond (nil? c) (raw-eof)
                       (or (ws? c) (= c 61) (= c 47) (= c 62))
                       (do (set attr-name (lower-slice attr-start pos))
                         (case c
                           61 (do (++ pos) (set state :before-value))
                           47 (do (finish-attr "") (++ pos) (set state :self-closing))
                           62 (do (finish-attr "") (emit-tag pos))
                           (do (++ pos) (set state :after-attr-name))))
                       (++ pos))
      :after-attr-name (cond (nil? c) (raw-eof)
                             (ws? c) (++ pos)
                             (= c 47) (do (finish-attr "") (++ pos) (set state :self-closing))
                             (= c 61) (do (++ pos) (set state :before-value))
                             (= c 62) (do (finish-attr "") (emit-tag pos))
                             (do (finish-attr "") (set attr-start pos) (++ pos) (set state :attr-name)))
      :before-value (cond (nil? c) (raw-eof)
                          (ws? c) (++ pos)
                          (or (= c 34) (= c 39))
                          (if-let [i (string/find (string/from-bytes c) s (inc pos))]
                            (do (finish-attr (string/slice s (inc pos) i)) (set pos (inc i)) (set state :before-attr))
                            (raw-eof))
                          (= c 62) (do (finish-attr "") (emit-tag pos :data))
                          (do (set value-start pos) (set state :unquoted)))
      :unquoted (cond (nil? c) (raw-eof)
                      (ws? c) (do (finish-attr (string/slice s value-start pos)) (++ pos) (set state :before-attr))
                      (= c 62) (do (finish-attr (string/slice s value-start pos)) (emit-tag pos))
                      (++ pos))
      :rawtext (if-let [i (string/find "<" s pos)]
                 (do (emit-text i) (set pos (inc i)) (set state :raw-lt))
                 (text-eof))
      :raw-lt (cond (nil? c) (text-eof)
                    (= c 47) (do (++ pos) (set state :raw-eto))
                    (do (emit-text pos) (set state :rawtext)))
      :raw-eto (cond (nil? c) (text-eof)
                     (alpha? c) (do (new-tag :end) (set state :raw-etn))
                     (do (emit-text pos) (set state :rawtext)))
      :raw-etn (end-tag-name c :rawtext)
      :plaintext (text-eof)
      :script (if-let [i (string/find "<" s pos)]
                (do (emit-text i) (set pos (inc i)) (set state :script-lt))
                (text-eof))
      :script-lt (cond (nil? c) (text-eof)
                       (= c 47) (do (++ pos) (set state :script-eto))
                       (= c 33) (do (++ pos) (set state :esc-start))
                       (do (emit-text pos) (set state :script)))
      :script-eto (cond (nil? c) (text-eof)
                        (alpha? c) (do (new-tag :end) (set state :script-etn))
                        (do (emit-text pos) (set state :script)))
      :script-etn (end-tag-name c :script)
      :esc-start (cond (at? "--") (do (+= pos 2) (set state :esc-dash-dash))
                       (nil? c) (text-eof)
                       (do (emit-text pos) (set state :script)))
      :esc-dash-dash (case c
                       nil (text-eof)
                       45 (++ pos)
                       60 (do (emit-text pos) (++ pos) (set state :esc-lt))
                       62 (do (emit-text pos) (set state :script))
                       (do (++ pos) (set state :esc)))
      :esc (cond (at? "--") (do (+= pos 2) (set state :esc-dash-dash))
                 (nil? c) (text-eof)
                 (= c 60) (do (emit-text pos) (++ pos) (set state :esc-lt))
                 (++ pos))
      :esc-lt (cond (at? "script" true) (do (+= pos 6) (set state :dbl-start))
                    (nil? c) (text-eof)
                    (= c 47) (do (++ pos) (set state :esc-eto))
                    (do (emit-text pos) (set state :esc)))
      :esc-eto (cond (nil? c) (text-eof)
                     (alpha? c) (do (new-tag :end) (set state :esc-etn))
                     (do (emit-text pos) (set state :esc)))
      :esc-etn (end-tag-name c :esc)
      :dbl-start (cond (nil? c) (text-eof)
                       (or (ws? c) (= c 47) (= c 62)) (do (++ pos) (set state :dbl))
                       (set state :esc))
      :dbl (cond (at? "--") (do (+= pos 2) (set state :dbl-dash-dash))
                 (nil? c) (text-eof)
                 (= c 60) (do (emit-text pos) (++ pos) (set state :dbl-lt))
                 (++ pos))
      :dbl-dash-dash (case c
                       nil (text-eof)
                       45 (++ pos)
                       60 (do (++ pos) (set state :dbl-lt))
                       62 (do (emit-text pos) (set state :script))
                       (do (++ pos) (set state :dbl)))
      :dbl-lt (cond (nil? c) (text-eof)
                    (= c 47) (do (++ pos) (set state :dbl-etn))
                    (set state :dbl))
      :dbl-etn (cond (at? "script" true) (do (+= pos 6) (set state :dbl-end))
                     (nil? c) (text-eof)
                     (set state :dbl))
      :dbl-end (cond (nil? c) (text-eof)
                     (or (ws? c) (= c 47) (= c 62)) (do (++ pos) (set state :esc))
                     (set state :dbl))))
  (if refused "" (sift out)))
