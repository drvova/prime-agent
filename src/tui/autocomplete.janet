# Autocomplete (pa-tui `autocomplete.rs`, `editor/autocomplete.rs`): slash
# commands while the first word of the prompt is one, `@` file mentions
# (fuzzy, below) while the word at the cursor starts with `@`, and paths for
# the word at the cursor on Tab. A suggestion list is {:kind
# :slash|:mention|:path :start col :items [{:label :detail :value}] :selected i}; accepting one replaces
# the word from :start to the cursor with the item's :value.

(import ./commands :as commands)
(import ../std/gitignore :as gitignore)

(def path-limit "The most entries a path completion lists." 200)

(defn slash
  ```The commands whose name starts with the typed `word` ("/mo"), then
  those that contain it; nil when `word` is not a slash word. `extra` are
  the session's own commands (session.commands: its prompt templates and
  `skill:` commands), {:name :description}, listed after the TUI's.```
  [word &opt extra]
  (when (string/has-prefix? "/" word)
    (def typed (string/ascii-lower (string/slice word 1)))
    (def docs (merge (tabseq [name :in commands/order] name (get-in commands/registry [name :doc]))
                     (tabseq [c :in (or extra [])] (c :name) (c :description))))
    (def names [;commands/order ;(filter |(nil? (commands/registry $)) (map |($ :name) (or extra [])))])
    (def items (map |{:label (string "/" $) :value (string "/" $ " ") :detail (docs $)}
                    [;(filter |(string/has-prefix? typed (string/ascii-lower $)) names)
                     ;(filter |(and (not (string/has-prefix? typed (string/ascii-lower $))) (string/find typed (string/ascii-lower $))) names)]))
    (unless (empty? items) items)))

(defn paths
  ```The entries that complete `word` as a path from `cwd` (`~` is `home`):
  directories end in "/", hidden ones only when the typed name starts with
  ".". Sorted, at most `path-limit`.```
  [word cwd home]
  (def full (if (and home (or (= word "~") (string/has-prefix? "~/" word))) (string home (string/slice word 1)) word))
  (def slash-at (last (string/find-all "/" full)))
  (def dir-part (if slash-at (string/slice full 0 (inc slash-at)) ""))
  (def typed-dir (if slash-at (string/slice word 0 (- (length word) (- (length full) (inc slash-at)))) ""))
  (def name-part (if slash-at (string/slice full (inc slash-at)) full))
  (def dir (cond (string/has-prefix? "/" dir-part) dir-part
                 (empty? dir-part) cwd
                 (string cwd "/" dir-part)))
  (def entries (try (os/dir dir) ([_] @[])))
  (def matches (sort (filter |(and (string/has-prefix? name-part $)
                                   (or (string/has-prefix? "." name-part) (not (string/has-prefix? "." $))))
                             entries)))
  (map (fn [e]
         (def is-dir (= :directory (os/stat (string dir (if (string/has-suffix? "/" dir) "" "/") e) :mode)))
         (def shown (string e (if is-dir "/" "")))
         {:label shown :value (string typed-dir shown) :detail nil})
       (take path-limit matches)))

(defn common-prefix
  "The longest prefix every string in `xs` shares."
  [xs]
  (if (empty? xs) ""
    (do
      (var p (first xs))
      (each x xs
        (var i 0)
        (while (and (< i (length p)) (< i (length x)) (= (p i) (x i))) (++ i))
        (set p (string/slice p 0 i)))
      p)))

# ------------------------------------------------------------------
# `@` file mentions (pa-tui `fuzzy.rs`, `autocomplete/fuzzy_file_search.rs`,
# `autocomplete/file_index.rs`): the word at the cursor starting with `@`
# is a fuzzy query over the files and directories under the session's
# folder. The folder is indexed once, off the paint path (the run loop
# builds it on a thread of its own with `file-index`), then every
# keystroke ranks the index.

(def index-cap "The most entries the file index holds; a larger tree is cut there." 50000)
(def mention-limit "The most `@` suggestions listed." 20)
(def- pruned "Directories a walk never enters." {".git" true "node_modules" true})

(def- ignore-files "The ignore files a walk reads in each directory, fd's set." [".gitignore" ".ignore" ".fdignore"])

(defn- ignore-set
  ```The rules of the ignore files in `dir`, or nil when it has none: {:rules
  :up :down}, a path under it matched as `up` joined to the path's part
  below `down` (`down` the directory relative to the index's root, `up` the
  root relative to an ancestor the rules came from).```
  [dir up down]
  (def rules (seq [f :in ignore-files
                   :let [text (try (slurp (string dir "/" f)) ([_] nil))] :when text
                   line :in (string/split "\n" text)
                   :let [r (gitignore/rule (string/trimr line "\r"))] :when r]
               r))
  (unless (empty? rules) {:rules rules :up up :down down}))

