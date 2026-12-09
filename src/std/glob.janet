# Glob patterns, matched against `/`-separated paths with the rules the Rust
# build's globset applied (literal separators): `*` and `?` never cross a `/`,
# `**/` stands for any number of leading directories, `/**` for everything
# under a directory and `/**/` for any directories between; `[abc]`, `[a-z]`,
# `[!a]` (or `[^a]`), `{a,b}` and `\` escapes. A `**` that is not a whole path
# segment counts as `*`.

(defn- expand-braces
  "Every pattern `{a,b}` alternatives spell, in order."
  [pattern]
  (def open (do
              (var at nil)
              (var i 0)
              (while (< i (length pattern))
                (case (pattern i)
                  (chr "\\") (++ i)
                  (chr "{") (do (set at i) (break)))
                (++ i))
              at))
  (if (nil? open)
    [pattern]
    (do
      (var depth 0)
      (var close nil)
      (def cuts @[])
      (var i open)
      (while (< i (length pattern))
        (case (pattern i)
          (chr "\\") (++ i)
          (chr "{") (++ depth)
          (chr ",") (when (= depth 1) (array/push cuts i))
          (chr "}") (do (-- depth) (when (zero? depth) (set close i) (break))))
        (++ i))
      (if (nil? close)
        (errorf "glob %q: unclosed '{'" pattern)
        (let [head (string/slice pattern 0 open)
              tail (string/slice pattern (inc close))
              bounds [open ;cuts close]]
          (mapcat (fn [j]
                    (expand-braces (string head (string/slice pattern (inc (bounds j)) (bounds (inc j))) tail)))
                  (range (dec (length bounds)))))))))

(defn- tokens
  "The pattern as [kind value] tokens: :lit, :one, :star, :rdir, :rall, :class."
  [pattern]
  (def out @[])
  (def n (length pattern))
  (var i 0)
  (while (< i n)
    (def c (pattern i))
    (cond
      (= c (chr "\\"))
      (do (when (>= (inc i) n) (errorf "glob %q: dangling '\\'" pattern))
        (array/push out [:lit (string/from-bytes (pattern (inc i)))])
        (+= i 2))
      (and (= c (chr "*")) (= (get pattern (inc i)) (chr "*")))
      (let [segment-start (or (zero? i) (= (pattern (dec i)) (chr "/")))
            after (get pattern (+ i 2))]
        (cond
          (and segment-start (nil? after)) (do (array/push out [:rall]) (+= i 2))
          (and segment-start (= after (chr "/"))) (do (array/push out [:rdir]) (+= i 3))
          (do (array/push out [:star]) (+= i 2))))
      (= c (chr "*")) (do (array/push out [:star]) (++ i))
      (= c (chr "?")) (do (array/push out [:one]) (++ i))
      (= c (chr "["))
      (do
        (var j (inc i))
        (def negate (index-of (get pattern j) [(chr "!") (chr "^")]))
        (when negate (++ j))
        (def parts @[])
        # A `]` first in the class is a member.
        (when (= (get pattern j) (chr "]")) (array/push parts (string/from-bytes (chr "]"))) (++ j))
        (while (and (< j n) (not= (pattern j) (chr "]")))
          (if (and (= (get pattern (inc j)) (chr "-")) (get pattern (+ j 2)) (not= (pattern (+ j 2)) (chr "]")))
            (do (array/push parts [:range (string/from-bytes (pattern j) (pattern (+ j 2)))]) (+= j 3))
            (do (array/push parts (string/from-bytes (pattern j))) (++ j))))
        (when (>= j n) (errorf "glob %q: unclosed '['" pattern))
        (array/push out [:class (truthy? negate) parts])
        (set i (inc j)))
      (do (array/push out [:lit (string/from-bytes c)]) (++ i))))
  out)

(defn- class-peg [parts]
  ~(+ ,;(map (fn [p] (if (string? p) ~(set ,p) ~(range ,(p 1)))) parts)))

(defn- pattern-peg
  ```A PEG grammar matching one brace-free pattern whole; `any` is what `*` and
  `?` may match (a byte, or a byte that is not `/`).```
  [pattern any]
  (def toks (tokens pattern))
  (def n (length toks))
  (def rule |(keyword "r" $))
  (def grammar @{(rule n) -1})
  (eachp [k tok] toks
    (def next (rule (inc k)))
    (def self (rule k))
    (put grammar self
         (case (tok 0)
           :lit ~(* ,(tok 1) ,next)
           :one ~(* ,any ,next)
           :star ~(+ ,next (* ,any ,self))
           :rdir ~(+ ,next (* (some (if-not "/" 1)) "/" ,self))
           :rall ~(* (any 1) ,next)
           :class (let [members (class-peg (tok 2))]
                    (if (tok 1)
                      ~(* (if-not (+ "/" ,members) 1) ,next)
                      ~(* ,members ,next))))))
  (put grammar :main (rule 0))
  (table/to-struct grammar))

(defn compile
  ```A matcher for `pattern`: a function of a path that is true when the
  pattern matches it whole. With :case-insensitive, letters match either case;
  with :literal-separator false, `*` and `?` match `/` too. Raises on a
  malformed pattern ("glob <pattern>: ...").```
  [pattern &named case-insensitive literal-separator]
  (def fold (if case-insensitive string/ascii-lower identity))
  (def any (if (= false literal-separator) 1 ~(if-not "/" 1)))
  (def pegs (map |(peg/compile (pattern-peg $ any)) (expand-braces (fold pattern))))
  (fn [path]
    (def text (fold path))
    (truthy? (some |(peg/match $ text) pegs))))

(defn match?
  "Whether `pattern` matches `path` whole (see `compile`)."
  [pattern path &named case-insensitive]
  ((compile pattern :case-insensitive case-insensitive) path))
