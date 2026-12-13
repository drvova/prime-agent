# lol_html 2.9's streaming rewriter, the engine spider's HTML passes run
# on: fast_html2md's CommonMark (./web_html2md), the transforms' element
# filters, spider's clean_html and its text extraction (./web_shape).
#
# The lexer is lol_html's: text split at each `<` (and at each `]` of a
# CDATA section), tags with their raw bytes, comments, doctypes, raw text,
# RCDATA and script data ended only by their own end tag, and the tree
# builder simulator's namespaces (svg and math entered, left by their end
# tag, a `p` or `br` end tag, an HTML-only start tag or a `font` with
# color, size or face) and integration points. A text-switching tag in a
# select, a select's template or a frameset is ambiguous: lol_html refuses
# the page.
#
# The dispatch is lol_html's stack: an element is open until an end tag of
# its name closes it and every element opened after it (a void HTML
# element and a self-closing foreign one never open); each start tag is
# counted among its parent's children by name (`:first-of-type`); text
# handlers run while an element their selector matches is open; an
# element's end handlers run innermost first when its end tag comes, each
# end tag taking the mutations of the outermost element it closes; content
# a removed element holds is not written, though its handlers still run;
# an end tag that closes nothing is written as it is. Comments and
# doctypes are written unless the settings remove them.

# ------------------------------------------------------------------
# Mutations (lol_html's): content before, a replacement when removed, and
# content after; each chunk [text content-type], :text escaped as HTML
# body text when written.

(defn mutations "A token's mutations: none yet." [] @{:before @[] :replacement @[] :after @[] :removed false})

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

(defn end-mutations
  "The mutations of the end tag of `el` (an element, or the end tag a handler is given)."
  [el]
  (or (el :end) ((put el :end (mutations)) :end)))

(defn before
  "Write `text` (:html as it is, :text escaped) before `el`'s start tag."
  [el text kind]
  (array/push ((el :start) :before) [text kind]))

(defn after
  "Write `text` (:html as it is, :text escaped) after `el`: after its end tag when it has one."
  [el text kind]
  (array/insert (if (el :can-content) ((end-mutations el) :after) ((el :start) :after)) 0 [text kind]))

(defn remove-content
  "Drop what `el` holds, keeping its tags."
  [el]
  (array/clear ((el :start) :after))
  (when-let [m (el :end)] (array/clear (m :before)))
  (put el :remove-content true))

(defn replace-element
  "Write `text` in place of `el`, its tags and what it holds."
  [el text kind]
  (def m (el :start))
  (put m :removed true)
  (array/clear (m :replacement))
  (array/push (m :replacement) [text kind])
  (when (el :can-content)
    (remove-content el)
    (put (end-mutations el) :removed true)))

(defn remove-element
  "Drop `el`, its tags and what it holds."
  [el]
  (put (el :start) :removed true)
  (when (el :can-content)
    (remove-content el)
    (put (end-mutations el) :removed true)))

(defn remove-keep-content
  "Drop `el`'s tags, keeping what it holds."
  [el]
  (put (el :start) :removed true)
  (when (el :can-content) (put (end-mutations el) :removed true)))

(defn on-end-tag
  "Run `handler` with the end tag that closes `el` (nothing when it never opens)."
  [el handler]
  (when (el :can-content) (array/push (el :end-handlers) handler)))

(defn attr
  "The first `name` attribute of `el` (its raw value; \"\" when it has none), or nil."
  [el name]
  (some |(when (= (first $) name) (last $)) (el :attrs)))

# ------------------------------------------------------------------
# The lexer, the tree builder simulator and the dispatch

(def- void-elements
  (tabseq [t :in ["area" "base" "basefont" "bgsound" "br" "col" "embed" "hr" "img" "input" "keygen"
                  "link" "meta" "param" "source" "track" "wbr"]] t true))