(defn- ancestor-sets
  ```The ignore sets of the directories above `cwd` up to its repository's
  root (the one holding `.git`), outermost first; none outside a repository.```
  [cwd]
  (def sets @[])
  (var dir (try (os/realpath cwd) ([_] cwd)))
  (var up "")
  (var root (os/stat (string dir "/.git")))
  (while (and (not root) (not= dir "/") (not (empty? dir)))
    (def cut (last (string/find-all "/" dir)))
    (set up (string (string/slice dir (inc cut)) "/" up))
    (set dir (if (zero? cut) "/" (string/slice dir 0 cut)))
    (when-let [found (ignore-set dir up "")] (array/insert sets 0 found))
    (set root (os/stat (string dir "/.git"))))
  (if root sets @[]))

(defn file-index
  ```The files and directories under `cwd`, relative, directories ending in
  "/", sorted; hidden ones included, `.git` and `node_modules` pruned, what
  the .gitignore, .ignore and .fdignore files of each directory (and of the
  repository's directories above `cwd`) ignore left out, symbolic links not
  followed, at most `index-cap`.```
  [cwd]
  (def out @[])
  (def queue @[["" (ancestor-sets cwd)]])
  (while (and (not (empty? queue)) (< (length out) index-cap))
    (def [rel inherited] (array/pop queue))
    (def dir (if (empty? rel) cwd (string cwd "/" rel)))
    (def sets (if-let [own (ignore-set dir "" rel)] [;inherited own] inherited))
    (each e (sort (try (os/dir dir) ([_] @[])))
      (when (>= (length out) index-cap) (break))
      (def path (string rel e))
      (def is-dir (= :directory (os/lstat (string dir "/" e) :mode)))
      (unless (or (and is-dir (pruned e))
                  (find |(gitignore/ignored? ($ :rules) (string ($ :up) (string/slice path (length ($ :down)))) is-dir)
                        sets))
        (if is-dir
          (do (array/push out (string path "/"))
            (array/insert queue 0 [(string path "/") sets]))
          (array/push out path)))))
  (sort out))

(defn- match-query
  "Score an ordered-subsequence match of `q` in `t` (lower-case strings; lower is better), or nil."
  [q t]
  (cond
    (empty? q) 0
    (> (length q) (length t)) nil
    (do
      (var qi 0)
      (var score 0)
      (var last-i nil)
      (var run 0)
      (for i 0 (length t)
        (when (and (< qi (length q)) (= (t i) (q qi)))
          (if (and last-i (= last-i (dec i)))
            (do (++ run) (-= score (* run 5)))
            (do (set run 0) (when last-i (+= score (* 2 (- i last-i 1))))))
          (when (or (zero? i) (index-of (t (dec i)) (string/bytes " \t-_./:"))) (-= score 10))
          (+= score (* i 0.1))
          (set last-i i)
          (++ qi)))
      (when (= qi (length q))
        (if (= q t) (- score 100) score)))))

(defn fuzzy-score
  ```How well `query` matches `text` (lower is better), or nil when it does
  not: every character of the query in order, case-insensitive; consecutive
  and word-start matches rank better, gaps worse. A query of letters and
  digits also matches with the two groups swapped, ranked a little lower.```
  [query text]
  (def q (string/ascii-lower query))
  (def t (string/ascii-lower text))
  (or (match-query q t)
      (let [letters (string/from-bytes ;(filter |(<= 97 $ 122) q))
            digits (string/from-bytes ;(filter |(<= 48 $ 57) q))]
        (when (and (not (empty? letters)) (not (empty? digits)) (= (length q) (+ (length letters) (length digits))))
          (when-let [s (match-query (if (<= 97 (q 0) 122) (string digits letters) (string letters digits)) t)]
            (+ s 5))))))

(defn mentions
  ```The `@` suggestions for `word` ("@src/ma") from index `entries`: a
  query with a `/` searches inside the directory before its last `/` (the
  rest fuzzy against what is under it), one without, the whole index;
  ranked by score, then by length, then by name; at most `mention-limit`.
  Accepting a file inserts `@path ` and a directory `@dir/`, which lists
  what is inside it next.```
  [word entries]
  (when (string/has-prefix? "@" word)
    (def query (string/slice word 1))
    (def cut (if-let [i (last (string/find-all "/" query))] (inc i) 0))
    (def dir (string/slice query 0 cut))
    (def rest (string/slice query cut))
    (def scored (seq [e :in entries
                      :when (and (string/has-prefix? dir e) (not= dir e))
                      :let [s (fuzzy-score rest (string/slice e cut))]
                      :when s]
                  [s (length e) e]))
    (map (fn [[_ _ e]] {:label e :value (string "@" e (if (string/has-suffix? "/" e) "" " "))})
         (take mention-limit (sort scored)))))
