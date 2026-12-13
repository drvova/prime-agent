# CSS selection over a page read by ./web_read `parse-html`: what
# `web-crawl :extract` finds on each page (pa-core's web_crawl/extract.rs
# over spider_utils' CSS selection). A selector is a comma-separated list
# of compound selectors joined by descendant (space) or child (`>`)
# combinators; a compound is a tag or `*`, `#id`, `.class`, attribute tests
# (`[a]`, `[a=v]`, `[a~=v]`, `[a^=v]`, `[a$=v]`, `[a*=v]`, quoted or not)
# and `:first-child` / `:last-child`. A match gives the element's text
# (whitespace collapsed), or a `meta`'s `content`, a `link`'s `href`, a
# `script`'s `src`, an `img`'s `[src]("alt")`. A selector that is not CSS is read as
# XPath, which gives the string value of what it selects first
# (./web_xpath).

(import ./web_read :as wr)
(import ./web_xpath :as xpath)

(def max-names "The most names one extraction takes." 100)
(def max-values "The most values kept for one name." 1000)
(def max-value-chars "Characters (not bytes) one value is cut at." 10000)
(def max-selectors "The most selectors one name lists." 20)
(def total-chars "Characters all values of one page hold together." 400000)
(def max-nesting "The deepest element nesting a page may have to be shaped or extracted from." 2000)

(defn check-nesting
  "Raise when the tree `root` (./web_read's) nests deeper than `max-nesting` elements."
  [root]
  (when (> (root :nesting) max-nesting)
    (errorf "the page nests %d elements deep, past the %d spider's parsers are given; read it without format:, transform: or extraction"
            (root :nesting) max-nesting)))

(def- grammar
  (peg/compile
    ~{:ws (any (set " \t\r\n"))
      :ident (some (+ (range "az" "AZ" "09") (set "-_") (range "\x80\xff")))
      # A type selector's name starts as a CSS identifier does: no digit,
      # nor a hyphen and a digit (`1 div 0` is XPath, not CSS).
      :tag (* (! (+ (range "09") (* "-" (range "09")))) :ident)
      :quoted (+ (* "\"" (<- (any (if-not "\"" 1))) "\"") (* "'" (<- (any (if-not "'" 1))) "'"))
      :attr (* "[" :ws (<- :ident) :ws
               (+ (* (<- (+ "~=" "^=" "$=" "*=" "|=" "=")) :ws (+ :quoted (<- :ident)) :ws "]")
                  (* (constant nil) (constant nil) "]")))
      :part (+ (/ (* "#" (<- :ident)) ,|[:id $])
               (/ (* "." (<- :ident)) ,|[:class $])
               (/ :attr ,(fn [a op v] [:attr (string/ascii-lower a) op v]))
               (/ ":first-child" ,(fn [] [:first]))
               (/ ":last-child" ,(fn [] [:last])))
      # Never empty, so the space before a comma or at the end is no combinator.
      :compound (/ (+ (* (+ (/ (<- :tag) ,|[:tag (string/ascii-lower $)]) (/ "*" ,(fn [] [:any]))) (any :part))
                      (* (constant [:any]) (some :part)))
                   ,(fn [& parts] parts))
      :combinator (+ (* :ws ">" :ws (constant :child)) (* (some (set " \t\r\n")) (constant :descendant)))
      :complex (/ (* :compound (any (* :combinator :compound))) ,(fn [& xs] xs))
      :main (* :ws (/ (* :complex (any (* :ws "," :ws :complex))) ,(fn [& cs] cs)) :ws -1)}))

(defn parse
  "Selector `s` as its list of complex selectors; nil when it is not a CSS selector this reads."
  [s]
  (unless (or (empty? (string/trim s)) (string/find ",," (string/replace-all " " "" s)))
    (when-let [m (peg/match grammar s)] (first m))))

(defn- compound? [el parts siblings]
  (all (fn [p]
         (match p
           [:any] true
           [:tag t] (= (el :tag) t)
           [:id v] (= (get-in el [:attrs "id"]) v)
           [:class v] (index-of v (string/split " " (get-in el [:attrs "class"] "")))
           [:first] (= el (first siblings))
           [:last] (= el (last siblings))
           [:attr a op v]
           (let [x (get-in el [:attrs a])]
             (and x (case op
                      nil true
                      "=" (= x v)
                      "~=" (truthy? (index-of v (string/split " " x)))
                      "^=" (string/has-prefix? v x)
                      "$=" (string/has-suffix? v x)
                      "*=" (truthy? (string/find v x))
                      "|=" (or (= x v) (string/has-prefix? (string v "-") x)))))))
       parts))

(defn- matches?
  "Whether `el` (with `ancestors`, nearest last, and each one's element siblings) is matched by complex selector `c`."
  [c path]
  # `c` is [compound comb compound ...]; matched right to left.
  (defn at [ci pi]
    (def [el siblings] (path pi))
    (when (compound? el (c ci) siblings)
      (if (zero? ci)
        true
        (let [comb (c (dec ci))]
          (if (= comb :child)
            (and (pos? pi) (at (- ci 2) (dec pi)))
            (do (var hit false)
              (var k (dec pi))
              (while (and (not hit) (>= k 0)) (when (at (- ci 2) k) (set hit true)) (-- k))
              hit))))))
  (at (dec (length c)) (dec (length path))))

