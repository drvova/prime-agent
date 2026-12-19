# Readable text from HTML: what web-read shows the model. Scripts, styles and markup
# are dropped; headings, paragraphs, list items, line breaks and links keep their shape
# as light markdown; entities are decoded.

(def- named-entities
  {"amp" "&" "lt" "<" "gt" ">" "quot" "\"" "apos" "'" "nbsp" " " "mdash" "—" "ndash" "–"
   "hellip" "…" "copy" "©" "reg" "®" "rsquo" "’" "lsquo" "‘" "rdquo" "”" "ldquo" "“"})

(def- entity-peg
  (peg/compile
    ~(% (any (+ (/ (* "&#" (+ "x" "X") (<- (some :h)) ";") ,|(utf8-encode (scan-number $ 16)))
                (/ (* "&#" (<- (some :d)) ";") ,|(utf8-encode (scan-number $)))
                (/ (* "&" (<- (some :w)) ";") ,|(get named-entities $ (string "&" $ ";")))
                (<- 1))))))

(defn decode-entities [text] (first (peg/match entity-peg text)))

(defn- attribute [tag name]
  (when-let [m (peg/match ~(* (thru (* (set " \t\n") ,name (any :s) "=" (any :s)))
                              (+ (* "\"" (<- (to "\"")))
                                 (* "'" (<- (to "'")))
                                 (<- (some (if-not (set " \t\n>") 1)))))
                          tag)]
    (decode-entities (first m))))

(def- block-tags {"p" "\n\n" "div" "\n" "br" "\n" "tr" "\n" "table" "\n" "ul" "\n" "ol" "\n"
                  "section" "\n" "article" "\n" "header" "\n" "footer" "\n" "blockquote" "\n\n" "pre" "\n"})

# Tokens: comments, raw blocks (script/style/...), tags, and text.
(def- token-peg
  (peg/compile
    ~{:name (/ (<- (some (+ :w "-"))) ,string/ascii-lower)
      :comment (* "<!--" (thru "-->"))
      :doctype (* "<!" (thru ">"))
      :raw (/ (* "<" (<- (+ "script" "style" "noscript" "template" "svg")) (thru ">")
                 (thru (* "</" (backmatch) (any :s) ">")))
              ,(fn [_] [:skip]))
      :tag (/ (<- (* "<" (? (<- "/")) :name (any (if-not ">" 1)) ">"))
              ,(fn [& parts] # inner captures, then the whole tag
                 (if (= "/" (first parts)) [:close (parts 1) (last parts)] [:open (first parts) (last parts)])))
      :text (/ (<- (some (if-not "<" 1))) ,|[:text $])
      :stray (/ (<- 1) ,|[:text $])
      :main (any (+ :comment :doctype :raw :tag :text :stray))}))

(defn- squeeze-prose [text]
  (var t (peg/replace-all ~(some (set " \t")) " " text))
  (set t (peg/replace-all ~(* " " (> 0 "\n")) "" t))
  (set t (peg/replace-all ~(* "\n" (some " ")) "\n" t))
  (peg/replace-all ~(at-least 3 "\n") "\n\n" t))

# Whitespace is normalized outside code fences; preformatted text is kept as written.
(defn- squeeze [text]
  (def parts (string/split "\n```\n" (string/replace-all "\r" "" text)))
  (string/trim (string/join (seq [[i part] :pairs parts] (if (even? i) (squeeze-prose part) part)) "\n```\n")))

