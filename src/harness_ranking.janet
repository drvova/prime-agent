# Harness relevance ranking (pa-core refinement/ranking.rs and the kernel's
# harness search): the query terms a text yields, their inverse document
# frequency over the entries ranked, an entry's score, the digest's order of
# one kind's entries, and `harness-query`'s search.
#
# An entry is the continual harness's {:kind :name :text} (src/continual.janet);
# one a refinement wrote also has :title and :path. The fields scored are the
# title (:title, else :name), the content (:text) and the identifier
# ("<path> <name>"). Lowercasing is ASCII's: Janet has no Unicode case table,
# so a non-ASCII letter matches only in the case it was written.

(import ./tui/width :as width)

(def digest-entry-limit "Entries of one kind a digest shows (DEFAULT_OVERVIEW_ENTRY_LIMIT)." 3)
(def search-limit "The most entries a search returns by default." 10)

(def- cjk-ranges
  [[0x3040 0x30ff] [0x3400 0x4dbf] [0x4e00 0x9fff] [0xf900 0xfaff] [0xac00 0xd7af]
   [0x20000 0x2a6df] [0x2a700 0x2b73f] [0x2b740 0x2b81f] [0x2b820 0x2ceaf] [0x2ceb0 0x2ebef]
   [0x2ebf0 0x2ee5f] [0x2f800 0x2fa1f] [0x30000 0x3134f] [0x31350 0x323af] [0x323b0 0x3347f]])

# Non-ASCII punctuation, symbols and spaces: they separate words as ASCII's do.
(def- separator-ranges
  [[0x80 0xbf] [0xd7 0xd7] [0xf7 0xf7] [0x2000 0x2bff] [0x3000 0x303f] [0xfe30 0xfe4f]
   [0xff00 0xff0f] [0xff1a 0xff20] [0xff3b 0xff40] [0xff5b 0xff65] [0xfffd 0xfffd]
   [0x1f000 0x1faff]])

(defn- in-ranges? [ranges cp] (truthy? (find (fn [[lo hi]] (<= lo cp hi)) ranges)))

(defn cjk? "Whether codepoint `cp` is CJK (a run of it has no spaces between words)." [cp]
  (in-ranges? cjk-ranges cp))

(defn- word-char? [cp]
  (if (< cp 0x80)
    (or (<= 48 cp 57) (<= 97 cp 122) (<= 65 cp 90))
    (not (in-ranges? separator-ranges cp))))

(defn- runs
  "The lowercased word runs of `text` as arrays of [cp text], split where CJK meets another script."
  [text]
  (def s (string/ascii-lower text))
  (def out @[])
  (var run nil)
  (var i 0)
  (while (< i (length s))
    (def [cp n] (width/utf8-at s i))
    (if (word-char? cp)
      (do
        (when (or (nil? run) (not= (cjk? cp) (cjk? (first (last run)))))
          (set run @[])
          (array/push out run))
        (array/push run [cp (string/slice s i (+ i n))]))
      (set run nil))
    (+= i n))
  out)

(defn- run-text [run] (string/join (map last run)))

(defn- bigrams [run]
  (if (= 1 (length run))
    [(run-text run)]
    (seq [i :range [0 (dec (length run))]] (run-text (slice run i (+ i 2))))))

(defn- distinct-terms [terms]
  (def seen @{})
  (filter |(unless (seen $) (put seen $ true)) terms))

(defn query-terms
  ```The distinct lowercase terms of `text`, in order: each word run of four
  characters or more, and each CJK run's overlapping bigrams.```
  [text]
  (distinct-terms
    (mapcat |(cond (cjk? (first (first $))) (bigrams $)
                   (>= (length $) 4) [(run-text $)]
                   [])
            (runs text))))

(defn search-terms
  ```A search query's terms, each weighing 1: a CJK run's bigrams (a lone CJK
  character itself), an ASCII run from three characters, a run of another
  script from two.```
  [query]
  (def terms @{})
  (each run (runs query)
    (cond
      (cjk? (first (first run))) (each t (bigrams run) (put terms t 1))
      (>= (length run) (if (all |(< (first $) 0x80) run) 3 2)) (put terms (run-text run) 1)))
  terms)

(defn digest-terms
  ```The digest's relevance terms ({term weight}): the goal's objective weighs
  3, then the newest four texts (newest first) 2, 1.5, 1, 1; a term keeps its
  first weight, and at most 48 terms are kept.```
  [objective recent-newest-first]
  (def terms @{})
  (defn add [text weight]
    (var full false)
    (each t (query-terms (or text ""))
      (if (and (>= (length terms) 48) (nil? (terms t)))
        (set full true)
        (unless (or full (terms t)) (put terms t weight)))))
  (add objective 3)
  (var weight 2)
  (each text (take 4 recent-newest-first)
    (add text weight)
    (set weight (max 1 (- weight 0.5))))
  terms)

(defn- fields [entry]
  [(string/ascii-lower (or (entry :title) (entry :name) ""))
   (string/ascii-lower (or (entry :text) ""))
   (string/ascii-lower (string (or (entry :path) "") " " (or (entry :name) "")))])

(defn term-idf
  ```Inverse document frequency of each term over `entries`: ln(1 + documents
  / matches). A term no entry matches is absent.```
  [entries terms]
  (def matches @{})
  (each e entries
    (def fs (fields e))
    (eachk t terms
      (when (find |(string/find t $) fs) (put matches t (inc (get matches t 0))))))
  (tabseq [[t n] :pairs matches] t (math/log (+ 1 (/ (length entries) n)))))

(defn score
  ```entry`'s relevance to `terms` ({term weight}): per matching term its
  weight times its idf (1 when `idf` is nil or lacks it) times 1 + 0.5 per
  field beyond the first it appears in.```
  [entry terms &opt idf]
  (def fs (fields entry))
  (var total 0)
  (eachp [t weight] terms
    (def n (count |(string/find t $) fs))
    (when (pos? n)
      (+= total (* weight (get idf t 1) (+ 1 (* 0.5 (dec n)))))))
  total)

# The cross-session entry before the session's own of the same name (Rust's
# merged map orders the global id before its local: twin).
(defn- sort-key [e] (string (or (e :path) "") "\0" (or (e :title) (e :name) "") "\0" (e :name) "\0" (get e :scope "global")))

(defn ranked
  ```One kind's `entries` in the digest's order: by relevance to `terms`
  (the kind's own entries are the idf corpus) when there are any, then by
  path, title and name.```
  [entries terms]
  (if (or (nil? terms) (empty? terms))
    (sort-by sort-key (array ;entries))
    (let [idf (term-idf entries terms)
          scored (map |[(score $ terms idf) (sort-key $) $] entries)]
      (map last (sort scored (fn [[sa ka] [sb kb]] (or (> sa sb) (and (= sa sb) (< ka kb)))))))))

(defn search
  ```entries` matching `query`, best first, at most `limit`: the query's terms
  weighted by their idf over `entries`; ties go to the entry written last.```
  [entries query &opt limit]
  (default limit search-limit)
  (def idf (term-idf entries (search-terms query)))
  (def scored (filter |(pos? (first $)) (map |[(score $ idf) (get $ :at 0) $] entries)))
  (map last (take limit (sort scored (fn [[sa ta] [sb tb]] (or (> sa sb) (and (= sa sb) (> ta tb))))))))
