# CSS selection over a page read by ./web_read `parse-html`: what
# `web-crawl :extract` finds on each page (pa-core's web_crawl/extract.rs
# over spider_utils' CSS selection). A selector is a comma-separated list
# of compound selectors joined by descendant (space) or child (`>`)
# combinators; a compound is a tag or `*`, `#id`, `.class`, attribute tests
# (`[a]`, `[a=v]`, `[a~=v]`, `[a^=v]`, `[a$=v]`, `[a*=v]`, quoted or not)
# and `:first-child` / `:last-child`. A match gives the element's text
# (whitespace collapsed), or a `meta`'s `content`, a `link`'s `href`, a
# `script`'s or an `img`'s `src`. A selector that is not CSS is read as
# XPath, which gives the string value of what it selects first
# (./web_xpath).

(import ./web_read :as wr)
(import ./web_xpath :as xpath)

(def max-names "The most names one extraction takes." 100)
(def max-values "The most values kept for one name." 1000)
(def max-value-chars "Characters one value is cut at." 10000)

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
  (def v (case (el :tag)
           "meta" (a "content")
           "link" (a "href")
           "script" (a "src")
           "img" (a "src")
           nil))
  (or v
      (do (defn text [n] (if (string? n) n (string/join (map text (n :children)) " ")))
        (string/join (filter |(not= $ "") (string/split " " (string/replace-all "\n" " " (string/replace-all "\t" " " (wr/decode-entities (text el)))))) " "))))

(defn matching
  "The elements under `root` any complex selector of `selectors` (parsed) matches, in document order, at most `limit`."
  [root selectors &opt limit]
  (def out @[])
  (defn walk [node path]
    (def kids (filter table? (node :children)))
    (each el kids
      (def here [;path [el kids]])
      (when (and (or (nil? limit) (< (length out) limit)) (some |(matches? $ here) selectors))
        (array/push out el))
      (walk el here)))
  (walk root [])
  out)

(defn select
  "The values each complex selector of `selectors` (parsed) finds in `root`, in document order."
  [root selectors]
  (seq [el :in (matching root selectors max-values) :let [v (value-of el)]]
    (string/slice v 0 (min (length v) max-value-chars))))

(defn extract
  ```The values `spec` ({name selector-or-list-of-them}) finds in `html`:
  {name [values]}: its CSS selectors' matches in turn, then its XPath
  expressions' values, each trimmed and an empty one dropped (pa-core's
  web_crawl/extract.rs over spider_utils). Raises naming a selector that is
  neither CSS nor XPath, and a spec past `max-names`.```
  [html spec]
  (when (> (length spec) max-names) (errorf "extract takes at most %d names" max-names))
  (def parsed
    (tabseq [[name sel] :pairs spec]
      name (seq [s :in (if (indexed? sel) sel [sel])]
             (unless (string? s) (errorf "extract %s: a selector is a string" name))
             # CSS first, then XPath, as spider_utils' build_selectors_base.
             (if-let [css (parse s)]
               [:css css]
               (match (protect (xpath/parse s))
                 [true tree] [:xpath tree]
                 _ (errorf "extract %s: %j is neither a CSS selector nor an XPath expression" name s))))))
  (def root (wr/parse-html html))
  (table/to-struct
    (tabseq [[name sels] :pairs parsed]
      name (tuple/slice
             (take max-values
                   (seq [v :in [;(mapcat |(select root ($ 1)) (filter |(= :css ($ 0)) sels))
                                ;(keep |(xpath/select ($ 1) root) (filter |(= :xpath ($ 0)) sels))]
                         :let [t (string/trim v)]
                         :unless (empty? t)]
                     (string/slice t 0 (min (length t) max-value-chars))))))))