# {:title s :text s :links [{:text :url}]} from an HTML document.
(defn html->text [html]
  (def out @"")
  (def links @[])
  (var title nil)
  (var in-title false)
  (var link nil)
  (var pre 0)
  (each token (or (peg/match token-peg html) [])
    (match token
      [:skip] nil
      [:text text]
      (let [text (decode-entities text)]
        (cond
          in-title (set title (string (or title "") text))
          (pos? pre) (buffer/push out text)
          (buffer/push out (peg/replace-all ~(some (set " \t\r\n")) " " text)))
        (when link (put link :text (string (link :text) text))))
      [:open "title" _] (set in-title true)
      [:open "a" whole] (set link @{:url (attribute whole "href") :text ""})
      [:open "pre" _] (do (++ pre) (buffer/push out "\n```\n"))
      [:open "li" _] (buffer/push out "\n- ")
      [:open (name (peg/match ~(* "h" (range "16") -1) name)) _]
      (buffer/push out "\n\n" (string/repeat "#" (scan-number (string/slice name 1))) " ")
      [:open "img" whole] (when-let [alt (attribute whole "alt")] (buffer/push out "[image: " alt "]"))
      [:open name _] (when-let [sep (block-tags name)] (buffer/push out sep))
      [:close "title" _] (set in-title false)
      [:close "a" _] (do
                       (when (and link (link :url) (not (string/has-prefix? "#" (link :url)))
                                  (not (string/has-prefix? "javascript:" (link :url))))
                         (def label (string/trim (link :text)))
                         (array/push links {:text label :url (link :url)})
                         (unless (empty? label) (buffer/push out " (" (link :url) ")")))
                       (set link nil))
      [:close "pre" _] (do (set pre (max 0 (dec pre))) (buffer/push out "\n```\n"))
      [:close (name (peg/match ~(* "h" (range "16") -1) name)) _] (buffer/push out "\n\n")
      [:close name _] (when-let [sep (block-tags name)] (buffer/push out sep))))
  {:title (when title (string/trim title)) :text (squeeze (string out)) :links links})

# Search results from DuckDuckGo's HTML endpoint: [{:title :url :snippet}].
(defn duckduckgo-results [html]
  (def results @[])
  (def blocks (string/split "class=\"result__a\"" html))
  (each block (array/slice blocks 1)
    (def href (attribute (string " " block) "href"))
    (def title-html (first (or (peg/match ~(* (thru ">") (<- (to "</a>"))) block) [""])))
    (def snippet-html (first (or (peg/match ~(* (thru "class=\"result__snippet\"") (thru ">") (<- (to "</a>"))) block) [""])))
    (def target
      (if-let [encoded (and href (first (or (peg/match ~(* (thru "uddg=") (<- (to (+ "&" -1)))) href) [])))]
        (string (peg/replace-all ~(* "%" (<- (2 :h))) (fn [_ h] (string/from-bytes (scan-number h 16))) encoded))
        href))
    (when target
      (array/push results {:title ((html->text title-html) :text) :url target
                           :snippet ((html->text snippet-html) :text)})))
  results)

(defn http-url-parts
  "[scheme authority path] of an absolute http(s) URL (the scheme lowercased, the path
  \"/\" when empty, the query kept in it), or nil; the fragment is dropped. With :origin
  true the authority is as the URL's origin has it: lowercased, without the scheme's
  default port (:443, :80)."
  [url &named origin]
  (when-let [[scheme authority path]
             (and (bytes? url)
                  (peg/match ~(* (/ (<- (* (set "hH") (set "tT") (set "tT") (set "pP") (? (set "sS")))) ,string/ascii-lower)
                                 "://" (<- (some (if-not (set "/?#") 1))) (<- (any (if-not "#" 1))))
                             url))]
    (def authority
      (if origin
        (let [lower (string/ascii-lower authority)
              port (if (= scheme "https") ":443" ":80")]
          (if (string/has-suffix? port lower) (string/slice lower 0 (- (length lower) (length port))) lower))
        authority))
    [scheme authority (if (empty? path) "/" path)]))

# An href resolved against the http(s) page it appeared on.
(defn resolve-url [base href]
  (def [scheme authority] (or (http-url-parts base) [nil nil]))
  (def origin (when scheme (string scheme "://" authority)))
  (cond
    (nil? href) nil
    (peg/match ~(* (some (+ :w (set "+.-"))) ":") href) href
    (nil? origin) href
    (string/has-prefix? "//" href) (string scheme ":" href)
    (string/has-prefix? "/" href) (string origin href)
    (string/has-prefix? "#" href) (string (first (string/split "#" base)) href)
    (let [path (first (string/split "?" (first (string/split "#" base))))
          dir (string/slice path 0 (+ 1 (or (last (string/find-all "/" path)) (- (length path) 1))))]
      (string (if (> (length dir) (length origin)) dir (string origin "/")) href))))

(defn url-encode [text]
  (string (peg/replace-all ~(if-not (+ :w (set "-_.~")) (<- 1))
                           (fn [_ ch] (string/format "%%%02X" (ch 0))) text)))