(defn- value-of [el]
  (def a (el :attrs))
  # An image is `[src]("alt")` (either part alone when the other is
  # missing), as spider_utils writes one.
  (def v (case (el :tag)
           "meta" (or (a "content") "")
           "link" (a "href")
           "script" (a "src")
           "img" (let [src (string/trim (or (a "src") "")) alt (or (a "alt") "")]
                   (cond (and (not= src "") (not= alt "")) (string "[" src "](\"" alt "\")")
                         (not= src "") (string "[" src "]")
                         alt))
           nil))
  (or v
      (do (defn text [n] (if (string? n) n (string/join (map text (n :children)) " ")))
        (string/join (filter |(not= $ "") (string/split " " (string/replace-all "\n" " " (string/replace-all "\t" " " (wr/decode-entities (text el)))))) " "))))

(defn matching
  ```The elements under `root` (./web_read's tree or ./web_html5's) any
  complex selector of `selectors` (parsed) matches, in document order, at
  most `limit`; a template's contents are under it, without it as their
  parent, as scraper holds them.```
  [root selectors &opt limit]
  (def out @[])
  (defn walk [node path]
    (def kids (filter |(and (table? $) (not (string/has-prefix? "#" ($ :tag)))) (node :children)))
    (each el kids
      (def here [;path [el kids]])
      (when (and (or (nil? limit) (< (length out) limit)) (some |(matches? $ here) selectors))
        (array/push out el))
      (walk el here)
      (when-let [c (el :content)] (walk c []))))
  (walk root [])
  out)

(defn select
  "The values each complex selector of `selectors` (parsed) finds in `root`, in document order."
  [root selectors]
  (map value-of (matching root selectors max-values)))

(defn parse-spec
  ```The `spec` ({name selector-or-list-of-them}, `who`'s `key` option) checked
  and parsed: {name [[:css parsed] or [:xpath tree] ...]}. A spec of the
  wrong shape or past the bounds, and a selector that is neither CSS nor
  XPath, raise with pa-core's words.```
  [spec who key]
  (unless (dictionary? spec) (errorf "%s %s must map names to CSS selectors or XPath expressions" who key))
  (unless (<= 1 (length spec) max-names) (errorf "%s %s takes 1 to %d names" who key max-names))
  (tabseq [[name sel] :pairs spec]
    name (let [sels (cond (string? sel) [sel] (indexed? sel) sel
                          (errorf "%s %s %j must be a selector or a list of them" who key (string name)))]
           (unless (<= 1 (length sels) max-selectors)
             (errorf "%s %s %j takes 1 to %d selectors" who key (string name) max-selectors))
           (seq [s :in sels]
             (unless (string? s) (errorf "%s %s %j takes selector strings" who key (string name)))
             # CSS first, then XPath, as spider_utils' build_selectors_base.
             (if-let [css (and (<= (length s) 1000) (parse s))]
               [:css css]
               (match (and (<= (length s) 1000) (protect (xpath/parse s)))
                 [true tree] [:xpath tree]
                 _ (errorf "%s %s %j: %j is neither a CSS selector nor an XPath expression" who key (string name) s)))))))

(defn- character-starts
  "The byte offsets where each UTF-8 character of `s` starts."
  [s]
  (seq [i :range [0 (length s)] :unless (= 0x80 (band (s i) 0xC0))] i))

(defn extract
  ```The values `spec` (`parse-spec`'s input) finds in `html`: {name
  [values]}: its CSS selectors' matches in turn, then its XPath
  expressions' values, each trimmed, an empty one dropped and one past
  `max-value-chars` cut with "…" (pa-core's web_crawl/extract.rs over
  spider_utils). Raises as `parse-spec` does (`who` and `key` name the
  option, web.crawl's extract by default), for a page nested past
  `max-nesting`, and when the values pass `total-chars`.```
  [html spec &opt who key]
  (def parsed (parse-spec spec (or who "web.crawl") (or key "extract")))
  (def root (wr/parse-html html :depth (inc max-nesting)))
  (check-nesting root)
  (var chars 0)
  (table/to-struct
    (tabseq [[name sels] :pairs parsed]
      name (let [kept (tuple/slice
                        (take max-values
                              (seq [v :in [;(mapcat |(select root ($ 1)) (filter |(= :css ($ 0)) sels))
                                           ;(keep |(xpath/select ($ 1) root) (filter |(= :xpath ($ 0)) sels))]
                                    :let [t (string/trim v)]
                                    :unless (empty? t)]
                                # Counted in characters, as pa-core counts them: the
                                # byte where the character past the bound starts.
                                (if-let [cut (get (character-starts t) max-value-chars)]
                                  (string (string/slice t 0 cut) "…")
                                  t))))]
             (+= chars (sum (map |(length (character-starts $)) kept)))
             (when (> chars total-chars)
               (errorf "the selectors found more than %d chars on the page; narrow them (at %j)" total-chars (string name)))
             kept))))