(def- foreign-exits
  (tabseq [t :in ["b" "big" "blockquote" "body" "br" "center" "code" "dd" "div" "dl" "dt" "em" "embed"
                  "h1" "h2" "h3" "h4" "h5" "h6" "head" "hr" "i" "img" "li" "listing" "menu" "meta" "nobr"
                  "ol" "p" "pre" "ruby" "s" "small" "span" "strong" "strike" "sub" "sup" "table" "tt"
                  "u" "ul" "var"]] t true))

(def- text-types
  {"textarea" :rcdata "title" :rcdata "plaintext" :plaintext "script" :script "style" :rawtext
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

(defn rewrite
  ```The page `html` through lol_html's rewriter: the output, or nil when
  lol_html refuses the page (an ambiguous text tag in a select or
  frameset). `element` is given each start tag's element: @{:name :attrs
  (each [name raw-value], in order) :can-content :parent (the open
  element's name, nil at the top) :first-of-type}, to change with this
  module's mutations. `text` is given each text chunk, @{:text :last
  :type} (:type :data, :rcdata, :rawtext, :script, :plaintext or :cdata;
  the last chunk of a text node is empty, :last true), followed by
  whether an element each of `text-selectors` (predicates of an element's
  name) matches is open; it may set the chunk's :text or its :mut
  (`mutations`). `comments` and `doctypes` :remove drop those tokens.```
  [html &named element text text-selectors comments doctypes]
  (def s html)
  (def n (length s))
  (def selectors (or text-selectors []))
  (def out @"")
  # The rewriter: the open elements (each with its children counted by
  # name), the open elements each text selector matches, those removing
  # their content, and whether output is written.
  (def stack @[])
  (def top-children @{})
  (def open-matches (array/new-filled (length selectors) 0))
  (var removing 0)
  (var emitting true)
  (var text-pending nil)
  (defn text-chunk [body last type]
    (def chunk @{:text body :last last :type type})
    (when text (text chunk ;(map pos? open-matches)))
    (when emitting (write-token out (chunk :mut) |(buffer/push out (chunk :text)))))
  (defn flush-text []
    (when-let [type text-pending]
      (set text-pending nil)
      (text-chunk "" true type)))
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
      (text-chunk (string/slice s lexeme-start end) false text-type)
      (set text-pending text-type)
      (set lexeme-start end)))
  (defn eof [] (flush-text) (set done true))
  (defn text-eof [] (emit-text n) (eof))
  (defn raw [end]
    (flush-text)
    (when emitting (buffer/push out (string/slice s lexeme-start end)))
    (set lexeme-start end))
  (defn raw-eof [] (raw n) (eof))
  (defn markup
    "A comment or doctype lexeme ending at `end`, written unless `setting` removes it."
    [end setting]
    (flush-text)
    (when (and emitting (not= setting :remove)) (buffer/push out (string/slice s lexeme-start end)))
    (set lexeme-start end))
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
  (defn emit-tag
    "The tag lexeme ending at `p`; lexing goes on in `next` (the text state when nil)."
    [p &opt next]
    (def name (tag :name))
    (def key (name-key name))
    (set text-type :data)
    (if (= (tag :kind) :start)
      (do
        (case guard
          :default (cond (= name "select") (set guard :in-select)
                         (= name "frameset") (set guard :frameset))
          :in-select (cond (index-of name ["select" "textarea" "input" "keygen"]) (set guard :default)
                           (= name "template") (do (set guard :in-template) (set template-depth 1))
                           (ambiguous name))
          :in-template (if (= name "template") (++ template-depth) (ambiguous name))
          :frameset (unless (= name "noframes") (ambiguous name)))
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
        (cond
          (and (= guard :in-select) (= name "select")) (set guard :default)
          (and (= guard :in-template) (= name "template"))
          (if (= template-depth 1) (set guard :in-select) (-- template-depth)))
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
      (if (= (tag :kind) :start)
        (do # The start tag: its element to the handlers, then written.
          (flush-text)
          (def opens (if (= (current-ns) :html) (not (void-elements name)) (not (tag :self-closing))))
          (def parent (last stack))
          (def siblings (if parent (parent :children) top-children))
          (def el @{:name name :attrs (tag :attrs) :can-content opens :start (mutations) :end-handlers @[]
                    :parent (when parent (parent :name)) :first-of-type (nil? (siblings name))})
          (put siblings name (inc (get siblings name 0)))
          (def item @{:name name :children @{} :matches (seq [m :in selectors] (m name))})
          (when opens
            (array/push stack item)
            (eachp [i hit] (item :matches) (when hit (++ (open-matches i)))))
          (when (pos? removing) (put (el :start) :removed true))
          (when element (element el))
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
        (do # The end tag: the elements it closes and their end handlers.
          (flush-text)
          (var at nil)
          (loop [i :down-to [(dec (length stack)) 0] :until at]
            (when (= ((stack i) :name) name) (set at i)))
          (def popped (if at (array/slice stack at) @[]))
          (when at (array/remove stack at (length popped)))
          (each item popped
            (eachp [i hit] (item :matches) (when hit (-- (open-matches i))))
            (when (item :remove) (-- removing)))
          (when (and (not emitting) (zero? removing)) (set emitting true))
          (def active (filter |($ :handler) popped))
          (def token @{:name name})
          (each item (reverse active) ((item :handler) token))
          (when emitting (write-token out (token :end) |(buffer/push out (tag :raw))))
          (set emitting (zero? removing))))
      (set lexeme-start (inc p))
      (set pos (inc p))
      (set state (or next (case text-type :data :data :rawtext :rawtext :rcdata :rawtext :script :script
                            :plaintext :plaintext :cdata :cdata)))))
  (defn new-tag [kind]
    (set tag @{:kind kind :attrs @[] :self-closing false})
    (set name-start pos)
    (++ pos))
  (defn finish-name [] (put tag :raw-name (string/slice s name-start pos)) (put tag :name (lower-slice name-start pos)))
  (defn end-tag-name
    "An end tag's name in raw text, script data or its escape: back to `text` when it is not the open element's."
    [c text]
    (cond
      (nil? c) (text-eof)
      (or (ws? c) (= c 47) (= c 62))
      (if (= (name-key (lower-slice name-start pos)) last-start-key)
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
               (do (markup (inc i) comments) (set pos (inc i)) (set state :data))
               (do (markup n comments) (eof)))
      :doctype (if-let [i (string/find ">" s pos)]
                 (do (markup (inc i) doctypes) (set pos (inc i)) (set state :data))
                 (do (markup n doctypes) (eof)))
      :comment-start (case c
                       45 (do (++ pos) (set state :comment-start-dash))
                       62 (do (markup (inc pos) comments) (++ pos) (set state :data))
                       (set state :comment))
      :comment (case c
                 nil (do (markup n comments) (eof))
                 45 (do (++ pos) (set state :comment-end-dash))
                 60 (do (++ pos) (set state :comment-lt))
                 (++ pos))
      :comment-start-dash (case c
                            nil (do (markup n comments) (eof))
                            45 (do (++ pos) (set state :comment-end))
                            62 (do (markup (inc pos) comments) (++ pos) (set state :data))
                            (set state :comment))
      :comment-end-dash (case c
                          nil (do (markup n comments) (eof))
                          45 (do (++ pos) (set state :comment-end))
                          (set state :comment))
      :comment-end (case c
                     nil (do (markup n comments) (eof))
                     62 (do (markup (inc pos) comments) (++ pos) (set state :data))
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
                          nil (do (markup n comments) (eof))
                          45 (do (++ pos) (set state :comment-end-dash))
                          62 (do (markup (inc pos) comments) (++ pos) (set state :data))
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
  (unless refused out))
