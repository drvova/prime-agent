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
(import ./web_rewriter :as rw)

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
        (when (rw/attr el name)
          (put el :attrs (filter |(not= (first $) name) (el :attrs)))
          (put el :modified true)))
      (rw/remove-keep-content el))
    (case tag
      "h1" (do (rw/before el "# " :html) (rw/after el "\n" :text))
      "h2" (do (rw/before el "## " :text) (rw/after el "\n" :text))
      "h3" (do (rw/before el "### " :text) (rw/after el "\n" :text))
      "h4" (do (rw/before el "#### " :text) (rw/after el "\n" :text))
      "h5" (do (rw/before el "##### " :text) (rw/after el "\n" :text))
      "h6" (do (rw/before el "###### " :text) (rw/after el "\n" :text))
      "p" (do (unless list-item-start (rw/before el "\n" :text)) (rw/after el "\n" :text))
      "hr" (do (rw/before el "\n" :text)
             (when (el :can-content) (array/push ((rw/end-mutations el) :before) ["---" :text]))
             (rw/after el "\n" :text))
      "br" (rw/after el "\n" :text)
      "a" (let [href (rw/attr el "href")]
            (if (and (or (nil? href) (string/find "#" href))
                     (> (length (el :attrs)) (if href 1 0))
                     (when-let [class (rw/attr el "class")]
                       (some |(index-of $ ["headerlink" "hash-link"]) (peg/match '(any (+ (some (set " \t\n\f\r")) (<- (some (if-not (set " \t\n\f\r") 1))))) class))))
              (rw/remove-element el)
              (when href
                (def decoded (percent-decode-lossy href))
                (def resolved (if (string/has-prefix? "/" decoded) (join-url decoded) decoded))
                (rw/before el "[\x02" :html)
                (rw/after el (if (some |(or (< $ 0x20) (= $ 0x7F) (= $ 32)) resolved)
                            (string "\x03](<" (strip-markers resolved) ">)")
                            (string "\x03](" resolved ")"))
                       :html))))
      "img" (let [src (or (rw/attr el "src") "")
                  alt (or (rw/attr el "alt") "")
                  title (or (rw/attr el "title") "")]
              # With a size or an alignment the image is an <img> set as the
              # element's content, which a void element does not take.
              (unless (or (rw/attr el "height") (rw/attr el "width") (rw/attr el "align"))
                (def target (cond
                              (string/find " " src) (fragment-encode src)
                              (string/has-prefix? "/" src) (join-url src)
                              src))
                (rw/replace-element el (string "![" (strip-markers alt) "](" (strip-markers target)
                                            (if (empty? title) ")" (string " \"" (strip-markers title) "\")")))
                                 :html)))
      "table" (do (set in-table true) (set table-row-start false))
      "tr" (do (when in-table (set table-row-start true)) (rw/after el "\n" :text))
      "th" (do (when (and in-table table-row-start) (rw/before el "|" :html) (set table-row-start false))
             (rw/before el "** " :html) (rw/after el "**|" :html))
      "td" (do (when (and in-table table-row-start) (rw/before el "|" :html) (set table-row-start false))
             (rw/after el "|" :html))
      "iframe" (when-let [src (rw/attr el "src") md (embed src)] (rw/replace-element el md :text))
      "b" (do (rw/before el "**" :text) (rw/after el "**" :text))
      "strong" (do (rw/before el "**" :text) (rw/after el "**" :text))
      "i" (do (rw/before el "*" :text) (rw/after el "*" :text))
      "em" (do (rw/before el "*" :text) (rw/after el "*" :text))
      "s" (do (rw/before el "~~" :text) (rw/after el "~~" :text))
      "del" (do (rw/before el "~~" :text) (rw/after el "~~" :text))
      "ul" (do (set list-type :ul) (set order-counter 0))
      "menu" (do (set list-type :ul) (set order-counter 0))
      "ol" (do (set list-type :ol) (set order-counter 0))
      "li" (do (set list-item-start true)
             (if (= list-type :ol)
               (do (++ order-counter) (rw/before el (string "\n" order-counter ". ") :text))
               (rw/before el "\n* " :text)))
      "q" (do (++ quote-depth) (rw/on-end-tag el (fn [_] (-- quote-depth))))
      "cite" (do (++ quote-depth) (rw/on-end-tag el (fn [_] (-- quote-depth))))
      "blockquote" (do (++ quote-depth) (rw/on-end-tag el (fn [_] (-- quote-depth))))
      "div" (do (rw/before el "\n" :text) (rw/after el "\n" :text))
      "section" (do (rw/before el "\n" :text) (rw/after el "\n" :text))
      "header" (do (rw/before el "\n" :text) (rw/after el "\n" :text))
      "footer" (do (rw/before el "\n" :text) (rw/after el "\n" :text))
      "pre" (do (rw/before el "\x0E" :html) (rw/after el "\x0F" :html))
      "code" (do (rw/before el "`" :html) (rw/after el "`" :html))
      "samp" (do (rw/before el "`" :html) (rw/after el "`" :html))))
  (defn element [el]
    (def parent (el :parent))
    (def tag (el :name))
    (def id (rw/attr el "id"))
    # The cookie banners.
    (when (or (and (= id "onetrust-banner-sdk") (= parent "body"))
              (index-of id ["didomi-host" "qc-cmp2-container" "cookie-banner" "__rptl-cookiebanner"]))
      (rw/remove-element el))
    (when (index-of tag ["head" "nav" "footer" "script" "noscript" "style"])
      (if (and (= tag "head") (not repaired-head))
        (rw/on-end-tag el (fn [end]
                         (if (and (= (end :name) "html") (not repaired-head))
                           (do (set repaired-head true) (array/insert ((rw/end-mutations end) :after) 0 ["</head>" :html]))
                           (put (rw/end-mutations end) :removed true))))
        (rw/remove-element el)))
    (if in-pre
      (do (rw/remove-keep-content el)
        (when (= tag "br") (rw/after el "\n" :text)))
      (do
        (def is-pre (= tag "pre"))
        (when (and (or is-pre (and (index-of tag ["code" "samp"]) (not in-code))) (el :can-content))
          (set in-code true)
          (set in-pre is-pre)
          (rw/on-end-tag el (fn [_] (set in-code false) (set in-pre false))))
        (cond
          (= tag "table")
          (do (set in-table-flag true)
            (set table-head 0)
            (rw/on-end-tag el (fn [end]
                             (set in-table-flag false)
                             (when-let [row (table-delimiter table-head)]
                               (array/push ((rw/end-mutations end) :before) [row :html]))
                             (set table-head 0))))
          in-table-flag
          (cond
            (= tag "tr") (let [row (table-delimiter table-head)
                               rows (min 2 (inc (band table-head t-rows)))]
                           (set table-head (bor (band (if row (bor table-head t-done) table-head) (bnot t-rows)) rows))
                           (when row (rw/before el row :html)))
            (and (index-of tag ["th" "td"]) (= (band table-head t-rows) 1))
            (let [spans |(if-let [v (rw/attr el $)] (not= (rust-trim v) "1") false)]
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
      (def m (or (chunk :mut) ((put chunk :mut (rw/mutations)) :mut)))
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

(defn convert
  ```The CommonMark fast_html2md 0.0.66 writes for the page `html` read from
  `url`: "" when lol_html refuses the page (an ambiguous text tag in a
  select or frameset).```
  [html url]
  (def {:element element :text text} (converter url))
  (if-let [out (rw/rewrite html :element element :text text :comments :remove :doctypes :remove
                           :text-selectors [|(index-of $ ["blockquote" "q" "cite"])
                                            |(not (index-of $ ["script" "head" "style" "svg"]))])]
    (sift out)
    ""))
